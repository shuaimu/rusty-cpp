import RustSpec.Impl.LowerDrops
import RustSpec.Impl.Flatten
/-!
# P8: Core, Drops and Flat at every fuel, also for ill-typed programs

`DropsCorrect` and `FlatCorrect` are about *every* program that does not get stuck, not
only the well-typed ones, and they compare the runs at every amount of fuel. The question
of the review: is there a program for which no lowering can be right? These are the cases
where that seemed most likely: a `break` outside every loop (Core runs the drops of the
scopes it leaves before it gets stuck, and a drop can panic first), a `return` of a value
in a `Drop` impl, a statement whose value needs dropping, `x = return`. For each, `sweep`
runs Core, `lowerDrops` + Drops and `flatten` + Flat at fuel 0 … m and returns the first
disagreement (`""`: none). The lowering is the one merged on `rust-spec-m2` (P5, P6).

`mono` checks `FuelMono` the same way: a run that neither times out nor gets stuck is the
same with one more unit of fuel.

Run with: `lake env lean docs/spec-review-2/Lowering.lean`
-/
open RustSpec RustSpec.Core

namespace P8.Lowering

def i (n : Int) : Expr := .int .i32 n
def v (x : Nat) : Expr := .copy ⟨x, []⟩
def args : List Expr → Args
  | [] => .nil
  | e :: es => .cons e (args es)
def stmts : List Expr → Expr
  | [] => .unit
  | e :: es => .seq e (stmts es)
def pr (e : Expr) : Expr := .print e
/-- `struct D { id: i32 }`, whose drop prints `id` -/
def structD : StructDef := ⟨[.int .i32], some (stmts [pr (.copy ⟨0, [.field 0]⟩)])⟩
/-- the same, but the drop panics after printing (division by zero) -/
def structP : StructDef :=
  ⟨[.int .i32], some (stmts [pr (.copy ⟨0, [.field 0]⟩), pr (.bin .div (i 1) (i 0))])⟩
def mkD (sid : Nat) (n : Int) : Expr := .mkStruct sid [0] (args [i n])
def D : Ty := .struct 0
def evText : Event → String
  | .int n => toString n | .bool b => toString b
def showObs : Obs → String
  | .done tr => "exit 0   out: " ++ " ".intercalate (tr.reverse.map evText)
  | .panic tr => "exit 134 out: " ++ " ".intercalate (tr.reverse.map evText)
  | .timeout tr => "TIMEOUT  out: " ++ " ".intercalate (tr.reverse.map evText)
  | .stuck => "STUCK"
def mainOnly (structs : List StructDef) (body : Expr) : Program :=
  ⟨structs, [], [⟨[], .unit, body⟩], 0⟩

/-- First fuel `≤ m` where Core is not stuck and Drops or Flat disagree with it. -/
def sweep (P : Program) (m : Nat) : String := Id.run do
  let D := lowerDrops P
  let F := flatten D
  for n in List.range (m + 1) do
    let c := Core.run n P
    if !(c matches .stuck) then
      let d := showObs (Drops.run n D)
      let f := showObs (Flat.run n F)
      if d != showObs c || f != showObs c then
        return s!"fuel {n}: core {showObs c} | drops {d} | flat {f}"
  return ""
/-- `FuelMono` up to fuel `m`. -/
def mono (P : Program) (m : Nat) : Bool :=
  (List.range (m + 1)).all fun n => match Core.run n P with
    | .timeout _ | .stuck => true
    | o => showObs (Core.run (n + 1) P) == showObs o
def table (P : Program) (m : Nat) : List String :=
  (List.range (m + 1)).map fun n => showObs (Core.run n P)

/-! ## Well-typed loops: the round limit -/

/-- `let mut n = 0; loop { let d = D { id: 0 }; n += 1; if n > 3 { break } else if n == 2
{ continue } println!("{}", 100); } println!("{}", n);` -/
def loopP := mainOnly [structD] <|
  .letE 0 (.int .i32) (i 0) <| .seq (.loop true (
    .letE 1 D (mkD 0 0) <| .seq (.assign ⟨0, []⟩ (.bin .add (v 0) (i 1))) <|
      .seq (.ite (.bin .gt (v 0) (i 3)) (.coerce .unit .brk)
              (.ite (.bin .eq (v 0) (i 2)) (.coerce .unit .cont) .unit))
           (pr (i 100)))) (pr (v 0))
