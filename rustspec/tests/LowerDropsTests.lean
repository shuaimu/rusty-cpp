import RustSpec.Impl.LowerDrops
/-!
Tests for `RustSpec.lowerDrops`: wherever the Core run is not stuck, the Drops run of the
lowered program must give the same observation, with the same fuel (0 to 15).
Run: `lake build RustSpec.Impl.LowerDrops && lake env lean tests/LowerDropsTests.lean`.
Any mismatch makes an `#eval` throw, so the command exits with a non-zero status.

Part 1 (`T`): the programs of milestone 1. Part 2 (`T2`): hand-written programs with
enums, `match`, loops and early exits out of nested scopes. Part 3 (`R`): random programs.
-/
open RustSpec

namespace T
open Core

def i (n : Int) : Expr := .int .i32 n
def v (x : Nat) : Place := ⟨x, []⟩
def a1 (e : Expr) : Args := .cons e .nil
def a2 (e f : Expr) : Args := .cons e (.cons f .nil)
def a3 (e f g : Expr) : Args := .cons e (.cons f (.cons g .nil))
def sS (n : Int) : Expr := .mkStruct 0 [0] (a1 (i n))
def seqs : List Expr → Expr
  | [] => .unit
  | [e] => e
  | e :: es => .seq e (seqs es)
def tS : Ty := .struct 0

/- structs:
 0: S { a: i32 }  Drop prints a
 1: T { s: S, b: Box<S> }  no Drop
 2: W { inner: S, k: i32 }  Drop: println!(self.k); self.inner = S { a: self.k + 100 }
 3: V { a: i32 }  Drop: self = V { a: self.a + 1 }   (ill-typed: replaces self)
 4: X { a: i32 }  Drop: println!(self.a); self.a = self.a * 2; println!(self.a)
 5: Y { x: X, s: S } Drop prints 555; fields reversed order written
-/
def structs : List StructDef := [
  ⟨[.int .i32], some (.print (.copy ⟨0, [.field 0]⟩))⟩,
  ⟨[tS, .box tS], none⟩,
  ⟨[tS, .int .i32], some (seqs [.print (.copy ⟨0, [.field 1]⟩),
      .assign ⟨0, [.field 0]⟩ (.mkStruct 0 [0] (a1 (.bin .add (.copy ⟨0, [.field 1]⟩) (i 100))))])⟩,
  ⟨[.int .i32], some (.assign ⟨0, []⟩ (.mkStruct 3 [0] (a1 (.bin .add (.copy ⟨0, [.field 0]⟩) (i 1)))))⟩,
  ⟨[.int .i32], some (seqs [.print (.copy ⟨0, [.field 0]⟩),
      .assign ⟨0, [.field 0]⟩ (.bin .mul (.copy ⟨0, [.field 0]⟩) (i 2)),
      .print (.copy ⟨0, [.field 0]⟩)])⟩,
  ⟨[.struct 4, tS], some (.print (i 555))⟩
]

-- fn 1: consume(s: S) { println!(s.a + 10) }
def consume : FnDef := ⟨[tS], .unit, .print (.bin .add (.copy ⟨0, [.field 0]⟩) (i 10))⟩
-- fn 2: rec(n: i32, s: S) -> i32 { println!(n); if n == 0 { 0 } else { rec(n-1, S{a:n}) } }
def recf : FnDef := ⟨[.int .i32, tS], .int .i32,
  .seq (.print (.copy (v 0)))
   (.ite (.bin .eq (.copy (v 0)) (i 0)) (i 0)
     (.call 2 (a2 (.bin .sub (.copy (v 0)) (i 1)) (sS (1000 + 0)))))⟩
