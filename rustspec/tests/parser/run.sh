#!/usr/bin/env bash
# Tests of the parser, the printer and the command line. See tests/parser/Tests.lean.
#
#   tests/parser/run.sh           everything
#   tests/parser/run.sh --quick   fewer random trees and programs
#   tests/parser/run.sh --no-exe  build only the parser and the printer, and skip
#                                 what needs the `rustspec` executable (the
#                                 command line tests of 2 and `rustspec run` on
#                                 accept/), for when the other passes do not build
#   KEEP=1 tests/parser/run.sh    keep the work directory
#
# 1. Unit tests in Lean: expected trees, rejected sources, parse (print p) = p
#    on random trees.
# 2. The command line: `dump`, and the exit status of a parse error, of running
#    out of fuel and of a usage error. After the rustc runs: `rustspec run` at
#    every level prints and exits like the rustc binary on accept/.
# 3. Against rustc ($RUSTC, default `rustc +1.95.0`): every file in accept/ and
#    rustc/ is compiled and run three times, as written, printed back by us,
#    and in our explicit form (every operator parenthesized, every statement in
#    a form that does not depend on rustc's statement rules). All three must
#    give the same result: so rustc reads the source as the tree we read.
#    Files in accept/ must compile; files named *_err.rs must not.
# 4. Random programs printed with as few parentheses as possible: rustc must
#    print what a small evaluator of our tree expects, and so must the
#    explicit form.
set -uo pipefail
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
RUSTC=${RUSTC:-"rustc +1.95.0"}
quick=0; exe=1
for a in "$@"; do
  case "$a" in
    --quick) quick=1 ;;
    --no-exe) exe=0 ;;
    *) echo "usage: tests/parser/run.sh [--quick] [--no-exe]"; exit 2 ;;
  esac
done
rounds=3000; ngen=40
[ $quick = 1 ] && { rounds=500; ngen=8; }
fail=0
ok()  { echo "PASS  $1"; }
bad() { echo "FAIL  $1"; fail=1; }
work=$(mktemp -d)
if [ -n "${KEEP:-}" ]; then echo "work directory: $work"; else trap 'rm -rf "$work"' EXIT; fi

if [ $exe = 1 ]; then targets=(); else targets=(RustSpec.Impl.Parser RustSpec.Impl.Print); fi
if lake build "${targets[@]}" > "$work/build.log" 2>&1; then ok "lake build ${targets[*]}"
else bad "lake build ${targets[*]}"; grep -v '^trace' "$work/build.log" | tail -20; exit 1; fi

# 1. unit tests
if lake env lean --run tests/parser/Tests.lean unit $rounds; then ok "unit tests"; else bad "unit tests"; fi

