import RustSpec.Impl.Driver
/-!
# The `rustspec` executable

See `RustSpec/Impl/Driver.lean` for the interface. The passes after the parser
are placeholders that report "not linked yet". To link the real ones, import
their modules and write

```
def passes : RustSpec.Driver.Passes where
  elaborate := some RustSpec.elaborate
  checkProgram := some RustSpec.checkProgram
  lowerDrops := some RustSpec.lowerDrops
  flatten := some RustSpec.flatten
```
-/

/-- The passes linked into this build. -/
def passes : RustSpec.Driver.Passes := RustSpec.Driver.Passes.placeholder

def main (args : List String) : IO UInt32 := RustSpec.Driver.main passes args