-- fn 3: g(a: S, b: S, c: bool) { if c { consume(a) } else { () } }
def gf : FnDef := ⟨[tS, tS, .bool], .unit, .ite (.copy (v 2)) (.call 1 (a1 (.move 0))) .unit⟩
-- fn 4: h() -> S { let s = S{a:41}; s }
def hf : FnDef := ⟨[], tS, .letE 0 tS (sS 41) (.move 0)⟩
-- fn 5: mkbox() -> Box<S>
def mkbox : FnDef := ⟨[], .box tS, .boxNew (sS 51)⟩
-- fn 6: id(s: S) -> S { s }
def idf : FnDef := ⟨[tS], tS, .move 0⟩
-- fn 7: id2(mut s: S) -> S { s = S{a:70}; s }  reassign a param
def id2 : FnDef := ⟨[tS], tS, .seq (.assign (v 0) (sS 70)) (.move 0)⟩

def prog (main : Expr) : Program :=
  ⟨structs, [], [⟨[], .unit, main⟩, consume, recf, gf, hf, mkbox, idf, id2], 0⟩

-- 1. conditional move
def p1 (c : Bool) : Program := prog <|
  .letE 0 tS (sS 1) (.letE 1 .bool (.bool c)
    (seqs [.ite (.copy (v 1)) (.call 1 (a1 (.move 0))) .unit, .print (i 5)]))
-- 2. reassignment after move
def p2 : Program := prog <|
  .letE 0 tS (sS 1) (.letE 1 tS (.move 0)
    (seqs [.assign (v 0) (sS 2), .assign (v 0) (sS 3), .print (i 9)]))
-- 3. nested boxes and structs
def p3 : Program := prog <|
  .letE 0 (.struct 1) (.mkStruct 1 [1, 0] (a2 (.boxNew (sS 5)) (sS 4)))
   (.letE 1 (.box (.box tS)) (.boxNew (.boxNew (sS 8)))
    (seqs [.assign ⟨0, [.field 0]⟩ (sS 6), .assign ⟨0, [.field 1, .deref]⟩ (sS 7),
           .assign ⟨1, [.deref, .deref]⟩ (sS 9), .assign ⟨1, [.deref, .deref, .field 0]⟩ (i 10),
           .assign ⟨1, [.deref]⟩ (.boxNew (sS 11)),
           .print (.copy ⟨1, [.deref, .deref, .field 0]⟩)]))
-- 4. Drop impls that print and modify fields
def p4 : Program := prog <|
  .letE 0 (.struct 2) (.mkStruct 2 [1, 0] (a2 (i 3) (sS 20)))
   (.letE 1 (.struct 5) (.mkStruct 5 [1, 0] (a2 (sS 30) (.mkStruct 4 [0] (a1 (i 31)))))
     (.letE 2 (.struct 4) (.mkStruct 4 [0] (a1 (i 40))) (.print (i 1))))
-- 5. shadowing / slot reuse in nested scopes
def p5 : Program := prog <|
  seqs [.letE 0 tS (sS 1) (.letE 1 tS (sS 2) .unit),
        .letE 0 tS (sS 3) (seqs [.letE 1 tS (sS 4) (.letE 2 tS (.move 1) .unit),
                                 .letE 1 tS (.move 0) (.print (i 99))]),
        .letE 0 (.int .i32) (i 7) (.print (.copy (v 0)))]
-- 6. recursion
def p6 (k : Int) : Program := prog <|
  .letE 0 (.int .i32) (.call 2 (a2 (i k) (sS 600))) (.print (.copy (v 0)))
-- 7. params dropped in reverse order, conditional param move
def p7 (c : Bool) : Program := prog <|
  .call 3 (a3 (sS 71) (sS 72) (.bool c))
-- 8. returned values, dropped statement results
def p8 : Program := prog <|
  seqs [.call 4 .nil, .call 5 .nil, sS 81,
        .letE 0 tS (.call 6 (a1 (.call 7 (a1 (sS 82))))) (.print (i 83)),
        .letE 0 (.box tS) (.call 5 .nil) (.letE 1 (.box tS) (.move 0) (.assign (v 0) (.move 1)))]
-- 9. Drop impl replacing self (ill-typed): never finishes
def p9 : Program := prog <| .letE 0 (.struct 3) (.mkStruct 3 [0] (a1 (i 1))) .unit
-- 10. panic while values are live
def p10 : Program := prog <|
  .letE 0 tS (sS 1) (seqs [.print (i 1), .print (.bin .add (i 2147483647) (i 1)), .print (i 2)])