-- With fuel `n`, a loop in `main` may go round `n - 1` times.
#guard table loopP 6 ==
  ["TIMEOUT  out: ", "TIMEOUT  out: ", "TIMEOUT  out: 100 0", "TIMEOUT  out: 100 0 0",
   "TIMEOUT  out: 100 0 0 100 0", "exit 0   out: 100 0 0 100 0 0 4",
   "exit 0   out: 100 0 0 100 0 0 4"]
#guard sweep loopP 12 == ""
#guard mono loopP 12

/-- Nested loops: each loop has its own limit, so the total number of rounds is not
bounded by the fuel (see the readability notes). -/
def nestP := mainOnly [structD] <|
  .letE 0 (.int .i32) (i 0) <| .seq (.loop true (
    .letE 1 D (mkD 0 7) <| .seq (.assign ⟨0, []⟩ (.bin .add (v 0) (i 1))) <|
      .seq (.loop true (.letE 2 D (mkD 0 8) (.coerce .unit .brk)))
      (.ite (.bin .gt (v 0) (i 2)) (.coerce .unit .brk) .unit))) (pr (v 0))
#guard sweep nestP 12 == ""
#guard mono nestP 12

/-- `loop {}` with a local: never finishes, at any fuel. -/
def foreverP := mainOnly [structD] <| .loop false (.letE 0 D (mkD 0 2) .unit)
#guard table foreverP 3 == ["TIMEOUT  out: ", "TIMEOUT  out: ", "TIMEOUT  out: 2", "TIMEOUT  out: 2 2"]
#guard sweep foreverP 6 == ""

/-! ## Ill-typed programs that do not get stuck at once -/

/-- `break` outside every loop. Core drops the local on the way out, and that drop panics
before the run can get stuck, so the lowering has to drop it too. -/
def brkOut := mainOnly [structP] <| .letE 0 (.struct 0) (mkD 0 5) <| .seq (pr (i 1)) .brk
#guard showObs (Core.run 10 brkOut) == "exit 134 out: 1 5"
#guard sweep brkOut 6 == ""
def contOut := mainOnly [structP] <| .letE 0 (.struct 0) (mkD 0 5) <| .seq (pr (i 1)) .cont
#guard sweep contOut 6 == ""
/-- The same in a called function: Core drops the parameter as well (`endParams`). -/
def brkParam : Program :=
  ⟨[structP], [], [⟨[], .unit, .call 1 (args [mkD 0 6])⟩, ⟨[.struct 0], .unit, .brk⟩], 0⟩
#guard showObs (Core.run 10 brkParam) == "exit 134 out: 6"
#guard sweep brkParam 6 == ""
/-- `x = return;` (well typed with `coerce`): `x` is not assigned, and dropped at its scope
end. -/
def assignRet := mainOnly [structD] <|
  .letE 0 D (mkD 0 1) <| .seq (.assign ⟨0, []⟩ (.coerce D (.ret .unit))) (pr (i 9))
#guard showObs (Core.run 10 assignRet) == "exit 0   out: 1"
#guard sweep assignRet 6 == ""
/-- The same without `coerce`. -/
def assignRet2 := mainOnly [structD] <|
  .letE 0 D (mkD 0 1) <| .seq (.assign ⟨0, []⟩ (.ret .unit)) (pr (i 9))
#guard sweep assignRet2 6 == ""
/-- `return` from a `Drop` impl. -/
def retInDrop : Program :=
  ⟨[⟨[.int .i32], some (.seq (pr (.copy ⟨0, [.field 0]⟩)) (.ret .unit))⟩, structD], [],
   [⟨[], .unit, .letE 0 (.struct 0) (mkD 0 3) (pr (i 1))⟩], 0⟩
