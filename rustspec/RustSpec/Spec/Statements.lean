import RustSpec.Spec.Elab
import RustSpec.Spec.Typing
import RustSpec.Spec.Flat
/-!
# What is proved about the compiler

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

Each statement takes the compiler pass as a parameter, so it cannot depend on how
the pass works. `RustSpec/Proofs/` and `RustSpec/Compile.lean` prove each one for the
real pass, and `scripts/Gate.lean` checks that they prove exactly these.
-/
namespace RustSpec.Statements
open RustSpec

/-- The elaborator accepts exactly the programs the rules allow, and gives
exactly the Core program they allow. (So the rules allow at most one.) -/
def ElabCorrect (elaborate : Surface.SProgram → Option Core.Program) : Prop :=
  ∀ s P, elaborate s = some P ↔ Surface.ElabProg s P

/-- The checker accepts only well-formed programs. -/
def CheckSound (check : Core.Program → Bool) : Prop :=
  ∀ P, check P = true → Core.WTProgram P

/-- The checker is not needlessly strict. -/
def CheckComplete (check : Core.Program → Bool) : Prop :=
  ∀ P, Core.WTProgram P → check P = true

/-- A well-formed program never has undefined behaviour. -/
def Safety : Prop := ∀ P, Core.WTProgram P → ∀ n, Core.run n P ≠ .stuck

/-- More fuel does not change a run that finished, that is, did not run out of fuel. -/
def FuelMono : Prop := ∀ P n, (∀ tr, Core.run n P ≠ .timeout tr) → Core.run n P ≠ .stuck →
  Core.run (n + 1) P = Core.run n P

/-- Writing the drops out keeps the behaviour, step for step. -/
def DropsCorrect (lower : Core.Program → Drops.Program) : Prop :=
  ∀ P n, Core.run n P ≠ .stuck → Drops.run n (lower P) = Core.run n P

/-- So does flattening. -/
def FlatCorrect (flatten : Drops.Program → Flat.Program) : Prop :=
  ∀ D n, Drops.run n D ≠ .stuck → Flat.run n (flatten D) = Drops.run n D

/-- The whole compiler, from syntax tree to Flat: if it accepts a program, then
the rules give that program one meaning, and the output behaves exactly like it,
without undefined behaviour. (That there is only one meaning already follows from
`ElabCorrect`; it is repeated here so that this statement can be read alone.) -/
def CompilerCorrect (compile : Surface.SProgram → Option Flat.Program) : Prop :=
  ∀ s F, compile s = some F → ∃ P, Surface.ElabProg s P ∧ (∀ Q, Surface.ElabProg s Q → Q = P) ∧
    ∀ n, Flat.run n F = Core.run n P ∧ Core.run n P ≠ .stuck

/-- And it accepts every program that has a meaning and is well formed. Without
this, a compiler that rejects everything would do. -/
def CompilerComplete (compile : Surface.SProgram → Option Flat.Program) : Prop :=
  ∀ s P, Surface.ElabProg s P → Core.WTProgram P → (compile s).isSome = true

end RustSpec.Statements
