import RustSpec.Impl.Elab
import RustSpec.Impl.Check
import RustSpec.Impl.LowerDrops
import RustSpec.Impl.Flatten
/-!
# The whole compiler, after parsing

Apart from the proofs, so that the executable can use it without them.
-/
namespace RustSpec

/-- Elaborate, check, write out the drops, flatten. -/
def compile (s : Surface.SProgram) : Option Flat.Program :=
  match elaborate s with
  | none => none
  | some P => if checkProgram P then some (flatten (lowerDrops P)) else none

end RustSpec
