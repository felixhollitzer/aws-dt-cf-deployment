#!/usr/bin/env bash
# Deletes every dt-test-* stack whose expires-at tag (ISO 8601 UTC) lies in the past, including the
# secrets Secrets Manager would otherwise keep in their recovery window (scripts/dt.sh down).
#
# Usage: scripts/destroy-expired.sh           (or: make destroy-expired)
#   DRY_RUN=1      only list what would be deleted
#   GRACE_HOURS=n  keep stacks until n hours after their expiry (default 0)
#   REGION         AWS region (default eu-central-1)
#
# Stacks without a valid expires-at tag are reported and left alone. Exit code 1 if a deletion failed.
set -euo pipefail

REGION=${REGION:-eu-central-1}
HERE=$(cd "$(dirname "$0")" && pwd)
grace=${GRACE_HOURS:-0}
[[ "$grace" =~ ^[0-9]+$ ]] || {
  echo "GRACE_HOURS must be a whole number" >&2
  exit 2
}

now=$(date -u +%s)
cutoff_epoch=$((now - grace * 3600))
if cutoff=$(date -u -d "@$cutoff_epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null); then :; else
  cutoff=$(date -u -r "$cutoff_epoch" +%Y-%m-%dT%H:%M:%SZ)
fi
iso='^20[0-9]{2}-[01][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z$'

# The backticks are JMESPath JSON literals, not command substitution.
# shellcheck disable=SC2016
stacks=$(aws --region "$REGION" cloudformation describe-stacks --output text \
  --query 'Stacks[?starts_with(StackName, `"dt-test-"`)].[StackName, StackStatus, join(`","`, Tags[?Key==`"expires-at"`].Value || `[]`)]')

expired=()
while IFS=$'\t' read -r name status expires; do
  [[ -n "$name" ]] || continue
  if [[ ! "$expires" =~ $iso ]]; then
    echo "skip   $name ($status): no valid expires-at tag"
  elif [[ "$expires" < "$cutoff" ]]; then
    echo "expired $name ($status): expires-at $expires"
    expired+=("$name")
  else
    echo "keep   $name ($status): expires-at $expires"
  fi
done <<<"$stacks"

if ((${#expired[@]} == 0)); then
  echo "Nothing to delete (cutoff $cutoff)."
  exit 0
fi
if [[ "${DRY_RUN:-0}" == 1 ]]; then
  echo "DRY_RUN=1: would delete ${expired[*]}"
  exit 0
fi

failed=0
for name in "${expired[@]}"; do
  echo "--- deleting $name"
  ENV=${name#dt-test-} REGION=$REGION "$HERE/dt.sh" down || failed=1
done
exit "$failed"