#guard sweep retInDrop 6 == ""
/-- `return` of a value that needs dropping from a `Drop` impl: Core drops it after the
locals. -/
def retValInDrop : Program :=
  ⟨[⟨[.int .i32], some (.letE 1 (.struct 1) (mkD 1 4)
      (.seq (pr (.copy ⟨0, [.field 0]⟩)) (.ret (mkD 1 5))))⟩, structD], [],
   [⟨[], .unit, .letE 0 (.struct 0) (mkD 0 3) (pr (i 1))⟩], 0⟩
#guard showObs (Core.run 10 retValInDrop) == "exit 0   out: 1 3 4 5"
#guard sweep retValInDrop 6 == ""
/-- The same as the value of the body, without `return`. -/
def tailValInDrop : Program :=
  ⟨[⟨[.int .i32], some (.letE 1 (.struct 1) (mkD 1 4) (mkD 1 5))⟩, structD], [],
   [⟨[], .unit, .letE 0 (.struct 0) (mkD 0 3) (pr (i 1))⟩], 0⟩
#guard showObs (Core.run 10 tailValInDrop) == "exit 0   out: 1 4 5"
#guard sweep tailValInDrop 6 == ""
/-- `break` in a `Drop` impl, outside every loop. -/
def brkInDrop : Program :=
  ⟨[⟨[.int .i32], some (.letE 1 (.struct 1) (mkD 1 4) .brk)⟩, structP], [],
   [⟨[], .unit, .letE 0 (.struct 0) (mkD 0 3) (pr (i 1))⟩], 0⟩
#guard showObs (Core.run 10 brkInDrop) == "exit 134 out: 1 4"
#guard sweep brkInDrop 6 == ""
/-- A statement whose value needs dropping. -/
def seqVal := mainOnly [structD] <| .seq (mkD 0 4) (pr (i 1))
#guard showObs (Core.run 10 seqVal) == "exit 0   out: 4 1"
#guard sweep seqVal 6 == ""
/-- `main` returns a value that needs dropping: no level drops it. -/
def mainVal : Program := ⟨[structD], [], [⟨[], D, .letE 0 D (mkD 0 1) (mkD 0 2)⟩], 0⟩
#guard showObs (Core.run 10 mainVal) == "exit 0   out: 1"
#guard sweep mainVal 6 == ""
/-- `x = f(x)`-like: the right side moves `x` out, so nothing is dropped by the store. -/
def assignMoved : Program :=
  ⟨[structD], [], [⟨[], .unit, .letE 0 D (mkD 0 1) (stmts [.assign ⟨0, []⟩ (.call 1 (args [.move 0])), pr (i 9)])⟩,
    ⟨[D], D, .seq (pr (i 7)) (mkD 0 2)⟩], 0⟩
#guard showObs (Core.run 10 assignMoved) == "exit 0   out: 7 1 9 2"
#guard sweep assignMoved 6 == ""
/-- An exit inside an operand: Core gets stuck at once (`M.noExit`). -/
def exitOperand := mainOnly [structP] <| .letE 0 (.struct 0) (mkD 0 5) <| pr (.bin .add (i 1) (.ret .unit))
#guard showObs (Core.run 10 exitOperand) == "STUCK"

/-! ## A Drops program that is not a lowering, for `FlatCorrect` (which is about every
Drops program). A variable of the loop body holds an integer when `break` leaves; in Flat its
slot keeps that value (no scope ends at an exit), and the next round declares it again.
`Flat.declare` allows that because the old value needs no drop. -/

def dropsLoop : Drops.Program :=
  ⟨[], [⟨0, .letE 0 (.int .i32 0) <| .seq (.loop (.letE 1 (.copy ⟨0, []⟩) <|
      .seq (.store ⟨0, []⟩ (.bin .add (.copy ⟨0, []⟩) (.int .i32 1))) <|
      .ite (.bin .gt (.copy ⟨1, []⟩) (.int .i32 1)) .brk .cont)) (.print (.copy ⟨0, []⟩))⟩], 0⟩
#guard (List.range 8).all fun n =>
  showObs (Drops.run n dropsLoop) == "STUCK" ||
  showObs (Flat.run n (flatten dropsLoop)) == showObs (Drops.run n dropsLoop)
#guard showObs (Drops.run 10 dropsLoop) == "exit 0   out: 3"

end P8.Lowering
