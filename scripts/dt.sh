#!/usr/bin/env bash
# Implements the Makefile targets (see `make help`). Settings come from the environment; the Makefile
# exports its variables: ENV, TTL, CIDRS, USERS, CI_KEY, INSTANCE_TYPE, VOLUME_GB, PARAMS, OWNER,
# DEBUG, NAME, TAIL, SERVICE, REGION.
#
# Nothing secret is written to disk: admin/user/ci-key print the value from Secrets Manager to stdout.
# Works with bash 3.2 (macOS) and AWS CLI v2.
set -euo pipefail

REGION=${REGION:-eu-central-1}
ENV=${ENV:-}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$HERE")
TEMPLATE=$ROOT/template.yaml
STACK=""
STATUS=""
STACK_ID=""

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}
warn() { printf 'warning: %s\n' "$*" >&2; }
aws_() { aws --region "$REGION" "$@"; }

need_env() {
  [[ -n "$ENV" ]] || die "set ENV=<name>, for example: make $1 ENV=alice"
  local re='^[a-z0-9]([a-z0-9-]{0,22}[a-z0-9])?$'
  [[ "$ENV" =~ $re ]] || die "ENV='$ENV' is invalid: 1-24 lowercase letters, digits and hyphens"
  STACK=dt-test-$ENV
}

# Sets STATUS and STACK_ID; both empty if the stack does not exist. Other errors abort.
load_stack() {
  local out rc=0
  out=$(aws_ cloudformation describe-stacks --stack-name "$STACK" \
    --query 'Stacks[0].[StackStatus,StackId]' --output text 2>&1) || rc=$?
  if ((rc == 0)); then
    read -r STATUS STACK_ID <<<"$out"
  elif [[ "$out" == *"does not exist"* ]]; then
    STATUS="" STACK_ID=""
  else
    printf '%s\n' "$out" >&2
    exit 1
  fi
}

require_stack() {
  load_stack
  [[ -n "$STATUS" ]] || die "$STACK does not exist (make list shows all environments)"
}