# 2. command line
bin=.lake/build/bin/rustspec
if [ $exe = 1 ]; then
for f in tests/parser/accept/*.rs tests/parser/rustc/*.rs; do
  if ! "$bin" dump --level surface "$f" > "$work/dump.rs"; then bad "rustspec dump $f"; continue; fi
  "$bin" dump --level surface "$work/dump.rs" | cmp -s - "$work/dump.rs" || bad "dump of the dump differs: $f"
done
printf 'fn main() {\n    x ^= 1;\n}\n' > "$work/reject.rs"
"$bin" run "$work/reject.rs" 2> "$work/reject.err"; st=$?
if [ $st = 2 ] && grep -q "rejected by parser: .*reject.rs:2:7: this compound assignment" "$work/reject.err"
then ok "command line: a parse error exits with 2"; else bad "command line: exit $st, $(cat "$work/reject.err")"; fi
"$bin" run --fuel 3 tests/parser/accept/recursion.rs > /dev/null 2>&1; st=$?
[ $st = 3 ] && ok "command line: out of fuel exits with 3" || bad "command line: out of fuel gave exit $st"
for lv in surface core drops flat; do
  "$bin" dump --level $lv tests/parser/accept/drops.rs > "$work/dump.txt" 2>&1 && [ -s "$work/dump.txt" ] \
    || bad "rustspec dump --level $lv"
done
"$bin" run --level surface tests/parser/accept/drops.rs > /dev/null 2>&1; st=$?
[ $st = 1 ] || bad "command line: a usage error gave exit $st"
else
  echo "SKIP  command line tests (--no-exe)"
fi

# 3. and 4. rustc
if ! $RUSTC --version > /dev/null 2>&1; then
  bad "rustc not found (\$RUSTC = $RUSTC): rustc comparisons not run"
  [ $fail = 0 ] && echo "PARSER TESTS PASSED" || echo "PARSER TESTS FAILED"
  exit 1
fi

# sig SRC PREFIX: write PREFIX.sig, the compile status, exit status and output.
# Each job has its own crate name and its own output directory: rustc names its
# temporary files after the crate and puts them next to the output, and
# parallel jobs sharing those would mix them up.
sig() {
  local crate d; crate=t_$(basename "$2" | tr -c 'A-Za-z0-9_\n' '_'); d="$2.d"
  rm -rf "$d"; mkdir -p "$d"
  if $RUSTC --edition 2021 -C panic=abort -C overflow-checks=on --cap-lints allow \
       --crate-name "$crate" "$1" -o "$d/prog" > "$2.log" 2>&1; then
    { "$d/prog" > "$2.out"; } 2> /dev/null  # also quiet about a panic's abort
    { echo "exit $?"; cat "$2.out"; } > "$2.sig"
  else
    echo "compile error" > "$2.sig"
  fi
  rm -rf "$d"
}
export -f sig; export RUSTC

files=(tests/parser/accept/*.rs tests/parser/rustc/*.rs)
# The work files are named after the file, so no two may share a name.
dups=$(for f in "${files[@]}"; do basename "$f"; done | sort | uniq -d)
[ -z "$dups" ] || bad "test files with the same name in accept/ and rustc/: $dups"
mkdir -p "$work/x" "$work/gen"
lake env lean --run tests/parser/Tests.lean explicit "$work/x" "${files[@]}" || bad "explicit printing"
lake env lean --run tests/parser/Tests.lean gen 1 $ngen "$work/gen" || bad "generating programs"

jobs="$work/jobs"; : > "$jobs"
for f in "${files[@]}"; do
  n=$(basename "$f" .rs)
  [ -f "$work/x/$n.error" ] && continue
  printf '%s %s\n' "$f" "$work/x/$n.orig" "$work/x/$n.print.rs" "$work/x/$n.print" \
    "$work/x/$n.explicit.rs" "$work/x/$n.explicit" >> "$jobs"
done
for ((i = 0; i < ngen; i++)); do
  printf '%s %s\n' "$work/gen/gen$i.rs" "$work/gen/gen$i.print" \
    "$work/gen/gen$i.explicit.rs" "$work/gen/gen$i.explicit" >> "$jobs"
done
xargs -P 8 -n 2 bash -c 'sig "$0" "$1"' < "$jobs"

nfile=0
for f in "${files[@]}"; do
  n=$(basename "$f" .rs)
  if [ -f "$work/x/$n.error" ]; then bad "$f does not parse: $(cat "$work/x/$n.error")"; continue; fi
  o="$work/x/$n.orig.sig"
  if ! cmp -s "$o" "$work/x/$n.print.sig"; then bad "$f: printed form behaves differently"; continue; fi
  if ! cmp -s "$o" "$work/x/$n.explicit.sig"; then
    bad "$f: explicit form behaves differently"
    diff "$o" "$work/x/$n.explicit.sig" | head -10
    grep -m3 '^error' "$work/x/$n.explicit.log"
    continue
  fi
  case "$f" in
    *_err.rs) grep -qx "compile error" "$o" || { bad "$f: rustc accepts it"; continue; } ;;
    *) grep -qx "compile error" "$o" && { bad "$f: rustc rejects it"; grep -m3 '^error' "$work/x/$n.orig.log"; continue; } ;;
  esac
  nfile=$((nfile + 1))
done
[ $nfile = ${#files[@]} ] && ok "rustc agrees on all $nfile files (as written, printed, explicit)"

# The whole command line on the programs of accept/: every level prints what
# the rustc binary prints, and exits the same way.
if [ $exe = 1 ]; then
ncli=0; ncli_want=0
for f in tests/parser/accept/*.rs; do
  n=$(basename "$f" .rs)
  for lv in core drops flat; do
    ncli_want=$((ncli_want + 1))
    ( "$bin" run --level $lv "$f" > "$work/cli.out" 2> "$work/cli.err" )
    { echo "exit $?"; cat "$work/cli.out"; } > "$work/cli.sig"
    if cmp -s "$work/x/$n.orig.sig" "$work/cli.sig"; then ncli=$((ncli + 1))
    else bad "rustspec run --level $lv $f differs from rustc: $(head -c 300 "$work/cli.err")"; fi
  done
done
[ $ncli = $ncli_want ] && ok "rustspec run agrees with rustc on $((ncli / 3)) programs at all three levels"
else
  echo "SKIP  rustspec run against rustc on accept/ (--no-exe)"
fi

ngood=0
for ((i = 0; i < ngen; i++)); do
  g="$work/gen/gen$i"
  { echo "exit 0"; cat "$g.expected"; } > "$g.want"
  if ! cmp -s "$g.want" "$g.print.sig"; then
    bad "random program $i: rustc output differs from our tree's"
    diff "$g.want" "$g.print.sig" | head -5; grep -m3 '^error' "$g.print.log"
    [ -n "${TMPDIR:-}" ] && cp "$g.rs" "$TMPDIR/parser-gen-failure-$i.rs" && echo "kept as $TMPDIR/parser-gen-failure-$i.rs"
  elif ! cmp -s "$g.want" "$g.explicit.sig"; then
    bad "random program $i: explicit form differs"
  else ngood=$((ngood + 1)); fi
done
[ $ngood = $ngen ] && ok "rustc agrees on $ngen random programs ($(cat "$work"/gen/*.expected | wc -l) printed values)"

[ $fail = 0 ] && echo "PARSER TESTS PASSED" || echo "PARSER TESTS FAILED"
exit $fail
