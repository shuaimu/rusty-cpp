#!/usr/bin/env bash
# Test rustspec against rustc: everything, at the amounts of milestone 1's
# "Definition of done", which milestone 2 keeps.
#
#   difftest/run.sh            hand-written cases, 5000 generated programs,
#                              2000 broken ones, every seeded bug
#   difftest/run.sh --quick    hand-written cases, 300 generated, 200 broken,
#                              no seeded bugs (a few minutes)
#
# The engine is the rustspec executable (.lake/build/bin/rustspec, or
# $RUSTSPEC). If it is missing, this fails; it never falls back. To test
# something else, say so:
#   --lean      the real passes through difftest/lean/Driver.lean (milestone 1 programs
#               only: it does not know enums, match and loops)
#   --standin   the Python transcription of the spec (difftest/standin)
#
# Exit status 0 only if every part passes. Failures are shrunk and saved to
# difftest/failures/. Scratch files go to $TMPDIR, or to difftest/work/
# (git-ignored) if TMPDIR is unset or under /tmp: /tmp is never used.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
export PATH="$HOME/.elan/bin:$PATH"

QUICK=0
ENGINE=exe
for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=1 ;;
    --lean) ENGINE=lean ;;
    --standin) ENGINE=standin ;;
    *) echo "run.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done

if [ -z "${TMPDIR:-}" ] || [ "${TMPDIR#/tmp}" != "$TMPDIR" ]; then
  export TMPDIR="$HERE/work"
  echo "run.sh: scratch files go to $TMPDIR"
fi
mkdir -p "$TMPDIR"

case "$ENGINE" in
  exe)
    BIN="${RUSTSPEC:-$ROOT/.lake/build/bin/rustspec}"
    if [ ! -x "$BIN" ]; then
      echo "run.sh: no rustspec executable at $BIN (build it with 'lake build rustspec'," >&2
      echo "        or pass --lean or --standin to test something else)" >&2
      exit 2
    fi
    ENG=(--rustspec "$BIN")
    SEEDED=() ;;
  lean)
    (cd "$ROOT" && lake build RustSpec.Impl.Elab RustSpec.Impl.Check RustSpec.Impl.LowerDrops \
        RustSpec.Impl.Flatten >/dev/null) || { echo "run.sh: lake build failed" >&2; exit 2; }
    ENG=(--engine lean)
    SEEDED=(--engine lean) ;;
  standin)
    ENG=(--standin)
    SEEDED=(--standin) ;;
esac

if [ "$QUICK" = 1 ]; then
  VALID=300; BROKEN=200
else
  VALID=5000; BROKEN=2000
fi

status=0
step() {
  echo
  echo "### $1"
  shift
  "$@"
  local rc=$?
  if [ $rc -ne 0 ]; then
    echo "### FAILED (exit $rc)"
    status=1
  fi
}

step "hand-written cases (tests/ok, tests/reject, tests/unsupported)" \
  python3 "$HERE/harness.py" "${ENG[@]}" --tests
step "$VALID generated programs" \
  python3 "$HERE/harness.py" "${ENG[@]}" --valid "$VALID" --seed 1
step "$BROKEN broken programs" \
  python3 "$HERE/harness.py" "${ENG[@]}" --broken "$BROKEN" --seed 1
if [ "$QUICK" = 0 ]; then
  step "seeded bugs" python3 "$HERE/seeded/make_patches.py"
  step "seeded bugs: each one must be caught" \
    python3 "$HERE/seeded/run_seeded.py" "${SEEDED[@]}"
fi

echo
if [ $status -eq 0 ]; then echo "run.sh: ALL PASS"; else echo "run.sh: FAIL"; fi
exit $status