-- 11. use after move (Core stuck)
def p11 : Program := prog <| .letE 0 tS (sS 1) (.letE 1 tS (.move 0) (.letE 2 tS (.move 0) .unit))
-- 12. moves inside the operands of an assignment to the same variable
def p12 : Program := prog <|
  .letE 0 tS (sS 1) (seqs [.assign (v 0) (.call 6 (a1 (.move 0))), .print (i 12)])
-- 13. assignment through a path whose old value is moved-from? (field of struct holding box)
def p13 : Program := prog <|
  .letE 0 (.struct 1) (.mkStruct 1 [0, 1] (a2 (sS 1) (.boxNew (sS 2))))
   (.letE 1 (.struct 1) (.move 0)
    (seqs [.assign (v 0) (.move 1), .assign ⟨0, [.field 1]⟩ (.boxNew (sS 3))]))
-- 14. if-else where both branches move, and let with ite init
def p14 (c : Bool) : Program := prog <|
  .letE 0 tS (sS 1) (.letE 1 tS (sS 2)
    (.letE 2 tS (.ite (.bool c) (.move 0) (.move 1)) (.print (.copy ⟨2, [.field 0]⟩))))
-- 15. statement that is a let whose body value is a struct (dropped after the scope ends)
def p15 : Program := prog <|
  seqs [.letE 0 tS (sS 1) (sS 2), .print (i 15)]

def progs : List (String × Program) :=
  [("p1t", p1 true), ("p1f", p1 false), ("p2", p2), ("p3", p3), ("p4", p4), ("p5", p5),
   ("p6_0", p6 0), ("p6_3", p6 3), ("p6_9", p6 9), ("p7t", p7 true), ("p7f", p7 false),
   ("p8", p8), ("p9", p9), ("p10", p10), ("p11", p11), ("p12", p12), ("p13", p13),
   ("p14t", p14 true), ("p14f", p14 false), ("p15", p15)]

def showEv : Event → String
  | .int i => toString i | .bool b => toString b
def showObs : Obs → String
  | .done tr => s!"done{(tr.reverse.map showEv)}" | .panic tr => s!"panic{(tr.reverse.map showEv)}"
  | .timeout tr => s!"timeout{(tr.reverse.map showEv)}" | .stuck => "stuck"

def check : IO Unit := do
  let mut bad := 0
  for (name, P) in progs do
    let mut line := name ++ ":"
    for n in List.range 16 do
      let c := Core.run n P
      let d := Drops.run n (lowerDrops P)
      if c != .stuck && d != c then
        bad := bad + 1
        IO.println s!"MISMATCH {name} fuel {n}: core {showObs c} drops {showObs d}"
      if n == 15 then line := line ++ s!" {showObs c}"
      else if c == .stuck then line := line ++ s!" [stuck@{n}]"
    IO.println line
  IO.println s!"mismatches: {bad}"
  if bad > 0 then throw (IO.userError s!"{bad} mismatches")

end T

#eval T.check

/-! ## Part 2: hand-written programs with enums, `match`, loops and early exits -/

namespace T2
open Core

def i (n : Int) : Expr := .int .i32 n
def v (x : Nat) : Place := ⟨x, []⟩
/-- `x.a`, the first field. -/
def fld (x : Nat) : Place := ⟨x, [.field 0]⟩
def a1 (e : Expr) : Args := .cons e .nil
def a2 (e f : Expr) : Args := .cons e (.cons f .nil)
def a3 (e f g : Expr) : Args := .cons e (.cons f (.cons g .nil))
def seqs : List Expr → Expr
  | [] => .unit
  | [e] => e
  | e :: es => .seq e (seqs es)
