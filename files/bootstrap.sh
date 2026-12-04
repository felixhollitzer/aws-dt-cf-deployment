#!/bin/bash
# Sets up a Dependency-Track 5.2.x test environment on Amazon Linux 2023 (arm64).
#
# Installed by cfn-init as /opt/dependency-track/bootstrap.sh and run once as root. The user data
# then sends cfn-signal; on failure it sends the failed step from $FAILURE_FILE as the signal's
# unique ID and copies the end of this script's output to the serial console. Every step checks what
# already exists, so running the script again is safe.
# The script never prints secret values.
#
# Local testing without AWS: DT_STACK_ENV, DT_APP_DIR, DT_DATA_ROOT, HTTPS_PORT and
# DT_SKIP_HOST_SETUP=1 (skip dnf/systemd/Compose installation) override the defaults.
set -Eeuo pipefail
umask 077

STACK_ENV=${DT_STACK_ENV:-/etc/dependency-track/stack.env}
APP_DIR=${DT_APP_DIR:-/opt/dependency-track}
DATA_ROOT=${DT_DATA_ROOT:-/var/lib/dependency-track}
HTTPS_PORT=${HTTPS_PORT:-443}
FAILURE_FILE=${DT_FAILURE_FILE:-/run/dependency-track-setup.failure}

# Docker Compose is not packaged for Amazon Linux 2023. The plugin comes from Docker's official
# compose-bin image ("only contains the compose binary"), pinned by its multi-arch index digest.
COMPOSE_VERSION=5.8.1
COMPOSE_BIN_IMAGE="docker/compose-bin:v${COMPOSE_VERSION}@sha256:37ba7d58d1177e10aa5a1bd0053aab6b8c4e09f20f24f5f27b5684bd430164cb"
COMPOSE_PLUGIN=/usr/local/lib/docker/cli-plugins/docker-compose

POSTGRES_UID=70      # "postgres" in the postgres:*-alpine image
APISERVER_UID=1000   # dependencytrack/apiserver runs as 1000:0
CERT_MARGIN_DAYS=30  # certificate validity = until ExpiresAt + this margin

CURRENT_STEP=start

