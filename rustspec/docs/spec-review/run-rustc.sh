#!/usr/bin/env bash
# Compile and run every docs/spec-review/rs/*.rs with the reference rustc and
# flags of milestone 1. Prints, per program: compile status, exit status, and
# the output lines joined by spaces.
#   docs/spec-review/run-rustc.sh [NAME_PATTERN]
set -u
here="$(cd "$(dirname "$0")" && pwd)"
out="${TMPDIR:?set TMPDIR to a scratch directory}/w8-rustc"
mkdir -p "$out"
for src in "$here"/rs/${1:-*}.rs; do
  n=$(basename "$src" .rs)
  if rustc +1.95.0 --edition 2021 -C panic=abort -C overflow-checks=on --cap-lints allow \
       -o "$out/$n" "$src" > "$out/$n.err" 2>&1; then
    o=$(ulimit -v 4000000; timeout 20 "$out/$n" 2>/dev/null | tr '\n' ' '); rc=${PIPESTATUS[0]}
    rc=$(ulimit -v 4000000; timeout 20 "$out/$n" > /dev/null 2>&1; echo $?)
    printf '%-38s exit %-3s out: %s\n' "$n" "$rc" "$o"
  else
    e=$(grep -m1 -oE 'error(\[E[0-9]+\])?: .*' "$out/$n.err")
    printf '%-38s REJECTED  %s\n' "$n" "$e"
  fi
  rm -f "$out/$n"
done