def iT : Ty := .int .i32
def tS : Ty := .struct 0
/-- `Sid { a: e }` for a struct with one `i32` field. -/
def mkE (sid : Nat) (e : Expr) : Expr := .mkStruct sid [0] (a1 e)
def mk (sid : Nat) (n : Int) : Expr := mkE sid (i n)
def sS (n : Int) : Expr := mk 0 n
def add (a b : Expr) : Expr := .bin .add a b
def eqE (a b : Expr) : Expr := .bin .eq a b
def geE (a b : Expr) : Expr := .bin .ge a b
def gtE (a b : Expr) : Expr := .bin .gt a b
def cp (x : Nat) : Expr := .copy (v x)
def cf (x : Nat) : Expr := .copy (fld x)
def incr (x : Nat) : Expr := .assign (v x) (add (cp x) (i 1))
def ifE (c t : Expr) : Expr := .ite c t .unit
def brkE : Expr := .coerce .unit .brk
def contE : Expr := .coerce .unit .cont
def retE (e : Expr) : Expr := .coerce .unit (.ret e)
/-- `let j = 0; loop { if j >= k { break } j += 1; body }`, with `j` in slot `j`. -/
def forN (j : Nat) (k : Int) (body : Expr) : Expr :=
  .letE j iT (i 0) (.loop true (seqs [ifE (geE (cp j) (i k)) brkE, incr j, body]))
/-- `self.a` in a `Drop` impl. -/
def sa : Expr := cf 0

/- structs:
 0 S { a: i32 }  Drop prints a
 1 D { a: i32 }  Drop: if a is even { print(a + 10000); return } print(a)
 2 L { a: i32 }  Drop: let k = S{a+1000}; let j = 0;
                       loop { j += 1; let t = S{3000+j}; if j == 2 { return } print(j) }
 3 P { a: i32 }  Drop: print(a); if a % 7 == 0 { panic (1/0) }
 4 N { s: S, b: Box<S> }  no Drop
 5 Q { a: i32 }  Drop: random in part 3, none here
 6 R { a: i32 }  Drop: let k = S{7000}; return S{7001}   (ill-typed: returns a value)
 7 H { e: E }    no Drop
 8 M { a: i32 }  Drop: let e = Two(S{a+500}, S{a+600}); let j = 0;
                       loop { j += 1; if j == 1 { continue }
                              match e { Two(y, x) => { let w = S{a+700}; if a > 50 { return }
                                                       print(j); break }
                                        _ => break } }
                       print(a)
enums: 0 E = A(S) | B(i32) | C;  1 Two = Two(S, S) | Mix(i32, S) | Nil;
       2 List = Nil | Cons(S, Box<List>)
-/
def dImpl : Expr :=
  seqs [ifE (eqE (.bin .rem sa (i 2)) (i 0)) (seqs [.print (add sa (i 10000)), retE .unit]), .print sa]
def lImpl : Expr :=
  .letE 1 tS (mkE 0 (add sa (i 1000))) (.letE 2 iT (i 0) (.loop false (seqs [incr 2,
    .letE 3 tS (mkE 0 (add (i 3000) (cp 2)))
      (seqs [ifE (eqE (cp 2) (i 2)) (retE .unit), .print (cp 2)])])))
def pImpl : Expr :=
  seqs [.print sa, ifE (eqE (.bin .rem sa (i 7)) (i 0)) (.print (.bin .div (i 1) (i 0)))]
def rImpl : Expr := .letE 1 tS (sS 7000) (.coerce .unit (.ret (sS 7001)))
def mImpl : Expr :=
  .letE 1 (.enum 1) (.mkEnum 1 0 (a2 (mkE 0 (add sa (i 500))) (mkE 0 (add sa (i 600)))))
   (.letE 2 iT (i 0) (seqs [
     .loop true (seqs [incr 2, ifE (eqE (cp 2) (i 1)) contE,
       .matchE (v 1) (.cons 0 true [(1, 3), (0, 4)]
          (.letE 5 tS (mkE 0 (add sa (i 700)))
            (seqs [ifE (gtE sa (i 50)) (retE .unit), .print (cp 2), brkE]))
         (.wild brkE))]),
     .print sa]))

