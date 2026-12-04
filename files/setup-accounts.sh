#!/bin/bash
# Creates the local accounts of a Dependency-Track 5.2.x test environment through its REST API.
#
#   1. Break-glass admin: the default "admin"/"admin" account (password change forced on first
#      login) gets the password from the admin-password secret.
#   2. LOCAL_USERS: managed users with a random initial password and "force password change",
#      members of team "testers". Initial passwords go to the user-passwords secret (JSON map).
#   3. CREATE_CI_API_KEY=true: team "ci" with BOM_UPLOAD and PROJECT_CREATION_UPLOAD only, and
#      one team API key, stored in the ci-api-key secret.
#
# Installed by cfn-init as /opt/dependency-track/setup-accounts.sh; run by bootstrap.sh once the
# API answers through Caddy. Idempotent: safe to run again after a reboot or a failed run.
# Secrets never appear on the command line or in the output: they are passed through environment
# variables, stdin and files in a private temporary directory.
#
# Endpoints and payloads checked against the OpenAPI document served by Dependency-Track 5.2.2
# (GET /api/openapi.json) and exercised against a running 5.2.2 instance.
set -Eeuo pipefail
umask 077

STACK_ENV=${DT_STACK_ENV:-/etc/dependency-track/stack.env}
DATA_ROOT=${DT_DATA_ROOT:-/var/lib/dependency-track}
HTTPS_PORT=${HTTPS_PORT:-443}
FAILURE_FILE=${DT_FAILURE_FILE:-/run/dependency-track-setup.failure}
CERT="$DATA_ROOT/tls/cert.pem"

# Must match the SecretString placeholder in template.yaml.
PLACEHOLDER=PENDING_SETUP
USER_EMAIL_DOMAIN=dt-test.invalid

TESTER_PERMISSIONS=(
  VIEW_PORTFOLIO PORTFOLIO_MANAGEMENT BOM_UPLOAD PROJECT_CREATION_UPLOAD
  VIEW_VULNERABILITY VULNERABILITY_ANALYSIS
  VIEW_POLICY_VIOLATION POLICY_VIOLATION_ANALYSIS POLICY_MANAGEMENT
)
CI_PERMISSIONS=(BOM_UPLOAD PROJECT_CREATION_UPLOAD)

CURRENT_STEP=accounts

log() { printf '%s dt-accounts: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
step() { CURRENT_STEP=$1; log "step: $1"; }
die() { log "$*"; return 1; }

on_error() {
  local rc=$?
  printf '%s\n' "$CURRENT_STEP" >"$FAILURE_FILE" 2>/dev/null || true
  log "FAILED in step '$CURRENT_STEP' (exit code $rc)"
  exit "$rc"
}
trap on_error ERR

# shellcheck source=/dev/null
source "$STACK_ENV"
: "${AWS_REGION:?}" "${PUBLIC_IP:?}" "${ADMIN_PASSWORD_SECRET_ARN:?}" "${USER_PASSWORDS_SECRET_ARN:?}"
LOCAL_USERS=${LOCAL_USERS:-}
CREATE_CI_API_KEY=${CREATE_CI_API_KEY:-false}
CI_API_KEY_SECRET_ARN=${CI_API_KEY_SECRET_ARN:-}

WORK=$(mktemp -d /tmp/dt-accounts.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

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

# --- AWS Secrets Manager -------------------------------------------------------------------------

# get_secret <arn> <file>: the secret value goes into a private file, not into the output.
get_secret() {
  # Retries cover IAM propagation of the instance role right after the stack created it.
  retry 12 10 aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$1" \
    --query SecretString --output text >"$2"
}

# put_secret <arn> <file>
put_secret() {
  retry 6 10 aws secretsmanager put-secret-value --region "$AWS_REGION" --secret-id "$1" \
    --secret-string "file://$2" >/dev/null
}

# --- Dependency-Track REST API -------------------------------------------------------------------

# api <method> <path> [curl options...]: response body in $WORK/body, status in $HTTP_STATUS.
# Talks to Caddy over loopback and verifies the environment's own certificate.
api() {
  local method=$1 path=$2
  shift 2
  HTTP_STATUS=$(curl -sS -o "$WORK/body" -w '%{http_code}' --max-time 60 \
    --cacert "$CERT" --connect-to "$PUBLIC_IP:443:127.0.0.1:$HTTPS_PORT" \
    -X "$method" "$@" "https://$PUBLIC_IP/api$path")
}

# authenticated API call (bearer token header kept in a file, not on the command line)
api_auth() {
  local method=$1 path=$2
  shift 2
  api "$method" "$path" -H "@$WORK/auth-header" "$@"
}

# login <username> <password>: on success stores the bearer token header in $WORK/auth-header.
login() {
  DT_USER=$1 DT_PASS=$2 jq -jn '"username=\(env.DT_USER|@uri)&password=\(env.DT_PASS|@uri)"' >"$WORK/form"
  api POST /v1/user/login -H 'Content-Type: application/x-www-form-urlencoded' --data-binary "@$WORK/form"
  if [[ "$HTTP_STATUS" != 200 ]]; then
    return 1
  fi
  printf 'Authorization: Bearer %s\n' "$(<"$WORK/body")" >"$WORK/auth-header"
}

# ensure_team <name>: prints the team UUID, creating the team if needed.
ensure_team() {
  DT_TEAM=$1 jq -n '{name: env.DT_TEAM}' >"$WORK/team.json"
  api_auth PUT /v1/team -H 'Content-Type: application/json' --data-binary "@$WORK/team.json"
  case "$HTTP_STATUS" in
    201) jq -er '.uuid' "$WORK/body" ;;
    409)
      # "Team already exists": 5.2.2 returns its UUID as teamUuid; fall back to the team list.
      if ! jq -er '.teamUuid // empty' "$WORK/body" 2>/dev/null; then
        api_auth GET /v1/team
        [[ "$HTTP_STATUS" == 200 ]] || die "listing teams failed (HTTP $HTTP_STATUS)"
        jq -er --arg n "$1" 'first(.[] | select(.name == $n) | .uuid)' "$WORK/body"
      fi
      ;;
    *) die "creating team $1 failed (HTTP $HTTP_STATUS)" ;;
  esac
}