# output <OutputKey>: prints the stack output, empty if it does not exist.
output() {
  local value
  value=$(aws_ cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'] | [0].OutputValue" --output text)
  [[ "$value" == None ]] && value=""
  printf '%s\n' "$value"
}

# instance_id: prints the instance ID of the stack.
instance_id() {
  local id
  id=$(output InstanceId)
  [[ -n "$id" ]] || die "$STACK has no instance (status $STATUS)"
  printf '%s\n' "$id"
}

get_secret() {
  aws_ secretsmanager get-secret-value --secret-id "$1" --query SecretString --output text
}

fingerprint() {
  aws_ ssm get-parameter --name "/dt-test/$ENV/tls-fingerprint" --query Parameter.Value --output text 2>/dev/null || true
}

# --- up / preview ---------------------------------------------------------------------------------

# Creation-only settings: they configure the first boot; changing them later would not change
# the running environment (or would replace the instance), so `up` ignores them on updates.
CREATE_ONLY_KEYS=" LocalUsers CreateCiApiKey VolumeSizeGb ApiServerImageTag FrontendImageTag PostgresImageTag CaddyImageTag LatestAmiId "
UPDATE_KEYS=" AllowedCidrs InstanceType "
MANAGED_KEYS=" EnvName ExpiresAt PinnedAmiId "

PARAM_KEYS=()
PARAM_VALUES=()

# set_param <key> <value>: later calls override earlier ones (make variables override PARAMS).
set_param() {
  local i
  for ((i = 0; i < ${#PARAM_KEYS[@]}; i++)); do
    if [[ "${PARAM_KEYS[i]}" == "$1" ]]; then
      PARAM_VALUES[i]=$2
      return 0
    fi
  done
  PARAM_KEYS+=("$1")
  PARAM_VALUES+=("$2")
}

get_param() {
  local i
  for ((i = 0; i < ${#PARAM_KEYS[@]}; i++)); do
    if [[ "${PARAM_KEYS[i]}" == "$1" ]]; then
      printf '%s\n' "${PARAM_VALUES[i]}"
      return 0
    fi
  done
  return 1
}

# read_params_file <file>: reads a file in the format of params.example.json, a JSON list of
# "Key=Value" strings with one entry per line (also accepted by `aws cloudformation deploy
# --parameter-overrides file://...`).
read_params_file() {
  local file=$1 line n=0
  local skip='^[[:space:]]*[][]?[[:space:]]*$'
  local entry='^[[:space:]]*"([A-Za-z0-9]+)=([^"\\]*)",?[[:space:]]*$'
  [[ -r "$file" ]] || die "cannot read PARAMS file '$file'"
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    [[ "$line" =~ $skip ]] && continue
    [[ "$line" =~ $entry ]] || die "$file line $n: expected one \"Key=Value\" entry per line, as in params.example.json"
    case $MANAGED_KEYS in
      *" ${BASH_REMATCH[1]} "*) die "$file line $n: ${BASH_REMATCH[1]} is set by make (use ENV= and TTL=)" ;;
    esac
    set_param "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  done <"$file"
}

show_failure() {
  printf '\nDeployment of %s failed. Recent failure events (newest first):\n' "$STACK" >&2
  aws_ cloudformation describe-stack-events --stack-name "$STACK" --max-items 60 \
    --query "StackEvents[?ends_with(ResourceStatus, 'FAILED')].[Timestamp,LogicalResourceId,ResourceStatusReason]" \
    --output table >&2 || true
  local id
  id=$(aws_ cloudformation describe-stack-resource --stack-name "$STACK" --logical-resource-id Instance \
    --query StackResourceDetail.PhysicalResourceId --output text 2>/dev/null || true)
  if [[ -n "$id" && "$id" != None ]]; then
    printf '\nSetup result on the serial console of %s:\n' "$id" >&2
    aws_ ec2 get-console-output --latest --instance-id "$id" --query Output --output text 2>/dev/null |
      grep -E 'DT-SETUP-FAILED|dt-bootstrap: (FAILED|step:)' | tail -n 5 >&2 || echo "  (not available)" >&2
  fi
  cat >&2 <<EOF

A failed setup shows up as a FAILURE signal on "Instance" with the unique ID failed-<step>.
EOF
  if [[ "${DEBUG:-0}" == 1 ]]; then
    cat >&2 <<EOF
DEBUG=1: the stack was not rolled back. Look around, then delete it:
  make shell ENV=$ENV     then: sudo tail -n 100 /var/log/cfn-init-cmd.log /var/log/cloud-init-output.log
  make logs ENV=$ENV
  make down ENV=$ENV
EOF
  else
    cat >&2 <<EOF
The stack rolls back and deletes what it created. Run \`make down ENV=$ENV\` once the rollback has
finished, then \`make up ... DEBUG=1\` to keep a failed instance for inspection.
EOF
  fi
}

cmd_up() {
  local preview=${1:-0}
  need_env "$([[ "$preview" == 1 ]] && echo preview || echo up)"
  [[ -f "$TEMPLATE" ]] || die "missing $TEMPLATE"
  "$HERE/embed-files.sh" --check "$TEMPLATE" >/dev/null ||
    die "template.yaml does not contain the current files/; run 'make build'"
  local size
  size=$(wc -c <"$TEMPLATE" | tr -d ' ')
  ((size < 51200)) || die "template.yaml has $size bytes; aws cloudformation deploy needs an S3 bucket above 51,200"

  local expires
  expires=$("$HERE/expires-at.sh" "${TTL:-72}")

  load_stack
  local mode=create
  case $STATUS in
    "" | REVIEW_IN_PROGRESS) mode=create ;;
    ROLLBACK_COMPLETE | ROLLBACK_FAILED | ROLLBACK_IN_PROGRESS | CREATE_FAILED | DELETE_*)
      die "$STACK is in state $STATUS and cannot be updated; run 'make down ENV=$ENV' first" ;;
    *_IN_PROGRESS) die "$STACK is busy ($STATUS); try again when it has finished" ;;
    *) mode=update ;;
  esac

  [[ -n "${PARAMS:-}" ]] && read_params_file "$PARAMS"
  [[ -n "${CIDRS:-}" ]] && set_param AllowedCidrs "$CIDRS"
  [[ -n "${USERS:-}" ]] && set_param LocalUsers "$USERS"
  [[ -n "${CI_KEY:-}" ]] && set_param CreateCiApiKey "$CI_KEY"
  [[ -n "${INSTANCE_TYPE:-}" ]] && set_param InstanceType "$INSTANCE_TYPE"
  [[ -n "${VOLUME_GB:-}" ]] && set_param VolumeSizeGb "$VOLUME_GB"

  local cidrs
  if cidrs=$(get_param AllowedCidrs); then
    "$HERE/check-cidrs.sh" "$cidrs" >/dev/null || exit 1
  elif [[ "$mode" == create ]]; then
    die "set CIDRS=<ip-range>[,...] (the ranges that may reach the environment), or AllowedCidrs in PARAMS"
  fi

  local overrides=("EnvName=$ENV" "ExpiresAt=$expires")
  local i key ignored="" iid="" state="" ami="" described
  for ((i = 0; i < ${#PARAM_KEYS[@]}; i++)); do
    key=${PARAM_KEYS[i]}
    if [[ "$mode" == update && "$CREATE_ONLY_KEYS" == *" $key "* ]]; then
      ignored="$ignored $key"
    elif [[ "$CREATE_ONLY_KEYS$UPDATE_KEYS" == *" $key "* ]]; then
      overrides+=("$key=${PARAM_VALUES[i]}")
    else
      die "unknown parameter '$key'"
    fi
  done
  [[ -z "$ignored" ]] || warn "ignored on an existing environment (only used at creation):$ignored"

  if [[ "$mode" == update ]]; then
    iid=$(instance_id)
    described=$(aws_ ec2 describe-instances --instance-ids "$iid" \
      --query 'Reservations[0].Instances[0].[ImageId,State.Name]' --output text)
    read -r ami state <<<"$described"
    [[ "$ami" == ami-* ]] || die "could not read the AMI of instance $iid"
    # CloudFormation resolves LatestAmiId again on every update; keep the AMI the instance runs.
    overrides+=("PinnedAmiId=$ami")
  fi

  local owner=${OWNER:-${USER:-unknown}}
  local args=(cloudformation deploy --template-file "$TEMPLATE" --stack-name "$STACK"
    --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND
    --parameter-overrides "${overrides[@]}"
    --tags project=dependency-track-test "environment=$ENV" "owner=$owner"
    managed-by=cloudformation "expires-at=$expires")
  [[ "${DEBUG:-0}" == 1 ]] && args+=(--disable-rollback)

  if [[ "$preview" == 1 ]]; then
    local out changeset
    args+=(--no-execute-changeset)
    echo "Creating a change set for $STACK ($mode, expires-at=$expires); nothing is executed."
    out=$(aws_ "${args[@]}") || {
      printf '%s\n' "$out"
      exit 1
    }
    changeset=$(printf '%s\n' "$out" | grep -o 'arn:aws[a-z-]*:cloudformation:[^ ]*:changeSet/[^ ]*' | head -n 1 || true)
    if [[ -z "$changeset" ]]; then
      printf '%s\n' "$out"
      return 0
    fi
    aws_ cloudformation describe-change-set --change-set-name "$changeset" \
      --query 'Changes[].ResourceChange.[Action,LogicalResourceId,ResourceType,Replacement]' --output table
    cat <<EOF
Not executed. Apply with \`make up\` and the same variables (it creates a fresh change set).
Discard:  aws cloudformation delete-change-set --region $REGION --change-set-name $changeset
EOF
    [[ "$mode" == create ]] && echo "The stack now exists in REVIEW_IN_PROGRESS without resources; \`make down ENV=$ENV\` removes it."
    return 0
  fi

  if [[ "$mode" == create ]]; then
    echo "Creating $STACK in $REGION (expires-at $expires). This returns once Dependency-Track is"
    echo "running and the accounts exist (the stack allows up to 45 minutes for that)."
  else
    echo "Updating $STACK (new expires-at $expires)."
  fi
  if ! aws_ "${args[@]}"; then
    show_failure
    exit 1
  fi

  if [[ "$mode" == update && "$state" == stopped ]]; then
    echo "The instance was stopped (expired); starting it again."
    aws_ ec2 start-instances --instance-ids "$iid" >/dev/null
    aws_ ec2 wait instance-running --instance-ids "$iid"
    echo "Running. Dependency-Track needs a few minutes after boot before it answers."
  elif [[ "$mode" == update && -n "$state" && "$state" != running ]]; then
    warn "the instance is $state; check again with 'make info ENV=$ENV'"
  fi

  cat <<EOF

Dependency-Track: $(output Url)
Certificate SHA-256 fingerprint (compare before accepting the browser warning):
  $(fingerprint)
Instance stops at: $expires (UTC); \`make down ENV=$ENV\` deletes everything.

Next steps:
  make cert ENV=$ENV                 save the certificate to certs/$ENV.pem (curl --cacert, CI)
  make admin ENV=$ENV                password of the break-glass user "admin"
  make user ENV=$ENV NAME=<user>     initial password of a tester (change forced at first login)
  make ci-key ENV=$ENV               API key of team "ci" (BOM upload)
EOF
}

# --- down -----------------------------------------------------------------------------------------

# TODO(verify): CloudFormation may leave deleted secrets in a recovery window; remove this stack's for good.
# Secret names end with the stack's UUID, so other and newer stacks with the same ENV are untouched.
purge_secrets() {
  local uuid=${STACK_ID##*/} arns arn
  arns=$(aws_ secretsmanager list-secrets --include-planned-deletion \
    --filters "Key=name,Values=dt-test/$ENV/" \
    --query "SecretList[?DeletedDate && ends_with(Name, '-$uuid')].ARN" --output text)
  for arn in $arns; do
    [[ "$arn" == None ]] && continue
    aws_ secretsmanager delete-secret --secret-id "$arn" --force-delete-without-recovery >/dev/null
    echo "Removed secret ${arn##*:secret:} from its recovery window."
  done
}

cmd_down() {
  need_env down
  load_stack
  if [[ -z "$STATUS" ]]; then
    echo "$STACK does not exist."
    return 0
  fi
  echo "Deleting $STACK ($STATUS) with all its data. This takes a few minutes."
  aws_ cloudformation delete-stack --stack-name "$STACK_ID"
  if ! aws_ cloudformation wait stack-delete-complete --stack-name "$STACK_ID"; then
    aws_ cloudformation describe-stack-events --stack-name "$STACK_ID" --max-items 30 \
      --query "StackEvents[?ends_with(ResourceStatus, 'FAILED')].[Timestamp,LogicalResourceId,ResourceStatusReason]" \
      --output table >&2 || true
    die "deleting $STACK failed; fix the cause above and run 'make down ENV=$ENV' again"
  fi
  purge_secrets
  if [[ -f "$ROOT/certs/$ENV.pem" ]]; then
    rm -f "$ROOT/certs/$ENV.pem"
    echo "Removed certs/$ENV.pem."
  fi
  echo "$STACK deleted."
}

# --- read-only helpers ----------------------------------------------------------------------------

cmd_list() {
  aws_ cloudformation describe-stacks --output table --query "sort_by(Stacks[?starts_with(StackName, 'dt-test-')], &StackName)[].{
    Stack: StackName, Status: StackStatus,
    ExpiresAt: Tags[?Key=='expires-at'] | [0].Value, Owner: Tags[?Key=='owner'] | [0].Value,
    Url: Outputs[?OutputKey=='Url'] | [0].OutputValue}"
}

cmd_info() {
  need_env info
  require_stack
  echo "$STACK: $STATUS"
  aws_ cloudformation describe-stacks --stack-name "$STACK" --output table \
    --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]'
  local id
  id=$(output InstanceId)
  if [[ -n "$id" ]]; then
    echo "Instance state: $(aws_ ec2 describe-instances --instance-ids "$id" \
      --query 'Reservations[0].Instances[0].State.Name' --output text)"
  fi
  echo "Certificate SHA-256 fingerprint: $(fingerprint)"
}

cmd_cert() {
  need_env cert
  require_stack
  local dir=$ROOT/certs tmp fp
  mkdir -p "$dir"
  tmp=$(mktemp "$dir/.$ENV.XXXXXX")
  if ! aws_ ssm get-parameter --name "/dt-test/$ENV/tls-cert" --query Parameter.Value --output text >"$tmp" ||
    ! grep -q -- '-----BEGIN CERTIFICATE-----' "$tmp"; then
    rm -f "$tmp"
    die "no certificate published yet for $ENV (setup still running or failed)"
  fi
  fp=$(fingerprint)
  if command -v openssl >/dev/null 2>&1; then
    local local_fp
    local_fp=$(openssl x509 -in "$tmp" -noout -fingerprint -sha256 | cut -d= -f2)
    if [[ "$local_fp" != "$fp" ]]; then
      rm -f "$tmp"
      die "the certificate ($local_fp) does not match the published fingerprint ($fp); not saved"
    fi
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$dir/$ENV.pem"
  echo "Saved certs/$ENV.pem"
  echo "SHA-256 fingerprint: $fp"
  echo "Use it with: curl --cacert certs/$ENV.pem $(output Url)/api/version"
}

cmd_admin() {
  need_env admin
  require_stack
  echo "user: admin   (break-glass account; testers use their own accounts)" >&2
  get_secret "$(output AdminPasswordSecretArn)"
}

cmd_user() {
  need_env user
  [[ -n "${NAME:-}" ]] || die "set NAME=<username>, for example: make user ENV=$ENV NAME=alice"
  local re='^[a-z0-9][a-z0-9._-]{0,63}$'
  [[ "$NAME" =~ $re ]] || die "invalid NAME '$NAME'"
  require_stack
  local map password
  map=$(get_secret "$(output UserPasswordsSecretArn)")
  if command -v jq >/dev/null 2>&1; then
    password=$(printf '%s' "$map" | jq -r --arg u "$NAME" '.[$u] // empty')
  else
    # The instance writes {"name": "<alphanumeric password>", ...}.
    password=$(printf '%s' "$map" | tr -d '\n' |
      sed -n "s/.*\"${NAME//./\\.}\"[[:space:]]*:[[:space:]]*\"\([A-Za-z0-9]*\)\".*/\1/p")
  fi
  [[ -n "$password" ]] || die "no initial password for '$NAME' (is the user in LocalUsers?)"
  echo "user: $NAME   (initial password; Dependency-Track asks for a new one at first login)" >&2
  printf '%s\n' "$password"
}

cmd_ci_key() {
  need_env ci-key
  require_stack
  local arn key
  arn=$(output CiApiKeySecretArn)
  [[ -n "$arn" ]] || die "$STACK was created with CreateCiApiKey=false"
  key=$(get_secret "$arn")
  [[ "$key" != PENDING_SETUP ]] || die "the CI API key has not been created yet (setup still running or failed)"
  echo "API key of team \"ci\" (BOM_UPLOAD, PROJECT_CREATION_UPLOAD); send it as header X-Api-Key" >&2
  printf '%s\n' "$key"
}

cmd_shell() {
  need_env shell
  require_stack
  local id
  id=$(instance_id)
  echo "Session Manager shell on $id. Dependency-Track lives in /opt/dependency-track:" >&2
  echo "  sudo docker compose --project-directory /opt/dependency-track logs -f apiserver" >&2
  exec aws --region "$REGION" ssm start-session --target "$id"
}

cmd_logs() {
  need_env logs
  local tail=${TAIL:-100} service=${SERVICE:-}
  [[ "$tail" =~ ^[0-9]+$ ]] || die "TAIL must be a number"
  case $service in
    "" | apiserver | frontend | postgres | caddy) ;;
    *) die "SERVICE must be one of apiserver, frontend, postgres, caddy" ;;
  esac
  require_stack
  local id cid status
  id=$(instance_id)
  # Run Command returns at most 24,000 characters of output; keep the newest part.
  local remote="cd /opt/dependency-track && docker compose logs --no-color --timestamps --tail $tail $service 2>&1 | tail -c 23500"
  cid=$(aws_ ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
    --comment "dt-test logs" --parameters "{\"commands\":[\"$remote\"]}" \
    --query Command.CommandId --output text)
  sleep 2
  aws_ ssm wait command-executed --command-id "$cid" --instance-id "$id" 2>/dev/null || true
  status=$(aws_ ssm get-command-invocation --command-id "$cid" --instance-id "$id" --query Status --output text)
  aws_ ssm get-command-invocation --command-id "$cid" --instance-id "$id" \
    --query StandardOutputContent --output text
  [[ "$status" == Success ]] || die "command status $status (is the instance running? make info ENV=$ENV)"
  echo "(last $tail lines per container; follow live with 'make shell ENV=$ENV')" >&2
}

main() {
  local cmd=${1:-}
  case $cmd in
    up) cmd_up 0 ;;
    preview) cmd_up 1 ;;
    down) cmd_down ;;
    list) cmd_list ;;
    info) cmd_info ;;
    cert) cmd_cert ;;
    admin) cmd_admin ;;
    user) cmd_user ;;
    ci-key) cmd_ci_key ;;
    shell) cmd_shell ;;
    logs) cmd_logs ;;
    *) die "usage: $0 up|preview|down|list|info|cert|admin|user|ci-key|shell|logs (use the Makefile)" ;;
  esac
}

main "$@"