def structsWith (qImpl : Option Expr) : List StructDef := [
  ⟨[iT], some (.print sa)⟩, ⟨[iT], some dImpl⟩, ⟨[iT], some lImpl⟩, ⟨[iT], some pImpl⟩,
  ⟨[tS, .box tS], none⟩, ⟨[iT], qImpl⟩, ⟨[iT], some rImpl⟩, ⟨[.enum 0], none⟩,
  ⟨[iT], some mImpl⟩]
def enums : List (List (List Ty)) :=
  [[[tS], [iT], []], [[tS, tS], [iT, tS], []], [[], [tS, .box (.enum 2)]]]

-- fn 1 consume(s: S) { print(s.a + 10) }
def consume : FnDef := ⟨[tS], .unit, .print (add (cf 0) (i 10))⟩
-- fn 2 f2(a: S, b: S, k: i32) -> i32 {
--   let t = S{200}; if k > 0 { let u = S{201}; return k + a.a } consume(b); k }
def f2 : FnDef := ⟨[tS, tS, iT], iT,
  .letE 3 tS (sS 200) (seqs [
    ifE (gtE (cp 2) (i 0)) (.letE 4 tS (sS 201) (retE (add (cp 2) (cf 0)))),
    .call 1 (a1 (.move 1)), cp 2])⟩
-- fn 3 mkList(n: i32) -> List { if n == 0 { Nil } else { Cons(S{n}, Box::new(mkList(n-1))) } }
def mkList : FnDef := ⟨[iT], .enum 2,
  .ite (eqE (cp 0) (i 0)) (.mkEnum 2 0 .nil)
    (.mkEnum 2 1 (a2 (mkE 0 (cp 0)) (.boxNew (.call 3 (a1 (.bin .sub (cp 0) (i 1)))))))⟩
-- fn 4 walk(l: List) -> i32 { let mut cur = l; let mut sum = 0;
--   loop { match cur { Cons(s, rest) => { sum += s.a; if s.a == 2 { return sum } cur = *rest }
--                      Nil => break } }
--   sum }
def walk : FnDef := ⟨[.enum 2], iT,
  .letE 1 (.enum 2) (.move 0) (.letE 2 iT (i 0) (seqs [
    .loop true (.matchE (v 1) (.cons 1 true [(0, 3), (1, 4)]
        (seqs [.assign (v 2) (add (cp 2) (cf 3)),
               ifE (eqE (cf 3) (i 2)) (retE (cp 2)),
               .assign (v 1) (.unbox (.move 4))])
      (.cons 0 false [] brkE .nil))),
    cp 2]))⟩
-- fn 5 id(s: S) -> S { s }
def idf : FnDef := ⟨[tS], tS, .move 0⟩
-- fn 6 stray() { let s = S{60}; let p = P{63}; break }   (ill-typed)
def stray : FnDef := ⟨[], .unit, .letE 0 tS (sS 60) (.letE 1 (.struct 3) (mk 3 63) brkE)⟩
-- fn 7 g7(e: E, s: S) -> i32 { match e { A(t) => { if t.a > 3 { return t.a } t.a }, B(n) => n, C => { consume(s); return 0 } } }
def g7 : FnDef := ⟨[.enum 0, tS], iT,
  .matchE (v 0) (.cons 0 true [(0, 2)] (seqs [ifE (gtE (cf 2) (i 3)) (retE (cf 2)), cf 2])
    (.cons 1 false [(0, 2)] (cp 2)
    (.cons 2 false [] (seqs [.call 1 (a1 (.move 1)), retE (i 0)]) .nil)))⟩

def prog (main : Expr) : Program :=
  ⟨structsWith none, enums, [⟨[], .unit, main⟩, consume, f2, mkList, walk, idf, stray, g7], 0⟩

/-- break and continue out of nested lets, with conditional moves; break in round `kb`. -/
def t1 (kb : Int) : Program := prog <|
  .letE 0 tS (sS 1) (seqs [
    forN 1 3 (.letE 2 tS (mkE 0 (add (i 10) (cp 1))) (.letE 3 tS (mkE 0 (add (i 20) (cp 1)))
      (seqs [ifE (eqE (cp 1) (i 1)) (seqs [.call 1 (a1 (.move 2)), contE]),
             ifE (eqE (cp 1) (i kb)) (.letE 4 tS (sS 30) (seqs [.call 1 (a1 (.move 3)), brkE])),
             .print (cp 1)]))),
    .print (i 99)])
