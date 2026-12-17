import RustSpec
/-!
# W8: hand translations of docs/spec-review/rs/*.rs into Core, run with `Core.run`

Each program is translated by following the rules of `Spec/Elab.lean` by hand:
slots are numbered as `ElabB.letS` numbers them, `e;` becomes `.seq`, a block
without a tail ends in `.unit`, and so on. The expected rustc output (from
`run-rustc.sh`) is in the comment, so `#guard` checks that the spec agrees.

Run with: `lake env lean docs/spec-review/Eval.lean`
-/
open RustSpec RustSpec.Core

namespace W8

/-! ## Helpers -/

def i (n : Int) : Expr := .int .i32 n
def lit (t : IntTy) (n : Int) : Expr := .int t n
def v (x : Nat) : Expr := .copy ⟨x, []⟩
def at' (x : Nat) (ps : List Proj) : Expr := .copy ⟨x, ps⟩
def f (k : Nat) : Proj := .field k
def args : List Expr → Args
  | [] => .nil
  | e :: es => .cons e (args es)
def call (fn : Nat) (es : List Expr) : Expr := .call fn (args es)
def mk (sid : Nat) (order : List Nat) (es : List Expr) : Expr := .mkStruct sid order (args es)
/-- `e; rest` -/
def st (e rest : Expr) : Expr := .seq e rest
def pr (e : Expr) : Expr := .print e
/-- statements `s1; s2; ...;` ending a block without a tail -/
def stmts : List Expr → Expr
  | [] => .unit
  | e :: es => .seq e (stmts es)

