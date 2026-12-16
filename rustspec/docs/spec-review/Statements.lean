import RustSpec
/-!
# W8: checks on the frozen statements

Run with: `lake env lean docs/spec-review/Statements.lean`
-/
open RustSpec

/-- w8-6: a compiler that accepts nothing satisfies `CompilerCorrect`. -/
example : Statements.CompilerCorrect (fun _ => none) := by
  intro s F h; cases h

