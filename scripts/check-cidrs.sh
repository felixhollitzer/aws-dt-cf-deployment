#!/bin/sh
# Validates the AllowedCidrs list before it reaches CloudFormation.
#
# Usage: scripts/check-cidrs.sh "203.0.113.0/24,198.51.100.7/32"
#
# Rejects: anything but IPv4 CIDRs, whitespace, host bits outside the prefix (203.0.113.5/24),
# /0 ranges, duplicates, and pairs that Fn::ForEach would turn into the same logical ID
# (&{Cidr} keeps only letters and digits: 1.12.3.0/24 and 11.2.3.0/24 both become
# HttpsIngress1123024). Prints the list unchanged on success.
set -eu

list=${1:-}
if [ -z "$list" ]; then
  echo "check-cidrs: no CIDRs given; set CIDRS=a.b.c.d/nn[,...] (for example your office or VPN egress range)" >&2
  exit 2
fi

printf '%s\n' "$list" | awk '
  function fail(msg) { print "check-cidrs: " msg > "/dev/stderr"; bad = 1 }
  {
    if ($0 ~ /[ \t]/) { fail("no spaces allowed in the list: \"" $0 "\""); exit }
    n = split($0, cidrs, ",")
    for (i = 1; i <= n; i++) {
      c = cidrs[i]
      if (c !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) { fail("not an IPv4 CIDR: \"" c "\""); continue }
      split(c, parts, "/")
      prefix = parts[2] + 0
      split(parts[1], o, ".")
      ok = (parts[2] ~ /^(0|[1-9][0-9]?)$/ && prefix <= 32)
      for (j = 1; j <= 4; j++) if (o[j] !~ /^(0|[1-9][0-9]*)$/ || o[j] + 0 > 255) ok = 0
      if (!ok) { fail("not an IPv4 CIDR: \"" c "\""); continue }
      if (prefix == 0) { fail(c " opens the environment to the whole internet; list the ranges that need access"); continue }
      addr = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
      size = 2 ^ (32 - prefix)
      if (addr % size != 0) {
        net = addr - addr % size
        fail(c " has host bits set; did you mean " int(net / 16777216) "." int(net / 65536) % 256 "." int(net / 256) % 256 "." net % 256 "/" prefix "?")
        continue
      }
      if (c in seen) { fail("duplicate entry " c); continue }
      seen[c] = 1
      id = c
      gsub(/[^0-9]/, "", id)
      if (id in ids) { fail(c " and " ids[id] " both map to the logical ID HttpsIngress" id "; merge or split one of the ranges"); continue }
      ids[id] = c
    }
  }
  END { exit bad }
'
printf '%s\n' "$list"