/-- Nested loops: the inner break and continue leave the outer loop's variables alone. -/
def t2 : Program := prog <|
  .letE 0 tS (sS 1) (forN 1 2 (.letE 2 tS (mkE 0 (add (i 10) (cp 1))) (seqs [
    forN 3 3 (.letE 4 tS (mkE 0 (add (i 100) (cp 3))) (seqs [
      ifE (eqE (cp 3) (i 2)) contE, ifE (eqE (cp 3) (i 3)) brkE, .print (cp 3)])),
    ifE (eqE (cp 1) (i 2)) (.letE 3 tS (sS 50) contE),
    .print (cp 1)])))
/-- return from nested scopes inside a loop, after conditional moves. -/
def t3 (c : Bool) : Program := prog <|
  .letE 0 tS (sS 1) (.letE 1 tS (sS 2) (seqs [
    ifE (.bool c) (.call 1 (a1 (.move 0))),
    .letE 2 iT (i 0) (.loop false (seqs [incr 2,
      .letE 3 tS (mkE 0 (add (i 10) (cp 2))) (seqs [
        .letE 4 tS (mkE 0 (add (i 20) (cp 2)))
          (ifE (eqE (cp 2) (i 2)) (seqs [.call 1 (a1 (.move 1)), retE .unit])),
        ifE (eqE (cp 2) (i 1)) (.call 1 (a1 (.move 3)))])]))]))
/-- return from a function with parameters, one of them moved on one path. -/
def t4 (k : Int) : Program := prog <|
  seqs [.print (.call 2 (a3 (sS 1) (sS 2) (i k))), .print (i 0)]
/-- Walk a list, returning out of an arm in a loop. -/
def t5 (n : Int) : Program := prog <| .print (.call 4 (a1 (.call 3 (a1 (i n)))))
/-- An arm that moves and breaks; the scrutinee's flag must be cleared. -/
def t6 (c : Bool) : Program := prog <|
  .letE 0 (.enum 0) (.mkEnum 0 0 (a1 (sS 5))) (seqs [
    .letE 1 iT (i 0) (.loop true (seqs [incr 1,
      .matchE (v 0)
        (.cons 0 true [(0, 2)] (.letE 3 tS (sS 6) (seqs [.print (cf 2), ifE (.bool c) brkE,
            .assign (v 0) (.mkEnum 0 1 (a1 (cp 1)))]))
        (.cons 1 false [(0, 2)] (seqs [ifE (gtE (cp 2) (i 1)) brkE,
            .assign (v 0) (.mkEnum 0 0 (a1 (sS 7)))])
        (.wild brkE)))])),
    .print (i 9)])
/-- Copied bindings, return out of the arm. -/
def t7 : Program := prog <|
  .letE 0 (.enum 0) (.mkEnum 0 1 (a1 (i 7))) (.letE 1 tS (sS 1) (seqs [
    .matchE (v 0) (.cons 1 false [(0, 2)] (.letE 3 tS (mkE 0 (cp 2)) (retE .unit)) (.wild .unit)),
    .print (i 99)]))
/-- Two bindings in either order: the last one bound is dropped first, on break or return. -/
def t8 (bs : Binds) (viaRet : Bool) : Program := prog <|
  .letE 0 (.enum 1) (.mkEnum 1 0 (a2 (sS 1) (sS 2))) (seqs [
    .loop true (.matchE (v 0) (.cons 0 true bs
      (seqs [.print (i 0), if viaRet then retE .unit else brkE]) (.wild brkE))),
    .print (i 9)])
/-- Drop impls that return early, from loops and arms, and one that returns a value. -/
def t9 : Program := prog <|
  .letE 0 (.struct 1) (mk 1 1) (.letE 1 (.struct 1) (mk 1 2) (.letE 2 (.struct 2) (mk 2 5)
    (.letE 3 (.struct 6) (mk 6 0) (.letE 4 (.struct 8) (mk 8 10) (.letE 5 (.struct 8) (mk 8 60)
      (.print (i 1)))))))
