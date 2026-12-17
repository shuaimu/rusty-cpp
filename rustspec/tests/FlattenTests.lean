import RustSpec.Impl.Flatten
/-!
Tests for `RustSpec.flatten`: wherever the Drops run is not stuck, the Flat run
of the flattened program must give the same observation, with the same fuel.
Every program is run at fuel 0 to 12.
Run: `lake build RustSpec.Impl.Flatten && lake env lean tests/FlattenTests.lean`.
Any mismatch makes the `#eval` fail, so the command exits with a non-zero status.

* Part 1: hand-written Drops programs, each with the observation expected at fuel 12.
* Part 2: blind random programs over a few slots. Most of them get stuck in Drops.
* Part 3: typed random programs. The generator tracks what each slot holds, cleans up
  before every exit and at the end of every branch, so almost none get stuck.
* Part 4: two random mutations of a typed program each: a drop deleted, an exit put into
  an operand, a slot renumbered, and so on. The runs that are not stuck are the
  ill-formed programs that the statement also covers. (Part 3 has some too: `if` and
  `match` with arms of different types, and a variable filled again with another type.)

Each random part reports how many runs got stuck, how the others ended, and how many
programs did something interesting at fuel 12 (found by running a copy of the program
that prints a marker at each such point).
-/
namespace FlattenTests
open RustSpec Drops

instance : Inhabited Expr := ⟨.unit⟩
instance : Inhabited Place := ⟨⟨0, []⟩⟩
instance : Inhabited BinOp := ⟨.add⟩
instance : Inhabited FnDef := ⟨⟨0, .unit⟩⟩
instance : Inhabited Program := ⟨⟨[], [], 0⟩⟩

def showEv : Event → String
  | .int i => toString i | .bool b => toString b
def showObs : Obs → String
  | .done tr => s!"done{tr.reverse.map showEv}" | .panic tr => s!"panic{tr.reverse.map showEv}"
  | .timeout tr => s!"timeout{tr.reverse.map showEv}" | .stuck => "stuck"

def fuels : List Nat := List.range 13

/-- Counts: (agree, Drops stuck, mismatches as fuel amounts). -/
def compare (P : Program) : Nat × Nat × List Nat :=
  fuels.foldl (fun (ok, ns, bad) n =>
    let a := Drops.run n P
    if a = .stuck then (ok, ns + 1, bad)
    else if Flat.run n (flatten P) = a then (ok + 1, ns, bad) else (ok, ns, bad ++ [n])) (0, 0, [])

/-! ## Part 1: hand-written programs -/

def i32 (i : Int) : Expr := .int .i32 i
def cp (x : Nat) (ps : List Proj := []) : Expr := .copy ⟨x, ps⟩
def pl (x : Nat) (ps : List Proj := []) : Place := ⟨x, ps⟩
def fd (n : Nat) (b : Expr) : FnDef := ⟨n, b⟩
def mk (es : List Expr) : Args := es.foldr .cons .nil
def seqs : List Expr → Expr
  | [] => .unit
  | [e] => e
  | e :: es => .seq e (seqs es)

/-- struct 0 `{ a: i32 }`, whose `Drop` prints `a`; struct 1 `{ b: Box<S0>, c: i32 }`,
whose `Drop` sets `c` to 99 and prints it. -/
def dimpl0 : FnDef := fd 1 (.seq (.print (cp 0 [.field 0])) (.move 0))
def dimpl1 : FnDef := fd 1 (.seq (.store ⟨0, [.field 1]⟩ (i32 99)) (.seq (.print (cp 0 [.field 1])) (.move 0)))
/-- The `Drop` of struct 0 again, leaving with `return`. -/
def dimpl0ret : FnDef := fd 1 (.seq (.print (cp 0 [.field 0])) (.ret (.move 0)))

def prog (fns : List FnDef) (main := 0) : Program := ⟨[some dimpl0, some dimpl1], fns, main⟩

/-! Enum 0 is `A | B(i32) | C(S0) | D(Box<E0>, i32)`, a list when `D` is used. -/
def eA : Expr := .mkEnum 0 0 .nil
def eB (e : Expr) : Expr := .mkEnum 0 1 (mk [e])
def eC (e : Expr) : Expr := .mkEnum 0 2 (mk [e])
def eD (nx v : Expr) : Expr := .mkEnum 0 3 (mk [nx, v])
def s0 (e : Expr) : Expr := .mkStruct 0 [0] (mk [e])
def arms (as : List (Nat × Bool × Core.Binds × Expr)) (wild : Option Expr) : Arms :=
  as.foldr (fun (k, mv, bs, b) r => .cons k mv bs b r) (match wild with | some w => .wild w | none => .nil)
/-- `if c { brk } ` as a statement. -/
def brkIf (c : Expr) : Expr := .ite c .brk .unit

/-- The sum of a list, by recursion: function 3 in the typed programs too. -/
def sumList : FnDef := fd 1 (.matchE (pl 0) (arms [
    (3, true, [(0, 1), (1, 2)], .bin .add (cp 2) (.call 3 (mk [.unbox (.move 1)]))),
    (1, false, [(0, 1)], .after (cp 1) (.drop (pl 0))),
    (2, true, [(0, 1)], .after (cp 1 [.field 0]) (.drop (pl 1)))]
  (some (.after (i32 0) (.drop (pl 0))))))
/-- The list `n, n-1, ..., 1` built by a loop: function 4 in the typed programs too. -/
def mkList : FnDef := fd 1 (.letE 1 eA (.letE 2 (cp 0)
  (.seq (.loop (seqs [brkIf (.bin .le (cp 2) (i32 0)),
      .store (pl 1) (eD (.boxNew (.move 1)) (cp 2)),
      .store (pl 2) (.bin .sub (cp 2) (i32 1))]))
    (.move 1))))

/-- A counting loop: `let i = 0; loop { if i >= n { break } i += 1; body }`, in slot `i`. -/
def countLoop (i : Nat) (n : Int) (body : Expr) : Expr :=
  .letE i (i32 0) (.loop (seqs [brkIf (.bin .ge (cp i) (i32 n)),
    .store (pl i) (.bin .add (cp i) (i32 1)), body]))

