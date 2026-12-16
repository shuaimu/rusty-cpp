import RustSpec.Impl.Check
/-!
Hand-built Core programs for `RustSpec.checkProgram`, good and bad.
Run: `lake build && lake env lean tests/CheckTests.lean`.
Each line prints the name, what the checker says, what it should say, and what
`Core.run` does with 1000 fuel. An accepted program must never be `stuck`.
-/
open RustSpec RustSpec.Core

namespace CheckTests

def i32 : Ty := .int .i32
def n (i : Int) : Expr := .int .i32 i
def args : List Expr → Args
  | [] => .nil
  | e :: es => .cons e (args es)
def pl (x : Nat) (ps : List Proj := []) : Place := ⟨x, ps⟩
def block : List Expr → Expr
  | [] => .unit
  | [e] => e
  | e :: es => .seq e (block es)

/-- struct S { a: i32, b: i32 }, with a `Drop` impl that prints `self.a`. -/
def sDrop : StructDef := ⟨[i32, i32], some (.print (.copy (pl 0 [.field 0])))⟩
/-- struct T { a: i32, b: Box<i32> }, no `Drop` impl. -/
def tPlain : StructDef := ⟨[i32, .box i32], none⟩
def mkS (a b : Int) : Expr := .mkStruct 0 [0, 1] (args [n a, n b])
def mkT (a b : Int) : Expr := .mkStruct 1 [0, 1] (args [n a, .boxNew (n b)])

def prog (main : Expr) (fns : List FnDef := []) (structs := [sDrop, tPlain]) : Program :=
  ⟨structs, ⟨[], .unit, main⟩ :: fns, 0⟩

def report (name : String) (expect : Bool) (P : Program) : IO Bool := do
  let got := checkProgram P
  let r := Core.run 1000 P
  let bad := got && r == .stuck
  let ok := got == expect && !bad
  IO.println s!"{if ok then "ok  " else "FAIL"} {name}: check={got} expected={expect} run={repr r}"
  return ok

