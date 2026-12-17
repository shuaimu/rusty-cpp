import RustSpec.Impl.Check
import RustSpec.Spec.Elab
/-!
Hand-built Core programs for `RustSpec.checkProgram`, good and bad.
Run: `lake build RustSpec.Impl.Check RustSpec.Spec.Elab && lake env lean tests/CheckTests.lean`.
Each line prints the name, what the checker says, what it should say, and what
`Core.run` does with 1000 fuel. An accepted program must never be `stuck`: it is run
with fuel 0 to 5 and 1000.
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
/-- struct W { e: E }, no `Drop` impl. -/
def wPlain : StructDef := ⟨[.enum 0], none⟩
/-- struct V { v: ! }. -/
def vNever : StructDef := ⟨[.never], none⟩
def mkS (a b : Int) : Expr := .mkStruct 0 [0, 1] (args [n a, n b])
def mkT (a b : Int) : Expr := .mkStruct 1 [0, 1] (args [n a, .boxNew (n b)])

def S : Ty := .struct 0
/-- enum E { A, B(S), C(i32, Box<i32>) } -/
def E : Ty := .enum 0
/-- enum List { Nil, Cons(i32, Box<List>) } -/
def Lst : Ty := .enum 1
/-- enum Void { } -/
def Void : Ty := .enum 2
def enums : List (List (List Ty)) :=
  [[[], [.struct 0], [i32, .box i32]], [[], [i32, .box (.enum 1)]], []]
def mkA : Expr := .mkEnum 0 0 .nil
def mkB (a : Int) : Expr := .mkEnum 0 1 (args [mkS a 0])
def mkC (a b : Int) : Expr := .mkEnum 0 2 (args [n a, .boxNew (n b)])

def brkU : Expr := .coerce .unit .brk
def contU : Expr := .coerce .unit .cont
def retU : Expr := .coerce .unit (.ret .unit)
/-- `while c { body }`, as the elaborator writes it. -/
def whileE (c body : Expr) : Expr := .loop true (.ite c body brkU)

def prog (main : Expr) (fns : List FnDef := []) (structs := [sDrop, tPlain, wPlain, vNever]) :
    Program :=
  ⟨structs, enums, ⟨[], .unit, main⟩ :: fns, 0⟩

def fuels : List Nat := [0, 1, 2, 3, 4, 5, 1000]

def report (name : String) (expect : Bool) (P : Program) : IO Bool := do
  let got := checkProgram P
  let stuckAt := fuels.filter fun f => Core.run f P == .stuck
  let bad := got && !stuckAt.isEmpty
  let ok := got == expect && !bad
  IO.println s!"{if ok then "ok  " else "FAIL"} {name}: check={got} expected={expect} run={repr (Core.run 1000 P)}{if bad then s!" STUCK at fuel {stuckAt}" else ""}"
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
  ("main has parameters", false, ⟨[], [], [⟨[i32], .unit, .unit⟩], 0⟩),
  ("main returns i32", false, ⟨[], [], [⟨[], i32, n 0⟩], 0⟩),
  ("no main", false, ⟨[], [], [], 0⟩),
  ("main is the second function", true, ⟨[], [], [⟨[i32], i32, .copy (pl 0)⟩, ⟨[], .unit, .print (.call 0 (args [n 4]))⟩], 1⟩),
  ("moved parameter, then parameter use", false,
    prog (.call 1 (args [mkS 1 2])) [⟨[.struct 0], .unit,
      .letE 1 (.struct 0) (.move 0) (.print (.copy (pl 0 [.field 0])))⟩]),
  ("box of a struct", true,
    prog <| .letE 0 (.box (.struct 0)) (.boxNew (mkS 1 2)) <|
      .seq (.assign (pl 0 [.deref, .field 0]) (n 6)) (.letE 1 (.box (.struct 0)) (.move 0) .unit)),
  ("a block's value is the last expression", true,
    prog <| .print (.letE 0 i32 (n 1) (.seq (.assign (pl 0) (n 2)) (.copy (pl 0)))))
]

/-! ## Milestone 2: loops, early exits, enums, `match`, `*x` -/