/-- A drop panics in the middle of a break. -/
def t10 (k : Int) : Program := prog <|
  .letE 0 tS (sS 1) (seqs [.loop true (.letE 1 (.struct 3) (mk 3 k) (.letE 2 tS (sS 2) brkE)),
    .print (i 3)])
/-- Deep values, so that drops run out of fuel in the middle of an exit. -/
def t11 : Program := prog <|
  .letE 0 (.struct 4) (.mkStruct 4 [1, 0] (a2 (.boxNew (sS 2)) (sS 1)))
   (.letE 1 (.box (.box (.box tS))) (.boxNew (.boxNew (.boxNew (sS 3)))) (seqs [
     .loop true (.letE 2 (.box (.box tS)) (.boxNew (.boxNew (sS 4)))
       (.letE 3 (.struct 2) (mk 2 1) (.letE 4 (.struct 8) (mk 8 2) brkE))),
     .print (i 5)]))
/-- break outside any loop (ill-typed): Core ends every scope, then is stuck, unless a
drop panics first. -/
def t12 (k : Int) : Program := prog <|
  .letE 0 (.struct 3) (mk 3 k) (.letE 1 tS (sS 1) brkE)
def t12b : Program := prog <| .letE 0 (.struct 3) (mk 3 14) (.call 6 .nil)
/-- An exit out of an argument (ill-typed): stuck in Core, unless a drop panics first. -/
def t13 (k : Int) : Program := prog <|
  .letE 0 tS (sS 1) (.call 1 (a1 (.letE 1 (.struct 3) (mk 3 k) (.coerce tS (.ret .unit)))))
/-- Exits that stand for values (`coerce`). -/
def t14 : Program := prog <|
  .letE 0 iT (i 0) (.loop true (seqs [incr 0,
    .letE 1 iT (.ite (gtE (cp 0) (i 2)) (.letE 2 tS (sS 40) (.coerce iT .brk)) (.bin .mul (cp 0) (i 10)))
      (seqs [.print (cp 1),
             .print (.ite (eqE (cp 0) (i 2)) (.coerce iT .cont) (add (cp 0) (i 100))),
             .letE 2 tS (sS 41) .unit])]))
/-- Moving out of boxes. -/
def t15 : Program := prog <|
  .letE 0 (.box tS) (.boxNew (sS 1)) (.letE 1 tS (.unbox (.move 0)) (seqs [
    .loop true (.letE 2 (.box (.box tS)) (.boxNew (.boxNew (sS 2)))
      (.letE 3 (.box tS) (.unbox (.move 2)) (.letE 4 tS (.unbox (.move 3)) brkE))),
    .print (cf 1)]))
/-- Exits out of a condition, an assigned value and a `let` initializer. -/
def t16 : Program := prog <|
  .letE 0 tS (sS 1) (.letE 1 tS (sS 2) (seqs [
    .letE 2 iT (i 0) (.loop true (seqs [incr 2,
      ifE (.ite (eqE (cp 2) (i 1)) (.coerce .bool .cont) (eqE (cp 2) (i 3))) brkE,
      .assign (v 1) (.ite (eqE (cp 2) (i 2)) (.letE 3 tS (sS 3) (.coerce tS .cont)) (sS 4)),
      .print (cp 2)])),
    .letE 2 tS (.ite (.bool true) (.coerce tS (.ret .unit)) (sS 5)) .unit]))
/-- A `match` on a field, without moving. -/
def t17 : Program := prog <|
  .letE 0 (.struct 7) (.mkStruct 7 [0] (a1 (.mkEnum 0 1 (a1 (i 4))))) (seqs [
    .matchE ⟨0, [.field 0]⟩ (.cons 1 false [(0, 1)] (.print (cp 1)) (.wild .unit)),
    .assign ⟨0, [.field 0]⟩ (.mkEnum 0 0 (a1 (sS 8))),
    .matchE ⟨0, [.field 0]⟩ (.cons 1 false [(0, 1)] (.print (cp 1)) (.wild (.print (i 0))))])
