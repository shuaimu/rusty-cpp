import RustSpec.Impl.Elab
import RustSpec.Impl.Check
import RustSpec.Impl.LowerDrops
import RustSpec.Impl.Flatten
/-!
# Batch driver for difftest, until the `rustspec` executable exists

  lake env lean --run difftest/lean/Driver.lean FUEL LEVELS INPUT

INPUT has one program per line: an id, a space, and the Surface syntax tree as
an s-expression (written by difftest/leanbridge.py from difftest/rsast.py's
parser, which stands in for the real one). For each program and each level in
LEVELS (comma separated, from core, drops and flat) it prints

  RESULT id level status event,event,...      status: done panic timeout stuck
  RESULT id - reject phase                     phase: sexp elaborate check

using the real `elaborate`, `checkProgram`, `Core.run`, `Drops.run ∘ lowerDrops` and
`Flat.run ∘ flatten ∘ lowerDrops`.
This file is a test tool: it is not part of the library and may use `partial`.
-/
open RustSpec Surface

inductive SX | atom (s : String) | list (xs : List SX)
deriving Inhabited

partial def tokens (cs : List Char) (cur : String) (acc : Array String) : Array String :=
  match cs with
  | [] => if cur.isEmpty then acc else acc.push cur
  | c :: rest =>
    if c == '(' || c == ')' then
      let acc := if cur.isEmpty then acc else acc.push cur
      tokens rest "" (acc.push c.toString)
    else if c == ' ' || c == '\t' || c == '\n' || c == '\r' then
      tokens rest "" (if cur.isEmpty then acc else acc.push cur)
    else tokens rest (cur.push c) acc

partial def parseSX (ts : List String) : Option (SX × List String) :=
  match ts with
  | "(" :: rest =>
    let rec go (ts : List String) (acc : Array SX) : Option (SX × List String) :=
      match ts with
      | ")" :: rest => some (.list acc.toList, rest)
      | [] => none
      | _ => match parseSX ts with
        | some (x, rest) => go rest (acc.push x)
        | none => none
    go rest #[]
  | ")" :: _ => none
  | t :: rest => some (.atom t, rest)
  | [] => none

abbrev E := Except String

def intTy : String → E IntTy
  | "u8" => pure .u8 | "i32" => pure .i32 | "i64" => pure .i64 | "u64" => pure .u64
  | s => throw s!"int type {s}"

def boolOf : String → E Bool
  | "t" => pure true | "f" => pure false | s => throw s!"bool {s}"

def natOf (s : String) : E Nat := match s.toNat? with
  | some n => pure n | none => throw s!"nat {s}"

partial def toTy : SX → E STy
  | .atom "bool" => pure .bool
  | .atom "unit" => pure .unit
  | .atom s => return .int (← intTy s)
  | .list [.atom "named", .atom s] => pure (.named s)
  | .list [.atom "box", t] => return .box (← toTy t)
  | _ => throw "type"

partial def toPlace : SX → E SPlace
  | .list [.atom "var", .atom x] => pure (.var x)
  | .list [.atom "field", p, .atom f] => return .field (← toPlace p) f
  | .list [.atom "deref", p] => return .deref (← toPlace p)
  | _ => throw "place"

def binOp : String → E SBinOp
  | "add" => pure (.op .add) | "sub" => pure (.op .sub) | "mul" => pure (.op .mul)
  | "div" => pure (.op .div) | "rem" => pure (.op .rem) | "eq" => pure (.op .eq)
  | "ne" => pure (.op .ne) | "lt" => pure (.op .lt) | "le" => pure (.op .le)
  | "gt" => pure (.op .gt) | "ge" => pure (.op .ge) | "and" => pure .and | "or" => pure .or
  | s => throw s!"op {s}"

