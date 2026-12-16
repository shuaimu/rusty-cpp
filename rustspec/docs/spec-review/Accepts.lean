import RustSpec
/-!
# W8: proofs that the rules accept some programs rustc rejects or runs differently

Each theorem proves `Surface.ElabProg src P` (and `Core.WTProgram P`) for a concrete
source tree, so by `Statements.ElabCorrect` and `CheckComplete` the compiler is
*required* to accept it. Also shows that the hypotheses are satisfiable at all.

Run with: `lake env lean docs/spec-review/Accepts.lean`
-/
open RustSpec RustSpec.Surface

namespace W8

/-- `fn main() { let <x> = 1; println!("{}", <x>); }` -/
def letPrint (x : String) : SProgram := [.fn "main" [] .unit
  (.letS false x none (.int false 1 none) (.stmt true (.print (.place (.var x))) .nil))]

def letPrintCore : Core.Program :=
  ⟨[], [⟨[], .unit, .letE 0 (.int .i32) (.int .i32 1) (.seq (.print (.copy ⟨0, []⟩)) .unit)⟩], 0⟩

def G0 : Globals := ⟨[], [⟨"main", [], .unit⟩]⟩

theorem letPrint_elab (x : String) (hx : x ≠ "self") : ElabProg (letPrint x) letPrintCore := by
  refine ⟨⟨G0, rfl, rfl, ?_, ?_, rfl, ⟨_, rfl, rfl, rfl⟩⟩⟩
  · intro i d c hd; simp [G0] at hd
  · refine .cons ?_ .nil
    refine ElabFn.mk (Ts := []) rfl rfl (by simp) ?_
    refine ElabB.letS hx (.int rfl rfl (by simp)) ?_
    refine ElabB.stmt (.print (.copy (.var (v := ⟨x, 0, .int .i32, false⟩) ?_) rfl) (.inr ⟨_, rfl⟩)) .nil
    all_goals simp [Locals.find, Locals.push, paramLocals]

theorem letPrint_wt : Core.WTProgram letPrintCore := by
  refine ⟨?_, ?_, ⟨_, rfl, rfl, rfl⟩⟩
  · intro d hd; simp [letPrintCore] at hd; subst hd
    exact ⟨⟨_, .letE rfl (.int rfl) (.seq (.print (.copy rfl rfl .nil rfl) (.inr ⟨_, rfl⟩)) .unit)⟩⟩
  · intro sid d b hd; simp [letPrintCore] at hd

/-- `let Some = 1; println!("{}", Some);` -- rustc: error[E0530]. -/
theorem some_accepted : ElabProg (letPrint "Some") letPrintCore := letPrint_elab _ (by decide)
/-- `let Ok = 1; ...`, `let Err = 1; ...`, `let None = 1; ...` likewise. -/
theorem ok_accepted : ElabProg (letPrint "Ok") letPrintCore := letPrint_elab _ (by decide)
theorem none_accepted : ElabProg (letPrint "None") letPrintCore := letPrint_elab _ (by decide)
/-- `_` is accepted as a variable name too: `let _ = 1; println!("{}", _);` is not Rust. -/
theorem underscore_accepted : ElabProg (letPrint "_") letPrintCore := letPrint_elab _ (by decide)

/-- The statement form without `;` is accepted for any expression of type `()`,
here `println!("{}", 1) println!("{}", 2)`, which has no Rust spelling. -/
def noSemi : SProgram := [.fn "main" [] .unit
  (.stmt false (.print (.int false 1 none)) (.stmt false (.print (.int false 2 none)) .nil))]
def noSemiCore : Core.Program :=
  ⟨[], [⟨[], .unit, .seq (.print (.int .i32 1)) (.seq (.print (.int .i32 2)) .unit)⟩], 0⟩
theorem noSemi_accepted : ElabProg noSemi noSemiCore := by
  refine ⟨⟨G0, rfl, rfl, ?_, ?_, rfl, ⟨_, rfl, rfl, rfl⟩⟩⟩
  · intro i d c hd; simp [G0] at hd
  · refine .cons ?_ .nil
    refine ElabFn.mk (Ts := []) rfl rfl (by simp) ?_
    exact .stmtNoSemi (.print (.int rfl rfl (by simp)) (.inr ⟨_, rfl⟩))
      (.stmtNoSemi (.print (.int rfl rfl (by simp)) (.inr ⟨_, rfl⟩)) .nil)

end W8