def cases : List (String × Bool × Program) := [
  ("move then use the new variable", true, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .letE 1 (.struct 0) (.move 0) <| .print (.copy (pl 1 [.field 1]))),
  ("use after move", false, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .letE 1 (.struct 0) (.move 0) <| .letE 2 (.struct 0) (.move 0) .unit),
  ("copy a field after move", false, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .letE 1 (.struct 0) (.move 0) <| .print (.copy (pl 0 [.field 0]))),
  ("move on one branch, then use", false, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .seq (.ite (.bool true) (.letE 1 (.struct 0) (.move 0) .unit) .unit) <|
      .letE 2 (.struct 0) (.move 0) .unit),
  ("move on both branches, then use", false, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .seq (.ite (.bool false) (.letE 1 (.struct 0) (.move 0) .unit)
        (.letE 1 (.struct 0) (.move 0) .unit)) <|
      .letE 2 (.struct 0) (.move 0) .unit),
  ("move on one branch, no use after", true, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .ite (.bool true) (.letE 1 (.struct 0) (.move 0) .unit) .unit),
  ("move on one branch, reassign, then use", true, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      block [.ite (.bool true) (.letE 1 (.struct 0) (.move 0) .unit) .unit,
             .assign (pl 0) (mkS 3 4),
             .letE 2 (.struct 0) (.move 0) .unit]),
  ("reassign after move", true, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .letE 1 (.struct 0) (.move 0) <| .seq (.assign (pl 0) (mkS 3 4)) <|
      .letE 2 (.struct 0) (.move 0) (.print (.copy (pl 2 [.field 0])))),
  ("x = move x", true, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .assign (pl 0) (.move 0)),
  ("assign to a field of a moved variable", false, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .letE 1 (.struct 0) (.move 0) <| .assign (pl 0 [.field 0]) (n 5)),
  ("assign to a field, the value moves the variable", false, prog <|
      .letE 0 (.struct 0) (mkS 1 2) <|
      .assign (pl 0 [.field 0]) (.letE 1 (.struct 0) (.move 0) (n 5))),
  ("assign to a field of a live variable", true, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .seq (.assign (pl 0 [.field 0]) (n 5)) (.print (.copy (pl 0 [.field 0])))),
  ("assign through a box in a field", true, prog <| .letE 0 (.struct 1) (mkT 1 2) <|
      .seq (.assign (pl 0 [.field 1, .deref]) (n 7)) (.print (.copy (pl 0 [.field 1, .deref])))),
  ("replace a box in a field", true, prog <| .letE 0 (.struct 1) (mkT 1 2) <|
      .seq (.assign (pl 0 [.field 1]) (.boxNew (n 9))) (.print (.copy (pl 0 [.field 1, .deref])))),
  ("path into a box without deref", false, prog <| .letE 0 (.box i32) (.boxNew (n 1)) <|
      .print (.copy (pl 0 [.field 0]))),
  ("move self in a Drop impl", false,
    prog (.letE 0 (.struct 0) (mkS 1 2) .unit)
      (structs := [⟨[i32, i32], some (.letE 1 (.struct 0) (.move 0) .unit)⟩, tPlain])),
  ("replace self in a Drop impl", false,
    prog (.letE 0 (.struct 0) (mkS 1 2) .unit)
      (structs := [⟨[i32, i32], some (.assign (pl 0) (mkS 5 6))⟩, tPlain])),
  ("Drop impl writes a field of self", true,
    prog (.letE 0 (.struct 0) (mkS 1 2) .unit)
      (structs := [⟨[i32, i32], some (.seq (.assign (pl 0 [.field 0]) (n 8))
        (.print (.copy (pl 0 [.field 0]))))⟩, tPlain])),
  ("Drop impl body is not ()", false,
    prog (.letE 0 (.struct 0) (mkS 1 2) .unit)
      (structs := [⟨[i32, i32], some (n 3)⟩, tPlain])),
  ("Drop impl ill-typed, struct never built", false,
    prog .unit (structs := [⟨[i32, i32], some (.print .unit)⟩, tPlain])),
  ("wrong argument type", false,
    prog (.call 1 (args [n 1])) [⟨[.bool], .unit, .ite (.copy (pl 0)) .unit .unit⟩]),
  ("right argument type", true,
    prog (.call 1 (args [.bool true])) [⟨[.bool], .unit, .ite (.copy (pl 0)) .unit .unit⟩]),
  ("too few arguments", false,
    prog (.call 1 (args [])) [⟨[.bool], .unit, .unit⟩]),
  ("too many arguments", false,
    prog (.call 1 (args [.bool true, .bool true])) [⟨[.bool], .unit, .unit⟩]),
  ("call an unknown function", false, prog (.call 7 (args []))),
  ("move a struct into a call, then use", false,
    prog (.letE 0 (.struct 0) (mkS 1 2) <|
      .seq (.call 1 (args [.move 0])) (.print (.copy (pl 0 [.field 0]))))
      [⟨[.struct 0], .unit, .unit⟩]),
  ("move a struct into a call", true,
    prog (.letE 0 (.struct 0) (mkS 1 2) <| .call 1 (args [.move 0]))
      [⟨[.struct 0], .unit, .print (.copy (pl 0 [.field 1]))⟩]),
  ("same variable moved twice in one call", false,
    prog (.letE 0 (.struct 0) (mkS 1 2) <| .call 1 (args [.move 0, .move 0]))
      [⟨[.struct 0, .struct 0], .unit, .unit⟩]),
  ("ill-typed function never called", false, prog .unit [⟨[], .unit, .print .unit⟩]),
  ("function returns the wrong type", false, prog .unit [⟨[], i32, .bool true⟩]),
  ("recursion", true,
    prog (.call 1 (args [n 3]))
      [⟨[i32], .unit, .ite (.bin .gt (.copy (pl 0)) (n 0))
        (.seq (.print (.copy (pl 0))) (.call 1 (args [.bin .sub (.copy (pl 0)) (n 1)])))
        .unit⟩]),
  ("duplicated struct field", false, prog <| .letE 0 (.struct 0) (.mkStruct 0 [0, 0] (args [n 1, n 2])) .unit),
  ("struct fields in another order", true,
    prog <| .letE 0 (.struct 1) (.mkStruct 1 [1, 0] (args [.boxNew (n 2), n 1])) <|
      .print (.copy (pl 0 [.field 1, .deref]))),
  ("struct field of the wrong type", false,
    prog <| .letE 0 (.struct 1) (.mkStruct 1 [1, 0] (args [n 1, .boxNew (n 2)])) .unit),
  ("missing struct field", false, prog <| .letE 0 (.struct 0) (.mkStruct 0 [0] (args [n 1])) .unit),
  ("unknown struct", false, prog <| .letE 0 (.struct 5) (.mkStruct 5 [] (args [])) .unit),
  ("copy a struct", false, prog <| .letE 0 (.struct 0) (mkS 1 2) <|
      .letE 1 (.struct 0) (.copy (pl 0)) .unit),
  ("move an integer", false, prog <| .letE 0 i32 (n 1) <| .letE 1 i32 (.move 0) .unit),
  ("redeclare a slot", false, prog <| .letE 0 i32 (n 1) <| .letE 0 i32 (n 2) .unit),
  ("reuse a slot after its scope", true,
    prog <| .seq (.letE 0 i32 (n 1) .unit) (.letE 0 .bool (.bool true) (.print (.copy (pl 0))))),
  ("let with the wrong annotation", false, prog <| .letE 0 .bool (n 1) .unit),
  ("variable out of scope", false,
    prog <| .seq (.letE 0 i32 (n 1) .unit) (.print (.copy (pl 0)))),
  ("literal out of range", false, prog <| .print (.int .u8 256)),
  ("literal in range", true, prog <| .print (.int .u8 255)),
  ("negate an unsigned", false, prog <| .print (.un .neg (.int .u8 1))),
  ("negate a signed", true, prog <| .print (.un .neg (n 1))),
  ("not on an integer", false, prog <| .print (.un .not (n 1))),
  ("compare booleans with <", false, prog <| .print (.bin .lt (.bool true) (.bool false))),
  ("compare booleans with ==", true, prog <| .print (.bin .eq (.bool true) (.bool false))),
  ("add a bool", false, prog <| .print (.bin .add (n 1) (.bool false))),
  ("add different integer types", false, prog <| .print (.bin .add (n 1) (.int .i64 1))),
  ("overflow panics", true, prog <| .print (.bin .add (n (2^31 - 1)) (n 1))),
  ("print unit", false, prog <| .print .unit),
  ("print a box", false, prog <| .print (.boxNew (n 1))),
  ("if with an integer condition", false, prog <| .ite (n 1) .unit .unit),
  ("if branches of different types", false, prog <| .seq (.ite (.bool true) (n 1) .unit) .unit),
  ("if branches of the same type", true, prog <| .print (.ite (.bool true) (n 1) (n 2))),
  ("assign a value of the wrong type", false, prog <| .letE 0 i32 (n 1) <| .assign (pl 0) (.bool true)),
  ("assign to an undeclared variable", false, prog <| .assign (pl 3) (n 1)),
  ("main has parameters", false, ⟨[], [⟨[i32], .unit, .unit⟩], 0⟩),
  ("main returns i32", false, ⟨[], [⟨[], i32, n 0⟩], 0⟩),
  ("no main", false, ⟨[], [], 0⟩),
  ("main is the second function", true, ⟨[], [⟨[i32], i32, .copy (pl 0)⟩, ⟨[], .unit, .print (.call 0 (args [n 4]))⟩], 1⟩),
  ("moved parameter, then parameter use", false,
    prog (.call 1 (args [mkS 1 2])) [⟨[.struct 0], .unit,
      .letE 1 (.struct 0) (.move 0) (.print (.copy (pl 0 [.field 0])))⟩]),
  ("box of a struct", true,
    prog <| .letE 0 (.box (.struct 0)) (.boxNew (mkS 1 2)) <|
      .seq (.assign (pl 0 [.deref, .field 0]) (n 6)) (.letE 1 (.box (.struct 0)) (.move 0) .unit)),
  ("a block's value is the last expression", true,
    prog <| .print (.letE 0 i32 (n 1) (.seq (.assign (pl 0) (n 2)) (.copy (pl 0)))))
]