/-- Each program with the observation expected from Drops (and so from Flat) at fuel 12. -/
def handwritten : List (String × Program × String) := [
  ("x + {x=5; x} uses the old x", prog [fd 0 (.letE 0 (i32 1)
      (.print (.bin .add (cp 0) (.seq (.store ⟨0, []⟩ (i32 5)) (cp 0)))))], "done[6]"),
  ("drop a struct", prog [fd 0 (.letE 0 (.mkStruct 0 [0] (mk [i32 7]))
      (.seq (.print (i32 1)) (.seq (.drop ⟨0, []⟩) .unit)))], "done[1, 7]"),
  ("conditional move, flag cleared", prog [fd 0 (.letE 0 (.mkStruct 0 [0] (mk [i32 3]))
      (.seq (.setFlag 0 true) (.seq (.ite (.bool true) (.seq (.discard (.move 0)) (.setFlag 0 false)) .unit)
        (.seq (.ifFlag 0 (.drop ⟨0, []⟩)) .unit))))], "done[3]"),
  ("conditional move, flag kept", prog [fd 0 (.letE 0 (.mkStruct 0 [0] (mk [i32 3]))
      (.seq (.setFlag 0 true) (.seq (.ite (.bool false) (.seq (.discard (.move 0)) (.setFlag 0 false)) .unit)
        (.seq (.print (i32 4)) (.seq (.ifFlag 0 (.drop ⟨0, []⟩)) .unit)))))], "done[4, 3]"),
  ("recursion", prog [fd 0 (.print (.call 1 (mk [.int .i64 6]))),
      fd 1 (.ite (.bin .le (cp 0) (.int .i64 1)) (.int .i64 1)
        (.bin .mul (cp 0) (.call 1 (mk [.bin .sub (cp 0) (.int .i64 1)]))))], "done[720]"),
  ("nested box, Drop changes a field", prog [fd 0 (.letE 0 (.mkStruct 1 [1, 0] (mk [i32 5, .boxNew (.mkStruct 0 [0] (mk [i32 8]))]))
      (.seq (.print (cp 0 [.field 0, .deref, .field 0])) (.seq (.drop ⟨0, []⟩) .unit)))], "done[8, 99, 8]"),
  ("overflow panic", prog [fd 0 (.seq (.print (i32 1)) (.print (.bin .add (.int .u8 255) (.int .u8 1))))],
    "panic[1]"),
  ("a let in its own initializer", prog [fd 0 (.letE 0 (.letE 0 (i32 1) (cp 0)) (.print (cp 0)))], "done[1]"),
  ("a let slot moved in its initializer", prog [fd 0 (.letE 0 (.move 0) .unit)], "stuck"),
  ("a slot never declared", prog [fd 0 (.print (cp 5))], "stuck"),
  ("a parameter dropped", prog [fd 0 (.print (.call 1 (mk [.mkStruct 0 [0] (mk [i32 11])]))),
      fd 1 (.seq (.drop ⟨0, []⟩) (i32 5))], "done[11, 5]"),
  ("a returned struct discarded", prog [fd 0 (.discard (.call 1 (mk [i32 2, i32 3]))),
      fd 2 (.mkStruct 0 [0] (mk [.bin .add (cp 0) (cp 1)]))], "done[5]"),
  ("after", prog [fd 0 (.letE 0 (.mkStruct 0 [0] (mk [i32 1]))
      (.discard (.after (.move 0) (.print (i32 2)))))], "done[2, 1]"),
  ("a leak", prog [fd 0 (.letE 0 (.mkStruct 0 [0] (mk [i32 1])) .unit)], "stuck"),
  ("drop and refill a field in place", prog [fd 0 (.letE 0 (.mkStruct 1 [0, 1] (mk [.boxNew (.mkStruct 0 [0] (mk [i32 8])), i32 5]))
      (.seq (.drop ⟨0, [.field 0, .deref]⟩) (.seq (.store ⟨0, [.field 0, .deref]⟩ (.mkStruct 0 [0] (mk [i32 9])))
        (.seq (.drop ⟨0, []⟩) .unit))))], "done[8, 99, 9]"),
  ("division by zero", prog [fd 0 (.print (.bin .div (i32 1) (.bin .sub (i32 1) (i32 1))))], "panic[]"),
  ("calls in operands, left to right", prog [fd 0 (.print (.bin .sub (.call 1 (mk [i32 1])) (.call 1 (mk [i32 2])))),
      fd 1 (.after (cp 0) (.print (cp 0)))], "done[1, 2, -1]"),
  ("an if giving a struct", prog [fd 0 (.letE 0 (.ite (.bin .lt (i32 1) (i32 2)) (.mkStruct 0 [0] (mk [i32 1])) (.mkStruct 0 [0] (mk [i32 2])))
      (.seq (.drop ⟨0, []⟩) .unit))], "done[1]"),
  ("more parameters than slots used", prog [fd 0 (.print (.call 1 (mk [i32 1, i32 2, i32 3]))), fd 3 (cp 1)],
    "done[2]"),
  ("store after a move", prog [fd 0 (.letE 0 (.mkStruct 0 [0] (mk [i32 1]))
      (.seq (.discard (.move 0)) (.seq (.store ⟨0, []⟩ (.mkStruct 0 [0] (mk [i32 2]))) (.drop ⟨0, []⟩))))],
    "done[1, 2]"),
  ("an unknown function", prog [fd 0 (.call 7 .nil)], "stuck"),
  ("a wrong number of arguments", prog [fd 0 (.call 1 .nil), fd 1 .unit], "stuck"),
  -- Milestone 2: enums, match, loops, exits.
  ("list walk with unbox and match in a loop", prog [fd 0 (.letE 0 (.call 4 (mk [i32 3]))
      (.seq (.loop (.matchE (pl 0) (arms [(3, true, [(0, 1), (1, 2)],
          .seq (.print (cp 2)) (.store (pl 0) (.unbox (.move 1))))] (some .brk))))
        (.drop (pl 0)))), fd 0 .unit, fd 0 .unit, sumList, mkList], "done[1, 2, 3]"),
  ("list sum by recursion, after building it in a loop", prog [fd 0 (.print (.call 3 (mk [.call 4 (mk [i32 4])]))),
      fd 0 .unit, fd 0 .unit, sumList, mkList], "done[10]"),
  ("list sum: C(S0) and B arms", prog [fd 0 (seqs [.print (.call 3 (mk [eC (s0 (i32 7))])),
      .print (.call 3 (mk [eB (i32 6)])), .print (.call 3 (mk [eD (.boxNew (eB (i32 2))) (i32 1)]))]),
      fd 0 .unit, fd 0 .unit, sumList, mkList], "done[7, 7, 6, 3]"),
  ("continue past a let, declared again in the next round", prog [fd 0 (countLoop 0 3
      (.letE 1 (s0 (cp 0)) (seqs [.ite (.bin .eq (cp 0) (i32 2)) (.seq (.drop (pl 1)) .cont) .unit,
        .print (i32 100), .drop (pl 1)])))], "done[100, 1, 2, 100, 3]"),
  ("continue past a let holding an int", prog [fd 0 (countLoop 0 3
      (.letE 1 (cp 0) (seqs [.ite (.bin .eq (cp 1) (i32 2)) .cont .unit, .print (cp 1)])))], "done[1, 3]"),
  ("break out of an arm whose variable holds an int", prog [fd 0 (.letE 0 (eB (i32 4))
      (seqs [.loop (.matchE (pl 0) (arms [(1, false, [(0, 1)], .seq (.print (cp 1)) .brk)] (some .brk))),
        .letE 1 (s0 (i32 5)) (.drop (pl 1)), .drop (pl 0)]))], "done[4, 5]"),
  ("return out of let, arm and loop, cleaned up", prog [fd 0 (.print (.call 1 (mk [i32 5]))),
      fd 1 (.letE 1 (s0 (i32 7)) (.letE 2 (eC (s0 (i32 8)))
        (.loop (.matchE (pl 2) (arms [(2, true, [(0, 3)], .letE 4 (i32 1)
            (.ret (.after (cp 0) (seqs [.drop (pl 3), .drop (pl 1)]))))] (some .brk))))))],
    "done[8, 7, 5]"),
  ("return out of let, arm and loop, let not cleaned", prog [fd 0 (.print (.call 1 (mk [i32 5]))),
      fd 1 (.letE 1 (s0 (i32 7)) (.letE 2 (eC (s0 (i32 8)))
        (.loop (.matchE (pl 2) (arms [(2, true, [(0, 3)], .letE 4 (i32 1)
            (.ret (.after (cp 0) (.drop (pl 3)))))] (some .brk))))))],
    "stuck"),
  ("return out of let, arm and loop, arm variable not cleaned", prog [fd 0 (.print (.call 1 (mk [i32 5]))),
      fd 1 (.letE 1 (s0 (i32 7)) (.letE 2 (eC (s0 (i32 8)))
        (.loop (.matchE (pl 2) (arms [(2, true, [(0, 3)], .letE 4 (i32 1)
            (.ret (.after (cp 0) (.drop (pl 1)))))] (some .brk))))))],
    "stuck"),
  ("return with a parameter left", prog [fd 0 (.print (.call 1 (mk [s0 (i32 1)]))),
      fd 1 (.ret (i32 2))], "stuck"),
  ("return after dropping the parameter", prog [fd 0 (.print (.call 1 (mk [s0 (i32 1)]))),
      fd 1 (.seq (.drop (pl 0)) (.ret (i32 2)))], "done[1, 2]"),
  ("break in a binary operand", prog [fd 0 (.loop (.print (.bin .add (i32 1) .brk)))], "stuck"),
  ("break in an argument while a box waits", prog [fd 0 (.loop (.discard (eD (.boxNew eA) .brk)))], "stuck"),
  ("break in after's second part while a struct waits", prog [fd 0
      (.loop (.discard (.after (s0 (i32 1)) .brk)))], "stuck"),
  ("break in a unary operand", prog [fd 0 (.seq (.loop (.print (.un .neg .brk))) (.print (i32 1)))], "done[1]"),
  ("break in a box, in a let initializer", prog [fd 0 (.seq (.loop (.letE 0 (.boxNew (.seq .brk (i32 1)))
      (.drop (pl 0)))) (.print (i32 2)))], "done[2]"),
  ("break in after's first part", prog [fd 0 (.seq (.loop (.discard (.after .brk (.print (i32 1)))))
      (.print (i32 2)))], "done[2]"),
  ("return in an if condition", prog [fd 0 (.print (.call 1 .nil)),
      fd 0 (.ite (.ret (i32 3)) (i32 1) (i32 2))], "done[3]"),
  ("return in the value of a return", prog [fd 0 (.print (.call 1 .nil)),
      fd 0 (.ret (.bin .add (i32 1) (.call 2 .nil))), fd 0 (.ret (.ret (i32 4)))], "done[5]"),
  ("return a struct moved out of a let", prog [fd 0 (.discard (.call 1 .nil)),
      fd 0 (.letE 0 (s0 (i32 9)) (.ret (.move 0)))], "done[9]"),
  ("return out of nested loops", prog [fd 0 (.seq (.print (.call 1 .nil)) (.print (i32 2))),
      fd 0 (.loop (.loop (.ret (i32 1))))], "done[1, 2]"),
  ("an infinite printing loop", prog [fd 0 (.loop (.print (i32 1)))],
    "timeout[1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]"),
  ("a loop body that is not ()", prog [fd 0 (.loop (.seq .brk (i32 1)))], "done[]"),
  ("a loop body giving a number", prog [fd 0 (.loop (i32 1))], "stuck"),
  ("a top-level break", prog [fd 0 .brk], "stuck"),
  ("a top-level continue", prog [fd 0 (.seq (.print (i32 1)) .cont)], "stuck"),
  ("a break out of a called function", prog [fd 0 (.loop (.call 1 .nil)), fd 0 .brk], "stuck"),
  ("a return inside a drop impl", ⟨[some dimpl0ret], [fd 0 (.letE 0 (s0 (i32 4)) (.drop (pl 0)))], 0⟩,
    "done[4]"),
  ("a return from a loop inside a drop impl", ⟨[some (fd 1 (.loop (.seq (.print (cp 0 [.field 0])) (.ret (.move 0)))))],
      [fd 0 (.letE 0 (s0 (i32 4)) (.drop (pl 0)))], 0⟩, "done[4]"),
  ("a copying arm through a box", prog [fd 0 (.letE 0 (.boxNew (eB (i32 5)))
      (.seq (.matchE (pl 0 [.deref]) (arms [(1, false, [(0, 1)], .print (cp 1))] (some .unit))) (.drop (pl 0))))],
    "done[5]"),
  ("a match giving a struct from every arm", prog [fd 0 (.letE 0 (eB (i32 2))
      (.letE 1 (.matchE (pl 0) (arms [(0, false, [], s0 (i32 10)), (1, false, [(0, 2)], s0 (cp 2))] (some (s0 (i32 30)))))
        (.seq (.drop (pl 1)) (.drop (pl 0)))))], "done[2]"),
  ("no arm fits", prog [fd 0 (.letE 0 (eB (i32 2)) (.seq (.matchE (pl 0) (arms [(0, false, [], .unit)] none))
      (.drop (pl 0))))], "stuck"),
  ("a moving arm that leaves a field behind", prog [fd 0 (.letE 0 (eC (s0 (i32 2)))
      (.matchE (pl 0) (arms [(2, true, [], .unit)] none)))], "stuck"),
  ("a moving arm through a box", prog [fd 0 (.letE 0 (.boxNew (eB (i32 2)))
      (.seq (.matchE (pl 0 [.deref]) (arms [(1, true, [(0, 1)], .unit)] none)) (.drop (pl 0))))], "stuck"),
  ("unbox", prog [fd 0 (.letE 0 (.boxNew (s0 (i32 6))) (.letE 1 (.unbox (.move 0)) (.drop (pl 1))))], "done[6]"),
  ("unbox a box whose content was dropped", prog [fd 0 (.letE 0 (.boxNew (s0 (i32 6)))
      (.seq (.drop (pl 0 [.deref])) (.letE 1 (.unbox (.move 0)) .unit)))], "done[6]"),
  ("unbox something else", prog [fd 0 (.discard (.unbox (s0 (i32 1))))], "stuck"),
  ("a temporary holding a struct, in every round", prog [fd 0 (countLoop 0 2 (.discard (s0 (cp 0))))],
    "done[1, 2]"),
  ("a slot used by a loop variable, declared again after the loop", prog [fd 0
      (.seq (.loop (.letE 1 (i32 5) .brk)) (.letE 1 (s0 (i32 3)) (.drop (pl 1))))], "done[3]"),
  ("a match in a loop in an argument", prog [fd 0 (.letE 0 (.call 4 (mk [i32 2]))
      (.print (.bin .add (i32 100) (.seq (.loop (.matchE (pl 0) (arms [(3, true, [(0, 1), (1, 2)],
          .seq (.print (cp 2)) (.store (pl 0) (.unbox (.move 1))))] (some (.seq (.drop (pl 0)) .brk)))))
        (i32 1))))), fd 0 .unit, fd 0 .unit, sumList, mkList], "done[1, 2, 101]"),
  ("a while-let that continues", prog [fd 0 (.letE 0 (.call 4 (mk [i32 3])) (.letE 3 (i32 0)
      (seqs [.loop (.matchE (pl 0) (arms [(3, true, [(0, 1), (1, 2)], seqs [
          .store (pl 0) (.unbox (.move 1)), .ite (.bin .eq (cp 2) (i32 2)) .cont .unit,
          .store (pl 3) (.bin .add (cp 3) (cp 2))])] (some .brk))),
        .print (cp 3), .drop (pl 0)])))
      , fd 0 .unit, fd 0 .unit, sumList, mkList], "done[4]"),
  ("a flag set in a loop, dropped after it", prog [fd 0 (.letE 0 (s0 (i32 1)) (seqs [.setFlag 0 true,
      countLoop 1 3 (.ite (.bin .eq (cp 1) (i32 2)) (seqs [.drop (pl 0), .setFlag 0 false]) .unit),
      .print (i32 7), .ifFlag 0 (.drop (pl 0))]))], "done[1, 7]"),
  ("an arm variable that its body does not use, in the highest slot", prog [fd 0 (.letE 0 (eB (i32 2))
      (.matchE (pl 0) (arms [(1, false, [(0, 1)], .drop (pl 0))] none)))], "done[]"),
  ("a panic while a parameter that is never mentioned holds a struct", prog [fd 0
      (.print (.call 1 (mk [i32 1, s0 (i32 2)]))), fd 2 (.seq (.print (i32 7)) (.bin .div (i32 1) (i32 0)))],
    "panic[7]"),
  ("a timeout while a parameter that is never mentioned holds a struct", prog [fd 0
      (.print (.call 1 (mk [i32 1, s0 (i32 2)]))), fd 2 (.loop (.print (i32 1)))],
    "timeout[1, 1, 1, 1, 1, 1, 1, 1, 1, 1]"),
  ("a store into a slot the loop moved, each round", prog [fd 0 (.letE 0 (s0 (i32 0)) (seqs [
      countLoop 1 3 (seqs [.discard (.move 0), .store (pl 0) (s0 (cp 1))]), .drop (pl 0)]))],
    "done[0, 1, 2, 3]")
]

