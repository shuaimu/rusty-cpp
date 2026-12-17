#!/usr/bin/env bash
# The definition of done for every milestone. See docs/milestone-1.md and milestone-2.md.
#   scripts/gate.sh          everything
#   scripts/gate.sh --quick  skip the large test run
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.elan/bin:$PATH"
fail=0
ok()  { echo "PASS  $1"; }
bad() { echo "FAIL  $1"; fail=1; }

if sha256sum --quiet -c scripts/spec.sha256; then ok "spec unchanged"; else bad "spec differs from scripts/spec.sha256"; fi
n_listed=$(wc -l < scripts/spec.sha256); n_files=$(find RustSpec/Spec -name '*.lean' | wc -l)
[ "$n_listed" = "$n_files" ] && ok "all $n_files spec files are recorded" || bad "spec.sha256 lists $n_listed files, there are $n_files"

missing=$(find RustSpec -name '*.lean' | sed 's#\.lean$##; s#/#.#g' | while read -r m; do grep -qx "import $m" RustSpec.lean || echo "$m"; done)
[ -z "$missing" ] && ok "root imports every module" || bad "not imported by RustSpec.lean: $missing"

log=$(mktemp)
if lake build > "$log" 2>&1; then ok "lake build"; else bad "lake build"; grep -v '^trace' "$log" | tail -30; fi
grep -q "declaration uses .sorry" "$log" && bad "sorry in build output"

words='\b(sorry|admit|axiom|native_decide|unsafe|implemented_by|extern|partial|opaque|reduceBool|ofReduceBool)\b|debug\.skipKernelTC'
hits=$(grep -rnE "$words" RustSpec/Impl RustSpec/Proofs RustSpec/*.lean 2>/dev/null | grep -vE 'RustSpec/Impl/(Parser|Print)\.lean:[0-9]+:.*\bpartial\b')
[ -z "$hits" ] && ok "no forbidden words" || { bad "forbidden words"; echo "$hits" | head; }

out=$(lake env lean scripts/Gate.lean 2>&1); rc=$?
[ $rc = 0 ] && ok "theorems match the frozen statements" || { bad "Gate.lean"; echo "$out" | head -30; }
n_ax=$(grep -cE "depends on axioms|does not depend on any axioms" <<< "$out")
other=$(tr '\n' ' ' <<< "$out" | grep -oE 'depends on axioms: \[[^]]*\]' | grep -oE '\[[^]]*\]' | tr -d '[],' | tr -s ' ' '\n' | grep -vxE 'propext|Classical.choice|Quot.sound|' | sort -u)
[ "$n_ax" = 9 ] && [ -z "$other" ] && ok "only standard axioms" || bad "axioms: $n_ax of 9 reported; unexpected: $other"

bad_tests=
for t in tests/*.lean docs/spec-review/*.lean docs/spec-review-2/*.lean; do
  lake env lean "$t" > "$log" 2>&1 || { bad_tests="$bad_tests $t"; tail -5 "$log"; }
done
[ -z "$bad_tests" ] && ok "Lean tests and the Lean checks of both spec reviews" || bad "failing:$bad_tests"

if out=$(docs/spec-review-2/check.sh 2>&1); then ok "spec review against rustc: $out"; else bad "spec review against rustc"; tail -10 <<< "$out"; fi

if bash tests/parser/run.sh > "$log" 2>&1; then ok "parser tests"; else bad "parser tests"; tail -20 "$log"; fi

if [ -x difftest/run.sh ]; then
  if [ "${1:-}" = --quick ]; then difftest/run.sh --quick; else difftest/run.sh; fi
  [ $? = 0 ] && ok "difftest" || bad "difftest"
else bad "difftest/run.sh missing"; fi

[ $fail = 0 ] && echo "GATE PASSED" || echo "GATE FAILED"
exit $fail
