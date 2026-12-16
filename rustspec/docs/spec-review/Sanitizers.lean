import RustSpec
/-!
# W8: gaps in the leak checks of the Drops and Flat interpreters

Run with: `lake env lean docs/spec-review/Sanitizers.lean`
-/
open RustSpec

namespace W8

/-! ## Flat trusts `FnDef.slots`

`Flat.runFn` checks for leaks with `allClean d.slots`, and `slots` is written by the
flattener. A flattener that forgets a `drop` and also under-counts `slots` is not
caught, and when the forgotten drop is not observable through fuel either, `Flat.run`
equals `Drops.run` for every fuel. -/

/-- Drops: `fn g() {}  fn main() { let b = Box::new(1); g(); }` with its drop written out. -/
def leakD : Drops.Program :=
  { dropImpls := [],
    fns := [⟨0, .unit⟩,
            ⟨0, .letE 0 (.boxNew (.int .i32 1)) (.seq (.call 0 .nil) (.drop ⟨0, []⟩))⟩],
    main := 1 }

/-- A wrong flattening of `leakD`: the box in slot 0 is never dropped, and `slots := 0`. -/
def leakF (slots : Nat) : Flat.Program :=
  { dropImpls := [],
    fns := [⟨0, 0, .skip, .unit⟩,
            ⟨0, slots, .seq (.letS 0 (.boxNew (.int .i32 1))) (.call 1 0 []), .unit⟩],
    main := 1 }

-- Same observation at every fuel up to 50 (and the argument in spec-review.md shows
-- it for all fuel): the leak is invisible.
#guard (List.range 50).all fun n => Flat.run n (leakF 0) == Drops.run n leakD
-- With an honest `slots := 2` the leak is caught:
#guard Flat.run 5 (leakF 2) == .stuck
#guard Drops.run 5 leakD == .done []

/-! ## The value `main` returns is never checked

`run` keeps only the observation, so a `main` that ends holding a box is not a leak
for any of the three interpreters. -/
def mainLeaksD : Drops.Program := { dropImpls := [], fns := [⟨0, .boxNew (.int .i32 1)⟩], main := 0 }
#guard Drops.run 5 mainLeaksD == .done []
def mainLeaksF : Flat.Program :=
  { dropImpls := [], fns := [⟨0, 1, .letS 0 (.boxNew (.int .i32 1)), .move 0⟩], main := 0 }
#guard Flat.run 5 mainLeaksF == .done []

end W8