/-! ## Statistics for the random parts -/

structure Stats where
  progs : Nat := 0
  runs : Nat := 0
  stuck : Nat := 0
  done : Nat := 0
  panic : Nat := 0
  timeout : Nat := 0
  bad : Nat := 0
  /-- Programs that are not stuck at fuel 12, and among those, programs whose run at fuel 12
  goes around some loop twice, breaks, continues, returns from inside a scope, enters a
  moving arm. -/
  live12 : Nat := 0
  rounds2 : Nat := 0
  brk : Nat := 0
  cont : Nat := 0
  retScope : Nat := 0
  movArm : Nat := 0

def Stats.show (name : String) (s : Stats) : String :=
  let pct (a b : Nat) := if b = 0 then "-" else s!"{a * 1000 / b / 10}.{a * 1000 / b % 10}%"
  s!"{name}: {s.progs} programs, {s.runs} runs: {s.stuck} stuck in Drops ({pct s.stuck s.runs}); \
  of the others {s.done} finished, {s.panic} panicked, {s.timeout} ran out of fuel; mismatches: {s.bad}\n  \
  at fuel 12, {s.live12} programs not stuck, of which {s.rounds2} went around a loop twice, \
  {s.brk} broke out of a loop, {s.cont} continued, {s.retScope} returned from inside a scope, \
  {s.movArm} entered a moving arm"

/-! ### Markers: a copy of the program that prints a marker before interesting points.
Printing does not change what else happens, and uses no fuel. -/

def mark (m : Nat) (e : Expr) : Expr := .seq (.print (.int .i64 m)) e
def mLoop : Nat := 2000000
def mRound : Nat := 3000000
def mBrk : Nat := 4000001
def mCont : Nat := 4000002
def mRetScope : Nat := 4000003
def mMovArm : Nat := 4000004