def runAll : IO Unit := do
  let mut fails := 0
  for (name, expect, P) in cases do
    if !(← report name expect P) then fails := fails + 1
  IO.println s!"{cases.length} cases, {fails} failures"
  if fails > 0 then throw (IO.userError s!"{fails} test failures")

#eval runAll

/-! ## Timing -/

/-- `let x = S { .. };`, then `k` times `if true { } else { }`, then `let y = x;`. -/
def manyIfs (k : Nat) : Program :=
  prog <| .letE 0 (.struct 0) (mkS 1 2) <|
    block ((List.replicate k (.ite (.bool true) .unit .unit)) ++ [.letE 1 (.struct 0) (.move 0) .unit])

/-- `k` nested `if`s (an `else if` chain alternating with nesting in the
`then` branch); the other side of each one moves `x`. After the chain `x` is
reassigned, then moved. The expression has size linear in `k`. -/
def nestedIfs : Nat → Expr
  | 0 => .print (.copy (pl 1))
  | k + 1 =>
    let c := .bin .lt (.copy (pl 1)) (n k)
    let mv := .letE 2 (.struct 0) (.move 0) .unit
    if k % 2 = 0 then .ite c (nestedIfs k) mv else .ite c mv (nestedIfs k)

def nestedIfsProg (k : Nat) : Program :=
  prog <| .letE 0 (.struct 0) (mkS 1 2) <| .letE 1 i32 (n 5) <|
    block [nestedIfs k, .assign (pl 0) (mkS 3 4), .letE 2 (.struct 0) (.move 0) .unit]

