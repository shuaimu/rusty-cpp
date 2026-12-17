#!/bin/bash
# Run every program in rs/ (or those matching $1) with `rustspec run` at the three levels
# core, drops and flat, and with rustc. Prints one line per program:
#   name  rustc: <exit> <out> | core/drops/flat: <exit> <out>   (+ DIFF if the levels differ)
# A spec rejection shows as "rejected by <phase>".
# Needs: `lake build rustspec` and rustc 1.95.0; run from rustspec/.
cd "$(dirname "$0")"
RS=../../.lake/build/bin/rustspec
T=${TMPDIR:?set TMPDIR}/p8-levels; mkdir -p "$T"
for f in rs/${1:-*}.rs; do
  n=$(basename "$f" .rs)
  d="$T/$n"; mkdir -p "$d"
  if rustc +1.95.0 --edition 2021 -C panic=abort -C overflow-checks=on --cap-lints allow \
      --crate-name "p8_$n" --out-dir "$d" -o "$d/bin" "$f" 2> "$d/err"; then
    { (ulimit -v 4000000; timeout 10 "$d/bin") > "$d/out" 2>/dev/null; } 2>/dev/null; r="exit $? $(tr '\n' ' ' < "$d/out")"
  else r="REJECTED $(grep -m1 '^error' "$d/err" | cut -c1-40)"; fi
  lv=()
  for l in core drops flat; do
    "$RS" run --level $l "$f" > "$d/o$l" 2> "$d/e$l"; c=$?
    if [ $c = 2 ]; then lv+=("$(cut -c11-40 "$d/e$l" | head -1)"); else lv+=("exit $c $(tr '\n' ' ' < "$d/o$l")"); fi
  done
  same=""; [ "${lv[0]}" = "${lv[1]}" ] && [ "${lv[0]}" = "${lv[2]}" ] || same="  DIFF drops: ${lv[1]} flat: ${lv[2]}"
  printf '%-38s rustc: %-40s | spec: %s%s\n' "$n" "$r" "${lv[0]}" "$same"
  rm -rf "$d"
done
