#!/usr/bin/env bash
# Runs the programs of the review with rustc and at the three levels, and checks that we
# accept nothing that rustc rejects, and that what both accept behaves the same.
#   docs/spec-review-2/check.sh     (from rustspec/; needs `lake build rustspec`)
set -uo pipefail
# Like difftest/run.sh, never use /tmp.
if [ -z "${TMPDIR:-}" ] || [ "${TMPDIR#/tmp}" != "$TMPDIR" ]; then
  TMPDIR="$(cd "$(dirname "$0")/../../difftest" && pwd)/work"
fi
mkdir -p "$TMPDIR"; export TMPDIR
bash "$(dirname "$0")/run-levels.sh" | awk -F' *[|] spec: ' '
  { split($1, l, / +rustc: /); r = l[2]; s = $2; sub(/ +$/, "", r); sub(/ +$/, "", s); n++ }
  s ~ /DIFF/                        { print "levels differ:  " $0; bad++; next }
  s !~ /^exit/                      { if (r ~ /^REJECTED/) both++; else only++; next }
  r != s                            { print "rustc differs:  " $0; bad++; next }
                                    { same++ }
  END { printf "%d programs: %d run the same, %d rejected by both, %d rejected only by us, %d wrong\n", n, same, both, only, bad
        exit (bad > 0 || n < 194 || same < 125) }'
