#!/bin/sh
# Prints now + <hours> as an ISO 8601 UTC timestamp (YYYY-MM-DDTHH:MM:SSZ), rounded down to the minute
# (EventBridge Scheduler's at() has minute precision). Works with GNU date (Linux) and BSD date (macOS).
#
# Usage: scripts/expires-at.sh <hours>      e.g. scripts/expires-at.sh 72
set -eu

hours=${1:-}
case $hours in
  '' | *[!0-9]*)
    echo "expires-at: TTL must be a whole number of hours, got '$hours'" >&2
    exit 2
    ;;
esac
# The certificate is valid until ExpiresAt + 30 days at the time of creation; 30 days keeps the
# environment short-lived and well inside that.
if [ "$hours" -lt 1 ] || [ "$hours" -gt 720 ]; then
  echo "expires-at: TTL must be between 1 and 720 hours (30 days), got $hours" >&2
  exit 2
fi

now=$(date -u +%s)
at=$((now + hours * 3600))
at=$((at - at % 60))
fmt=+%Y-%m-%dT%H:%M:%SZ

if date -u -d "@$at" "$fmt" >/dev/null 2>&1; then
  date -u -d "@$at" "$fmt" # GNU
else
  date -u -r "$at" "$fmt" # BSD
fi
