#!/bin/sh
# Embeds files/* into template.yaml. Every block
#     # BEGIN EMBED <path> ...
#     content: <base64 of the gzip-compressed file>
#     # END EMBED <path>
# gets the current file, compressed (cfn-init writes it with "encoding: base64"; the instance
# unpacks it). Plain text would not fit: `aws cloudformation deploy` accepts at most 51,200 bytes
# without an S3 bucket, and the YAML indentation alone would add about 11 KB.
#
# Usage: scripts/embed-files.sh [--check] [template]
#   --check  exit 1 if the template does not contain the current files/ (compares the decoded
#            content, so GNU and BSD gzip producing different bytes does not matter).
set -eu

check=0
if [ "${1:-}" = "--check" ]; then
  check=1
  shift
fi
template=${1:-template.yaml}
root=$(cd "$(dirname "$template")" && pwd)
built="$template.built.$$"
norm_a="$template.norm-a.$$"
norm_b="$template.norm-b.$$"
trap 'rm -f "$built" "$norm_a" "$norm_b"' EXIT INT TERM

# build <template> > <output>: replaces the content line of every EMBED block.
build() {
  awk -v root="$root" '
    function fail(msg) { print "embed-files: " msg > "/dev/stderr"; failed = 1; exit 1 }
    /^[ ]*# BEGIN EMBED [^ ]+/ {
      if (embedding) fail("nested BEGIN EMBED at line " NR)
      print
      match($0, /^[ ]*/)
      indent = substr($0, 1, RLENGTH)
      file = $4
      path = root "/" file
      if ((getline probe < path) <= 0) fail("cannot read " file)
      close(path)
      cmd = "gzip -9nc \"" path "\" | base64 | tr -d \"\\n\""
      blob = ""
      cmd | getline blob
      close(cmd)
      if (blob == "") fail("compressing " file " failed")
      print indent "content: " blob
      embedding = 1
      next
    }
    /^[ ]*# END EMBED [^ ]+/ {
      if (!embedding || $4 != file) fail("unexpected END EMBED at line " NR)
      embedding = 0
      print
      next
    }
    embedding { next }
    { print }
    END { if (!failed && embedding) fail("missing END EMBED for " file) }
  ' "$1"
}

# normalize <template> > <output>: replaces every embedded blob with the checksum of its
# decompressed content, so two templates can be compared independently of the gzip implementation.
normalize() {
  awk '
    /^[ ]*# BEGIN EMBED / { embedding = 1; print; next }
    /^[ ]*# END EMBED / { embedding = 0; print; next }
    embedding && /^[ ]*content: / {
      blob = $0
      sub(/^[ ]*content: /, "", blob)
      cmd = "printf \"%s\" \"" blob "\" | base64 --decode 2>/dev/null | gzip -dc 2>/dev/null | cksum"
      sum = ""
      cmd | getline sum
      close(cmd)
      print "content-cksum: " sum
      next
    }
    { print }
  ' "$1"
}

build "$template" >"$built"

if [ "$check" -eq 1 ]; then
  normalize "$template" >"$norm_a"
  normalize "$built" >"$norm_b"
  if cmp -s "$norm_a" "$norm_b"; then
    echo "embed-files: $template contains the current files/"
  else
    echo "embed-files: $template is out of date with files/; run './dt build'" >&2
    exit 1
  fi
elif cmp -s "$template" "$built"; then
  echo "embed-files: $template unchanged"
else
  normalize "$template" >"$norm_a"
  normalize "$built" >"$norm_b"
  if cmp -s "$norm_a" "$norm_b"; then
    # Same content, different compressed bytes (other gzip implementation): keep the file as is.
    echo "embed-files: $template unchanged"
  else
    mv "$built" "$template"
    echo "embed-files: updated $template ($(wc -c <"$template" | tr -d ' ') bytes)"
  fi
fi
