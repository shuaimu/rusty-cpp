#!/usr/bin/env bash
# Compile and run every docs/spec-review-2/rs/*.rs with the reference rustc and the
# flags of milestone 1, each in its own output directory and with its own crate name.
# Prints, per program: compile status, exit status, and the output lines joined by spaces.
#   docs/spec-review-2/run-rustc.sh [NAME_PATTERN]
set -u
here="$(cd "$(dirname "$0")" && pwd)"
out="${TMPDIR:?set TMPDIR to a scratch directory}/p8-rustc"
mkdir -p "$out"
for src in "$here"/rs/${1:-*}.rs; do
  n=$(basename "$src" .rs)
  d="$out/$n"; mkdir -p "$d"
  if rustc +1.95.0 --edition 2021 -C panic=abort -C overflow-checks=on --cap-lints allow \
       --crate-name "p8_$n" --out-dir "$d" -o "$d/bin" "$src" > "$d/err" 2>&1; then
    o=$(ulimit -v 4000000; timeout 10 "$d/bin" 2>/dev/null | tr '\n' ' ')
    rc=$(ulimit -v 4000000; timeout 10 "$d/bin" > /dev/null 2>&1; echo $?)
    printf '%-34s exit %-3s out: %s\n' "$n" "$rc" "$o"
  else
    e=$(grep -m1 -oE 'error(\[E[0-9]+\])?: .*' "$d/err")
    printf '%-34s REJECTED  %s\n' "$n" "$e"
  fi
  rm -rf "$d"
done