/-- `let x = S { a: 1, .. };` then `body`. -/
def withS (body : Expr) : Expr := .letE 0 S (mkS 1 2) body
/-- `fn f(x: i32) -> i32 { loop { if x > 0 { return x; } return 0; } }` -/
def retFromLoop : FnDef := ⟨[i32], i32, .coerce i32 <| .loop false <|
  .seq (.ite (.bin .gt (.copy (pl 0)) (n 0)) (.coerce .unit (.ret (.copy (pl 0)))) .unit)
    (.coerce .unit (.ret (n 0)))⟩
/-- `fn sum(l: List) -> i32`: walk down the list with a moving `match` and `*next`. -/
def sumList : FnDef := ⟨[Lst], i32,
  .letE 1 Lst (.move 0) <| .letE 2 i32 (n 0) <| .seq
    (.loop true (.matchE (pl 1)
      (.cons 1 true [(0, 3), (1, 4)]
        (.seq (.assign (pl 2) (.bin .add (.copy (pl 2)) (.copy (pl 3))))
              (.assign (pl 1) (.unbox (.move 4))))
      (.cons 0 false [] brkU .nil))))
    (.copy (pl 2))⟩
def cons (v : Int) (rest : Expr) : Expr := .mkEnum 1 1 (args [n v, .boxNew rest])
def nil : Expr := .mkEnum 1 0 .nil
/-- A `Drop` impl that returns from inside a loop. -/
def sRetDrop : StructDef := ⟨[i32, i32], some (.loop true
  (.ite (.bin .gt (.copy (pl 0 [.field 0])) (n 0)) retU brkU))⟩

