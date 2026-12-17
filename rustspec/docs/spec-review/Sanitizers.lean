import RustSpec
/-!
# W8: gaps in the leak checks of the Drops and Flat interpreters

Run with: `lake env lean docs/spec-review/Sanitizers.lean`
-/
open RustSpec

namespace W8

/-! ## Flat trusted `FnDef.slots` (issue w8-3, fixed by spec change 2)

`Flat.runFn` checked for leaks with `allClean d.slots`, and `slots` was written by
the flattener. A flattener that forgot a `drop` and also under-counted `slots` was not
caught: with `slots := 0` the program below gave `Flat.run n = Drops.run n leakD` for
every fuel `n`, and only `slots := 2` made it `stuck`. Since spec change 2 the bound is
`FnDef.bound`, computed from the body, so the same program is caught. -/

/-- Drops: `fn g() {}  fn main() { let b = Box::new(1); g(); }` with its drop written out. -/
def leakD : Drops.Program :=
  { dropImpls := [],
    fns := [⟨0, .unit⟩,
            ⟨0, .letE 0 (.boxNew (.int .i32 1)) (.seq (.call 0 .nil) (.drop ⟨0, []⟩))⟩],
    main := 1 }

/-- A wrong flattening of `leakD`: the box in slot 0 is never dropped. -/
def leakF : Flat.Program :=
  { dropImpls := [],
    fns := [⟨0, .skip, .unit⟩,
            ⟨0, .seq (.letS 0 (.boxNew (.int .i32 1))) (.call 1 0 []), .unit⟩],
    main := 1 }

#guard Drops.run 5 leakD == .done []
-- Now caught at every fuel at which `main` gets to its end:
#guard Flat.run 5 leakF == .stuck
#guard (List.range 50).all fun n => n < 2 || Flat.run n leakF == .stuck

/-! ## The value `main` returns is never checked

`run` keeps only the observation, so a `main` that ends holding a box is not a leak
for any of the three interpreters. -/
def mainLeaksD : Drops.Program := { dropImpls := [], fns := [⟨0, .boxNew (.int .i32 1)⟩], main := 0 }
#guard Drops.run 5 mainLeaksD == .done []
def mainLeaksF : Flat.Program :=
  { dropImpls := [], fns := [⟨0, .letS 0 (.boxNew (.int .i32 1)), .move 0⟩], main := 0 }
#guard Flat.run 5 mainLeaksF == .done []
-- Left alone by spec change 2: `WTProgram` makes `main` return `()`, and the
-- statements only ever run the output of a well-formed Core program.

/-! ## Not expressible in Drops: drop every field, then forget the shell

A struct whose fields have all been dropped still `needsDrop`, and dropping it reaches
the holes. Not needed in milestone 1 (assignment refills the field it drops); partial
moves will need it. -/
def shellD : Drops.Program :=
  { dropImpls := [none], fns := [⟨0, .letE 0 (.mkStruct 0 [0] (.cons (.boxNew (.int .i32 1)) .nil))
      (.seq (.drop ⟨0, [.field 0]⟩) (.drop ⟨0, []⟩))⟩], main := 0 }
#guard Drops.run 5 shellD == .stuck

/-! ## `DropsCorrect` covers ill-typed Core programs

`let x: i32 = E {};` with `E: Drop` printing 42 is ill-typed, but `Core.run` is not
stuck, so `DropsCorrect` requires the lowering to drop it, whatever `letE` says. -/
def illTyped : Core.Program :=
  ⟨[⟨[], some (.seq (.print (.int .i32 42)) .unit)⟩], [],
   [⟨[], .unit, .letE 0 (.int .i32) (.mkStruct 0 [] .nil) .unit⟩], 0⟩
#guard Core.run 5 illTyped == .done [.int 42]
#guard !checkProgram illTyped
#guard Drops.run 5 (lowerDrops illTyped) == .done [.int 42]

end W8
