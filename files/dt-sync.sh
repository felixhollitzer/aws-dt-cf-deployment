#!/bin/bash
# Keeps the instance in step with its stack, without AWS credentials. Installed by cfn-init as
# /opt/dependency-track/dt-sync.sh; bootstrap.sh runs it once during the setup (--setup) and
# installs dt-sync.timer, which runs it every minute.
#
#   AllowedCidrs  Caddy answers only these ranges: a second check behind the security group. The
#                 list goes to allowed-cidrs.env; a running Caddy container is recreated when the
#                 list changes (`./dt up CIDRS=...`), so Caddy follows within about a minute.
#   ExpiresAt     Once it has passed, the instance powers itself off. EC2 then stops it, because the
#                 template sets InstanceInitiatedShutdownBehavior: stop. `./dt up TTL=...` moves the
#                 time and starts the instance again.
#
# Both values come from the DtSync metadata of the stack's Instance resource. cfn-get-metadata needs
# no credentials: CloudFormation limits the call to the stack the instance belongs to. If a value
# cannot be read or is invalid, nothing changes (no new allowlist, no power-off).
#
# Local testing: DT_STACK_ENV, DT_APP_DIR, DT_CFN_GET_METADATA, DT_POWEROFF and DT_LOCK override the
# defaults.
set -euo pipefail

STACK_ENV=${DT_STACK_ENV:-/etc/dependency-track/stack.env}
APP_DIR=${DT_APP_DIR:-/opt/dependency-track}
CFN_GET_METADATA=${DT_CFN_GET_METADATA:-/opt/aws/bin/cfn-get-metadata}
LOCK=${DT_LOCK:-/run/dt-sync.lock}
ALLOWLIST=$APP_DIR/allowed-cidrs.env

ISO='^20[0-9]{2}-[01][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z$'
# Only IPv4 CIDRs reach the Caddyfile: the value is expanded there before parsing.
CIDR='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'

log() { printf '%s dt-sync: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
compose() { docker compose --project-directory "$APP_DIR" -f "$APP_DIR/docker-compose.yml" "$@"; }

# valid_cidrs <space-separated list>: at least one entry, every entry an IPv4 CIDR.
valid_cidrs() {
  local cidr n=0
  for cidr in $1; do
    [[ "$cidr" =~ $CIDR ]] || return 1
    n=$((n + 1))
  done
  ((n > 0))
}

# The list in the running Caddy container; empty if Caddy is not running.
running_cidrs() {
  local id
  id=$(compose ps -q caddy 2>/dev/null) || return 0
  [[ -n "$id" ]] || return 0
  docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$id" | sed -n 's/^DT_ALLOWED_CIDRS=//p'
}

sync_allowlist() {
  local cidrs=$1 setup=$2 running
  if ! valid_cidrs "$cidrs"; then
    log "AllowedCidrs in the stack metadata is invalid; keeping the current list: '$cidrs'"
    return 1
  fi
  if [[ "$(cat "$ALLOWLIST" 2>/dev/null)" != "DT_ALLOWED_CIDRS=$cidrs" ]]; then
    printf 'DT_ALLOWED_CIDRS=%s\n' "$cidrs" >"$ALLOWLIST.new"
    chmod 0644 "$ALLOWLIST.new"
    mv -f "$ALLOWLIST.new" "$ALLOWLIST"
    log "allowed ranges: $cidrs"
  fi
  # During the setup, bootstrap.sh starts the containers itself.
  [[ "$setup" == 0 ]] || return 0
  running=$(running_cidrs)
  if [[ -n "$running" && "$running" != "$cidrs" ]]; then
    log "Caddy still allows '$running'; recreating it with '$cidrs'"
    compose up -d --no-deps --force-recreate caddy
  fi
}

check_expiry() {
  local expires=$1 setup=$2 now msg
  if [[ ! "$expires" =~ $ISO ]]; then
    log "ExpiresAt in the stack metadata is invalid; not powering off: '$expires'"
    return 1
  fi
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [[ "$setup" == 1 ]]; then
    log "the instance powers itself off after $expires"
  elif [[ ! "$now" < "$expires" ]]; then
    msg="DT-EXPIRED: ExpiresAt $expires has passed; powering off. The instance stops; the stack and its data remain."
    echo "$msg" >/dev/console 2>/dev/null || true
    log "$msg"
    ${DT_POWEROFF:-systemctl poweroff}
  fi
}

main() {
  local setup=0
  case "${1:-}" in
    "") ;;
    --setup) setup=1 ;;
    *)
      echo "usage: $0 [--setup]" >&2
      exit 2
      ;;
  esac
  # shellcheck source=/dev/null
  source "$STACK_ENV"
  : "${STACK_NAME:?}" "${AWS_REGION:?}"

  # One run at a time (the timer and the setup can overlap).
  exec 9>"$LOCK"
  flock 9

  local json expires cidrs rc=0
  json=$("$CFN_GET_METADATA" --stack "$STACK_NAME" --resource Instance --region "$AWS_REGION" --key DtSync)
  expires=$(jq -r '.ExpiresAt // ""' <<<"$json")
  cidrs=$(jq -r '.AllowedCidrs // ""' <<<"$json")
  sync_allowlist "$cidrs" "$setup" || rc=1
  check_expiry "$expires" "$setup" || rc=1
  return "$rc"
}

main "$@"
