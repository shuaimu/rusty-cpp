import RustSpec
/-!
# W8: checks on the frozen statements

Run with: `lake env lean docs/spec-review/Statements.lean`
-/
open RustSpec

/-- w8-6: a compiler that accepts nothing satisfies `CompilerCorrect`. -/
example : Statements.CompilerCorrect (fun _ => none) := by
  intro s F h; cases h

/-- Since spec change 2, `CompilerComplete` rules it out: `fn main() {}` has a meaning
and is well formed. -/
example : ¬ Statements.CompilerComplete (fun _ => none) := by
  intro h
  have e : Surface.ElabProg [.fn "main" [] .unit .nil] ⟨[], [], [⟨[], .unit, .unit⟩], 0⟩ := by
    refine ⟨⟨⟨[], [], [⟨"main", [], .unit⟩]⟩, rfl, rfl, ?_, rfl, ?_, rfl, ⟨_, rfl, rfl, rfl⟩⟩⟩
    · intro i d c hd; simp at hd
    · exact .cons (Surface.ElabFn.mk (Ts := []) rfl rfl (by simp) .nil rfl) .nil
  have w : Core.WTProgram ⟨[], [], [⟨[], .unit, .unit⟩], 0⟩ := by
    refine ⟨?_, ?_, ⟨_, rfl, rfl, rfl⟩⟩
    · intro d hd; simp at hd; subst hd; exact ⟨⟨_, .unit⟩⟩
    · intro sid d b hd; simp at hd
  simpa using h _ _ e w

