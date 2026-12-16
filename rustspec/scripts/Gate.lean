import RustSpec
/-! Checks that the theorems prove the frozen statements for the real passes. -/
open RustSpec

theorem gate_elab : Statements.ElabCorrect elaborate := Theorems.elabCorrect
theorem gate_checkSound : Statements.CheckSound checkProgram := Theorems.checkSound
theorem gate_checkComplete : Statements.CheckComplete checkProgram := Theorems.checkComplete
theorem gate_safety : Statements.Safety := Theorems.safety
theorem gate_fuelMono : Statements.FuelMono := Theorems.fuelMono
theorem gate_drops : Statements.DropsCorrect lowerDrops := Theorems.dropsCorrect
theorem gate_flat : Statements.FlatCorrect flatten := Theorems.flatCorrect
theorem gate_compiler : Statements.CompilerCorrect compile := Theorems.compilerCorrect
theorem gate_compilerComplete : Statements.CompilerComplete compile := Theorems.compilerComplete

#print axioms gate_elab
#print axioms gate_checkSound
#print axioms gate_checkComplete
#print axioms gate_safety
#print axioms gate_fuelMono
#print axioms gate_drops
#print axioms gate_flat
#print axioms gate_compiler
#print axioms gate_compilerComplete