# ensure_permissions <team-uuid> <permission...>: 200 = added, 304 = already assigned.
ensure_permissions() {
  local team=$1 permission
  shift
  for permission in "$@"; do
    api_auth POST "/v1/permission/$permission/team/$team"
    [[ "$HTTP_STATUS" == 200 || "$HTTP_STATUS" == 304 ]] ||
      die "adding $permission to team $team failed (HTTP $HTTP_STATUS)"
  done
}

# --- 1. Break-glass admin ------------------------------------------------------------------------

ensure_admin() {
  step accounts-admin
  get_secret "$ADMIN_PASSWORD_SECRET_ARN" "$WORK/admin-password"
  local password
  password=$(<"$WORK/admin-password")
  ((${#password} >= 16)) || die "admin-password secret is shorter than 16 characters"

  if login admin "$password"; then
    log "admin password is already set"
    return 0
  fi
  # First start: default credentials, password change forced on first login.
  if ! login admin admin && [[ "$(<"$WORK/body")" == FORCE_PASSWORD_CHANGE ]]; then
    DT_PASS=$password jq -jn \
      '"username=admin&password=admin&newPassword=\(env.DT_PASS|@uri)&confirmPassword=\(env.DT_PASS|@uri)"' \
      >"$WORK/form"
    api POST /v1/user/forceChangePassword \
      -H 'Content-Type: application/x-www-form-urlencoded' --data-binary "@$WORK/form"
    [[ "$HTTP_STATUS" == 200 ]] || die "changing the default admin password failed (HTTP $HTTP_STATUS)"
  fi
  login admin "$password" || die "admin login failed (HTTP $HTTP_STATUS); neither the secret nor the default password works"
  log "admin password set from the admin-password secret"
}

# --- 2. Local users ------------------------------------------------------------------------------

new_password() {
  # 24 random characters from [A-Za-z0-9]
  local pw=""
  while ((${#pw} < 24)); do
    pw+=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')
  done
  printf '%s' "${pw:0:24}"
}

# user_payload <username> <password-file>: JSON body for creating or resetting a managed user.
user_payload() {
  DT_USER=$1 DT_PASS=$(<"$2") DT_DOMAIN=$USER_EMAIL_DOMAIN jq -n '{
    username: env.DT_USER, fullname: env.DT_USER, email: "\(env.DT_USER)@\(env.DT_DOMAIN)",
    newPassword: env.DT_PASS, confirmPassword: env.DT_PASS,
    forcePasswordChange: true, nonExpiryPassword: false, suspended: false
  }' >"$WORK/user.json"
}

ensure_users() {
  step accounts-users
  local users=() user team exists known
  IFS=',' read -r -a users <<<"$LOCAL_USERS"
  if ((${#users[@]} == 0)); then
    log "no local users requested"
    return 0
  fi

  team=$(ensure_team testers)
  ensure_permissions "$team" "${TESTER_PERMISSIONS[@]}"

  get_secret "$USER_PASSWORDS_SECRET_ARN" "$WORK/passwords.json"
  if ! jq -e 'type == "object"' "$WORK/passwords.json" >/dev/null 2>&1; then
    echo '{}' >"$WORK/passwords.json" # placeholder: nothing stored yet
  fi

  api_auth GET /v1/user/managed
  [[ "$HTTP_STATUS" == 200 ]] || die "listing managed users failed (HTTP $HTTP_STATUS)"
  cp "$WORK/body" "$WORK/managed-users.json"

  for user in "${users[@]}"; do
    user=${user//[[:space:]]/}
    [[ -n "$user" ]] || continue
    exists=$(jq --arg u "$user" 'any(.[]; .username == $u)' "$WORK/managed-users.json")
    known=$(jq --arg u "$user" 'has($u)' "$WORK/passwords.json")

    if [[ "$known" == false ]]; then
      # Store the initial password before using it, so a failed run never loses it.
      new_password >"$WORK/pw"
      DT_PASS=$(<"$WORK/pw") jq --arg u "$user" '.[$u] = env.DT_PASS' "$WORK/passwords.json" >"$WORK/passwords.new"
      mv -f "$WORK/passwords.new" "$WORK/passwords.json"
      put_secret "$USER_PASSWORDS_SECRET_ARN" "$WORK/passwords.json"
    else
      jq -j --arg u "$user" '.[$u]' "$WORK/passwords.json" >"$WORK/pw"
    fi

    if [[ "$exists" == false ]]; then
      user_payload "$user" "$WORK/pw"
      api_auth PUT /v1/user/managed -H 'Content-Type: application/json' --data-binary "@$WORK/user.json"
      [[ "$HTTP_STATUS" == 201 ]] || die "creating user $user failed (HTTP $HTTP_STATUS)"
      log "created user $user"
    elif [[ "$known" == false ]]; then
      # The user exists but its password was never stored (interrupted run): reset it.
      user_payload "$user" "$WORK/pw"
      api_auth POST /v1/user/managed -H 'Content-Type: application/json' --data-binary "@$WORK/user.json"
      [[ "$HTTP_STATUS" == 200 ]] || die "resetting the password of $user failed (HTTP $HTTP_STATUS)"
      log "reset the initial password of $user"
    else
      log "user $user already exists; keeping its password"
    fi

    jq -n --arg t "$team" '{uuid: $t}' >"$WORK/membership.json"
    api_auth POST "/v1/user/$user/membership" -H 'Content-Type: application/json' --data-binary "@$WORK/membership.json"
    [[ "$HTTP_STATUS" == 200 || "$HTTP_STATUS" == 304 ]] ||
      die "adding $user to team testers failed (HTTP $HTTP_STATUS)"
  done
}

# --- 3. CI API key -------------------------------------------------------------------------------

ensure_ci_key() {
  step accounts-ci-key
  if [[ "$CREATE_CI_API_KEY" != true ]]; then
    log "no CI API key requested"
    return 0
  fi
  [[ -n "$CI_API_KEY_SECRET_ARN" ]] || die "CI_API_KEY_SECRET_ARN is not set"

  local team public_id
  team=$(ensure_team ci)
  ensure_permissions "$team" "${CI_PERMISSIONS[@]}"

  get_secret "$CI_API_KEY_SECRET_ARN" "$WORK/ci-key"
  if [[ "$(<"$WORK/ci-key")" != "$PLACEHOLDER" ]]; then
    printf 'X-Api-Key: %s\n' "$(<"$WORK/ci-key")" >"$WORK/key-header"
    api GET /v1/team/self -H "@$WORK/key-header"
    if [[ "$HTTP_STATUS" == 200 ]] && [[ "$(jq -r '.uuid' "$WORK/body")" == "$team" ]]; then
      log "stored CI API key is valid"
      return 0
    fi
    log "stored CI API key does not work (HTTP $HTTP_STATUS); creating a new one"
  fi

  # Keys of team "ci" that are not in the secret cannot be read again: remove them.
  api_auth GET "/v1/team/$team"
  [[ "$HTTP_STATUS" == 200 ]] || die "reading team ci failed (HTTP $HTTP_STATUS)"
  for public_id in $(jq -r '.apiKeys[]?.publicId // empty' "$WORK/body"); do
    api_auth DELETE "/v1/team/key/$public_id"
    [[ "$HTTP_STATUS" == 204 || "$HTTP_STATUS" == 404 ]] || die "deleting API key failed (HTTP $HTTP_STATUS)"
  done

  api_auth PUT "/v1/team/$team/key"
  [[ "$HTTP_STATUS" == 201 ]] || die "creating the CI API key failed (HTTP $HTTP_STATUS)"
  jq -j '.key' "$WORK/body" >"$WORK/ci-key"
  public_id=$(jq -r '.publicId' "$WORK/body")
  put_secret "$CI_API_KEY_SECRET_ARN" "$WORK/ci-key"

  api_auth POST "/v1/team/key/$public_id/comment" -H 'Content-Type: text/plain' \
    --data-binary 'Created by setup-accounts.sh; value in the ci-api-key secret'
  log "created CI API key $public_id (team ci) and stored it in Secrets Manager"
}

main() {
  ensure_admin
  ensure_users
  ensure_ci_key
  step accounts-done
  log "accounts are set up"
}

main "$@"