def cases2 : List (String × Bool × Program) := [
  -- loops
  ("loop with break", true, prog <| .loop true brkU),
  ("loop without break never ends", true, prog <| .coerce .unit (.loop false .unit)),
  ("loop marked as breaking, without break", true, prog <| .loop true .unit),
  ("break in a loop marked as not breaking", false, prog <| .coerce .unit (.loop false brkU)),
  ("break outside a loop", false, prog brkU),
  ("continue outside a loop", false, prog contU),
  ("loop body of type never", false, prog <| .loop true .brk),
  ("loop body of type i32", false, prog <| .loop true (.seq brkU (n 1))),
  ("loop false has type never, not ()", false, prog <| .loop false .unit),
  ("move in a loop", false, prog <| withS <| .coerce .unit (.loop false (.letE 1 S (.move 0) .unit))),
  ("move in a while loop", false, prog <| withS <| whileE (.bool true) (.letE 1 S (.move 0) .unit)),
  ("move in a loop, then break", true, prog <| withS <| .loop true (.letE 1 S (.move 0) brkU)),
  ("move in a loop, break, use after the loop", false, prog <| withS <|
      .seq (.loop true (.letE 1 S (.move 0) brkU)) (.letE 1 S (.move 0) .unit)),
  ("assign a field after a loop that moved on the way out", false, prog <| withS <|
      .seq (.loop true (.letE 1 S (.move 0) brkU)) (.assign (pl 0 [.field 0]) (n 1))),
  ("break before the move, use after the loop", true, prog <| withS <|
      .seq (.loop true (.seq (.ite (.bool true) brkU .unit) (.letE 1 S (.move 0) (.assign (pl 0) (mkS 3 4)))))
        (.letE 1 S (.move 0) .unit)),
  ("move and reassign in a loop, then use", true, prog <| withS <| .letE 1 i32 (n 0) <| .seq
      (.loop true (block [.letE 2 S (.move 0) .unit, .assign (pl 0) (mkS 3 4),
        .assign (pl 1) (.bin .add (.copy (pl 1)) (n 1)),
        .ite (.bin .ge (.copy (pl 1)) (n 3)) brkU .unit]))
      (.letE 2 S (.move 0) .unit)),
  ("move on the path to continue", false, prog <| withS <|
      .loop true (.seq (.ite (.bool true) (.letE 1 S (.move 0) contU) .unit) brkU)),
  ("move and reassign on the path to continue", true, prog <| withS <| .letE 1 i32 (n 0) <|
      .loop true (block [.assign (pl 1) (.bin .add (.copy (pl 1)) (n 1)),
        .ite (.bin .lt (.copy (pl 1)) (n 3))
          (.letE 2 S (.move 0) (.seq (.assign (pl 0) (mkS 5 6)) contU)) .unit,
        brkU])),
  ("conditional move at the end of the body", false, prog <| withS <| .letE 1 i32 (n 0) <|
      whileE (.bin .lt (.copy (pl 1)) (n 3))
        (.seq (.assign (pl 1) (.bin .add (.copy (pl 1)) (n 1)))
          (.ite (.bin .eq (.copy (pl 1)) (n 2)) (.letE 2 S (.move 0) .unit) .unit))),
  ("moved before the loop, assigned in it, used after", true, prog <| withS <|
      .letE 1 S (.move 0) <| .seq (.loop true (.seq (.assign (pl 0) (mkS 7 8)) brkU))
        (.letE 2 S (.move 0) .unit)),
  ("moved before the loop, assigned on one path in it", false, prog <| withS <|
      .letE 1 S (.move 0) <| .seq (.loop true (.ite (.bool true) (.seq (.assign (pl 0) (mkS 7 8)) brkU) brkU))
        (.letE 2 S (.move 0) .unit)),
  ("maybe moved before the loop, used in it", false, prog <| withS <|
      .seq (.ite (.bool true) (.letE 1 S (.move 0) .unit) .unit)
        (.loop true (.seq (.print (.copy (pl 0 [.field 0]))) brkU))),
  ("maybe moved before the loop, assigned first in it", true, prog <| withS <|
      .seq (.ite (.bool true) (.letE 1 S (.move 0) .unit) .unit)
        (.loop true (block [.assign (pl 0) (mkS 3 3), .print (.copy (pl 0 [.field 0])), brkU]))),
  ("while loop with a counter", true, prog <| .letE 0 i32 (n 0) <|
      whileE (.bin .lt (.copy (pl 0)) (n 3))
        (.seq (.print (.copy (pl 0))) (.assign (pl 0) (.bin .add (.copy (pl 0)) (n 1))))),
  ("for loop, as the elaborator writes it", true, prog <|
      Surface.forLoop 0 0 1 .i32 (n 0) (n 3) (.print (.copy (pl 2)))),
  ("for loop with continue", true, prog <|
      Surface.forLoop 0 0 1 .i32 (n 0) (n 4)
        (.seq (.ite (.bin .eq (.copy (pl 2)) (n 1)) contU .unit) (.print (.copy (pl 2))))),
  ("for loop moving an outer variable", false, prog <| .letE 0 S (mkS 1 2) <|
      Surface.forLoop 1 1 2 .i32 (n 0) (n 3) (.letE 4 S (.move 0) .unit)),
  ("nested loops", true, prog <| .loop true (.seq (.loop true brkU) brkU)),
  ("inner break does not leave the outer loop", false, prog <| withS <|
      .coerce .unit (.loop false (.seq (.letE 1 S (.move 0) .unit) (.loop true brkU)))),
  ("continue in the inner loop", true, prog <| .letE 0 i32 (n 0) <|
      .loop true (.seq (.loop true (.seq (.assign (pl 0) (.bin .add (.copy (pl 0)) (n 1)))
        (.ite (.bin .lt (.copy (pl 0)) (n 3)) contU brkU))) brkU)),
  ("move in the inner loop, break both", true, prog <| withS <|
      .loop true (.seq (.loop true (.letE 1 S (.move 0) brkU)) brkU)),
  ("move in the inner loop, which goes around", false, prog <| withS <|
      .loop true (.seq (.loop true (.seq (.letE 1 S (.move 0) .unit) (.ite (.bool true) brkU .unit))) brkU)),
  ("break inside an operand", false, prog <| .loop true (.print (.bin .add (.coerce i32 .brk) (n 1)))),
  ("break inside an argument", false,
    prog (.loop true (.call 1 (args [.coerce i32 .brk]))) [⟨[i32], .unit, .unit⟩]),
  ("break inside a field initializer", false,
    prog <| .loop true (.letE 0 S (.mkStruct 0 [0, 1] (args [.coerce i32 .brk, n 1])) .unit)),
  ("break inside an enum argument", false,
    prog <| .loop true (.letE 0 E (.mkEnum 0 2 (args [.coerce i32 .brk, .boxNew (n 1)])) .unit)),
  ("break inside print", true, prog <| .loop true (.print (.coerce i32 .brk))),
  ("break inside a let initializer", true, prog <| withS <| .loop true (.letE 1 S (.coerce S .brk) .unit)),
  ("break inside an if condition", true, prog <| .loop true (.ite (.coerce .bool .brk) .unit .unit)),
  ("break inside a box", true, prog <| .loop true (.letE 0 (.box i32) (.boxNew (.coerce i32 .brk)) .unit)),
  ("break inside an assignment", true, prog <| .letE 0 i32 (n 0) <| .loop true (.assign (pl 0) (.coerce i32 .brk))),
  ("break inside a negation", true, prog <| .loop true (.print (.un .neg (.coerce i32 .brk)))),
  ("loop inside an operand, break inside it", true,
    prog <| .print (.bin .add (.seq (.loop true brkU) (n 1)) (n 2))),
  ("return inside an operand, in a loop", false,
    prog <| .loop true (.print (.bin .add (.coerce i32 (.ret .unit)) (n 1)))),
  -- return
  ("return from main", true, prog <| .seq retU .unit),
  ("return the wrong type", false, prog <| .coerce .unit (.ret (n 1))),
  ("return inside a return", true, prog <| .coerce .unit (.ret (.coerce .unit (.ret .unit)))),
  ("break inside a return", true, prog <| .loop true (.coerce .unit (.ret (.coerce .unit .brk)))),
  ("return from a loop in a function", true, prog (.print (.call 1 (args [n 5]))) [retFromLoop]),
  ("return drops the locals", true, prog <| .letE 0 S (mkS 7 0) (.seq retU .unit)),
  ("break drops the loop's locals", true, prog <| .loop true (.letE 0 S (mkS 8 0) brkU)),
  ("continue drops the loop's locals", true, prog <| .letE 0 i32 (n 0) <|
      .loop true (.seq (.assign (pl 0) (.bin .add (.copy (pl 0)) (n 1)))
        (.letE 1 S (mkS 9 0) (.ite (.bin .lt (.copy (pl 0)) (n 3)) contU brkU)))),
  ("slot of the loop body used again after the loop", true, prog <|
      .seq (.loop true (.letE 0 S (mkS 1 0) brkU)) (.letE 0 i32 (n 5) (.print (.copy (pl 0))))),
  ("variable of the loop body used after the loop", false, prog <|
      .seq (.loop true (.letE 0 i32 (n 1) brkU)) (.print (.copy (pl 0)))),
  -- dead code
  ("one move after return", true, prog <| withS <|
      .seq (.letE 1 S (.move 0) .unit) (.seq retU (.letE 1 S (.move 0) .unit))),
  ("two moves after return (rustc accepts, see p3-1)", false, prog <| withS <|
      .seq retU (.seq (.letE 1 S (.move 0) .unit) (.letE 1 S (.move 0) .unit))),
  ("loop after return", true, prog <| .seq retU (.loop true (.letE 0 S (mkS 1 0) brkU))),
  ("move in a loop after return (rustc accepts, see p3-1)", false, prog <| withS <|
      .seq retU (.coerce .unit (.loop false (.letE 1 S (.move 0) .unit)))),
  ("code after an endless loop", true, prog <| withS <|
      .seq (.letE 1 S (.move 0) .unit) (.seq (.coerce .unit (.loop false .unit)) (.letE 1 S (.move 0) .unit))),
  ("code after a loop whose only break is dead", true, prog <| withS <|
      .seq (.letE 1 S (.move 0) .unit) (.seq (.loop true (.seq retU brkU)) (.letE 1 S (.move 0) .unit))),
  -- match
  ("match copies a field", true, prog <| .letE 0 E (mkC 4 5) <|
      .matchE (pl 0) (.cons 0 false [] .unit (.cons 1 false [] .unit
        (.cons 2 false [(0, 1)] (.print (.copy (pl 1))) .nil)))),
  ("match moves the variant", true, prog <| .letE 0 E (mkB 6) <|
      .matchE (pl 0) (.cons 1 true [(0, 1)] .unit (.wild .unit))),
  ("use after a moving match", false, prog <| .letE 0 E (mkB 6) <|
      .seq (.matchE (pl 0) (.cons 1 true [(0, 1)] .unit (.wild .unit))) (.letE 1 E (.move 0) .unit)),
  ("moving match, then reassign in the arm, then use", true, prog <| .letE 0 E (mkB 6) <|
      .seq (.matchE (pl 0) (.cons 1 true [(0, 1)] (.assign (pl 0) mkA) (.wild .unit)))
        (.letE 1 E (.move 0) .unit)),
  ("moving arm leaves a box behind", false, prog <| .letE 0 E (mkC 1 2) <|
      .matchE (pl 0) (.cons 2 true [(0, 1)] .unit (.wild .unit))),
  ("moving arm takes everything", true, prog <| .letE 0 E (mkC 1 2) <|
      .matchE (pl 0) (.cons 2 true [(0, 1), (1, 2)] (.print (.copy (pl 2 [.deref]))) (.wild .unit))),
  ("moving arm binds one field twice", false, prog <| .letE 0 E (mkC 1 2) <|
      .matchE (pl 0) (.cons 2 true [(0, 1), (1, 2), (1, 3)] .unit (.wild .unit))),
  ("copying arm binds a struct", false, prog <| .letE 0 E (mkB 6) <|
      .matchE (pl 0) (.cons 1 false [(0, 1)] .unit (.wild .unit))),
  ("copying arm binds one field twice", true, prog <| .letE 0 E (mkC 1 2) <|
      .matchE (pl 0) (.cons 2 false [(0, 1), (0, 2)] (.print (.bin .add (.copy (pl 1)) (.copy (pl 2)))) (.wild .unit))),
  ("moving arm without binders", true, prog <| .letE 0 E mkA <|
      .matchE (pl 0) (.cons 0 true [] .unit (.wild .unit))),
  ("moving arm without binders, then use", false, prog <| .letE 0 E mkA <|
      .seq (.matchE (pl 0) (.cons 0 true [] .unit (.wild .unit))) (.letE 1 E (.move 0) .unit)),
  ("moving match on a field", false, prog <| .letE 0 (.struct 2) (.mkStruct 2 [0] (args [mkA])) <|
      .matchE (pl 0 [.field 0]) (.cons 0 true [] .unit (.wild .unit))),
  ("copying match on a field", true, prog <| .letE 0 (.struct 2) (.mkStruct 2 [0] (args [mkC 3 4])) <|
      .matchE (pl 0 [.field 0]) (.cons 2 false [(0, 1)] (.print (.copy (pl 1))) (.wild .unit))),
  ("match binds a variable in scope", false, prog <| .letE 0 E (mkC 1 2) <| .letE 1 i32 (n 0) <|
      .matchE (pl 0) (.cons 2 false [(0, 1)] .unit (.wild .unit))),
  ("match binds two fields to one variable", false, prog <| .letE 0 E (mkC 1 2) <|
      .matchE (pl 0) (.cons 2 true [(0, 1), (1, 1)] .unit (.wild .unit))),
  ("match binds a field that does not exist", false, prog <| .letE 0 E (mkC 1 2) <|
      .matchE (pl 0) (.cons 2 false [(2, 1)] .unit (.wild .unit))),
  ("match without all variants", false, prog <| .letE 0 E mkA <|
      .matchE (pl 0) (.cons 0 false [] .unit (.cons 1 false [] .unit .nil))),
  ("match without arms", false, prog <| .letE 0 E mkA <| .matchE (pl 0) .nil),
  ("match on a variant that does not exist", false, prog <| .letE 0 E mkA <|
      .matchE (pl 0) (.cons 7 false [] .unit (.wild .unit))),
  ("build a variant that does not exist", false, prog <| .letE 0 E (.mkEnum 0 5 .nil) .unit),
  ("build a variant with wrong fields", false, prog <| .letE 0 E (.mkEnum 0 2 (args [n 1, n 2])) .unit),
  ("match arms of different types", false, prog <| .letE 0 E mkA <|
      .print (.matchE (pl 0) (.cons 0 false [] (n 1) (.wild .unit)))),
  ("match arms of the same type", true, prog <| .letE 0 E mkA <|
      .print (.matchE (pl 0) (.cons 0 false [] (n 1) (.wild (n 2))))),
  ("match on a moved variable", false, prog <| .letE 0 E mkA <| .letE 1 E (.move 0) <|
      .matchE (pl 0) (.wild .unit)),
  ("match on an integer", false, prog <| .letE 0 i32 (n 1) <| .matchE (pl 0) (.wild .unit)),
  ("match on an empty enum", true, prog .unit [⟨[Void], .unit, .matchE (pl 0) (.wild .unit)⟩]),
  ("match on an empty enum without arms", false, prog .unit [⟨[Void], .unit, .matchE (pl 0) .nil⟩]),
  ("arm variable used after the arm", false, prog <| .letE 0 E (mkC 1 2) <|
      .seq (.matchE (pl 0) (.cons 2 false [(0, 1)] .unit (.wild .unit))) (.print (.copy (pl 1)))),
  ("arm variable slot used again after the match", true, prog <| .letE 0 E (mkC 1 2) <|
      .seq (.matchE (pl 0) (.cons 2 false [(0, 1)] .unit (.wild .unit))) (.letE 1 .bool (.bool true) .unit)),
  ("sum of a list", true, prog (.print (.call 1 (args [cons 1 (cons 2 (cons 3 nil))]))) [sumList]),
  ("break inside a moving arm", true, prog <| .letE 0 E (mkB 2) <|
      .loop true (.matchE (pl 0) (.cons 1 true [(0, 1)] brkU (.wild brkU)))),
  ("moving arm in a loop that goes around", false, prog <| .letE 0 E (mkB 2) <|
      .coerce .unit (.loop false (.matchE (pl 0) (.cons 1 true [(0, 1)] .unit (.wild .unit))))),
  ("moving arm in a loop, reassigned in the arm", true, prog <| .letE 0 E (mkB 2) <| .letE 1 i32 (n 0) <|
      .loop true (block [.assign (pl 1) (.bin .add (.copy (pl 1)) (n 1)),
        .matchE (pl 0) (.cons 1 true [(0, 2)] (.assign (pl 0) (mkB 3)) (.wild .unit)),
        .ite (.bin .ge (.copy (pl 1)) (n 3)) brkU .unit])),
  ("continue inside an arm drops its variables", true, prog <| .letE 0 E (mkB 2) <| .letE 1 i32 (n 0) <|
      .loop true (block [.assign (pl 1) (.bin .add (.copy (pl 1)) (n 1)),
        .matchE (pl 0) (.cons 1 true [(0, 2)]
          (.seq (.assign (pl 0) (mkB 4)) (.ite (.bin .lt (.copy (pl 1)) (n 3)) contU .unit)) (.wild .unit)),
        brkU])),
  ("match on *b, as the elaborator writes it", true, prog <| .letE 0 (.box E) (.boxNew (mkB 3)) <|
      .letE 1 E (.unbox (.move 0)) (.matchE (pl 1) (.cons 1 true [(0, 2)] .unit (.wild .unit)))),
  ("copying match through a box", true, prog <| .letE 0 (.box E) (.boxNew (mkC 3 4)) <|
      .matchE (pl 0 [.deref]) (.cons 2 false [(0, 1)] (.print (.copy (pl 1))) (.wild .unit))),
  ("moving match through a box", false, prog <| .letE 0 (.box E) (.boxNew (mkB 3)) <|
      .matchE (pl 0 [.deref]) (.cons 1 true [(0, 1)] .unit (.wild .unit))),
  -- *x
  ("move out of a box", true, prog <| .letE 0 (.box S) (.boxNew (mkS 1 2)) <|
      .letE 1 S (.unbox (.move 0)) .unit),
  ("use a box after moving out of it", false, prog <| .letE 0 (.box S) (.boxNew (mkS 1 2)) <|
      .letE 1 S (.unbox (.move 0)) (.letE 2 (.box S) (.move 0) .unit)),
  ("unbox something that is not a box", false, prog <| .print (.unbox (n 1))),
  ("unbox twice", true, prog <| .letE 0 (.box (.box S)) (.boxNew (.boxNew (mkS 1 2))) <|
      .letE 1 S (.unbox (.unbox (.move 0))) .unit),
  -- never
  ("function returning never", true, prog (.seq (.call 1 .nil) .unit) [⟨[], .never, .loop false .unit⟩]),
  ("parameter of type never", true, prog .unit [⟨[.never], i32, .coerce i32 (.move 0)⟩]),
  ("argument of type never", true,
    prog (.print (.call 1 (args [.loop false .unit]))) [⟨[.never], i32, .coerce i32 (.move 0)⟩]),
  ("field of type never", true, prog <| .letE 0 (.struct 3) (.mkStruct 3 [0] (args [.loop false .unit])) .unit),
  ("coerce a value that finishes", false, prog <| .print (.coerce i32 (n 1))),
  ("let of type never", true, prog <| .coerce .unit (.letE 0 .never (.ret .unit) (.move 0))),
  ("never variable moved twice", false, prog <|
      .coerce .unit (.letE 0 .never (.ret .unit) (.seq (.move 0) (.move 0)))),
  ("coerce to never", true, prog <| .coerce .unit (.coerce .never (.ret .unit))),
  ("box of never", true, prog <| .letE 0 (.box .never) (.boxNew (.ret .unit)) .unit),
  -- Drop impls
  ("Drop impl returns from a loop", true,
    prog (.letE 0 S (mkS 1 2) .unit) (structs := [sRetDrop, tPlain, wPlain, vNever])),
  ("Drop impl breaks outside a loop", false,
    prog .unit (structs := [⟨[i32, i32], some brkU⟩, tPlain, wPlain, vNever])),
  ("Drop impl returns i32", false,
    prog .unit (structs := [⟨[i32, i32], some (.coerce .unit (.ret (n 1)))⟩, tPlain, wPlain, vNever])),
  ("Drop impl moves self in a loop after break", false,
    prog .unit (structs := [⟨[i32, i32], some (.loop true (.seq brkU (.letE 1 S (.move 0) .unit)))⟩,
      tPlain, wPlain, vNever]))
]

