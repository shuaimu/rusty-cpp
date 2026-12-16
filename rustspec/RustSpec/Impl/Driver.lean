import RustSpec.Impl.Parser
import RustSpec.Impl.Print
import RustSpec.Spec.Flat
/-!
# The `rustspec` command line

```
rustspec run [--level core|drops|flat] [--fuel N] FILE.rs
rustspec dump [--level surface|core|drops|flat] FILE.rs
```

`run` prints one event per line, oldest first: integers in decimal, booleans as
`true`/`false`. Exit status: 0 finished, 134 panic, 2 rejected (stderr says by
which phase), 3 out of fuel, 4 stuck, 1 usage or I/O error or a pass that is not
linked into this build. The default level is `flat`, the compiler's output.

`dump` prints a level: `surface` is the parsed program printed back as Rust,
the others are the Lean trees.

The passes after the parser come from other work packages. `Driver.main` takes
them as a `Passes` record; `Main.lean` says which ones are linked.
-/
namespace RustSpec.Driver

/-- The compiler passes after parsing. `none`: not linked into this build. -/
structure Passes where
  elaborate : Option (Surface.SProgram → Option Core.Program) := none
  checkProgram : Option (Core.Program → Bool) := none
  lowerDrops : Option (Core.Program → Drops.Program) := none
  flatten : Option (Drops.Program → Flat.Program) := none

/-- Nothing linked: every pass after the parser reports "not linked yet". -/
def Passes.placeholder : Passes := {}

/-- Fuel bounds how deeply calls and drops nest: each nested call or drop
uses one unit, calls one after the other do not add up. `handlers P n` is built
before the program starts, at a cost proportional to `n` (measured on an empty
program: 0.01 s and 28 MB for 100000, 0.15 s and 200 MB for 1000000; the stack
is not the limit). So the default is above the nesting depth of real tests
(a recursion 99990 deep runs at every level, in at most 1.6 s for `flat`) but
costs nothing noticeable. -/
def defaultFuel : Nat := 100000

inductive Level | surface | core | drops | flat
deriving BEq, Repr

def Level.ofString? : String → Option Level
  | "surface" => some .surface
  | "core" => some .core
  | "drops" => some .drops
  | "flat" => some .flat
  | _ => none

structure Options where
  run : Bool
  level : Level := .flat
  fuel : Nat := defaultFuel
  file : Option String := none

def usage : String :=
  "usage: rustspec run [--level core|drops|flat] [--fuel N] FILE.rs\n" ++
  "       rustspec dump [--level surface|core|drops|flat] FILE.rs"

def parseOptions (o : Options) : List String → Except String Options
  | [] => match o.file with
    | some _ => .ok o
    | none => .error "no input file"
  | "--level" :: l :: rest => match Level.ofString? l with
    | some lv =>
      if o.run && lv == .surface then .error "`run` has no level `surface`"
      else parseOptions { o with level := lv } rest
    | none => .error s!"unknown level `{l}`"
  | "--fuel" :: n :: rest => match n.toNat? with
    | some k => if o.run then parseOptions { o with fuel := k } rest
                else .error "`--fuel` is only for `run`"
    | none => .error s!"`--fuel` needs a number, not `{n}`"
  | arg :: rest =>
    if arg.startsWith "-" then .error s!"unknown option `{arg}`"
    else match o.file with
      | none => parseOptions { o with file := some arg } rest
      | some _ => .error "more than one input file"

def eventText : Event → String
  | .int i => toString i
  | .bool b => if b then "true" else "false"

/-- Print the events of a run, oldest first, and give the exit status. -/
def report (o : Obs) : IO UInt32 := do
  let (tr, code, msg) : Trace × UInt32 × Option String := match o with
    | .done tr => (tr, 0, none)
    | .panic tr => (tr, 134, some "panicked")
    | .timeout tr => (tr, 3, some "out of fuel")
    | .stuck => ([], 4, some "stuck: undefined behaviour")
  let out ← IO.getStdout
  for e in tr.reverse do
    out.putStrLn (eventText e)
  out.flush
  if let some m := msg then IO.eprintln s!"rustspec: {m}"
  return code

def rejected (phase msg : String) : IO UInt32 := do
  IO.eprintln s!"rustspec: rejected by {phase}: {msg}"
  return 2

def notLinked (pass : String) : IO UInt32 := do
  IO.eprintln s!"rustspec: the pass `{pass}` is not linked yet"
  return 1

def dumpText {α : Type} [Repr α] (a : α) : IO UInt32 := do
  IO.println (toString (repr a))
  return 0

def main (passes : Passes) (args : List String) : IO UInt32 := do
  let parsed : Except String Options := match args with
    | "run" :: rest => parseOptions { run := true } rest
    | "dump" :: rest => parseOptions { run := false } rest
    | _ => .error "expected `run` or `dump`"
  let o ← match parsed with
    | .ok o => pure o
    | .error e =>
      IO.eprintln s!"rustspec: {e}\n{usage}"
      return 1
  let some file := o.file | return 1
  let src ← match ← (IO.FS.readFile file).toBaseIO with
    | .ok s => pure s
    | .error e =>
      IO.eprintln s!"rustspec: cannot read {file}: {e}"
      return 1
  let surface ← match parseProgram src with
    | .ok p => pure p
    | .error e => return ← rejected "parser" s!"{file}:{e}"
  if o.level == .surface then
    IO.print (printProgram surface)
    return 0
  let some elaborate := passes.elaborate | notLinked "elaborate"
  let some core := elaborate surface
    | rejected "elaborate" "the program is outside the subset or ill-typed"
  let some check := passes.checkProgram | notLinked "checkProgram"
  unless check core do
    return ← rejected "checkProgram" "the program is ill-typed or uses a moved value"
  if o.level == .core then
    return ← if o.run then report (Core.run o.fuel core) else dumpText core
  let some lowerDrops := passes.lowerDrops | notLinked "lowerDrops"
  let drops := lowerDrops core
  if o.level == .drops then
    return ← if o.run then report (Drops.run o.fuel drops) else dumpText drops
  let some flatten := passes.flatten | notLinked "flatten"
  let flat := flatten drops
  if o.run then report (Flat.run o.fuel flat) else dumpText flat

end RustSpec.Driver
