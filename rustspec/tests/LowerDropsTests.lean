import RustSpec.Impl.LowerDrops
/-!
Tests for `RustSpec.lowerDrops`: wherever the Core run is not stuck, the Drops run of the
lowered program must give the same observation, with the same fuel (0 to 15).
Run: `lake build RustSpec.Impl.LowerDrops && lake env lean tests/LowerDropsTests.lean`.
Any mismatch makes an `#eval` throw, so the command exits with a non-zero status.

Part 1 (`T`): the programs of milestone 1. Part 2 (`T2`): hand-written programs with
enums, `match`, loops and early exits out of nested scopes. Part 3 (`R`): random programs;
`R.big` is a larger run of them (see there).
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
-- fn 8 stray2(a: S, p: P) { let s = S{80}; break }   (ill-typed)
def stray2 : FnDef := ⟨[tS, .struct 3], .unit, .letE 2 tS (sS 80) brkE⟩
-- fn 7 g7(e: E, s: S) -> i32 { match e { A(t) => { if t.a > 3 { return t.a } t.a }, B(n) => n, C => { consume(s); return 0 } } }
def g7 : FnDef := ⟨[.enum 0, tS], iT,
  .matchE (v 0) (.cons 0 true [(0, 2)] (seqs [ifE (gtE (cf 2) (i 3)) (retE (cf 2)), cf 2])
    (.cons 1 false [(0, 2)] (cp 2)
    (.cons 2 false [] (seqs [.call 1 (a1 (.move 1)), retE (i 0)]) .nil)))⟩

def prog (main : Expr) : Program :=
  ⟨structsWith none, enums, [⟨[], .unit, main⟩, consume, f2, mkList, walk, idf, stray, g7, stray2], 0⟩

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
/-- Two bindings, the arm ends normally: the last one bound is dropped first. -/
def t8n (bs : Binds) : Program := prog <|
  .letE 0 (.enum 1) (.mkEnum 1 0 (a2 (sS 1) (sS 2))) (seqs [
    .matchE (v 0) (.cons 0 true bs (.print (i 0)) (.wild .unit)), .print (i 9)])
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
/-- The same in a function with parameters, which are dropped too. -/
def t12c (k : Int) : Program := prog <| .call 8 (a2 (sS 81) (mk 3 k))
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

/-- Exits through `!` and `-`, which do not stop them. -/
def t22 (c : Bool) : Program := prog <|
  .letE 0 tS (sS 1) (seqs [
    .letE 1 iT (i 0) (.loop true (seqs [incr 1,
      .letE 2 tS (mkE 0 (add (i 10) (cp 1)))
        (ifE (.un .not (.ite (eqE (cp 1) (i 1)) (.coerce .bool .cont) (eqE (cp 1) (i 2)))) brkE)])),
    .letE 1 iT (.un .neg (.ite (.bool c) (.coerce iT (.ret .unit)) (i 1))) (.print (cp 1))])

def progs : List (String × Program) :=
  [("t1_2", t1 2), ("t1_3", t1 3), ("t1_9", t1 9), ("t2", t2), ("t3t", t3 true), ("t3f", t3 false),
   ("t4_1", t4 1), ("t4_0", t4 0), ("t5_0", t5 0), ("t5_1", t5 1), ("t5_3", t5 3), ("t5_5", t5 5),
   ("t6t", t6 true), ("t6f", t6 false), ("t7", t7),
   ("t8a", t8 [(0, 1), (1, 2)] false), ("t8b", t8 [(1, 1), (0, 2)] false),
   ("t8c", t8 [(0, 1), (1, 2)] true), ("t8d", t8 [(1, 1), (0, 2)] true),
   ("t8e", t8n [(0, 1), (1, 2)]), ("t8f", t8n [(1, 1), (0, 2)]),
   ("t9", t9), ("t10_14", t10 14), ("t10_15", t10 15), ("t11", t11),
   ("t12_7", t12 7), ("t12_8", t12 8), ("t12b", t12b), ("t12c_14", t12c 14), ("t12c_8", t12c 8), ("t13_7", t13 7), ("t13_8", t13 8),
   ("t14", t14), ("t15", t15), ("t16", t16), ("t17", t17), ("t18", t18), ("t19", t19),
   ("t20a", t20 (.mkEnum 0 0 (a1 (sS 2)))), ("t20b", t20 (.mkEnum 0 0 (a1 (sS 5)))),
   ("t20c", t20 (.mkEnum 0 1 (a1 (i 3)))), ("t20d", t20 (.mkEnum 0 2 .nil)), ("t21", t21),
   ("t22t", t22 true), ("t22f", t22 false)]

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