/-- `struct D { id: i32 }` with `impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }` -/
def structD : StructDef := ⟨[.int .i32], some (stmts [pr (at' 0 [f 0])])⟩
def D (sid : Nat := 0) : Ty := .struct sid
def mkD (n : Int) : Expr := mk 0 [0] [i n]
/-- `fn consume(d: T) { println!("{}", 100); }` -/
def consume (T : Ty) : FnDef := ⟨[T], .unit, stmts [pr (i 100)]⟩

def evText : Event → String
  | .int n => toString n | .bool b => toString b
/-- What a run shows, oldest event first, in the format of `run-rustc.sh`. -/
def showObs : Obs → String
  | .done tr => "exit 0   out: " ++ " ".intercalate ((tr.reverse.map evText))
  | .panic tr => "exit 134 out: " ++ " ".intercalate ((tr.reverse.map evText))
  | .timeout tr => "TIMEOUT  out: " ++ " ".intercalate ((tr.reverse.map evText))
  | .stuck => "STUCK"
def runP (P : Program) : String := showObs (Core.run 1000 P)
def prog (structs : List StructDef) (fns : List FnDef) (main : Nat) : Program := ⟨structs, [], fns, main⟩
def mainOnly (structs : List StructDef) (body : Expr) : Program := prog structs [⟨[], .unit, body⟩] 0

/-! ## Evaluation order -/

-- e01: let mut x = 1; let y = x + { x = 5; x }; println!(y); println!(x);   rustc: 6 5
def e01 := mainOnly [] <| .letE 0 (.int .i32) (i 1) <|
  .letE 1 (.int .i32) (.bin .add (v 0) (st (.assign ⟨0, []⟩ (i 5)) (v 0))) <|
  stmts [pr (v 1), pr (v 0)]
#guard runP e01 = "exit 0   out: 6 5"

-- e02: let mut x = 1; let y = x < { x = 0; x }; println!(y);   rustc: false
def e02 := mainOnly [] <| .letE 0 (.int .i32) (i 1) <|
  .letE 1 .bool (.bin .lt (v 0) (st (.assign ⟨0, []⟩ (i 0)) (v 0))) <| stmts [pr (v 1)]
#guard runP e02 = "exit 0   out: false"

-- e03: f(x, { x = 5; x }) with f(a, b) = a * 10 + b   rustc: 15
def e03 := prog [] [⟨[.int .i32, .int .i32], .int .i32, .bin .add (.bin .mul (v 0) (i 10)) (v 1)⟩,
  ⟨[], .unit, .letE 0 (.int .i32) (i 1) <| stmts [pr (call 0 [v 0, st (.assign ⟨0, []⟩ (i 5)) (v 0)])]⟩] 1
#guard runP e03 = "exit 0   out: 15"

-- e04: struct S { a, b }; S { b: x, a: { x = 5; x } }; S { b: {print 1; 1}, a: {print 2; 2} }
--      rustc: 5 1 1 2 2
def e04 := mainOnly [⟨[.int .i32, .int .i32], none⟩] <| .letE 0 (.int .i32) (i 1) <|
  .letE 1 (.struct 0) (mk 0 [1, 0] [v 0, st (.assign ⟨0, []⟩ (i 5)) (v 0)]) <|
  st (pr (at' 1 [f 0])) <| st (pr (at' 1 [f 1])) <|
  .letE 2 (.struct 0) (mk 0 [1, 0] [st (pr (i 1)) (i 1), st (pr (i 2)) (i 2)]) <|
  stmts [pr (at' 2 [f 0])]
#guard runP e04 = "exit 0   out: 5 1 1 2 2"

-- e05: let mut s = S { a: 0, d: D{1} }; s.a = { s = S { a: 10, d: D{2} }; 100 };
--      println!(s.a); println!(s.d.id);   rustc: 1 100 2 2
def e05 := mainOnly [structD, ⟨[.int .i32, D], none⟩] <|
  .letE 0 (.struct 1) (mk 1 [0, 1] [i 0, mkD 1]) <|
  stmts [.assign ⟨0, [f 0]⟩ (st (.assign ⟨0, []⟩ (mk 1 [0, 1] [i 10, mkD 2])) (i 100)),
         pr (at' 0 [f 0]), pr (at' 0 [f 1, f 0])]
#guard runP e05 = "exit 0   out: 1 100 2 2"

-- e06: let mut b = Box::new(1); *b = { b = Box::new(2); 3 }; println!(*b);   rustc: 3
def e06 := mainOnly [] <| .letE 0 (.box (.int .i32)) (.boxNew (i 1)) <|
  stmts [.assign ⟨0, [.deref]⟩ (st (.assign ⟨0, []⟩ (.boxNew (i 2))) (i 3)), pr (at' 0 [.deref])]
#guard runP e06 = "exit 0   out: 3"

-- e07: same with D: *b = { b = Box::new(D{2}); D{3} }; println!(b.id);   rustc: 1 2 3 3
def e07 := mainOnly [structD] <| .letE 0 (.box D) (.boxNew (mkD 1)) <|
  stmts [.assign ⟨0, [.deref]⟩ (st (.assign ⟨0, []⟩ (.boxNew (mkD 2))) (mkD 3)),
         pr (at' 0 [.deref, f 0])]
#guard runP e07 = "exit 0   out: 1 2 3 3"

/-! ## Drop order -/

-- e08: let x = D{1}; let y = D{2}; let x = D{3}; println!(0);   rustc: 0 3 2 1
def e08 := mainOnly [structD] <| .letE 0 D (mkD 1) <| .letE 1 D (mkD 2) <| .letE 2 D (mkD 3) <|
  stmts [pr (i 0)]
#guard runP e08 = "exit 0   out: 0 3 2 1"

-- e09: fn f(a: D, b: D, c: D) { let x = D{4}; println!(0); } f(D{1}, D{2}, D{3}); println!(9);
--      rustc: 0 4 3 2 1 9
def e09 := prog [structD] [⟨[D, D, D], .unit, .letE 3 D (mkD 4) (stmts [pr (i 0)])⟩,
  ⟨[], .unit, stmts [call 0 [mkD 1, mkD 2, mkD 3], pr (i 9)]⟩] 1
#guard runP e09 = "exit 0   out: 0 4 3 2 1 9"

-- e10: fn f(x: D) { let x = D{2}; println!(0); } f(D{1});   rustc: 0 2 1
def e10 := prog [structD] [⟨[D], .unit, .letE 1 D (mkD 2) (stmts [pr (i 0)])⟩,
  ⟨[], .unit, stmts [call 0 [mkD 1]]⟩] 1
#guard runP e10 = "exit 0   out: 0 2 1"

-- e11: struct P { a: D, b: D, c: D } with Drop printing 0;
--      let p = P { c: D{3}, a: D{1}, b: D{2} }; println!(9);   rustc: 9 0 1 2 3
def e11 := mainOnly [structD, ⟨[D, D, D], some (stmts [pr (i 0)])⟩] <|
  .letE 0 (.struct 1) (mk 1 [2, 0, 1] [mkD 3, mkD 1, mkD 2]) <| stmts [pr (i 9)]
#guard runP e11 = "exit 0   out: 9 0 1 2 3"

-- e12: block and statement results   rustc: 1 2 0 3 5 6 7 8 10 4
def e12 := prog [structD] [⟨[.int .i32], D, mk 0 [0] [v 0]⟩, ⟨[], .unit,
  st (.letE 0 D (mkD 1) (mkD 2)) <| st (pr (i 0)) <|
  .letE 0 D (.letE 0 D (mkD 3) (mkD 4)) <|
  stmts [pr (i 5), call 0 [i 6], pr (i 7), .ite (.bool true) (mkD 8) (mkD 9), pr (i 10)]⟩] 1
#guard runP e12 = "exit 0   out: 1 2 0 3 5 6 7 8 10 4"

-- e13: let x = D{1}; let y = D{2}; x; println!(0);   rustc: 1 0 2
def e13 := mainOnly [structD] <| .letE 0 D (mkD 1) <| .letE 1 D (mkD 2) <|
  stmts [.move 0, pr (i 0)]
#guard runP e13 = "exit 0   out: 1 0 2"

-- e14: let mut x = D{1}; x = { println!(0); D{2} }; println!(3);   rustc: 0 1 3 2
def e14 := mainOnly [structD] <| .letE 0 D (mkD 1) <|
  stmts [.assign ⟨0, []⟩ (st (pr (i 0)) (mkD 2)), pr (i 3)]
#guard runP e14 = "exit 0   out: 0 1 3 2"

-- e15: let mut x = D{1}; consume(x); x = D{2}; println!(0);   rustc: 100 1 0 2
def e15 := prog [structD] [consume D, ⟨[], .unit, .letE 0 D (mkD 1) <|
  stmts [call 0 [.move 0], .assign ⟨0, []⟩ (mkD 2), pr (i 0)]⟩] 1
#guard runP e15 = "exit 0   out: 100 1 0 2"

-- e16: conditional move, then reassignment: t(true); println!(55); t(false);
--      rustc: 100 1 0 2 55 1 0 2
def e16 := prog [structD] [consume D,
  ⟨[.bool], .unit, .letE 1 D (mkD 1) <|
    stmts [.ite (v 0) (stmts [call 0 [.move 1]]) .unit, .assign ⟨1, []⟩ (mkD 2), pr (i 0)]⟩,
  ⟨[], .unit, stmts [call 1 [.bool true], pr (i 55), call 1 [.bool false]]⟩] 2
#guard runP e16 = "exit 0   out: 100 1 0 2 55 1 0 2"

-- e17: struct S { d: D, e: D } with Drop printing 50; s.d = D{3}; println!(0);
--      rustc: 1 0 50 3 2
def e17 := mainOnly [structD, ⟨[D, D], some (stmts [pr (i 50)])⟩] <|
  .letE 0 (.struct 1) (mk 1 [0, 1] [mkD 1, mkD 2]) <|
  stmts [.assign ⟨0, [f 0]⟩ (mkD 3), pr (i 0)]
#guard runP e17 = "exit 0   out: 1 0 50 3 2"

-- e18: Drop for S { self.d = D{9}; println!(50); }; let s = S { d: D{1}, e: D{2} };
--      rustc: 1 50 9 2
def e18 := mainOnly [structD, ⟨[D, D], some (stmts [.assign ⟨0, [f 0]⟩ (mkD 9), pr (i 50)])⟩] <|
  .letE 0 (.struct 1) (mk 1 [0, 1] [mkD 1, mkD 2]) .unit
#guard runP e18 = "exit 0   out: 1 50 9 2"

-- e19: let mut x = D{1}; x = x; println!(0);   rustc: 0 1
def e19 := mainOnly [structD] <| .letE 0 D (mkD 1) <| stmts [.assign ⟨0, []⟩ (.move 0), pr (i 0)]
#guard runP e19 = "exit 0   out: 0 1"

-- e20: *b = { consume(b); b = Box::new(D{2}); D{3} }; println!(b.id);   rustc: 100 1 2 3 3
def e20 := prog [structD] [consume (.box D), ⟨[], .unit, .letE 0 (.box D) (.boxNew (mkD 1)) <|
  stmts [.assign ⟨0, [.deref]⟩ (st (call 0 [.move 0]) (st (.assign ⟨0, []⟩ (.boxNew (mkD 2))) (mkD 3))),
         pr (at' 0 [.deref, f 0])]⟩] 1
#guard runP e20 = "exit 0   out: 100 1 2 3 3"

-- e21: s.a = { let t = s; s = S { a: 2, d: D{2} }; 7 }; println!(s.a);   rustc: 1 7 2
def e21 := mainOnly [structD, ⟨[.int .i32, D], none⟩] <|
  .letE 0 (.struct 1) (mk 1 [0, 1] [i 1, mkD 1]) <|
  stmts [.assign ⟨0, [f 0]⟩ (.letE 1 (.struct 1) (.move 0)
            (st (.assign ⟨0, []⟩ (mk 1 [0, 1] [i 2, mkD 2])) (i 7))),
         pr (at' 0 [f 0])]
#guard runP e21 = "exit 0   out: 1 7 2"

-- e22: let x = D{1}; if c { consume(x); } println!(0);  t(true); t(false);   rustc: 100 1 0 0 1
def e22 := prog [structD] [consume D,
  ⟨[.bool], .unit, .letE 1 D (mkD 1) <| stmts [.ite (v 0) (stmts [call 0 [.move 1]]) .unit, pr (i 0)]⟩,
  ⟨[], .unit, stmts [call 1 [.bool true], call 1 [.bool false]]⟩] 2
#guard runP e22 = "exit 0   out: 100 1 0 0 1"

-- e23: let r = c && consume(x); println!(r);   rustc: 100 1 true false 1
def e23 := prog [structD] [⟨[D], .bool, st (pr (i 100)) (.bool true)⟩,
  ⟨[.bool], .unit, .letE 1 D (mkD 1) <| .letE 2 .bool (.ite (v 0) (call 0 [.move 1]) (.bool false)) <|
    stmts [pr (v 2)]⟩,
  ⟨[], .unit, stmts [call 1 [.bool true], call 1 [.bool false]]⟩] 2
#guard runP e23 = "exit 0   out: 100 1 true false 1"

-- e24: let s = Box::new(S { b: Box::new(D{2}), d: D{1} }); let bb = Box::new(Box::new(D{3}));
--      println!(s.b.id);   rustc: 2 3 1 2
def e24 := mainOnly [structD, ⟨[D, .box D], none⟩] <|
  .letE 0 (.box (.struct 1)) (.boxNew (mk 1 [1, 0] [.boxNew (mkD 2), mkD 1])) <|
  .letE 1 (.box (.box D)) (.boxNew (.boxNew (mkD 3))) <|
  stmts [pr (at' 0 [.deref, f 1, .deref, f 0])]
#guard runP e24 = "exit 0   out: 2 3 1 2"

-- m06: Drop for S { b: Box<D>, n: i32 } { *self.b = D{9}; self.n = 3; println!(self.n); }
--      rustc: 1 3 9
def m06 := mainOnly [structD, ⟨[.box D, .int .i32],
    some (stmts [.assign ⟨0, [f 0, .deref]⟩ (mkD 9), .assign ⟨0, [f 1]⟩ (i 3), pr (at' 0 [f 1])])⟩] <|
  .letE 0 (.struct 1) (mk 1 [0, 1] [.boxNew (mkD 1), i 0]) .unit
#guard runP m06 = "exit 0   out: 1 3 9"

-- x03: struct E {} with Drop printing 42; let e = E {}; E {}; println!(0);   rustc: 42 0 42
def x03 := mainOnly [⟨[], some (stmts [pr (i 42)])⟩] <|
  .letE 0 (.struct 0) (mk 0 [] []) <| stmts [mk 0 [] [], pr (i 0)]
#guard runP x03 = "exit 0   out: 42 0 42"

-- x06: fn f(x: i32) -> u8 { if x < 0 { 0 } else if x == 0 { 1 } else { 255 } }
--      rustc: 0 1 255 then panic
def x06 := prog [] [⟨[.int .i32], .int .u8,
    .ite (.bin .lt (v 0) (i 0)) (lit .u8 0) (.ite (.bin .eq (v 0) (i 0)) (lit .u8 1) (lit .u8 255))⟩,
  ⟨[], .unit, stmts [pr (call 0 [i (-3)]), pr (call 0 [i 0]), pr (call 0 [i 9]),
                     pr (.bin .add (call 0 [i 9]) (lit .u8 1))]⟩] 1
#guard runP x06 = "exit 134 out: 0 1 255"

/-! ## Arithmetic -/

def arith (t : IntTy) (pre : List Expr) (a : Int) (op : BinOp) (b : Int) : Program :=
  mainOnly [] <| .letE 0 (.int t) (lit t a) <| .letE 1 (.int t) (lit t b) <|
    stmts (pre ++ [pr (.bin op (v 0) (v 1))])

-- a01 MIN / -1, a02 MIN % -1: rustc prints 0, then panics
#guard runP (arith .i32 [pr (i 0)] (-2147483648) .div (-1)) = "exit 134 out: 0"
#guard runP (arith .i32 [pr (i 0)] (-2147483648) .rem (-1)) = "exit 134 out: 0"
-- a03: let a: i64 = MIN; println!(a); println!(-a);
#guard runP (mainOnly [] <| .letE 0 (.int .i64) (lit .i64 (-9223372036854775808)) <|
  stmts [pr (v 0), pr (.un .neg (v 0))]) = "exit 134 out: -9223372036854775808"
-- a04: -7 % 3, 7 % -3, -7 / 3, 7 / -3, -7 % -3, -7 / -3   rustc: -1 1 -2 -2 -1 2
#guard runP (mainOnly [] <| stmts [pr (.bin .rem (i (-7)) (i 3)), pr (.bin .rem (i 7) (i (-3))),
  pr (.bin .div (i (-7)) (i 3)), pr (.bin .div (i 7) (i (-3))),
  pr (.bin .rem (i (-7)) (i (-3))), pr (.bin .div (i (-7)) (i (-3)))]) = "exit 0   out: -1 1 -2 -2 -1 2"
-- a05: u8 200 + 55, then + 56   rustc: 255, panic
#guard runP (mainOnly [] <| .letE 0 (.int .u8) (lit .u8 200) <|
  stmts [pr (.bin .add (v 0) (lit .u8 55)), pr (.bin .add (v 0) (lit .u8 56))]) = "exit 134 out: 255"
-- a06: u8 0 - 1
#guard runP (arith .u8 [pr (v 0)] 0 .sub 1) = "exit 134 out: 0"
-- a07: u64 MAX + 1
#guard runP (arith .u64 [pr (v 0)] 18446744073709551615 .add 1) = "exit 134 out: 18446744073709551615"
-- a09: 5 % 0 (i32)
#guard runP (arith .i32 [pr (i 1)] 5 .rem 0) = "exit 134 out: 1"
-- a10: let x: u8 = 255 + 1;  (constant, rustc's lint is capped: it panics at run time)
#guard runP (mainOnly [] <| st (pr (i 1)) <| .letE 0 (.int .u8) (.bin .add (lit .u8 255) (lit .u8 1)) <|
  stmts [pr (v 0)]) = "exit 134 out: 1"
-- a13: -2147483648 / -1 ; a14: -(-2147483648)
#guard runP (mainOnly [] <| stmts [pr (i 1), pr (.bin .div (i (-2147483648)) (i (-1)))]) = "exit 134 out: 1"
#guard runP (mainOnly [] <| stmts [pr (i 1), pr (.un .neg (i (-2147483648)))]) = "exit 134 out: 1"
-- a16: u64 4294967296 * 4294967295, then * 4294967296
#guard runP (mainOnly [] <| .letE 0 (.int .u64) (lit .u64 4294967296) <|
  stmts [pr (.bin .mul (v 0) (lit .u64 4294967295)), pr (.bin .mul (v 0) (v 0))])
  = "exit 134 out: 18446744069414584320"
-- a17: i64 MIN % 2, then MIN % -1   rustc: 0, panic
#guard runP (mainOnly [] <| .letE 0 (.int .i64) (lit .i64 (-9223372036854775808)) <|
  stmts [pr (.bin .rem (v 0) (lit .i64 2)), pr (.bin .rem (v 0) (lit .i64 (-1)))]) = "exit 134 out: 0"
-- a18: u8 16 * 15, then 16 * 16
#guard runP (mainOnly [] <| .letE 0 (.int .u8) (lit .u8 16) <|
  stmts [pr (.bin .mul (v 0) (lit .u8 15)), pr (.bin .mul (v 0) (lit .u8 16))]) = "exit 134 out: 240"

/-! ## Expected types: `t01`..`t13` all print 1 and then panic in rustc because the
literal was typed `u8`. In Core the literal is `u8` by `litTy`; one example: -/
-- t01: let b: Box<u8> = Box::new(255); println!(1); println!(*b + 1);
#guard runP (mainOnly [] <| .letE 0 (.box (.int .u8)) (.boxNew (lit .u8 255)) <|
  stmts [pr (i 1), pr (.bin .add (at' 0 [.deref]) (lit .u8 1))]) = "exit 134 out: 1"

/-! ## Names -/

-- n04: let Some = 1; println!(Some);   rustc REJECTS (E0530); the rules give this Core program:
def n04 := mainOnly [] <| .letE 0 (.int .i32) (i 1) <| stmts [pr (v 0)]
#guard runP n04 = "exit 0   out: 1"

-- n13: let _ = D{1}; println!(0);   rustc: 1 0 (dropped at once)
-- if `_` is read as a variable name, the rules give:
def n13 := mainOnly [structD] <| .letE 0 D (mkD 1) <| stmts [pr (i 0)]
#guard runP n13 = "exit 0   out: 0 1"

-- n14: let x = D{1}; let y = D{2}; let _ = x; println!(0);   rustc: 0 2 1 (`x` not moved)
def n14 := mainOnly [structD] <| .letE 0 D (mkD 1) <| .letE 1 D (mkD 2) <| .letE 2 D (.move 0) <|
  stmts [pr (i 0)]
#guard runP n14 = "exit 0   out: 0 1 2"

/-! ## Fuel is nesting depth, not a step count

`fn g() { println!("{}", 1); }  fn main() { g(); g(); ... }` with 100 calls finishes
with fuel 2 (`main` runs at depth 1, each `g` at depth 2); a chain of nested calls
needs fuel equal to its depth. -/
def manyCalls := prog [] [⟨[], .unit, stmts [pr (i 1)]⟩,
  ⟨[], .unit, stmts ((List.replicate 100 (call 0 [])))⟩] 1
#guard Core.run 2 manyCalls == .done (List.replicate 100 (.int 1))
#guard Core.run 1 manyCalls == .timeout []
/-- `fn f(n: i32) { if n > 0 { f(n - 1) } }` called with 10: depth 11 below `main`. -/
def chain := prog [] [⟨[.int .i32], .unit, .ite (.bin .gt (v 0) (i 0)) (call 0 [.bin .sub (v 0) (i 1)]) .unit⟩,
  ⟨[], .unit, stmts [call 0 [i 10]]⟩] 1
#guard Core.run 12 chain == .done [] && Core.run 11 chain == .timeout []

end W8