mutual
partial def toExpr : SX → E SExpr
  | .list [.atom "int", .atom neg, .atom n, .atom suf] => do
      let s ← if suf == "-" then pure none else some <$> intTy suf
      return .int (← boolOf neg) (← natOf n) s
  | .list [.atom "bool", .atom b] => return .bool (← boolOf b)
  | .atom "unit" => pure .unit
  | .list [.atom "place", p] => return .place (← toPlace p)
  | .list [.atom "neg", e] => return .un .neg (← toExpr e)
  | .list [.atom "not", e] => return .un .not (← toExpr e)
  | .list [.atom "bin", .atom op, a, b] => return .bin (← binOp op) (← toExpr a) (← toExpr b)
  | .list (.atom "struct" :: .atom s :: fs) => return .structLit s (← toFields fs)
  | .list [.atom "box", e] => return .boxNew (← toExpr e)
  | .list (.atom "call" :: .atom f :: args) => return .call f (← toArgs args)
  | .list [.atom "ite", c, t, e] => return .ite (← toExpr c) (← toBlock t) (← toBlock e)
  | .list [.atom "ifonly", c, t] => return .ifOnly (← toExpr c) (← toBlock t)
  | .list [.atom "block", b] => return .block (← toBlock b)
  | .list [.atom "assign", p, e] => return .assign (← toPlace p) (← toExpr e)
  | .list [.atom "print", e] => return .print (← toExpr e)
  | _ => throw "expr"
partial def toFields : List SX → E SFields
  | [] => pure .nil
  | .list [.atom f, e] :: rest => return .cons f (← toExpr e) (← toFields rest)
  | _ => throw "fields"
partial def toArgs : List SX → E SArgs
  | [] => pure .nil
  | e :: rest => return .cons (← toExpr e) (← toArgs rest)
partial def toBlock : SX → E SBlock
  | .list [.atom "nil"] => pure .nil
  | .list [.atom "tail", e] => return .tail (← toExpr e)
  | .list [.atom "stmt", .atom semi, e, rest] => return .stmt (← boolOf semi) (← toExpr e) (← toBlock rest)
  | .list [.atom "let", .atom m, .atom x, ty, e, rest] => do
      let t ← match ty with
        | .atom "-" => pure none
        | t => some <$> toTy t
      return .letS (← boolOf m) x t (← toExpr e) (← toBlock rest)
  | _ => throw "block"
end

def toParam : SX → E SParam
  | .list [.atom "p", .atom m, .atom x, t] => return { mutable := ← boolOf m, name := x, ty := ← toTy t }
  | _ => throw "param"

def toItem : SX → E SItem
  | .list (.atom "struct" :: .atom s :: fs) => do
      let fs ← fs.mapM fun
        | .list [.atom f, t] => return (f, ← toTy t)
        | _ => throw "field"
      return .struct s fs
  | .list [.atom "drop", .atom s, b] => return .dropImpl s (← toBlock b)
  | .list [.atom "fn", .atom f, .list ps, r, b] =>
      return .fn f (← ps.mapM toParam) (← toTy r) (← toBlock b)
  | _ => throw "item"

def toProgram : SX → E SProgram
  | .list (.atom "prog" :: items) => items.mapM toItem
  | _ => throw "program"

def showEvents (tr : Trace) : String :=
  ",".intercalate (tr.reverse.map fun
    | .int i => toString i
    | .bool b => if b then "true" else "false")

def showObs : Obs → String
  | .done tr => "done " ++ showEvents tr
  | .panic tr => "panic " ++ showEvents tr
  | .timeout tr => "timeout " ++ showEvents tr
  | .stuck => "stuck "

def runOne (fuel : Nat) (levels : List String) (id : String) (body : String) : IO Unit := do
  match parseSX (tokens body.toList "" #[]).toList with
  | none => IO.println s!"RESULT {id} - reject sexp"
  | some (sx, _) =>
    match toProgram sx with
    | .error e => IO.println s!"RESULT {id} - reject sexp {e}"
    | .ok prog =>
      match elaborate prog with
      | none => IO.println s!"RESULT {id} - reject elaborate"
      | some P =>
        if !checkProgram P then IO.println s!"RESULT {id} - reject check"
        else
          for lv in levels do
            let o := if lv == "core" then Core.run fuel P
              else if lv == "drops" then Drops.run fuel (lowerDrops P)
              else if lv == "flat" then Flat.run fuel (flatten (lowerDrops P))
              else .stuck
            IO.println s!"RESULT {id} {lv} {showObs o}"

def main (args : List String) : IO UInt32 := do
  match args with
  | [fuel, levels, input] =>
    let fuel := fuel.toNat!
    let levels := levels.splitOn ","
    let text ← IO.FS.readFile input
    for line in text.splitOn "\n" do
      if line.isEmpty then continue
      match line.splitOn " " with
      | id :: _ => runOne fuel levels id ((line.drop (id.length + 1)).toString)
      | [] => pure ()
    return 0
  | _ => IO.eprintln "usage: Driver FUEL LEVELS INPUT"; return 64