/-! ## Part 3: random programs

The generator tracks which variables certainly hold a value, so that most programs are not
stuck in Core. Variables are numbered like the elaborator does (the next free slot), so
slots are used again by sibling scopes and in every round of a loop. Every loop counts its
rounds (0 to 3); a round that moved one of the variables that hold a value at the start of a
round assigns it again before `continue` and at the end. Exits (`break`, `continue`,
`return`) come in many places: as statements, in branches, and as values (`coerce`) in
conditions, `let` initializers, assigned values and printed values. With
`ill` percent, ill-typed code is mixed in: exits outside a loop or in arguments, moves of
variables that may already be moved, `coerce` of code that finishes.

The struct `Q` gets a random `Drop` impl, with exits of its own. -/

namespace R
open Core T2

instance : Inhabited Expr := ⟨.unit⟩
instance : Inhabited Args := ⟨.nil⟩
instance : Inhabited Arms := ⟨.nil⟩

/-- The kinds of variables: `i32`, the structs `S D L P N Q M`, `Box<S>`, and the enums. -/
inductive K | int | s | box | e | two | d | l | p | n | q | m
deriving DecidableEq, Inhabited, Repr

def K.ty : K → Ty
  | .int => iT | .s => tS | .box => .box tS | .e => .enum 0 | .two => .enum 1
  | .d => .struct 1 | .l => .struct 2 | .p => .struct 3 | .n => .struct 4 | .q => .struct 5
  | .m => .struct 8
/-- The structs with one field `a: i32`. -/
def K.sid? : K → Option Nat
  | .s => some 0 | .d => some 1 | .l => some 2 | .p => some 3 | .q => some 5 | .m => some 8
  | _ => none
def K.isEnum : K → Bool | .e | .two => true | _ => false

structure GS where
  seed : UInt64
  id : Nat := 1
  budget : Nat := 0
  /-- For each loop around this point: what certainly holds a value at each `break` so far. -/
  brks : List (Option (List Nat)) := []
  ill : Nat := 0
instance : Inhabited GS := ⟨{ seed := 1 }⟩

abbrev G := StateM GS

def next : G UInt64 := do
  let st ← get
  let x0 := st.seed
  let x1 := x0 ^^^ (x0 <<< 13)
  let x2 := x1 ^^^ (x1 >>> 7)
  let x3 := x2 ^^^ (x2 <<< 17)
  set { st with seed := x3 }
  pure x3
def rand (n : Nat) : G Nat := do
  let x ← next
  pure (if n == 0 then 0 else (x.toNat >>> 11) % n)
def chance (pct : Nat) : G Bool := do pure ((← rand 100) < pct)
def pick [Inhabited α] (xs : List α) : G α := do pure (xs[← rand xs.length]?.getD default)
def pickOp (xs : List BinOp) : G BinOp := do pure (xs[← rand xs.length]?.getD .add)
def freshId : G Int := do
  let st ← get
  set { st with id := st.id + 1 }
  pure st.id
def spend : G Bool := do
  let st ← get
  if st.budget == 0 then pure false
  else
    set { st with budget := st.budget - 1 }
    pure true
def nat (n : Nat) : G Int := do pure (Int.ofNat (← rand n))
partial def shuffle [Inhabited α] (xs : List α) : G (List α) := do
  match xs with
  | [] => pure []
  | _ =>
    let k ← rand xs.length
    pure (xs[k]! :: (← shuffle (xs.eraseIdx k)))

structure Ctx where
  vars : List (Nat × K)
  /-- Certainly hold a value. -/
  live : List Nat
  /-- May not be moved or assigned as a whole: `self`, loop counters. -/
  pinned : List Nat := []
  /-- In a loop: what holds a value at the start of every round. -/
  loop : Option (List Nat) := none
  /-- What `return` gives; `none` is `()`. -/
  ret : Option K := none
  /-- `return` is allowed: not inside an operand, argument or field initializer. -/
  retOk : Bool := true
  /-- Functions that can be called: index, parameters, result. -/
  fns : List (Nat × List K × Option K) := []
  kinds : List K
  /-- Loops around this point. -/
  depth : Nat := 0
  /-- Values around this point, within one expression. -/
  vdepth : Nat := 0
  /-- The counters of the loops around this point, innermost first. -/
  counters : List Nat := []