/-- Moving an integer variable (ill-typed, but Core runs it). -/
def t18 : Program := prog <|
  .letE 0 iT (i 5) (.letE 1 iT (.move 0) (seqs [.assign (v 0) (i 6), .print (cp 0), .print (cp 1)]))
/-- Variables declared again in every round, conditionally moved. -/
def t19 : Program := prog <|
  forN 0 4 (.letE 1 tS (mkE 0 (cp 0)) (seqs [
    ifE (eqE (.bin .rem (cp 0) (i 2)) (i 1)) (.call 1 (a1 (.move 1))),
    .letE 2 (.enum 0) (.mkEnum 0 0 (a1 (mkE 0 (add (i 10) (cp 0)))))
      (.matchE (v 2) (.cons 0 true [(0, 3)] (ifE (eqE (cp 0) (i 2)) (.call 1 (a1 (.move 3))))
        (.wild .unit)))]))
/-- A function with a `match` that returns from arms; parameters dropped on every path. -/
def t20 (e : Expr) : Program := prog <|
  .print (.call 7 (a2 e (sS 9)))
/-- A `while let` that breaks out of a nested arm after moving the scrutinee. -/
def t21 : Program := prog <|
  .letE 0 (.enum 2) (.call 3 (a1 (i 4))) (seqs [
    .loop true (.matchE (v 0)
      (.cons 1 true [(1, 1), (0, 2)] (.letE 3 tS (sS 77) (seqs [
          ifE (eqE (cf 2) (i 2)) (seqs [.assign (v 0) (.mkEnum 2 0 .nil), brkE]),
          .assign (v 0) (.unbox (.move 1))]))
      (.wild brkE))),
    .print (i 5)])

def progs : List (String × Program) :=
  [("t1_2", t1 2), ("t1_3", t1 3), ("t1_9", t1 9), ("t2", t2), ("t3t", t3 true), ("t3f", t3 false),
   ("t4_1", t4 1), ("t4_0", t4 0), ("t5_0", t5 0), ("t5_1", t5 1), ("t5_3", t5 3), ("t5_5", t5 5),
   ("t6t", t6 true), ("t6f", t6 false), ("t7", t7),
   ("t8a", t8 [(0, 1), (1, 2)] false), ("t8b", t8 [(1, 1), (0, 2)] false),
   ("t8c", t8 [(0, 1), (1, 2)] true), ("t8d", t8 [(1, 1), (0, 2)] true),
   ("t9", t9), ("t10_14", t10 14), ("t10_15", t10 15), ("t11", t11),
   ("t12_7", t12 7), ("t12_8", t12 8), ("t12b", t12b), ("t13_7", t13 7), ("t13_8", t13 8),
   ("t14", t14), ("t15", t15), ("t16", t16), ("t17", t17), ("t18", t18), ("t19", t19),
   ("t20a", t20 (.mkEnum 0 0 (a1 (sS 2)))), ("t20b", t20 (.mkEnum 0 0 (a1 (sS 5)))),
   ("t20c", t20 (.mkEnum 0 1 (a1 (i 3)))), ("t20d", t20 (.mkEnum 0 2 .nil)), ("t21", t21)]

def check : IO Unit := do
  let mut bad := 0
  for (name, P) in progs do
    let mut line := name ++ ":"
    for n in List.range 16 do
      let c := Core.run n P
      let d := Drops.run n (lowerDrops P)
      if c != .stuck && d != c then
        bad := bad + 1
        IO.println s!"MISMATCH {name} fuel {n}: core {T.showObs c} drops {T.showObs d}"
      if n == 15 then line := line ++ s!" {T.showObs c}"
      else if c == .stuck then line := line ++ s!" [stuck@{n}]"
    IO.println line
  IO.println s!"mismatches: {bad}"
  if bad > 0 then throw (IO.userError s!"{bad} mismatches")

end T2

#eval T2.check
