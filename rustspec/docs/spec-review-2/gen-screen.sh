#!/bin/bash
# Regenerate Screen.lean (and run-rustc.sh's output) from rs/*.rs. Needs TMPDIR, rustc
# 1.95.0, and `lake build` of the merged passes. Run from rustspec/.
set -e
T=${TMPDIR:?set TMPDIR}/p8-gen; mkdir -p "$T"
docs/spec-review-2/run-rustc.sh > "$T/rustc.txt"
cat > "$T/Gen.lean" <<'LEAN'
import RustSpec.Impl.Parser
import RustSpec.Impl.Elab
import RustSpec.Impl.Check
open RustSpec
def evText : Event → String
  | .int n => toString n | .bool b => toString b
def showObs : Obs → String
  | .done tr => "exit 0   out: " ++ " ".intercalate (tr.reverse.map evText)
  | .panic tr => "exit 134 out: " ++ " ".intercalate (tr.reverse.map evText)
  | .timeout tr => "TIMEOUT  out: " ++ " ".intercalate (tr.reverse.map evText)
  | .stuck => "STUCK"
def main (args : List String) : IO Unit := do
  let dir : System.FilePath := args[0]!
  let mut fs := (← dir.readDir).map (·.path) |>.filter (·.extension == some "rs")
  fs := fs.qsort (fun a b => a.toString < b.toString)
  for f in fs do
    let n := (f.fileStem.getD "")
    match parseProgram (← IO.FS.readFile f) with
    | .error _ => pure ()
    | .ok sp =>
      let v := match elaborate sp with
        | none => "ELAB-REJECT"
        | some P => (if checkProgram P then "WT " else "ILL ") ++ showObs (Core.run 2000 P)
      IO.println s!"@@{n} {v}\n{(repr sp).pretty 100}"
LEAN
lake env lean --run "$T/Gen.lean" docs/spec-review-2/rs > "$T/trees.txt"
python3 docs/spec-review-2/gen_screen.py "$T/rustc.txt" "$T/trees.txt" > docs/spec-review-2/Screen.lean
