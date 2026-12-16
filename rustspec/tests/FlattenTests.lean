import RustSpec.Impl.Flatten
/-!
Tests for `RustSpec.flatten`: wherever the Drops run is not stuck, the Flat run
of the flattened program must give the same observation, with the same fuel.
Run: `lake build && lake env lean tests/FlattenTests.lean`. Any mismatch makes
the `#eval` fail, so the command exits with a non-zero status.

Part 1 is hand-written Drops programs, at fuel 0 to 11. Part 2 is random Drops
programs over a few slots; most of them get stuck in Drops (and so test
nothing), the rest must agree.
-/
namespace FlattenTests
open RustSpec Drops

def showEv : Event → String
  | .int i => toString i | .bool b => toString b
def showObs : Obs → String
  | .done tr => s!"done{tr.reverse.map showEv}" | .panic tr => s!"panic{tr.reverse.map showEv}"
  | .timeout tr => s!"timeout{tr.reverse.map showEv}" | .stuck => "stuck"

/-- Counts: (agree, Drops stuck, mismatches as fuel amounts). -/
def compare (P : Program) (fuels : List Nat) : Nat × Nat × List Nat :=
  fuels.foldl (fun (ok, ns, bad) n =>
    let a := Drops.run n P
    if a = .stuck then (ok, ns + 1, bad)
    else if Flat.run n (flatten P) = a then (ok + 1, ns, bad) else (ok, ns, bad ++ [n])) (0, 0, [])

/-! ## Part 1: hand-written programs -/

def i32 (i : Int) : Expr := .int .i32 i
def cp (x : Nat) (ps : List Proj := []) : Expr := .copy ⟨x, ps⟩
def fd (n : Nat) (b : Expr) : FnDef := ⟨n, b⟩
def mk (es : List Expr) : Args := es.foldr .cons .nil

/-- struct 0 `{ a: i32 }`, whose `Drop` prints `a`; struct 1 `{ b: Box<S0>, c: i32 }`,
whose `Drop` sets `c` to 99 and prints it. -/
def dimpl0 : FnDef := fd 1 (.seq (.print (cp 0 [.field 0])) (.move 0))
def dimpl1 : FnDef := fd 1 (.seq (.store ⟨0, [.field 1]⟩ (i32 99)) (.seq (.print (cp 0 [.field 1])) (.move 0)))

def prog (fns : List FnDef) (main := 0) : Program := ⟨[some dimpl0, some dimpl1], fns, main⟩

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
  ("a wrong number of arguments", prog [fd 0 (.call 1 .nil), fd 1 .unit], "stuck")
]

/-! ## Part 2: random programs -/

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
  let (k, g) := g.below 7
  match k with
  | 0 => let (i, g) := g.below 5; (.int .i32 i, g)
  | 1 => let (b, g) := g.below 2; (.bool (b = 1), g)
  | 2 => (.unit, g)
  | 3 => let (p, g) := place g; (.copy p, g)
  | 4 => let (x, g) := g.below 3; (.move x, g)
  | 5 => let (x, g) := g.below 3; let (b, g) := g.below 2; (.setFlag x (b = 1), g)
  | _ => let (p, g) := place g; (.drop p, g)

/-- One node whose children come from `sub`. -/
def node (sub : G → Expr × G) (g : G) : Expr × G :=
  let (k, g) := g.below 19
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

def main : IO Unit := do
  let mut bad := 0
  -- Part 1
  for (name, P, expect) in handwritten do
    let (ok, ns, mism) := compare P (List.range 12)
    let got := showObs (Drops.run 12 P)
    let flat := showObs (Flat.run 12 (flatten P))
    if !mism.isEmpty then
      bad := bad + mism.length
      IO.println s!"MISMATCH {name} at fuel {mism}"
    if got != expect then
      bad := bad + 1
      IO.println s!"UNEXPECTED {name}: Drops gives {got}, expected {expect}"
    IO.println s!"{name}: drops {got}, flat {flat}; {ok} agree, {ns} stuck"
  -- Part 2
  let mut g : G := ⟨1⟩
  let mut agree := 0
  let mut finished := 0
  let mut stuck := 0
  let count := 3000
  for i in [0:count] do
    let (P, g') := genProg g
    g := g'
    for n in [0, 1, 2, 3, 5, 8] do
      let a := Drops.run n P
      if a = .stuck then stuck := stuck + 1
      else if Flat.run n (flatten P) = a then
        agree := agree + 1
        match a with | .timeout _ => pure () | _ => finished := finished + 1
      else
        bad := bad + 1
        IO.println s!"MISMATCH random program {i} at fuel {n}: drops {showObs a}, flat {showObs (Flat.run n (flatten P))}"
  IO.println s!"random: {count} programs, 6 fuel amounts each: {agree} agree ({finished} not out of fuel), {stuck} stuck in Drops"
  IO.println s!"mismatches: {bad}"
  if bad > 0 then throw (IO.userError s!"{bad} mismatches")

end FlattenTests

#eval FlattenTests.main