log() { printf '%s dt-bootstrap: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
step() { CURRENT_STEP=$1; log "step: $1"; }

on_error() {
  local rc=$?
  # setup-accounts.sh records its own, more precise step (accounts-admin, accounts-users, ...).
  if [[ "$CURRENT_STEP" != accounts || ! -s "$FAILURE_FILE" ]]; then
    printf '%s\n' "$CURRENT_STEP" >"$FAILURE_FILE" 2>/dev/null || true
  fi
  log "FAILED in step '$CURRENT_STEP' (exit code $rc)"
  # Container states (no container logs: they can contain data values). The user data copies the
  # end of this output to the serial console, the only debugging channel: there is no shell access.
  if [[ "$CURRENT_STEP" =~ ^(start-containers|https-check|accounts)$ ]]; then
    compose ps --all --format 'table {{.Service}}\t{{.Status}}' >&2 2>/dev/null || true
  fi
  exit "$rc"
}
trap on_error ERR

# retry <attempts> <delay-seconds> <command...>
retry() {
  local attempts=$1 delay=$2 n=1
  shift 2
  until "$@"; do
    if ((n >= attempts)); then
      return 1
    fi
    log "attempt $n/$attempts failed: $1 ... (retrying in ${delay}s)"
    sleep "$delay"
    n=$((n + 1))
  done
}

compose() { docker compose --project-directory "$APP_DIR" -f "$APP_DIR/docker-compose.yml" "$@"; }

load_config() {
  step config
  # shellcheck source=/dev/null
  source "$STACK_ENV"
  : "${AWS_REGION:?}" "${PUBLIC_IP:?}" "${EXPIRES_AT:?}" "${TLS_CERT_PARAM:?}" "${TLS_FINGERPRINT_PARAM:?}"
  : "${APISERVER_IMAGE_TAG:?}" "${FRONTEND_IMAGE_TAG:?}" "${POSTGRES_IMAGE_TAG:?}" "${CADDY_IMAGE_TAG:?}"
}

install_host_packages() {
  step packages
  # No remote access: the AMI ships SSM Agent, which could register the instance through Default Host
  # Management Configuration even though the instance role has no Systems Manager permissions.
  # TODO(verify): the AL2023 AMI ships it as the RPM amazon-ssm-agent (README, Verification notes).
  if rpm -q amazon-ssm-agent >/dev/null 2>&1; then
    retry 5 15 dnf remove -y amazon-ssm-agent
  fi
  # Also stops an agent installed some other way, and keeps it from coming back.
  systemctl mask --now amazon-ssm-agent >/dev/null 2>&1 || true
  if systemctl is-active --quiet amazon-ssm-agent; then
    log "SSM Agent is still running"
    return 1
  fi
  retry 5 15 dnf install -y docker jq openssl
  systemctl enable --now docker
}

install_compose() {
  step compose-plugin
  if [[ "$(docker compose version --short 2>/dev/null || true)" == "$COMPOSE_VERSION" ]]; then
    return 0
  fi
  retry 5 20 docker pull -q "$COMPOSE_BIN_IMAGE" >/dev/null
  local cid
  cid=$(docker create "$COMPOSE_BIN_IMAGE" none)
  install -d -m 0755 "$(dirname "$COMPOSE_PLUGIN")"
  docker cp "$cid:/docker-compose" "$COMPOSE_PLUGIN.tmp"
  docker rm "$cid" >/dev/null
  chmod 0755 "$COMPOSE_PLUGIN.tmp"
  mv -f "$COMPOSE_PLUGIN.tmp" "$COMPOSE_PLUGIN"
  [[ "$(docker compose version --short)" == "$COMPOSE_VERSION" ]]
}

prepare_dirs() {
  step directories
  install -d -m 0755 "$DATA_ROOT"
  install -d -m 0700 -o "$POSTGRES_UID" -g "$POSTGRES_UID" "$DATA_ROOT/postgres"
  # API server data: KEK keyset (keys/) and local file storage (storage/).
  install -d -m 0700 -o "$APISERVER_UID" -g 0 "$DATA_ROOT/apiserver"
  install -d -m 0700 "$DATA_ROOT/tls" "$DATA_ROOT/caddy" "$DATA_ROOT/caddy/data" "$DATA_ROOT/caddy/config" "$DATA_ROOT/secrets"
  install -d -m 0500 -o "$POSTGRES_UID" -g "$POSTGRES_UID" "$DATA_ROOT/secrets/postgres"
  install -d -m 0500 -o "$APISERVER_UID" -g 0 "$DATA_ROOT/secrets/apiserver"
}

db_password() {
  step db-password
  local pg="$DATA_ROOT/secrets/postgres/db-password" api="$DATA_ROOT/secrets/apiserver/db-password"
  if [[ ! -s "$pg" ]]; then
    if [[ -n "$(ls -A "$DATA_ROOT/postgres")" ]]; then
      log "database exists but its password file is missing"
      return 1
    fi
    local tmp
    tmp=$(mktemp "$DATA_ROOT/secrets/.db-password.XXXXXX")
    openssl rand -hex 32 >"$tmp"
    install -m 0400 -o "$POSTGRES_UID" -g "$POSTGRES_UID" "$tmp" "$pg"
    rm -f "$tmp"
  fi
  # One copy per container user, each readable only by that uid.
  if ! cmp -s "$pg" "$api"; then
    install -m 0400 -o "$APISERVER_UID" -g 0 "$pg" "$api"
  fi
}

certificate() {
  step certificate
  local cert="$DATA_ROOT/tls/cert.pem" key="$DATA_ROOT/tls/key.pem"
  if [[ -s "$cert" && -s "$key" ]] &&
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null &&
    openssl x509 -in "$cert" -noout -ext subjectAltName | grep -q "IP Address:${PUBLIC_IP}\$"; then
    log "keeping the existing certificate"
  else
    local now expires days
    now=$(date -u +%s)
    expires=$(date -u -d "$EXPIRES_AT" +%s)
    days=$(((expires - now + 86399) / 86400))
    ((days > 0)) || days=0
    days=$((days + CERT_MARGIN_DAYS))
    log "creating a self-signed certificate for IP:$PUBLIC_IP, valid for $days days"
    rm -f "$key.new" "$cert.new"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -sha256 -nodes \
      -days "$days" -keyout "$key.new" -out "$cert.new" \
      -subj "/O=Dependency-Track test environment/CN=$PUBLIC_IP" \
      -addext "subjectAltName=IP:$PUBLIC_IP" \
      -addext "basicConstraints=critical,CA:FALSE" \
      -addext "keyUsage=critical,digitalSignature" \
      -addext "extendedKeyUsage=serverAuth" 2>/dev/null
    chmod 0600 "$key.new"
    chmod 0644 "$cert.new"
    mv -f "$key.new" "$key"
    mv -f "$cert.new" "$cert"
  fi
}

publish_certificate() {
  step publish-certificate
  local cert="$DATA_ROOT/tls/cert.pem" fingerprint
  fingerprint=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 | cut -d= -f2)
  # The certificate and its fingerprint are public. The private key never leaves the instance.
  # Retries cover IAM propagation of the instance role right after the stack created it.
  retry 12 10 aws ssm put-parameter --region "$AWS_REGION" --name "$TLS_CERT_PARAM" \
    --type String --overwrite --value "file://$cert" >/dev/null
  retry 12 10 aws ssm put-parameter --region "$AWS_REGION" --name "$TLS_FINGERPRINT_PARAM" \
    --type String --overwrite --value "$fingerprint" >/dev/null
  log "certificate SHA-256 fingerprint: $fingerprint"
}

