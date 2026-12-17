import RustSpec.Spec.Statements
/-!
# P8: the full types of every rule

Lean adds every name that a rule uses but does not introduce as an implicit argument
(`{eid : Nat}` and so on). A misspelt name therefore does not give an error: it gives a
rule that holds for *any* value of a new variable. `#print` shows those arguments, so they
can be checked by eye. Findings are in `spec-review-2.md` ("Statements and rules").

Run with: `lake env lean docs/spec-review-2/Constructors.lean`
-/
open RustSpec

#print Core.HasTy
#print Core.HasTys
#print Core.HasArms
#print Core.ArmOk
#print Core.PathTy
#print Core.BinTy
#print Core.WTProgram
#print Surface.ElabE
#print Surface.ElabFs
#print Surface.ElabAs
#print Surface.ElabArms
#print Surface.ElabB
#print Surface.ElabP
#print Surface.FieldOf
#print Surface.ElabFn
#print Surface.ElabStruct
#print Surface.ElabProg
