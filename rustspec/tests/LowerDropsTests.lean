import RustSpec.Impl.LowerDrops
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
