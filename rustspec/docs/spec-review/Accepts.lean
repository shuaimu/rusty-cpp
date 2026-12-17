import RustSpec
/-!
# W8: proofs that the rules accept some programs rustc rejects or runs differently

Each theorem proves `Surface.ElabProg src P` (and `Core.WTProgram P`) for a concrete
source tree, so by `Statements.ElabCorrect` and `CheckComplete` the compiler is
*required* to accept it. Also shows that the hypotheses are satisfiable at all.

Before spec change 1 the premise of `letPrint_elab` was `x ≠ "self"`, and the same
proof gave `ElabProg (letPrint "Some") letPrintCore` (issue w8-1) and the same for
`"_"` (w8-2). After the change those programs are rejected; see the `#guard`s.

Run with: `lake env lean docs/spec-review/Accepts.lean`
-/
open RustSpec RustSpec.Surface

namespace W8

/-- `fn main() { let <x> = 1; println!("{}", <x>); }` -/
def letPrint (x : String) : SProgram := [.fn "main" [] .unit
  (.letS false x none (.int false 1 none) (.stmt true (.print (.place (.var x))) .nil))]

def letPrintCore : Core.Program :=
  ⟨[], [], [⟨[], .unit, .letE 0 (.int .i32) (.int .i32 1) (.seq (.print (.copy ⟨0, []⟩)) .unit)⟩], 0⟩

def G0 : Globals := ⟨[], [], [⟨"main", [], .unit⟩]⟩

theorem letPrint_elab (x : String) (hx : x ∉ notVariables) : ElabProg (letPrint x) letPrintCore := by
  refine ⟨⟨G0, rfl, rfl, ?_, rfl, ?_, rfl, ⟨_, rfl, rfl, rfl⟩⟩⟩
  · intro i d c hd; simp [G0] at hd
  · refine .cons ?_ .nil
    refine ElabFn.mk (Ts := []) (T := .unit) rfl rfl (by simp) ?_ rfl
    refine ElabB.letS hx (.int rfl rfl) (by simp) ?_
    refine ElabB.stmt (.print (.copy (.var (v := ⟨x, 0, .int .i32, false⟩) ?_) rfl) (.inr ⟨_, rfl⟩)) .nil
    all_goals simp [Locals.find, Locals.push, paramLocals]

theorem letPrint_wt : Core.WTProgram letPrintCore := by
  refine ⟨?_, ?_, ⟨_, rfl, rfl, rfl⟩⟩
  · intro d hd; simp [letPrintCore] at hd; subst hd
    exact ⟨⟨_, .letE rfl (.int rfl) (.seq (.print (.copy rfl rfl .nil rfl) (.inr ⟨_, rfl⟩)) .unit)⟩⟩
  · intro sid d b hd; simp [letPrintCore] at hd

/-- A name rustc accepts as a variable is still accepted. -/
theorem plain_accepted : ElabProg (letPrint "Box") letPrintCore := letPrint_elab _ (by decide)

-- Since spec change 1: `let Some = 1; println!("{}", Some);` (rustc: E0530) and the same
-- with `Ok`, `Err`, `None`, `_` are rejected by the real elaborator (= the rules, by
-- `Theorems.elabCorrect`).
#guard ["Some", "None", "Ok", "Err", "_", "self"].all fun x => (elaborate (letPrint x)).isNone
#guard (elaborate (letPrint "Box")).isSome

/-! The statement form without `;` was accepted for any expression of type `()`,
here `println!("{}", 1) println!("{}", 2)`, which has no Rust spelling (issue w8-5;
the proof was `.stmtNoSemi (.print ..) (.stmtNoSemi (.print ..) .nil)`). Since spec
change 2 it needs `SExpr.isBlockLike`, and the program is rejected. -/
def noSemi : SProgram := [.fn "main" [] .unit
  (.stmt false (.print (.int false 1 none)) (.stmt false (.print (.int false 2 none)) .nil))]
def noSemiCore : Core.Program :=
  ⟨[], [], [⟨[], .unit, .seq (.print (.int .i32 1)) (.seq (.print (.int .i32 2)) .unit)⟩], 0⟩
#guard (elaborate noSemi).isNone
-- An `if` without `;` is still accepted: `if true { println!("{}", 1) } println!("{}", 2);`
#guard (elaborate [.fn "main" [] .unit (.stmt false
  (.ifOnly (.bool true) (.tail (.print (.int false 1 none)))) (.stmt true (.print (.int false 2 none)) .nil))]).isSome

end W8