def runAll : IO Unit := do
  let mut fails := 0
  for (name, expect, P) in cases ++ cases2 do
    if !(← report name expect P) then fails := fails + 1
  IO.println s!"{cases.length + cases2.length} cases, {fails} failures"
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

/-- `k` nested loops. Each level declares a struct, moves the one of the level outside it,
gives it a new value, and breaks when its counter reaches 2. -/
def nestedLoops (k : Nat) : Program :=
  let rec go : Nat → Nat → Expr
    | 0, _ => .unit
    | j + 1, x =>   -- slots: x = counter, x + 1 = struct of this level
      .letE x i32 (n 0) <| .letE (x + 1) (.struct 0) (mkS 1 2) <| .loop true <| block [
        .assign (pl x) (.bin .add (.copy (pl x)) (n 1)),
        .ite (.bin .ge (.copy (pl x)) (n 2)) brkU .unit,
        go j (x + 2),
        .letE (x + 2) (.struct 0) (.move (x + 1)) .unit,
        .assign (pl (x + 1)) (mkS 3 4)]
  prog (go k 0)

/-- The same loops after `return`, where every variable counts as holding a value and
the state before each loop is not the largest invariant. -/
def deadLoops (k : Nat) : Program :=
  match nestedLoops k with
  | ⟨ss, es, ⟨ps, r, b⟩ :: fs, m⟩ => ⟨ss, es, ⟨ps, r, .seq retU b⟩ :: fs, m⟩
  | P => P

#eval do
  for k in [12, 50, 200] do time s!"{k} nested loops" (nestedLoops k)
  for k in [12, 50, 200] do time s!"{k} nested loops after return" (deadLoops k)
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
