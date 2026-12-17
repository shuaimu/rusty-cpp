import RustSpec.Impl.Driver
/-!
# The `rustspec` executable

See `RustSpec/Impl/Driver.lean` for the interface.
-/
def main (args : List String) : IO UInt32 := RustSpec.Driver.main args
