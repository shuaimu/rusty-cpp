import RustSpec.Impl.Driver
import RustSpec.Impl.Elab
import RustSpec.Impl.Check
import RustSpec.Impl.LowerDrops
import RustSpec.Impl.Flatten
/-!
# The `rustspec` executable

See `RustSpec/Impl/Driver.lean` for the interface. This build links the real
passes; `RustSpec.Driver.Passes.placeholder` would leave them out.
-/

/-- The passes linked into this build. -/
def passes : RustSpec.Driver.Passes where
  elaborate := some RustSpec.elaborate
  checkProgram := some RustSpec.checkProgram
  lowerDrops := some RustSpec.lowerDrops
  flatten := some RustSpec.flatten

def main (args : List String) : IO UInt32 := RustSpec.Driver.main passes args