mutual
/-- `sc`: inside a `let` body or an arm of the same function. -/
partial def instrE (sc : Bool) : Expr → StateM Nat Expr
  | .loop b => do
      let id ← getModify (· + 1)
      let b' ← instrE sc b
      return mark (mLoop + id) (.loop (mark (mRound + id) b'))
  | .brk => return mark mBrk .brk
  | .cont => return mark mCont .cont
  | .ret e => do
      let e' ← instrE sc e
      return if sc then mark mRetScope (.ret e') else .ret e'
  | .letE x i b => return .letE x (← instrE sc i) (← instrE true b)
  | .matchE p as => return .matchE p (← instrArms as)
  | .un op e => return .un op (← instrE sc e)
  | .bin op a b => return .bin op (← instrE sc a) (← instrE sc b)
  | .mkStruct s o as => return .mkStruct s o (← instrArgs sc as)
  | .mkEnum s k as => return .mkEnum s k (← instrArgs sc as)
  | .boxNew e => return .boxNew (← instrE sc e)
  | .unbox e => return .unbox (← instrE sc e)
  | .call f as => return .call f (← instrArgs sc as)
  | .ite c t e => return .ite (← instrE sc c) (← instrE sc t) (← instrE sc e)
  | .seq a b => return .seq (← instrE sc a) (← instrE sc b)
  | .after a b => return .after (← instrE sc a) (← instrE sc b)
  | .store p e => return .store p (← instrE sc e)
  | .discard e => return .discard (← instrE sc e)
  | .ifFlag x e => return .ifFlag x (← instrE sc e)
  | .print e => return .print (← instrE sc e)
  | e => return e
partial def instrArgs (sc : Bool) : Args → StateM Nat Args
  | .nil => return .nil
  | .cons e rest => return .cons (← instrE sc e) (← instrArgs sc rest)
partial def instrArms : Arms → StateM Nat Arms
  | .nil => return .nil
  | .wild b => return .wild (← instrE true b)
  | .cons k mv bs b rest => do
      let b' ← instrE true b
      return .cons k mv bs (if mv then mark mMovArm b' else b') (← instrArms rest)
end

def instrProg (P : Program) : Program :=
  let go : StateM Nat Program := do
    let ds ← P.dropImpls.mapM fun o => o.mapM fun d => return ({ d with body := ← instrE false d.body } : FnDef)
    let fs ← P.fns.mapM fun d => return ({ d with body := ← instrE false d.body } : FnDef)
    return ⟨ds, fs, P.main⟩
  (go.run' 0)

/-- Rounds ≥ 2 of one loop, break, continue, return from a scope, moving arm. -/
def coverage (tr : Trace) : Bool × Bool × Bool × Bool × Bool := Id.run do
  let mut counts : List (Nat × Nat) := []
  let mut r2 := false
  let mut b := false
  let mut c := false
  let mut rs := false
  let mut ma := false
  for ev in tr.reverse do
    match ev with
    | .int i =>
      let m := i.toNat
      if m == mBrk then b := true
      else if m == mCont then c := true
      else if m == mRetScope then rs := true
      else if m == mMovArm then ma := true
      else if mRound ≤ m && m < mRound + 1000000 then
        let n := (counts.lookup m).getD 0
        if n + 1 ≥ 2 then r2 := true
        counts := (m, n + 1) :: counts.filter (·.1 != m)
      else if mLoop ≤ m && m < mLoop + 1000000 then
        counts := counts.filter (·.1 != m - mLoop + mRound)
    | _ => pure ()
  return (r2, b, c, rs, ma)

def Stats.add (s : Stats) (P : Program) (report : String → IO Unit) : IO Stats := do
  let mut s := { s with progs := s.progs + 1 }
  for n in fuels do
    let a := Drops.run n P
    s := { s with runs := s.runs + 1 }
    if a = .stuck then s := { s with stuck := s.stuck + 1 }
    else
      let f := Flat.run n (flatten P)
      if f != a then
        s := { s with bad := s.bad + 1 }
        report s!"fuel {n}: drops {showObs a}, flat {showObs f}"
      match a with
      | .done _ => s := { s with done := s.done + 1 }
      | .panic _ => s := { s with panic := s.panic + 1 }
      | _ => s := { s with timeout := s.timeout + 1 }
  match Drops.run 12 (instrProg P) with
  | .stuck => pure ()
  | .done tr | .panic tr | .timeout tr =>
    let (r2, b, c, rs, ma) := coverage tr
    let one (x : Bool) := if x then 1 else 0
    s := { s with live12 := s.live12 + 1, rounds2 := s.rounds2 + one r2, brk := s.brk + one b,
                  cont := s.cont + one c, retScope := s.retScope + one rs, movArm := s.movArm + one ma }
  return s

/-! ## Part 2: blind random programs -/

structure G where s : Nat
def G.next (g : G) : Nat × G := let s := (g.s * 1103515245 + 12345) % 2147483648; (s / 65536, ⟨s⟩)
def G.below (g : G) (n : Nat) : Nat × G := let (r, g) := g.next; (r % n, g)

def place (g : G) : Place × G :=
  let (x, g) := g.below 3
  let (k, g) := g.below 4
  let path : List Proj := match k with
    | 0 => [] | 1 => [.field 0] | 2 => [.deref] | _ => [.field 1, .deref, .field 0]
  (⟨x, if k = 0 then [] else if x = 0 then path else []⟩, g)

def leaf (g : G) : Expr × G :=
  let (k, g) := g.below 9
  match k with
  | 0 => let (i, g) := g.below 5; (.int .i32 i, g)
  | 1 => let (b, g) := g.below 2; (.bool (b = 1), g)
  | 2 => (.unit, g)
  | 3 => let (p, g) := place g; (.copy p, g)
  | 4 => let (x, g) := g.below 3; (.move x, g)
  | 5 => let (x, g) := g.below 3; let (b, g) := g.below 2; (.setFlag x (b = 1), g)
  | 6 => let (p, g) := place g; (.drop p, g)
  | 7 => (.brk, g)
  | _ => (.cont, g)

/-- One node whose children come from `sub`. -/
def node (sub : G → Expr × G) (g : G) : Expr × G :=
  let (k, g) := g.below 25
  match k with
  | 0 => let (e, g) := sub g; (.un .neg e, g)
  | 1 => let (a, g) := sub g; let (b, g) := sub g; let (o, g) := g.below 3
         (.bin (match o with | 0 => .add | 1 => .lt | _ => .sub) a b, g)
  | 2 => let (e, g) := sub g; (.mkStruct 0 [0] (.cons e .nil), g)
  | 3 => let (e, g) := sub g; (.boxNew e, g)
  | 4 => let (a, g) := sub g; let (b, g) := sub g; let (f, g) := g.below 3
         (.call f (.cons a (.cons b .nil)), g)
  | 5 => let (c, g) := sub g; let (t, g) := sub g; let (e, g) := sub g; (.ite c t e, g)
  | 6 | 7 => let (x, g) := g.below 3; let (i, g) := sub g; let (b, g) := sub g; (.letE x i b, g)
  | 8 | 9 => let (a, g) := sub g; let (b, g) := sub g; (.seq a b, g)
  | 10 => let (a, g) := sub g; let (b, g) := sub g; (.after a b, g)
  | 11 => let (p, g) := place g; let (e, g) := sub g; (.store p e, g)
  | 12 => let (e, g) := sub g; (.discard e, g)
  | 13 => let (x, g) := g.below 3; let (e, g) := sub g; (.ifFlag x e, g)
  | 14 => let (e, g) := sub g; (.print e, g)
  | 15 => let (f, g) := g.below 3; (.call f .nil, g)
  | 16 => let (a, g) := sub g; let (b, g) := sub g
          (.mkStruct 1 [1, 0] (.cons a (.cons (.boxNew b) .nil)), g)
  | 17 => let (e, g) := sub g; let (k, g) := g.below 2; (.mkEnum 0 k (if k = 0 then .nil else .cons e .nil), g)
  | 18 => let (e, g) := sub g; (.unbox e, g)
  | 19 => let (x, g) := g.below 3; let (y, g) := g.below 3; let (k, g) := g.below 2
          let (mv, g) := g.below 2; let (a, g) := sub g; let (b, g) := sub g
          (.matchE ⟨x, []⟩ (.cons k (mv = 1) (if k = 0 then [] else [(0, y)]) a (.wild b)), g)
  | 20 | 21 => let (e, g) := sub g; (.loop e, g)
  | 22 => let (e, g) := sub g; (.ret e, g)
  | _ => leaf g

def gen : Nat → G → Expr × G
  | 0, g => leaf g
  | d + 1, g => node (gen d) g

def genProg (g : G) : Program × G :=
  let (b0, g) := gen 4 g
  let (b1, g) := gen 3 g
  let (b2, g) := gen 3 g
  let (n1, g) := g.below 3
  let (n2, g) := g.below 3
  let (di, g) := gen 2 g
  (⟨[some dimpl0, some dimpl1, some ⟨1, .seq di (.move 0)⟩], [⟨0, b0⟩, ⟨n1, b1⟩, ⟨n2, b2⟩], 0⟩, g)

/-! ## Part 3: typed random programs

The generator keeps, for each slot, whether it is absent, moved, live or "maybe live"
(then its drop flag says which), and with which type. It makes an expression of a wanted
type and updates the slots. Where control flow joins (after an `if`, a `match`, a loop
round, an exit to a loop), it appends drops and flag settings so that every path ends
in the same state. Before an exit it drops everything that the exit's scopes still hold. -/
namespace TGen

/-- Types: `S0 { a: i32 }`, `S1 { b: Box<S0>, c: i32 }`, and the enum
`E0 = A | B(i32) | C(S0) | D(Box<E0>, i32)`. -/
inductive T | i32 | bool | unit | s0 | s1 | e0 | bxI | bxS | bxE
deriving BEq, Repr, Inhabited

def T.drops : T → Bool
  | .i32 | .bool | .unit => false
  | _ => true

def allTypes : List T := [.i32, .i32, .bool, .unit, .s0, .s0, .s1, .e0, .e0, .e0, .bxI, .bxS, .bxE]

def variants : Array (List T) := #[[], [.i32], [.s0], [.bxE, .i32]]

inductive Sl | absent | moved (t : T) | live (t : T) | maybe (t : T)
deriving BEq, Repr, Inhabited

def Sl.ty? : Sl → Option T
  | .absent => none | .moved t | .live t | .maybe t => some t

/-- Slots per function. -/
def NS : Nat := 9

structure GS where
  rng : Nat
  sl : Array Sl
  /-- Variables of `let`s and arms in scope, innermost first. -/
  scopes : List Nat
  /-- The innermost loop that `break` and `continue` may leave to: the number of scopes
  outside it, and the state at the start of a round, which every round and exit restores. -/
  loop : Option (Nat × Array Sl)
  retOk : Bool
  retTy : T
  nparams : Nat
  /-- Slots that may be read but not moved, dropped or written: loop counters, and a
  variable while a field of it is being written. -/
  frozen : List Nat
  callees : List Nat
  budget : Nat
deriving Inhabited

abbrev Gen := StateM GS

def rand (n : Nat) : Gen Nat := modifyGet fun s =>
  let r := (s.rng * 6364136223846793005 + 1442695040888963407) % 18446744073709551616
  ((r / 4294967296) % max n 1, { s with rng := r })
def chance (pct : Nat) : Gen Bool := return (← rand 100) < pct
def pick (xs : List α) [Inhabited α] : Gen α := do return xs[← rand xs.length]!
def shuffle (xs : List α) [Inhabited α] : Gen (List α) := do
  let mut rest := xs
  let mut out := []
  for _ in xs do
    let i ← rand rest.length
    out := rest[i]! :: out
    rest := rest.eraseIdx i
  return out

def seqsU : List Expr → Expr
  | [] => .unit
  | [a] => a
  | a :: rest => .seq a (seqsU rest)
def thenE (cs : List Expr) (e : Expr) : Expr := cs.foldr .seq e
def withAfter (e : Expr) (cs : List Expr) : Expr := if cs.isEmpty then e else .after e (seqsU cs)
def seqAfter (e : Expr) (cs : List Expr) : Expr := if cs.isEmpty then e else .seq e (seqsU cs)

def getSl (x : Nat) : Gen Sl := return (← get).sl[x]!
def setSl (x : Nat) (v : Sl) : Gen Unit := modify fun s => { s with sl := s.sl.set! x v }
def freeLocals : Gen (List Nat) := do
  let s ← get
  return (List.range NS).filter fun x => x ≥ s.nparams && s.sl[x]! == .absent
/-- Live slots of a type that may be moved. -/
def movable (t : T) : Gen (List Nat) := do
  let s ← get
  return (List.range NS).filter fun x => s.sl[x]! == .live t && !s.frozen.contains x

/-- A value of type `t` that touches no slot. -/
partial def freshVal (d : Nat) (t : T) : Gen Expr := do
  match t with
  | .i32 => return .int .i32 (← rand 10)
  | .bool => return .bool ((← rand 2) == 0)
  | .unit => return .unit
  | .s0 => return .mkStruct 0 [0] (mk [.int .i32 (← rand 10)])
  | .s1 => return .mkStruct 1 [1, 0] (mk [.int .i32 (← rand 10), .boxNew (← freshVal d .s0)])
  | .e0 =>
    let k ← if d = 0 then pure 0 else rand 4
    match k with
    | 0 => return .mkEnum 0 0 .nil
    | 1 => return .mkEnum 0 1 (mk [.int .i32 (← rand 10)])
    | 2 => return .mkEnum 0 2 (mk [← freshVal (d - 1) .s0])
    | _ => return .mkEnum 0 3 (mk [.boxNew (← freshVal (d - 1) .e0), .int .i32 (← rand 10)])
  | .bxI => return .boxNew (← freshVal d .i32)
  | .bxS => return .boxNew (← freshVal d .s0)
  | .bxE => return .boxNew (← freshVal d .e0)

/-- Make slot `x` clean: drop it if it holds something, or may hold something. -/
def cleanOne (x : Nat) : Gen (List Expr) := do
  match ← getSl x with
  | .live t => if t.drops then do setSl x (.moved t); return [.drop ⟨x, []⟩] else return []
  | .maybe t => do setSl x (.moved t); return [.ifFlag x (.drop ⟨x, []⟩)]
  | _ => return []
def cleanAll (xs : List Nat) : Gen (List Expr) := do
  let mut out := []
  for x in xs do out := out ++ (← cleanOne x)
  return out

/-- Statements that bring slot `x` from state `a` to state `b`. The two may have different
types (a slot may be filled again with a value of another type). -/
def trans (x : Nat) (a b : Sl) : Gen (List Expr) := do
  if a == b then return []
  let toMoved : List Expr := match a with
    | .live t => if t.drops then [.drop ⟨x, []⟩] else []
    | .maybe _ => [.ifFlag x (.drop ⟨x, []⟩)]
    | _ => []
  match a, b with
  | .live t, .maybe t' => return if t == t' then [.setFlag x true] else toMoved ++ [.setFlag x false]
  | _, .maybe _ => return toMoved ++ [.setFlag x false]
  | _, .moved _ => return toMoved
  | _, .live t => return toMoved ++ [.store ⟨x, []⟩ (← freshVal 1 t)]
  | _, .absent => return []

/-- Bring every slot that is not absent in `target` to its state there. -/
def fixTo (target : Array Sl) : Gen (List Expr) := do
  let mut out := []
  for x in [0:NS] do
    if target[x]! != .absent then
      out := out ++ (← trans x (← getSl x) target[x]!)
      setSl x target[x]!
  return out

/-- Where states differ, choose "moved" or (for a type that needs dropping) "maybe". -/
def joinTargets (sts : List (Array Sl)) : Gen (Array Sl) := do
  let s := sts.head!
  let mut out := s
  for x in [0:NS] do
    if !(sts.all (·[x]! == s[x]!)) then
      match (sts.filterMap (·[x]!.ty?)).head? with
      | some t => out := out.set! x (if t.drops && (← chance 50) then .maybe t else .moved t)
      | none => pure ()
  return out

/-- Run alternatives from the same state, and make those that finish end alike. -/
def branches (gs : List (Gen (α × Expr × Bool))) : Gen (List (α × Expr) × Bool) := do
  let sl0 := (← get).sl
  let mut res := []
  for g in gs do
    modify fun s => { s with sl := sl0 }
    let (a, e, dv) ← g
    res := res ++ [(a, e, dv, (← get).sl)]
  let fin := res.filter fun r => !r.2.2.1
  if fin.isEmpty then
    modify fun s => { s with sl := sl0 }
    return (res.map fun r => (r.1, r.2.1), true)
  let target ← joinTargets (fin.map fun r => r.2.2.2)
  let mut out := []
  for (a, e, dv, st) in res do
    if dv then out := out ++ [(a, e)]
    else
      modify fun s => { s with sl := st }
      let fx ← fixTo target
      out := out ++ [(a, withAfter e fx)]
  modify fun s => { s with sl := target }
  return (out, false)

/-- An operand, argument or field initializer, or `c` in `after e c`: no exit may leave it. -/
def noExit (g : Gen α) : Gen α := do
  let s ← get
  set { s with loop := none, retOk := false }
  let a ← g
  modify fun s' => { s' with loop := s.loop, retOk := s.retOk }
  return a
def frozenWith (x : Nat) (g : Gen α) : Gen α := do
  let fr := (← get).frozen
  modify fun s => { s with frozen := x :: fr }
  let a ← g
  modify fun s => { s with frozen := fr }
  return a
def canExit : Gen Bool := do let s ← get; return s.loop.isSome || s.retOk

def copyPlaces (t : T) : Gen (List Place) := do
  let s ← get
  return (List.range NS).flatMap fun x => match s.sl[x]!, t with
    | .live .i32, .i32 | .live .bool, .bool | .live .unit, .unit => [⟨x, []⟩]
    | .live .s0, .i32 => [⟨x, [.field 0]⟩]
    | .live .s1, .i32 => [⟨x, [.field 1]⟩, ⟨x, [.field 0, .deref, .field 0]⟩]
    | .live .bxI, .i32 => [⟨x, [.deref]⟩]
    | .live .bxS, .i32 => [⟨x, [.deref, .field 0]⟩]
    | _, _ => []

def leafE (t : T) : Gen Expr := do
  let ps ← copyPlaces t
  if !ps.isEmpty && (← chance 60) then return .copy (← pick ps)
  let mv ← movable t
  if !mv.isEmpty && (← chance (if t.drops then 60 else 10)) then
    let x ← pick mv
    setSl x (.moved t)
    return .move x
  freshVal 2 t

/-- `break` or `continue`: clean the scopes inside the loop, restore the state of a round. -/
def loopExit (isBrk : Bool) : Gen Expr := do
  let s ← get
  match s.loop with
  | none => return .unit
  | some (depth, sl0) =>
    let c1 ← cleanAll (s.scopes.take (s.scopes.length - depth))
    let c2 ← fixTo sl0
    return thenE (c1 ++ c2) (if isBrk then .brk else .cont)

/-- Signatures of the callable functions: index, parameters, result. -/
def sigs : List (Nat × List T × T) :=
  [(1, [.i32, .i32], .i32), (2, [.s0], .i32), (3, [.e0], .i32), (4, [.i32], .e0), (5, [.s0, .i32], .s0)]

mutual
partial def genE (d : Nat) (t : T) : Gen (Expr × Bool) := do
  let s ← get
  if d == 0 || s.budget == 0 then return (← leafE t, false)
  set { s with budget := s.budget - 1 }
  let k ← rand 100
  if k < (if s.loop.isSome then 8 else 4) && (← canExit) then return (← genExit (d - 1), true)
  if k < 13 then return ← genLet d t
  if k < 20 then return ← genIte d t
  if k < 30 then
    match ← genMatch d t with
    | some r => return r
    | none => pure ()
  if k < 32 then
    let (a, dv) ← genE (d - 1) .unit
    if dv then return (.seq a (← freshVal 0 t), true)
    let (b, dvb) ← genE (d - 1) t
    return (.seq a b, dvb)
  if k < 36 then
    let (e, dv) ← genE (d - 1) t
    if dv then return (.after e .unit, true)
    let (c, _) ← noExit (genE (d - 2) .unit)
    return (.after e c, false)
  genTyped d t

partial def genExit (d : Nat) : Gen Expr := do
  let s ← get
  let k ← rand 4
  if s.loop.isSome && (k < 3 || !s.retOk) then loopExit (k < 1)
  else if s.retOk then
    let (e, dv) ← genE d s.retTy
    if dv then return .ret e
    let s ← get
    let c ← cleanAll (s.scopes ++ (List.range s.nparams).reverse)
    return .ret (withAfter e c)
  else return .unit

partial def genLet (d : Nat) (t : T) : Gen (Expr × Bool) := do
  let free ← freeLocals
  if free.isEmpty then return ← genTyped d t
  let x ← pick free
  let ty ← pick allTypes
  let (i, dv) ← genE (d - 1) ty
  if dv then return (.letE x i (← freshVal 0 t), true)
  setSl x (.live ty)
  modify fun s => { s with scopes := x :: s.scopes }
  let (b, dvb) ← genE (d - 1) t
  let c ← if dvb then pure [] else cleanOne x
  setSl x .absent
  modify fun s => { s with scopes := s.scopes.drop 1 }
  return (.letE x i (withAfter b c), dvb)

partial def genIte (d : Nat) (t : T) : Gen (Expr × Bool) := do
  let (c, dvc) ← genE (d - 1) .bool
  if dvc then return (.ite c (← freshVal 0 t) (← freshVal 0 t), true)
  let (bs, dv) ← branches [do let (e, x) ← genE (d - 1) t; return ((), e, x),
                           do let (e, x) ← genE (d - 1) t; return ((), e, x)]
  return (.ite c bs[0]!.2 bs[1]!.2, dv)

partial def genArm (d : Nat) (t : T) (p : Place) (canMove : Bool) (v : Nat) :
    Gen (Option (Nat × Bool × Core.Binds) × Expr × Bool) := do
  let fts := variants[v]!
  let mut free ← freeLocals
  let mut mv := canMove && (fts.any (·.drops) || (← chance 40))
  let mut bs : Core.Binds := []
  for i in [0:fts.length] do
    let ft := fts[i]!
    if (mv && ft.drops) || (!ft.drops && (← chance 50)) then
      match free with
      | y :: rest => bs := bs ++ [(i, y)]; free := rest
      | [] => pure ()
  if mv && !(List.range fts.length).all (fun i => !fts[i]!.drops || bs.any (·.1 == i)) then
    mv := false
  if !mv then bs := bs.filter fun b => !fts[b.1]!.drops
  if mv then setSl p.slot (.moved .e0)
  for (i, y) in bs do setSl y (.live fts[i]!)
  modify fun s => { s with scopes := (bs.map (·.2)).reverse ++ s.scopes }
  let (b, dv) ← genE (d - 1) t
  let c ← if dv then pure [] else cleanAll (bs.map (·.2)).reverse
  for (_, y) in bs do setSl y .absent
  modify fun s => { s with scopes := s.scopes.drop bs.length }
  return (some (v, mv, bs), withAfter b c, dv)

/-- With `mixed`, every arm gives a value of its own type (then the match must be discarded). -/
partial def genMatch (d : Nat) (t : T) (mixed := false) : Gen (Option (Expr × Bool)) := do
  let s ← get
  let cands : List (Place × Bool) := (List.range NS).filterMap fun x => match s.sl[x]! with
    | .live .e0 => some (⟨x, []⟩, !s.frozen.contains x)
    | .live .bxE => some (⟨x, [.deref]⟩, false)
    | _ => none
  if cands.isEmpty then return none
  let (p, canMove) ← pick cands
  let perm ← shuffle [0, 1, 2, 3]
  let n ← rand 5
  let wild := n < 4 || (← chance 30)
  let ty : Gen T := if mixed then pick allTypes else pure t
  let gens := (perm.take n).map (fun v => do genArm d (← ty) p canMove v) ++
    (if wild then [do let (e, x) ← genE (d - 1) (← ty); return (none, e, x)] else [])
  let (res, dv) ← branches gens
  let as := res.foldr (fun (info, body) acc => match info with
    | some (v, mv, bs) => .cons v mv bs body acc
    | none => .wild body) .nil
  return some (.matchE p as, dv)

partial def genLoop (d : Nat) : Gen (Expr × Bool) := do
  let free ← freeLocals
  let lists ← movable .e0
  let k ← rand 10
  let saved := (← get).loop
  if k < 3 && !lists.isEmpty && free.length ≥ 2 then
    -- while let D(nx, v) = l { body; l = *nx }
    let l ← pick lists
    let nx := free[0]!
    let v := free[1]!
    let sl0 := (← get).sl
    modify fun s => { s with loop := some (s.scopes.length, sl0) }
    setSl l (.moved .e0); setSl nx (.live .bxE); setSl v (.live .i32)
    modify fun s => { s with scopes := v :: nx :: s.scopes }
    let slArm := (← get).sl
    let (b, dv) ← frozenWith nx (genE (d - 1) .unit)
    let fx ← if dv then pure [] else fixTo slArm
    modify fun s => { s with loop := saved, sl := sl0, scopes := s.scopes.drop 2 }
    setSl nx .absent; setSl v .absent
    let body := .seq (seqAfter b fx) (.store ⟨l, []⟩ (.unbox (.move nx)))
    return (.loop (.matchE ⟨l, []⟩ (.cons 3 true [(0, nx), (1, v)] body (.wild .brk))), false)
  else if k < 9 && !free.isEmpty then
    -- let i = 0; loop { if i >= n { break } i += 1; body }
    let i := free[0]!
    setSl i (.live .i32)
    modify fun s => { s with scopes := i :: s.scopes, frozen := i :: s.frozen }
    let sl0 := (← get).sl
    modify fun s => { s with loop := some (s.scopes.length, sl0) }
    let n ← rand 4
    let (b, dv) ← genE (d - 1) .unit
    let fx ← if dv then pure [] else fixTo sl0
    modify fun s => { s with loop := saved, sl := sl0, scopes := s.scopes.drop 1,
                             frozen := s.frozen.erase i }
    setSl i .absent
    let body := thenE [.ite (.bin .ge (.copy ⟨i, []⟩) (.int .i32 n)) .brk .unit,
      .store ⟨i, []⟩ (.bin .add (.copy ⟨i, []⟩) (.int .i32 1))] (seqAfter b fx)
    return (.letE i (.int .i32 0) (.loop body), false)
  else
    -- loop { body }, which may never end
    let sl0 := (← get).sl
    modify fun s => { s with loop := some (s.scopes.length, sl0) }
    let (b, dv) ← genE (d - 1) .unit
    let fx ← if dv then pure [] else fixTo sl0
    modify fun s => { s with loop := saved, sl := sl0 }
    return (.loop (seqAfter b fx), false)

partial def genCall (d : Nat) (t : T) : Gen (Option Expr) := do
  let s ← get
  let cands := sigs.filter fun (f, _, r) => r == t && s.callees.contains f
  if cands.isEmpty then return none
  let (f, ps, _) ← pick cands
  let mut es := []
  for p in ps do es := es ++ [(← noExit (genE (d - 1) p)).1]
  return some (.call f (mk es))

partial def genStore (d : Nat) : Gen (Expr × Bool) := do
  let s ← get
  let wholes := (List.range NS).filter fun x => s.sl[x]! != .absent && !s.frozen.contains x
  let fields : List (Place × T × Nat) := (List.range NS).flatMap fun x =>
    if s.frozen.contains x then [] else match s.sl[x]! with
    | .live .s0 => [(⟨x, [.field 0]⟩, .i32, x)]
    | .live .s1 => [(⟨x, [.field 1]⟩, .i32, x), (⟨x, [.field 0, .deref, .field 0]⟩, .i32, x),
                    (⟨x, [.field 0, .deref]⟩, .s0, x)]
    | .live .bxI => [(⟨x, [.deref]⟩, .i32, x)]
    | .live .bxS => [(⟨x, [.deref]⟩, .s0, x), (⟨x, [.deref, .field 0]⟩, .i32, x)]
    | .live .bxE => [(⟨x, [.deref]⟩, .e0, x)]
    | _ => []
  if !wholes.isEmpty && (fields.isEmpty || (← chance 50)) then
    let x ← pick wholes
    let t0 := ((← getSl x).ty?).getD .i32
    -- ill-typed in Rust: a moved variable filled again with a value of another type
    let t ← if (← getSl x) == .moved t0 && (← chance 25) then pick allTypes else pure t0
    let (e, dv) ← genE (d - 1) t
    if dv then return (.store ⟨x, []⟩ e, true)
    let c ← cleanOne x
    setSl x (.live t)
    return (.store ⟨x, []⟩ (withAfter e c), false)
  else if !fields.isEmpty then
    let (p, t, x) ← pick fields
    let (e, dv) ← frozenWith x (genE (d - 1) t)
    if dv || !t.drops then return (.store p e, dv)
    return (.store p (.after e (.drop p)), false)
  else return (.unit, false)

partial def genStmt (d : Nat) : Gen (Expr × Bool) := do
  match ← rand 14 with
  | 0 | 1 =>
    let (e, dv) ← genE (d - 1) (← pick ([.i32, .i32, .bool] : List T))
    return (.print e, dv)
  | 2 | 3 => genStore d
  | 4 =>
    let s ← get
    let xs := (List.range NS).filter fun x => !s.frozen.contains x && match s.sl[x]! with
      | .live t => t.drops | _ => false
    if xs.isEmpty then return (.unit, false)
    let x ← pick xs
    let t := ((← getSl x).ty?).getD .i32
    setSl x (.moved t)
    return (.drop ⟨x, []⟩, false)
  | 5 =>
    match ← rand 4 with
    | 0 =>
      -- ill-typed in Rust, fine in Drops: an `if` whose branches have different types
      let (c, dvc) ← genE (d - 1) .bool
      if dvc then return (.discard c, true)
      let (bs, dv) ← branches [do let (e, x) ← genE (d - 1) (← pick allTypes); return ((), e, x),
                               do let (e, x) ← genE (d - 1) (← pick allTypes); return ((), e, x)]
      return (.discard (.ite c bs[0]!.2 bs[1]!.2), dv)
    | 1 =>
      match ← genMatch d .unit true with
      | some (m, dv) => return (.discard m, dv)
      | none => return (.unit, false)
    | _ =>
      let (e, dv) ← genE (d - 1) (← pick allTypes)
      return (.discard e, dv)
  | 6 => return (.setFlag (20 + (← rand 2)) ((← rand 2) == 0), false)
  | 7 =>
    let sl0 := (← get).sl
    let (e, dv) ← genE (d - 1) .unit
    let fx ← if dv then pure [] else fixTo sl0
    modify fun s => { s with sl := sl0 }
    return (.ifFlag (20 + (← rand 2)) (seqAfter e fx), false)
  | 8 | 9 => genLoop d
  | 10 | 11 =>
    if ← canExit then
      let (c, dvc) ← genE (d - 1) .bool
      if dvc then return (.ite c .unit .unit, true)
      let (bs, dv) ← branches [do return ((), ← genExit (d - 1), true), do return ((), Expr.unit, false)]
      return (.ite c bs[0]!.2 bs[1]!.2, dv)
    else return (.unit, false)
  | _ =>
    let (a, dv) ← genE (d - 1) .unit
    if dv then return (a, true)
    let (b, dvb) ← genE (d - 1) .unit
    return (.seq a b, dvb)

partial def genTyped (d : Nat) (t : T) : Gen (Expr × Bool) := do
  let k ← rand 10
  match t with
  | .i32 =>
    if k < 1 then let (e, dv) ← genE (d - 1) .i32; return (.un .neg e, dv)
    if k < 4 then
      let op ← pick ([.add, .add, .sub, .mul, .div, .rem] : List BinOp)
      let (a, _) ← noExit (genE (d - 1) .i32)
      let (b, _) ← noExit (genE (d - 1) .i32)
      return (.bin op a b, false)
    if k < 6 then
      match ← genCall d t with
      | some e => return (e, false)
      | none => pure ()
    if k < 7 then let (e, dv) ← genE (d - 1) .bxI; return (.unbox e, dv)
    return (← leafE t, false)
  | .bool =>
    if k < 1 then let (e, dv) ← genE (d - 1) .bool; return (.un .not e, dv)
    if k < 5 then
      let op ← pick ([.lt, .le, .gt, .ge, .eq, .ne] : List BinOp)
      let (a, _) ← noExit (genE (d - 1) .i32)
      let (b, _) ← noExit (genE (d - 1) .i32)
      return (.bin op a b, false)
    return (← leafE t, false)
  | .unit => genStmt d
  | .s0 =>
    if k < 4 then let (e, _) ← noExit (genE (d - 1) .i32); return (.mkStruct 0 [0] (mk [e]), false)
    if k < 5 then let (e, dv) ← genE (d - 1) .bxS; return (.unbox e, dv)
    if k < 6 then
      match ← genCall d t with
      | some e => return (e, false)
      | none => pure ()
    return (← leafE t, false)
  | .s1 =>
    if k < 5 then
      if ← chance 50 then
        let (a, _) ← noExit (genE (d - 1) .i32)
        let (b, _) ← noExit (genE (d - 1) .bxS)
        return (.mkStruct 1 [1, 0] (mk [a, b]), false)
      else
        let (b, _) ← noExit (genE (d - 1) .bxS)
        let (a, _) ← noExit (genE (d - 1) .i32)
        return (.mkStruct 1 [0, 1] (mk [b, a]), false)
    return (← leafE t, false)
  | .e0 =>
    if k < 5 then
      let v ← rand 4
      let mut es := []
      for ft in variants[v]! do es := es ++ [(← noExit (genE (d - 1) ft)).1]
      return (.mkEnum 0 v (mk es), false)
    if k < 6 then let (e, dv) ← genE (d - 1) .bxE; return (.unbox e, dv)
    if k < 7 then
      match ← genCall d t with
      | some e => return (e, false)
      | none => pure ()
    return (← leafE t, false)
  | .bxI | .bxS | .bxE =>
    let inner := match t with | .bxI => T.i32 | .bxS => .s0 | _ => .e0
    if k < 6 then let (e, dv) ← genE (d - 1) inner; return (.boxNew e, dv)
    return (← leafE t, false)
end

/-- A function body: some statements, its value, then the parameters made clean. -/
def genBody (d stmts : Nat) : Gen Expr := do
  let mut pre : List Expr := []
  for _ in [0:stmts] do
    let (a, dv) ← genE d .unit
    if dv then return thenE pre a
    pre := pre ++ [a]
  let s ← get
  let (b, dv) ← genE d s.retTy
  if dv then return thenE pre b
  let c ← cleanAll (List.range s.nparams).reverse
  return thenE pre (withAfter b c)

def runGen (g : Gen α) (seed : Nat) (params : List T) (ret : T) (callees : List Nat)
    (budget : Nat) : α × Nat :=
  let sl := (List.range NS).toArray.map fun x => match params[x]? with
    | some t => Sl.live t | none => .absent
  let st0 : GS := ⟨seed, sl, [], none, true, ret, params.length, [], callees, budget⟩
  let (a, st) := g.run st0
  (a, st.rng)

/-- Function 0 is `main`; 3 and 4 are `sumList` and `mkList`; the others are generated,
and call only functions with a larger index (so recursion goes through `sumList` only). -/
def genProgram (seed : Nat) : Program :=
  let (b0, r) := runGen (genBody 4 4) seed [] .unit [1, 2, 3, 4, 5] 60
  let (b1, r) := runGen (genBody 3 1) r [.i32, .i32] .i32 [2, 3, 4, 5] 20
  let (b2, r) := runGen (genBody 3 1) r [.s0] .i32 [3, 4, 5] 20
  let (b5, _) := runGen (genBody 3 1) r [.s0, .i32] .s0 [3, 4] 20
  ⟨[some dimpl0ret, some dimpl1], [⟨0, b0⟩, ⟨2, b1⟩, ⟨1, b2⟩, sumList, mkList, ⟨2, b5⟩], 0⟩

end TGen

/-! ## Part 4: mutations of typed programs -/
namespace Mutate

mutual
/-- Apply `f` at the node with the index in the state (preorder), if `f` applies there. -/
partial def rwE (f : Expr → Option Expr) (e : Expr) : StateM (Option Nat) Expr := do
  match ← get with
  | some 0 =>
    match f e with
    | some e' => set (none : Option Nat); return e'
    | none => set (some 0); return e
  | some (k + 1) => set (some k)
  | none => return e
  match e with
  | .un op a => return .un op (← rwE f a)
  | .bin op a b => return .bin op (← rwE f a) (← rwE f b)
  | .mkStruct s o as => return .mkStruct s o (← rwA f as)
  | .mkEnum s k as => return .mkEnum s k (← rwA f as)
  | .boxNew a => return .boxNew (← rwE f a)
  | .unbox a => return .unbox (← rwE f a)
  | .call g as => return .call g (← rwA f as)
  | .ite c t e => return .ite (← rwE f c) (← rwE f t) (← rwE f e)
  | .letE x i b => return .letE x (← rwE f i) (← rwE f b)
  | .seq a b => return .seq (← rwE f a) (← rwE f b)
  | .after a b => return .after (← rwE f a) (← rwE f b)
  | .store p a => return .store p (← rwE f a)
  | .discard a => return .discard (← rwE f a)
  | .ifFlag x a => return .ifFlag x (← rwE f a)
  | .print a => return .print (← rwE f a)
  | .matchE p as => return .matchE p (← rwArms f as)
  | .loop a => return .loop (← rwE f a)
  | .ret a => return .ret (← rwE f a)
  | e => return e
partial def rwA (f : Expr → Option Expr) : Args → StateM (Option Nat) Args
  | .nil => return .nil
  | .cons e rest => return .cons (← rwE f e) (← rwA f rest)
partial def rwArms (f : Expr → Option Expr) : Arms → StateM (Option Nat) Arms
  | .nil => return .nil
  | .wild b => return .wild (← rwE f b)
  | .cons k mv bs b rest => return .cons k mv bs (← rwE f b) (← rwArms f rest)
end

mutual
partial def sizeE : Expr → Nat
  | .un _ a | .boxNew a | .unbox a | .store _ a | .discard a | .ifFlag _ a | .print a | .loop a
  | .ret a => 1 + sizeE a
  | .bin _ a b | .letE _ a b | .seq a b | .after a b => 1 + sizeE a + sizeE b
  | .mkStruct _ _ as | .mkEnum _ _ as | .call _ as => 1 + sizeA as
  | .ite c t e => 1 + sizeE c + sizeE t + sizeE e
  | .matchE _ as => 1 + sizeArms as
  | _ => 1
partial def sizeA : Args → Nat
  | .nil => 0
  | .cons e rest => sizeE e + sizeA rest
partial def sizeArms : Arms → Nat
  | .nil => 0
  | .wild b => sizeE b
  | .cons _ _ _ b rest => sizeE b + sizeArms rest
end

def flipFirst : Arms → Option Arms
  | .cons k mv bs b rest => some (.cons k (!mv) bs b rest)
  | _ => none
def unbindFirst : Arms → Option Arms
  | .cons k mv (_ :: bs) b rest => some (.cons k mv bs b rest)
  | _ => none

/-- Mutation `m` with the random numbers `x` (a slot) and `y`. -/
def mutation (m x y : Nat) (e : Expr) : Option Expr :=
  match m, e with
  | 0, .drop _ => some .unit
  | 1, .ifFlag _ _ => some .unit
  | 2, .setFlag f b => some (.setFlag f !b)
  | 3, .matchE p as => (flipFirst as).map (.matchE p)
  | 4, .matchE p as => (unbindFirst as).map (.matchE p)
  | 5, .after a c => some (.after a (.seq c (if y % 2 = 0 then .brk else .ret (.int .i32 0))))
  | 6, .bin op a b => some (.bin op a (.seq (if y % 2 = 0 then .brk else .cont) b))
  | 7, .mkEnum s k (.cons a rest) => some (.mkEnum s k (.cons a (.cons .brk rest)))
  | 8, .call f (.cons a rest) => some (.call f (.cons a (.cons (.seq .brk (.int .i32 1)) rest)))
  | 9, e => some (.seq (if y % 3 = 0 then .brk else if y % 3 = 1 then .cont else .ret (.int .i32 y)) e)
  | 10, .letE _ i b => some (.letE x i b)
  | 11, .copy p => some (.copy { p with slot := x })
  | 11, .move _ => some (.move x)
  | 12, .drop p => some (.drop { p with slot := x })
  | 13, .store p a => some (.store { p with slot := x } a)
  | 14, e => some (.seq (.drop ⟨x, []⟩) e)
  | 15, e => some (.after e (.drop ⟨x, []⟩))
  | 16, .ite c t e => some (.ite c e t)
  | 17, .loop b => some (.loop (.seq b .brk))
  | 18, .ret a => some a
  | 19, .brk => some .cont
  | 19, .cont => some .brk
  | 20, e => some (.seq (.unbox (.move x)) e)
  | 21, .matchE _ as => some (.matchE ⟨x, []⟩ as)
  | _, _ => none

/-- One mutation of a random function body of `P`. -/
def mutate (P : Program) (seed : Nat) : Program := Id.run do
  let mut g : TGen.GS := default
  g := { g with rng := seed }
  let mut res := P
  for _ in [0:30] do
    let ((fi, m, x, y), g') := (do
      let fi ← TGen.rand (P.fns.length + 2)
      return (fi, ← TGen.rand 22, ← TGen.rand 6, ← TGen.rand 9)).run g
    g := g'
    let fi := if fi ≥ P.fns.length then 0 else fi
    let d := P.fns[fi]!
    let (k, g') := (TGen.rand (sizeE d.body)).run g
    g := g'
    let (b, st) := (rwE (mutation m x y) d.body).run (some k)
    if st.isNone then
      res := { P with fns := P.fns.set fi { d with body := b } }
      break
  return res

/-- Two mutations, each of them in `main` with probability 70%, where it is surely run. -/
def mutate2 (P : Program) (seed : Nat) : Program := Id.run do
  let mut P := P
  let mut g : TGen.GS := default
  g := { g with rng := seed }
  for j in [0:2] do
    let (r, g') := (TGen.rand 100).run g
    g := g'
    if r < 70 then
      let Q := mutate ({ P with fns := [P.fns[0]!] } : Program) (seed * 31 + j)
      P := { P with fns := P.fns.set 0 Q.fns[0]! }
    else P := mutate P (seed * 31 + j)
  return P

end Mutate

/-- Is `P` not stuck at some fuel where it behaves differently from `P0`? -/
def differs (P0 P : Program) : Bool :=
  fuels.any fun n => (Drops.run n P != .stuck) && (Drops.run n P != Drops.run n P0)

def main : IO Unit := do
  let mut bad := 0
  -- Part 1
  let mut hagree := 0
  let mut hstuck := 0
  for (name, P, expect) in handwritten do
    let (ok, ns, mism) := compare P
    hagree := hagree + ok
    hstuck := hstuck + ns
    let got := showObs (Drops.run 12 P)
    if !mism.isEmpty then
      bad := bad + mism.length
      IO.println s!"MISMATCH {name} at fuel {mism}"
    if got != expect then
      bad := bad + 1
      IO.println s!"UNEXPECTED {name}: Drops gives {got}, expected {expect}"
  IO.println s!"hand-written: {handwritten.length} programs, {hagree} runs agree, {hstuck} stuck in Drops"
  -- Part 2
  let mut g : G := ⟨1⟩
  let mut st2 : Stats := {}
  for i in [0:3000] do
    let (P, g') := genProg g
    g := g'
    st2 ← st2.add P fun msg => IO.println s!"MISMATCH blind program {i}: {msg}"
  IO.println (st2.show "blind random")
  -- Part 3
  let mut st3 : Stats := {}
  let mut typed : Array Program := #[]
  for i in [0:2000] do
    let P := TGen.genProgram (i * 7919 + 17)
    typed := typed.push P
    st3 ← st3.add P fun msg => IO.println s!"MISMATCH typed program {i}: {msg}"
  IO.println (st3.show "typed random")
  -- Part 4
  let mut st4 : Stats := {}
  let mut changed := 0
  for i in [0:2000] do
    let P0 := typed[i % typed.size]!
    let P := Mutate.mutate2 P0 (i * 104729 + 3)
    st4 ← st4.add P fun msg => IO.println s!"MISMATCH mutated program {i}: {msg}"
    if differs P0 P then changed := changed + 1
  IO.println (st4.show "mutated typed")
  IO.println s!"  {changed} mutated programs are not stuck at some fuel where they behave differently from the original"
  bad := bad + st2.bad + st3.bad + st4.bad
  IO.println s!"mismatches: {bad}"
  if bad > 0 then throw (IO.userError s!"{bad} mismatches")

end FlattenTests

#eval FlattenTests.main