/-- `k` nested `let`s, each reading the previous one; then `k` assignments. -/
def manyLets (k : Nat) : Program :=
  let rec go : Nat → Nat → Expr
    | 0, x => block ((List.range x).map fun y => .assign (pl y) (.copy (pl (x - 1))))
    | j + 1, x => .letE x i32 (if x = 0 then n 0 else .copy (pl (x - 1))) (go j (x + 1))
  prog (go k 0)

/-- `k` struct variables live at once, then `k` `if`s each moving one of them. -/
def wideIfs (k : Nat) : Program :=
  let rec lets : Nat → Nat → Expr
    | 0, _ => block ((List.range k).map fun y =>
        .ite (.bool true) (.letE (k + y) (.struct 0) (.move y) .unit) .unit)
    | j + 1, x => .letE x (.struct 0) (mkS x 0) (lets j (x + 1))
  prog (lets k 0)

def time (name : String) (P : Program) : IO Unit := do
  let t0 ← IO.monoMsNow
  let b ← IO.lazyPure fun _ => checkProgram P
  let t1 ← IO.monoMsNow
  IO.println s!"{name}: check={b} {t1 - t0} ms"

#eval do
  for k in [22, 300, 3000] do time s!"{k} sequential ifs" (manyIfs k)
  for k in [22, 300, 1000] do time s!"{k} nested ifs" (nestedIfsProg k)
  for k in [300, 1000] do time s!"{k} nested lets and {k} assignments" (manyLets k)
  for k in [100, 300] do time s!"{k} live structs and {k} ifs" (wideIfs k)

/-! ## Why the checker does not keep the spec's `Inits` functions -/

/-- The spec's `Inits` after `k` sequential `if`s that change nothing: each `if`
gives `I₁.both I₂`, both built from the state before it, so one lookup
evaluates the state before the first `if` `2^k` times. -/
def afterIfs : Nat → Inits → Inits
  | 0, I => I
  | k + 1, I => afterIfs k ((I.set 99 true).both (I.set 98 true))

#eval show IO Unit from do
  for k in [12, 16, 20] do
    let t0 ← IO.monoMsNow
    let b ← IO.lazyPure fun _ => afterIfs k ((Inits.ofParams []).set 0 true) 0
    let t1 ← IO.monoMsNow
    IO.println s!"spec Inits, one lookup after {k} ifs: {b} {t1 - t0} ms"

end CheckTests