write_compose_env() {
  step compose-env
  local mem_mb
  mem_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
  # Half of the memory for the API server (JVM heap = 80% of that), PostgreSQL sized from the rest.
  cat >"$APP_DIR/.env.new" <<EOF
APISERVER_IMAGE_TAG=$APISERVER_IMAGE_TAG
FRONTEND_IMAGE_TAG=$FRONTEND_IMAGE_TAG
POSTGRES_IMAGE_TAG=$POSTGRES_IMAGE_TAG
CADDY_IMAGE_TAG=$CADDY_IMAGE_TAG
PUBLIC_IP=$PUBLIC_IP
HTTPS_PORT=$HTTPS_PORT
DT_DATA_ROOT=$DATA_ROOT
APISERVER_MEMORY=$((mem_mb / 2))m
POSTGRES_SHARED_BUFFERS=$((mem_mb / 8))MB
POSTGRES_EFFECTIVE_CACHE_SIZE=$((mem_mb * 3 / 8))MB
EOF
  mv -f "$APP_DIR/.env.new" "$APP_DIR/.env"
}

start_stack() {
  step pull-images
  retry 5 30 compose pull --quiet
  step start-containers
  # Waits until every container is running and healthy (the first start runs schema migrations).
  compose up -d --wait --wait-timeout 1200
}

check_https() {
  step https-check
  # Through Caddy and the self-signed certificate, exactly as a client would, but over loopback:
  # the security group does not let the instance reach its own Elastic IP.
  local curl_tls=(--cacert "$DATA_ROOT/tls/cert.pem" --connect-to "$PUBLIC_IP:443:127.0.0.1:$HTTPS_PORT")
  retry 30 10 curl -fsS -o /dev/null --max-time 10 "${curl_tls[@]}" "https://$PUBLIC_IP/api/version"
  retry 6 10 curl -fsS -o /dev/null --max-time 10 "${curl_tls[@]}" "https://$PUBLIC_IP/"
}

setup_accounts() {
  step accounts
  DT_STACK_ENV="$STACK_ENV" DT_DATA_ROOT="$DATA_ROOT" HTTPS_PORT="$HTTPS_PORT" \
    "$APP_DIR/setup-accounts.sh"
}

main() {
  load_config
  if [[ "${DT_SKIP_HOST_SETUP:-0}" != 1 ]]; then
    install_host_packages
    install_compose
  fi
  prepare_dirs
  db_password
  certificate
  publish_certificate
  write_compose_env
  start_stack
  check_https
  setup_accounts
  step finished
  rm -f "$FAILURE_FILE"
  log "Dependency-Track is ready at https://$PUBLIC_IP"
}

main "$@"