def Ctx.next (c : Ctx) : Nat := c.vars.length
/-- Inside an argument or field initializer: no exit may leave it. -/
def Ctx.barrier (c : Ctx) : Ctx := { c with loop := none, retOk := false }
def Ctx.canExit (c : Ctx) : Bool := c.loop.isSome || c.retOk
def Ctx.kindOf (c : Ctx) (x : Nat) : K := ((c.vars.find? (·.1 == x)).map (·.2)).getD .int
def Ctx.movable (c : Ctx) (k : K) : List Nat :=
  (c.vars.filter fun (x, k') => k' == k && c.live.contains x && !c.pinned.contains x).map (·.1)
def Ctx.liveOf (c : Ctx) (f : K → Bool) : List Nat :=
  (c.vars.filter fun (x, k) => f k && c.live.contains x).map (·.1)

/-- What certainly holds a value after one of two paths; `none` after an exit. -/
def join : Option (List Nat) → Option (List Nat) → Option (List Nat)
  | none, b => b
  | a, none => a
  | some a, some b => some (a.filter b.contains)

/-- A value made of literals. -/
def litVal (k : K) : G Expr := do
  match k with
  | .int => pure (i (← nat 6))
  | .box => pure (.boxNew (sS (← freshId)))
  | .e => match ← rand 3 with
    | 0 => pure (.mkEnum 0 0 (a1 (sS (← freshId))))
    | 1 => pure (.mkEnum 0 1 (a1 (i (← nat 5))))
    | _ => pure (.mkEnum 0 2 .nil)
  | .two => match ← rand 4 with
    | 0 | 1 => pure (.mkEnum 1 0 (a2 (sS (← freshId)) (sS (← freshId))))
    | 2 => pure (.mkEnum 1 1 (a2 (i (← nat 5)) (sS (← freshId))))
    | _ => pure (.mkEnum 1 2 .nil)
  | .n => if ← chance 50 then pure (.mkStruct 4 [0, 1] (a2 (sS (← freshId)) (.boxNew (sS (← freshId)))))
          else pure (.mkStruct 4 [1, 0] (a2 (.boxNew (sS (← freshId))) (sS (← freshId))))
  | k => pure (mk (k.sid?.getD 0) (← freshId))

partial def genInt (c : Ctx) : G Expr := do
  let ints := c.liveOf (· == .int)
  let sts := c.liveOf (·.sid?.isSome)
  let boxes := c.liveOf (· == .box)
  let ns := c.liveOf (· == .n)
  match ← rand 13 with
  | 0 | 1 | 2 => pure (i (← nat 6))
  | 3 | 4 | 5 => if ints.isEmpty then pure (i 1) else pure (cp (← pick ints))
  | 6 | 7 => if sts.isEmpty then pure (i 2) else pure (cf (← pick sts))
  | 8 => if boxes.isEmpty then pure (i 3) else pure (.copy ⟨← pick boxes, [.deref, .field 0]⟩)
  | 9 => if ns.isEmpty then pure (i 4) else
      pure (.copy ⟨← pick ns, ← pick [[.field 0, .field 0], [.field 1, .deref, .field 0]]⟩)
  | 10 => pure (.bin (← pickOp [.add, .sub, .mul]) (← genInt c) (i ((← nat 3) + 1)))
  | 11 => pure (.un .neg (← genInt c))
  | _ => if ← chance 4 then pure (add (i 2147483647) (← genInt c))
         else pure (.bin .rem (← genInt c) (i 3))

partial def genCond (c : Ctx) : G Expr := do
  if !c.counters.isEmpty && (← chance 50) then
    pure (.bin (← pickOp [.lt, .le, .eq, .ne, .gt, .ge]) (cp (← pick c.counters)) (i ((← nat 3) + 1)))
  else if ← chance 15 then pure (.bool (← chance 50))
  else if ← chance 10 then pure (.un .not (← genCond c))
  else pure (.bin (← pickOp [.lt, .le, .eq, .ne, .gt, .ge]) (.bin .rem (← genInt c) (i 3)) (i (← nat 3)))

mutual
/-- `return` with a value of the function's result type. -/
partial def genRet (c : Ctx) : G Expr := do
  match c.ret with
  | none =>
    -- ill-typed: a value that needs dropping where `()` is expected
    if (← get).ill > 0 && (← chance (← get).ill) then pure (.ret (sS (← freshId)))
    else pure (.ret .unit)
  | some k => do
    let (e, _) ← genVal c k
    pure (.ret e)

/-- An exit that is allowed here (`c.canExit`). `continue` first assigns again what the next
round needs. -/
partial def genExit (c : Ctx) : G Expr := do
  match c.loop with
  | some L =>
    match ← rand (if c.retOk then 3 else 2) with
    | 0 =>
      modify fun st => { st with brks := match st.brks with
        | b :: bs => join b (some c.live) :: bs
        | [] => [] }
      pure .brk
    | 1 =>
      let rs ← (L.filter (!c.live.contains ·)).mapM fun x => do
        pure (Expr.assign (v x) (← litVal (c.kindOf x)))
      pure (seqs (rs ++ [.cont]))
    | _ => genRet c
  | none => genRet c

partial def genArgs (c : Ctx) (exitPct : Nat) : List K → G (Args × List Nat)
  | [] => pure (.nil, c.live)
  | k :: ks => do
    let (e, l) ← genVal (if ← chance exitPct then c else c.barrier) k
    let (rest, l') ← genArgs { c with live := l } exitPct ks
    pure (.cons e rest, l')

/-- A constructor with generated parts. -/
partial def genCons (c : Ctx) (k : K) : G (Expr × List Nat) := do
  match k with
  | .int => pure (← genInt c, c.live)
  | .box => do let (e, l) ← genVal c .s; pure (.boxNew e, l)
  | .e => match ← rand 3 with
    | 0 => do let (e, l) ← genVal c.barrier .s; pure (.mkEnum 0 0 (a1 e), l)
    | 1 => pure (.mkEnum 0 1 (a1 (← genInt c)), c.live)
    | _ => pure (.mkEnum 0 2 .nil, c.live)
  | .two => match ← rand 4 with
    | 0 | 1 => do let (args, l) ← genArgs c 0 [.s, .s]; pure (.mkEnum 1 0 args, l)
    | 2 => do let (args, l) ← genArgs c 0 [.int, .s]; pure (.mkEnum 1 1 args, l)
    | _ => pure (.mkEnum 1 2 .nil, c.live)
  | .n => if ← chance 50 then do let (args, l) ← genArgs c 0 [.s, .box]; pure (.mkStruct 4 [0, 1] args, l)
          else do let (args, l) ← genArgs c 0 [.box, .s]; pure (.mkStruct 4 [1, 0] args, l)
  | k => pure (mk (k.sid?.getD 0) (← freshId), c.live)

/-- A value of kind `k`, and what certainly holds a value afterwards. -/
partial def genVal (c0 : Ctx) (k : K) : G (Expr × List Nat) := do
  let c := { c0 with vdepth := c0.vdepth + 1 }
  let r ← rand 40
  let mv := c.movable k
  if c.vdepth > 4 then
    if r < 16 && !mv.isEmpty then do
      let x ← pick mv
      pure (.move x, c.live.erase x)
    else pure (← litVal k, c.live)
  else if r < 4 && c.canExit then do
    let cond ← genCond c
    let ex ← genExit c
    let (e, l) ← genVal c k
    pure (.ite cond (.coerce k.ty ex) e, l)
  else if r < 14 && !mv.isEmpty then do
    let x ← pick mv
    pure (.move x, c.live.erase x)
  else if r < 17 && k == .s && !(c.movable .box).isEmpty then do
    let b ← pick (c.movable .box)
    pure (.unbox (.move b), c.live.erase b)
  else if r < 21 && (c.fns.any fun (_, _, rk) => rk == some k) then do
    let (f, ps, _) ← pick (c.fns.filter fun (_, _, rk) => rk == some k)
    let (args, l) ← genArgs c (← get).ill ps
    pure (.call f args, l)
  else if r < (if c.canExit then 23 else 22) && (← spend) then do
    let (e, l) ← genBlock c (some k)
    pure (e, l.getD c.live)
  else if r < 25 && (← spend) then do
    let cond ← genCond c
    let (a, la) ← genVal c k
    let (b, lb) ← genVal c k
    pure (.ite cond a b, la.filter lb.contains)
  else genCons c k

/-- `p = e` for a place inside a variable. The value may not move that variable. -/
partial def genPathAssign (c : Ctx) : G (Expr × Option (List Nat)) := do
  let cands := c.vars.filter fun (x, k) => c.live.contains x && (k.sid?.isSome || k == .box || k == .n)
  if cands.isEmpty then pure (.unit, some c.live) else
  let (x, k) ← pick cands
  let c' := { c with pinned := x :: c.pinned }
  match k with
  | .box =>
    if ← chance 50 then do
      let (e, l) ← genVal c' .s
      pure (.assign ⟨x, [.deref]⟩ e, some l)
    else pure (.assign ⟨x, [.deref, .field 0]⟩ (← genInt c), some c.live)
  | .n => match ← rand 3 with
    | 0 => do let (e, l) ← genVal c' .s; pure (.assign ⟨x, [.field 0]⟩ e, some l)
    | 1 => do let (e, l) ← genVal c' .box; pure (.assign ⟨x, [.field 1]⟩ e, some l)
    | _ => pure (.assign ⟨x, [.field 1, .deref, .field 0]⟩ (← genInt c), some c.live)
  | _ => pure (.assign ⟨x, [.field 0]⟩ (← genInt c), some c.live)

/-- `let j = 0; loop { if j >= n { break } j += 1; body; <assign again> }`. -/
partial def genLoop (c : Ctx) : G (Expr × Option (List Nat)) := do
  let j := c.next
  let n ← if ← chance 10 then pure 0 else do pure ((← nat 3) + 1)
  let c1 := { c with vars := (j, .int) :: c.vars, live := j :: c.live, pinned := j :: c.pinned,
                     depth := c.depth + 1, counters := j :: c.counters }
  let L := c1.live
  modify fun st => { st with brks := none :: st.brks }
  let (body, lb) ← genBlock { c1 with loop := some L } none
  let st ← get
  let bl := st.brks.headD none
  set { st with brks := st.brks.tail }
  let repairs ← match lb with
    | none => pure []
    | some lb => (L.filter (!lb.contains ·)).mapM fun x => do
        pure (Expr.assign (v x) (← litVal (c1.kindOf x)))
  let lp := Expr.loop true (seqs ([ifE (geE (cp j) (i n)) brkE, incr j, body] ++ repairs))
  let after := ((join (some L) bl).getD L).filter c.live.contains
  pure (.letE j iT (i 0) lp, some after)

/-- The arms for the variants `ks` (fields of variant `k`: `variants[k]`), then a `_` arm
if `wild`. -/
partial def genArms (c : Ctx) (x : Nat) (movable : Bool) (variants : List (List K)) :
    List Nat → Bool → G (Arms × Option (List Nat))
  | [], wild => do
    if wild then
      let (b, l) ← genBlock c none
      pure (.wild b, l)
    else pure (.nil, none)
  | k :: ks, wild => do
    let fks := variants[k]?.getD []
    let moves ← if movable && fks.any (· != .int) then chance 70 else
      if movable then chance 5 else pure false
    let bound ← (List.range fks.length).filterM fun f => do
      if moves then (if fks[f]! != .int then pure true else chance 50)
      else (if fks[f]! == .int then chance 60 else pure false)
    let bound ← shuffle bound
    let base := c.next
    let bs : Binds := bound.zip ((List.range bound.length).map (base + ·))
    let c' := { c with vars := bs.reverse.map (fun (f, y) => (y, fks[f]!)) ++ c.vars,
                       live := bs.map (·.2) ++ (if moves then c.live.erase x else c.live) }
    let (body, lb) ← genBlock c' none
    let lb' := lb.map (·.filter fun y => !bs.any (·.2 == y))
    let (rest, lr) ← genArms c x movable variants ks wild
    pure (.cons k moves bs body rest, join lb' lr)

partial def genMatch (c : Ctx) : G (Expr × Option (List Nat)) := do
  let cands := c.vars.filter fun (x, k) => k.isEnum && c.live.contains x
  if cands.isEmpty then pure (.print (← genInt c), some c.live) else
  let (x, k) ← pick cands
  let variants : List (List K) := if k == .e then [[.s], [.int], []] else [[.s, .s], [.int, .s], []]
  let order ← shuffle [0, 1, 2]
  let chosen := order.take (← rand 4)
  let wild := chosen.length < 3 || (← chance 20)
  let (arms, l) ← genArms c x (!c.pinned.contains x) variants chosen wild
  pure (.matchE (v x) arms, l)

/-- Ill-typed code that Core may still run. -/
partial def genIll (c : Ctx) : G (Expr × Option (List Nat)) := do
  match ← rand 4 with
  | 0 => pure (if ← chance 50 then .brk else .cont, none)
  | 1 =>
    let cands := c.vars.filter fun (x, k) => k != .int && !c.pinned.contains x
    if cands.isEmpty then pure (.unit, some c.live) else
    let (x, _) ← pick cands
    pure (.move x, some (c.live.erase x))
  | 2 =>
    if c.fns.isEmpty then pure (.unit, some c.live) else
    let (f, ps, _) ← pick c.fns
    let (args, l) ← genArgs c 60 ps
    pure (.call f args, some l)
  | _ => pure (.coerce .unit (.print (← genInt c)), some c.live)

/-- A statement, and what certainly holds a value afterwards (`none`: it never finishes). -/
partial def genStmt (c : Ctx) : G (Expr × Option (List Nat)) := do
  let r ← rand 100
  if r < 8 then do
    if c.canExit && (← chance 10) then
      let e := Expr.ite (← genCond c) (.coerce iT (← genExit c)) (← genInt c)
      pure (.print (if ← chance 50 then .un .neg e else e), some c.live)
    else pure (.print (← genInt c), some c.live)
  else if r < 16 then do
    let (e, l) ← genVal c (← pick c.kinds)
    pure (e, some l)
  else if r < 22 && !c.fns.isEmpty then do
    let (f, ps, _) ← pick c.fns
    let (args, l) ← genArgs c (← get).ill ps
    pure (.call f args, some l)
  else if r < 30 then do
    let cands := c.vars.filter fun (x, _) => !c.pinned.contains x
    if cands.isEmpty then pure (.print (← genInt c), some c.live) else
    let (x, k) ← pick cands
    let (e, l) ← genVal c k
    pure (.assign (v x) e, some (x :: l.erase x))
  else if r < 36 then genPathAssign c
  else if r < 48 then do
    let cond ← if c.canExit && (← chance 8) then do
        let e := Expr.ite (← genCond c) (.coerce .bool (← genExit c)) (← genCond c)
        pure (if ← chance 50 then .un .not e else e)
      else genCond c
    let (t, lt) ← genBlock c none
    let (e, le) ← genBlock c none
    pure (.ite cond t e, join lt le)
  else if r < 52 then genBlock c none
  else if r < 62 && c.depth < 2 then genLoop c
  else if r < 74 then genMatch c
  else if r < 90 && c.canExit then do
    let cond ← genCond c
    let (b, lb) ← genBlock c none
    let ex ← genExit { c with live := lb.getD c.live }
    pure (.ite cond (.seq b ex) .unit, some c.live)
  else if r < 93 && c.canExit then do pure (← genExit c, none)
  else if r < 96 && (← get).ill > 0 then genIll c
  else pure (.print (← genInt c), some c.live)

/-- A block of statements, ending with a value of kind `fin` (or `()`). -/
partial def genBlock (c : Ctx) (fin : Option K) : G (Expr × Option (List Nat)) := do
  if !(← spend) || (← chance 12) then
    match fin with
    | none => pure (.unit, some c.live)
    | some k => do let (e, l) ← genVal c k; pure (e, some l)
  else if ← chance 35 then do
    let k ← pick c.kinds
    let (init, l1) ← genVal c k
    let x := c.next
    let (body, l2) ← genBlock { c with vars := (x, k) :: c.vars, live := x :: l1 } fin
    pure (.letE x k.ty init body, l2.map (·.filter (· != x)))
  else do
    let (s, l1) ← genStmt c
    match l1 with
    | none => pure (s, none)
    | some l1 =>
      let (rest, l2) ← genBlock { c with live := l1 } fin
      pure (.seq s rest, l2)
end

def allKinds : List K := [.int, .int, .s, .s, .s, .box, .e, .e, .two, .two, .d, .l, .p, .n, .q, .m]

def genFn (fns : List (Nat × List K × Option K)) : G (FnDef × List K × Option K) := do
  let np ← rand 4
  let ps ← (List.range np).mapM fun _ => pick [K.int, .s, .s, .e, .box, .two, .d, .p]
  let rk ← pick [none, some K.int, some .s, some .e]
  let c : Ctx := { vars := (List.range np).reverse.map (fun x => (x, ps[x]!)),
                   live := List.range np, ret := rk, fns, kinds := allKinds }
  modify fun st => { st with budget := 25 }
  let (body, _) ← genBlock c rk
  pure (⟨ps.map K.ty, (rk.map K.ty).getD .unit, body⟩, ps, rk)

def litArgs : List K → G Args
  | [] => pure .nil
  | k :: ks => do pure (.cons (← litVal k) (← litArgs ks))

/-- A random program: `Q`'s `Drop` impl, up to 3 helper functions (each calls only the ones
before it), and `main`, which first calls each helper once, then often runs a loop, then a
block. -/
def genProg (seed : UInt64) (ill : Nat) : Program :=
  let act : G Program := do
    modify fun st => { st with budget := 12 }
    let qc : Ctx := { vars := [(0, .q)], live := [0], pinned := [0],
                      kinds := [.int, .s, .s, .e, .box, .two, .d, .p] }
    let (qImpl, _) ← genBlock qc none
    let nh ← rand 4
    let mut fns : List (Nat × List K × Option K) := []
    let mut defs : List FnDef := []
    for idx in List.range nh do
      let (d, ps, rk) ← genFn fns
      defs := defs ++ [d]
      fns := fns ++ [(idx + 1, ps, rk)]
    let calls ← fns.mapM fun (f, ps, _) => do pure (Expr.call f (← litArgs ps))
    modify fun st => { st with budget := 45 }
    let mc : Ctx := { vars := [], live := [], fns, kinds := allKinds }
    let (pre, _) ← if ← chance 50 then genLoop mc else pure (.unit, some [])
    let (mainBody, _) ← genBlock mc none
    pure ⟨structsWith (some qImpl), enums, ⟨[], .unit, seqs (calls ++ [pre, mainBody])⟩ :: defs, 0⟩
  (act.run { seed := seed * 2654435761 + 12345, ill }).1

/-! ### A lowering that forgets the drops before exits

Only used to measure how many random programs would notice. -/
partial def strip : Drops.Expr → Drops.Expr
  | .seq _ .brk => .brk
  | .seq _ .cont => .cont
  | .ret (.after e _) => .ret (strip e)
  | .ret (.seq (.discard (.after e _)) m) => .ret (.seq (.discard (strip e)) m)
  | .un op e => .un op (strip e)
  | .bin op a b => .bin op (strip a) (strip b)
  | .mkStruct sid order args => .mkStruct sid order (stripArgs args)
  | .mkEnum eid k args => .mkEnum eid k (stripArgs args)
  | .boxNew e => .boxNew (strip e)
  | .unbox e => .unbox (strip e)
  | .call f args => .call f (stripArgs args)
  | .ite c t e => .ite (strip c) (strip t) (strip e)
  | .letE x a b => .letE x (strip a) (strip b)
  | .seq a b => .seq (strip a) (strip b)
  | .after e c => .after (strip e) (strip c)
  | .store p e => .store p (strip e)
  | .discard e => .discard (strip e)
  | .ifFlag x e => .ifFlag x (strip e)
  | .print e => .print (strip e)
  | .matchE p arms => .matchE p (stripArms arms)
  | .loop b => .loop (strip b)
  | .ret e => .ret (strip e)
  | e => e
where
  stripArgs : Drops.Args → Drops.Args
    | .nil => .nil
    | .cons e r => .cons (strip e) (stripArgs r)
  stripArms : Drops.Arms → Drops.Arms
    | .nil => .nil
    | .wild b => .wild (strip b)
    | .cons k m bs b r => .cons k m bs (strip b) (stripArms r)

def stripProg (D : Drops.Program) : Drops.Program :=
  { D with dropImpls := D.dropImpls.map (·.map fun d => { d with body := strip d.body }),
           fns := D.fns.map fun d => { d with body := strip d.body } }

structure Stats where
  progs : Nat := 0
  /-- (program, fuel) pairs where Core is not stuck: these are compared. -/
  runs : Nat := 0
  /-- Of those: finished, panicked, ran out of fuel. -/
  runsDone : Nat := 0
  runsPanic : Nat := 0
  runsTimeout : Nat := 0
  done15 : Nat := 0
  panic15 : Nat := 0
  timeout15 : Nat := 0
  stuck15 : Nat := 0
  /-- Programs where forgetting the drops before exits changes the result. -/
  exitSensitive : Nat := 0
  bad : Nat := 0

def run (seeds : List Nat) (ill : Nat) (verbose : Bool := false) : IO Stats := do
  let mut st : Stats := {}
  for seed in seeds do
    let P := genProg seed.toUInt64 ill
    let D := lowerDrops P
    let S := stripProg D
    let mut sensitive := false
    for n in List.range 16 do
      let c := Core.run n P
      if c != .stuck then
        st := { st with runs := st.runs + 1 }
        match c with
        | .done _ => st := { st with runsDone := st.runsDone + 1 }
        | .panic _ => st := { st with runsPanic := st.runsPanic + 1 }
        | _ => st := { st with runsTimeout := st.runsTimeout + 1 }
        let d := Drops.run n D
        if d != c then
          st := { st with bad := st.bad + 1 }
          IO.println s!"MISMATCH seed {seed} ill {ill} fuel {n}: core {T.showObs c} drops {T.showObs d}"
          if verbose then IO.println (repr P).pretty
        if Drops.run n S != c then sensitive := true
      if n == 15 then
        match c with
        | .done _ => st := { st with done15 := st.done15 + 1 }
        | .panic _ => st := { st with panic15 := st.panic15 + 1 }
        | .timeout _ => st := { st with timeout15 := st.timeout15 + 1 }
        | .stuck => st := { st with stuck15 := st.stuck15 + 1 }
    st := { st with progs := st.progs + 1, exitSensitive := st.exitSensitive + (if sensitive then 1 else 0) }
  pure st

def report (name : String) (st : Stats) : IO Unit := do
  IO.println s!"{name}: {st.progs} programs; at fuel 15: {st.done15} done, {st.panic15} panic, \
    {st.timeout15} timeout, {st.stuck15} stuck; {st.runs} (program, fuel) runs compared \
    ({st.runsDone} done, {st.runsPanic} panic, {st.runsTimeout} timeout); \
    {st.exitSensitive} programs notice missing exit drops; mismatches: {st.bad}"

end R

/-- The large run (8,000 programs, about 5 minutes), not run by default:
`(cat tests/LowerDropsTests.lean; echo '#eval R.big') > $TMPDIR/big.lean && lake env lean $TMPDIR/big.lean` -/
def R.big : IO Unit := do
  let a ← R.run ((List.range 5000).map (· + 7000000)) 0
  R.report "random, well-scoped (seeds 7000000..7004999)" a
  let b ← R.run ((List.range 2000).map (· + 9000000)) 5
  R.report "random, 5% ill-typed (seeds 9000000..9001999)" b
  let c ← R.run ((List.range 1000).map (· + 11000000)) 25
  R.report "random, 25% ill-typed (seeds 11000000..11000999)" c
  let bad := a.bad + b.bad + c.bad
  if bad > 0 then throw (IO.userError s!"{bad} mismatches")

/- Fails on a mismatch, and also when the random programs stop testing much: when more than
a tenth of the well-scoped ones are stuck in Core at fuel 15, or fewer than two fifths would
notice a lowering that forgets the drops before exits. -/
#eval show IO Unit from do
  let a ← R.run (List.range 400) 0
  R.report "random, well-scoped" a
  let b ← R.run ((List.range 200).map (· + 100000)) 5
  R.report "random, 5% ill-typed" b
  if a.bad + b.bad > 0 then throw (IO.userError s!"{a.bad + b.bad} mismatches")
  if a.stuck15 * 10 > a.progs then throw (IO.userError "too many random programs are stuck")
  if a.exitSensitive * 5 < a.progs * 2 then throw (IO.userError "too few random programs leave scopes early")
