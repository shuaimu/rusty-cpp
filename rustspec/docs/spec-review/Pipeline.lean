import RustSpec
/-!
# W8: rustc programs as Surface trees, run through the real passes

`elaborate` is the rules (`Theorems.elabCorrect`), `checkProgram` is `WTProgram`
(`checkSound`, `checkComplete`). Each case gives the rustc result from
`run-rustc.sh` in the comment; `#guard` checks that Core and Drops agree with it.

Run with: `lake env lean docs/spec-review/Pipeline.lean`
-/
open RustSpec RustSpec.Surface

namespace W8P

/-! ## Helpers for writing Surface trees -/

def n (k : Nat) : SExpr := .int false k none
def neg (k : Nat) : SExpr := .int true k none
def u8 (k : Nat) : SExpr := .int false k (some .u8)
def x (s : String) : SExpr := .place (.var s)
def dot (p : SPlace) (f : String) : SPlace := .field p f
def pv (s : String) : SPlace := .var s
def pl (p : SPlace) : SExpr := .place p
def add (a b : SExpr) : SExpr := .bin (.op .add) a b
def pr (e : SExpr) : SExpr := .print e
def asg (p : SPlace) (e : SExpr) : SExpr := .assign p e
def sargs : List SExpr → SArgs | [] => .nil | e :: es => .cons e (sargs es)
def call (f : String) (es : List SExpr) : SExpr := .call f (sargs es)
def sfields : List (String × SExpr) → SFields | [] => .nil | (f, e) :: r => .cons f e (sfields r)
def lit (s : String) (fs : List (String × SExpr)) : SExpr := .structLit s (sfields fs)
def boxNew (e : SExpr) : SExpr := .boxNew e

/-- A block from statements: `.l m x ty e` is a let, `.s e` is `e;`, `.t e` the tail. -/
inductive St | l (m : Bool) (x : String) (ty : Option STy) (e : SExpr) | s (e : SExpr) | ns (e : SExpr)
def blk : List St → Option SExpr → SBlock
  | [], none => .nil
  | [], some e => .tail e
  | .l m x ty e :: r, t => .letS m x ty e (blk r t)
  | .s e :: r, t => .stmt true e (blk r t)
  | .ns e :: r, t => .stmt false e (blk r t)
def bl (ss : List St) (t : Option SExpr := none) : SExpr := .block (blk ss t)
def fn (name : String) (ps : List (Bool × String × STy)) (ret : STy) (ss : List St)
    (t : Option SExpr := none) : SItem :=
  .fn name (ps.map fun (m, x, ty) => ⟨m, x, ty⟩) ret (blk ss t)
def main (ss : List St) : SItem := fn "main" [] .unit ss

def structD : List SItem :=
  [.struct "D" [("id", .int .i32)], .dropImpl "D" (blk [.s (pr (pl (dot (pv "self") "id")))] none)]
def D (k : Nat) : SExpr := lit "D" [("id", n k)]
def tD : STy := .named "D"
def consumeD : SItem := fn "consume" [(false, "d", tD)] .unit [.s (pr (n 100))]

def evText : Event → String
  | .int k => toString k | .bool b => toString b
def showObs : Obs → String
  | .done tr => "exit 0   out: " ++ " ".intercalate (tr.reverse.map evText)
  | .panic tr => "exit 134 out: " ++ " ".intercalate (tr.reverse.map evText)
  | .timeout tr => "TIMEOUT  out: " ++ " ".intercalate (tr.reverse.map evText)
  | .stuck => "STUCK"
/-- Elaborate, check, run Core and the lowered Drops program; both must agree. -/
def pipe (s : SProgram) : String :=
  match elaborate s with
  | none => "REJECTED by elaborate"
  | some P =>
    if !checkProgram P then "REJECTED by checkProgram" else
    let c := Core.run 1000 P
    let d := Drops.run 1000 (lowerDrops P)
    if c == d then showObs c else "CORE/DROPS DIFFER: " ++ showObs c ++ " / " ++ showObs d

/-! ## Evaluation order -/

-- e01: let mut x = 1; let y = x + { x = 5; x }; println!(y); println!(x);   rustc: 6 5
#guard pipe [main [.l true "x" none (n 1), .l false "y" none (add (x "x") (bl [.s (asg (pv "x") (n 5))] (x "x"))),
  .s (pr (x "y")), .s (pr (x "x"))]] = "exit 0   out: 6 5"

-- e03: f(x, { x = 5; x })   rustc: 15
#guard pipe [fn "f" [(false, "a", .int .i32), (false, "b", .int .i32)] (.int .i32) []
    (some (add (.bin (.op .mul) (x "a") (n 10)) (x "b"))),
  main [.l true "x" none (n 1), .s (pr (call "f" [x "x", bl [.s (asg (pv "x") (n 5))] (x "x")]))]]
  = "exit 0   out: 15"

-- e04: S { b: x, a: { x = 5; x } }; S { b: {print 1; 1}, a: {print 2; 2} }   rustc: 5 1 1 2 2
#guard pipe [.struct "S" [("a", .int .i32), ("b", .int .i32)],
  main [.l true "x" none (n 1), .l false "s" none (lit "S" [("b", x "x"), ("a", bl [.s (asg (pv "x") (n 5))] (x "x"))]),
    .s (pr (pl (dot (pv "s") "a"))), .s (pr (pl (dot (pv "s") "b"))),
    .l false "t" none (lit "S" [("b", bl [.s (pr (n 1))] (n 1)), ("a", bl [.s (pr (n 2))] (n 2))]),
    .s (pr (pl (dot (pv "t") "a")))]] = "exit 0   out: 5 1 1 2 2"

-- e05: s.a = { s = S { a: 10, d: D{2} }; 100 };   rustc: 1 100 2 2
#guard pipe (structD ++ [.struct "S" [("a", .int .i32), ("d", tD)],
  main [.l true "s" none (lit "S" [("a", n 0), ("d", D 1)]),
    .s (asg (dot (pv "s") "a") (bl [.s (asg (pv "s") (lit "S" [("a", n 10), ("d", D 2)]))] (n 100))),
    .s (pr (pl (dot (pv "s") "a"))), .s (pr (pl (dot (dot (pv "s") "d") "id")))]])
  = "exit 0   out: 1 100 2 2"

-- e07: *b = { b = Box::new(D{2}); D{3} }; println!(b.id);   rustc: 1 2 3 3
#guard pipe (structD ++ [main [.l true "b" none (boxNew (D 1)),
    .s (asg (.deref (pv "b")) (bl [.s (asg (pv "b") (boxNew (D 2)))] (D 3))),
    .s (pr (pl (dot (pv "b") "id")))]]) = "exit 0   out: 1 2 3 3"

/-! ## Drop order -/

-- e09: params dropped last first, after the locals   rustc: 0 4 3 2 1 9
#guard pipe (structD ++ [fn "f" [(false, "a", tD), (false, "b", tD), (false, "c", tD)] .unit
    [.l false "x" none (D 4), .s (pr (n 0))],
  main [.s (call "f" [D 1, D 2, D 3]), .s (pr (n 9))]]) = "exit 0   out: 0 4 3 2 1 9"

-- e11: Drop impl first, then the fields in declaration order   rustc: 9 0 1 2 3
#guard pipe (structD ++ [.struct "P" [("a", tD), ("b", tD), ("c", tD)],
  .dropImpl "P" (blk [.s (pr (n 0))] none),
  main [.l false "p" none (lit "P" [("c", D 3), ("a", D 1), ("b", D 2)]), .s (pr (n 9))]])
  = "exit 0   out: 9 0 1 2 3"

-- e12: block and statement results   rustc: 1 2 0 3 5 6 7 8 10 4
#guard pipe (structD ++ [fn "mk" [(false, "i", .int .i32)] tD [] (some (lit "D" [("id", x "i")])),
  main [.ns (bl [.l false "a" none (D 1)] (D 2)) /- `{..}` without `;` must be () -/]])
  = "REJECTED by elaborate"
#guard pipe (structD ++ [fn "mk" [(false, "i", .int .i32)] tD [] (some (lit "D" [("id", x "i")])),
  main [.s (bl [.l false "a" none (D 1)] (D 2)), .s (pr (n 0)),
    .l false "y" none (bl [.l false "a" none (D 3)] (D 4)), .s (pr (n 5)),
    .s (call "mk" [n 6]), .s (pr (n 7)),
    .s (.ite (.bool true) (blk [] (D 8)) (blk [] (D 9))), .s (pr (n 10))]])
  = "exit 0   out: 1 2 0 3 5 6 7 8 10 4"

-- e13: `x;` moves and drops x at once   rustc: 1 0 2
#guard pipe (structD ++ [main [.l false "x" none (D 1), .l false "y" none (D 2), .s (x "x"), .s (pr (n 0))]])
  = "exit 0   out: 1 0 2"

-- e16: conditional move, then reassignment   rustc: 100 1 0 2 55 1 0 2
#guard pipe (structD ++ [consumeD,
  fn "t" [(false, "c", .bool)] .unit [.l true "x" none (D 1),
    .ns (.ifOnly (x "c") (blk [.s (call "consume" [x "x"])] none)), .s (asg (pv "x") (D 2)), .s (pr (n 0))],
  main [.s (call "t" [.bool true]), .s (pr (n 55)), .s (call "t" [.bool false])]])
  = "exit 0   out: 100 1 0 2 55 1 0 2"

-- e17: assignment to a field of a struct with a Drop impl   rustc: 1 0 50 3 2
#guard pipe (structD ++ [.struct "S" [("d", tD), ("e", tD)], .dropImpl "S" (blk [.s (pr (n 50))] none),
  main [.l true "s" none (lit "S" [("d", D 1), ("e", D 2)]), .s (asg (dot (pv "s") "d") (D 3)), .s (pr (n 0))]])
  = "exit 0   out: 1 0 50 3 2"

-- e18: a Drop impl that assigns a droppable field   rustc: 1 50 9 2
#guard pipe (structD ++ [.struct "S" [("d", tD), ("e", tD)],
  .dropImpl "S" (blk [.s (asg (dot (pv "self") "d") (D 9)), .s (pr (n 50))] none),
  main [.l false "s" none (lit "S" [("d", D 1), ("e", D 2)])]]) = "exit 0   out: 1 50 9 2"

-- e20: *b = { consume(b); b = Box::new(D{2}); D{3} }   rustc: 100 1 2 3 3
#guard pipe (structD ++ [fn "consume" [(false, "b", .box tD)] .unit [.s (pr (n 100))],
  main [.l true "b" none (boxNew (D 1)),
    .s (asg (.deref (pv "b")) (bl [.s (call "consume" [x "b"]), .s (asg (pv "b") (boxNew (D 2)))] (D 3))),
    .s (pr (pl (dot (pv "b") "id")))]]) = "exit 0   out: 100 1 2 3 3"

-- e21: s.a = { let t = s; s = S { a: 2, d: D{2} }; 7 }   rustc: 1 7 2
#guard pipe (structD ++ [.struct "S" [("a", .int .i32), ("d", tD)],
  main [.l true "s" none (lit "S" [("a", n 1), ("d", D 1)]),
    .s (asg (dot (pv "s") "a") (bl [.l false "t" none (x "s"), .s (asg (pv "s") (lit "S" [("a", n 2), ("d", D 2)]))] (n 7))),
    .s (pr (pl (dot (pv "s") "a")))]]) = "exit 0   out: 1 7 2"

-- e23: let r = c && consume(x);   rustc: 100 1 true false 1
#guard pipe (structD ++ [fn "consume" [(false, "d", tD)] .bool [.s (pr (n 100))] (some (.bool true)),
  fn "t" [(false, "c", .bool)] .unit [.l false "x" none (D 1),
    .l false "r" none (.bin .and (x "c") (call "consume" [x "x"])), .s (pr (x "r"))],
  main [.s (call "t" [.bool true]), .s (call "t" [.bool false])]]) = "exit 0   out: 100 1 true false 1"

-- m06: Drop impl assigning through a box field   rustc: 1 3 9
#guard pipe (structD ++ [.struct "S" [("b", .box tD), ("n", .int .i32)],
  .dropImpl "S" (blk [.s (asg (.deref (dot (pv "self") "b")) (D 9)), .s (asg (dot (pv "self") "n") (n 3)),
    .s (pr (pl (dot (pv "self") "n")))] none),
  main [.l false "s" none (lit "S" [("b", boxNew (D 1)), ("n", n 0)])]]) = "exit 0   out: 1 3 9"

-- p01: a panic drops nothing   rustc: 0, exit 134
#guard pipe (structD ++ [main [.l false "d" none (D 1), .l false "x" (some (.int .u8)) (n 255), .s (pr (n 0)),
  .s (pr (add (x "x") (n 1)))]]) = "exit 134 out: 0"

-- p02 / p05: a block's local is dropped before the value is used   rustc: 1 5 / 1 10 5
#guard pipe (structD ++ [main [.s (pr (bl [.l false "d" none (D 1)] (n 5)))]]) = "exit 0   out: 1 5"
#guard pipe (structD ++ [fn "f" [(false, "x", .int .i32)] (.int .i32) [.s (pr (n 10))] (some (x "x")),
  main [.l false "r" none (call "f" [bl [.l false "d" none (D 1)] (n 5)]), .s (pr (x "r"))]])
  = "exit 0   out: 1 10 5"

-- p03: panic inside a Drop impl   rustc: 1 4 1, exit 134
#guard pipe [.struct "S" [("a", .int .u8)],
  .dropImpl "S" (blk [.s (pr (n 1)), .l false "y" none (add (pl (dot (pv "self") "a")) (n 1)), .s (pr (x "y"))] none),
  main [.l false "s" none (lit "S" [("a", n 255)]), .l false "t" none (lit "S" [("a", n 3)])]]
  = "exit 134 out: 1 4 1"

/-! ## Literal typing -/

-- t04: let x: u8 = 255; let y: u8 = 1 + x;   rustc: panic (the 1 is u8)
#guard pipe [main [.l false "x" (some (.int .u8)) (n 255), .l false "y" (some (.int .u8)) (add (n 1) (x "x")),
  .s (pr (x "y"))]] = "exit 134 out: "
-- t17: let x: i64 = 2147483647 + 1;   rustc: 2147483648
#guard pipe [main [.l false "x" (some (.int .i64)) (add (n 2147483647) (n 1)), .s (pr (x "x"))]]
  = "exit 0   out: 2147483648"
-- t02/t03/t01: expected u8 through if, block and Box::new   rustc: 1, then panic
#guard pipe [main [.l false "x" (some (.int .u8)) (.ite (.bool true) (blk [] (n 255)) (blk [] (n 0))),
  .s (pr (n 1)), .s (pr (add (x "x") (n 1)))]] = "exit 134 out: 1"
#guard pipe [main [.l false "x" (some (.int .u8)) (bl [.l false "y" none (n 3)] (n 255)),
  .s (pr (n 1)), .s (pr (add (x "x") (n 1)))]] = "exit 134 out: 1"
#guard pipe [main [.l false "b" (some (.box (.int .u8))) (boxNew (n 255)),
  .s (pr (n 1)), .s (pr (add (pl (.deref (pv "b"))) (n 1)))]] = "exit 134 out: 1"
-- a15: i64::MIN and i32::MIN as negative literals   rustc: both print
#guard pipe [main [.l false "x" (some (.int .i64)) (neg 9223372036854775808), .s (pr (x "x")),
  .s (pr (neg 2147483648))]] = "exit 0   out: -9223372036854775808 -2147483648"
-- a14: -(-2147483648)   rustc: 1, then panic
#guard pipe [main [.s (pr (n 1)), .s (pr (.un .neg (neg 2147483648)))]] = "exit 134 out: 1"
-- a19: -(2147483648) as `neg` applied to a literal: rustc prints -2147483648; the
-- rules reject it (the literal alone is out of range). Rejecting is allowed.
#guard pipe [main [.s (pr (.un .neg (n 2147483648)))]] = "REJECTED by elaborate"

-- Accepted by rustc, rejected by the left-to-right rule (allowed: documented subset)
-- t05: 3 < x with x: u64; t06: 3 + x with x: u8; t07: let x = 5; let y: u8 = x;
-- t08: if true { 5 } else { y } with y: u8
#guard pipe [main [.l false "x" (some (.int .u64)) (n 5), .s (pr (.bin (.op .lt) (n 3) (x "x")))]]
  = "REJECTED by elaborate"
#guard pipe [main [.l false "x" (some (.int .u8)) (n 5), .l false "y" none (add (n 3) (x "x"))]]
  = "REJECTED by elaborate"
#guard pipe [main [.l false "x" none (n 5), .l false "y" (some (.int .u8)) (x "x")]] = "REJECTED by elaborate"
#guard pipe [main [.l false "y" (some (.int .u8)) (n 7),
  .l false "x" none (.ite (.bool true) (blk [] (n 5)) (blk [] (x "y")))]] = "REJECTED by elaborate"

/-! ## Rejected by rustc: must be rejected -/

-- m01..m05: assignment without `mut`, through an immutable box or struct, after a move
#guard pipe [main [.l false "x" none (n 1), .s (asg (pv "x") (n 2))]] = "REJECTED by elaborate"
#guard pipe [main [.l false "b" none (boxNew (n 1)), .s (asg (.deref (pv "b")) (n 2))]] = "REJECTED by elaborate"
#guard pipe [.struct "S" [("a", .int .i32)],
  main [.l false "s" none (lit "S" [("a", n 1)]), .s (asg (dot (pv "s") "a") (n 2))]] = "REJECTED by elaborate"
#guard pipe (structD ++ [consumeD, main [.l false "x" none (D 1), .s (call "consume" [x "x"]),
  .s (asg (pv "x") (D 2))]]) = "REJECTED by elaborate"
#guard pipe (structD ++ [.struct "S" [("a", .int .i32)], fn "c" [(false, "s", .named "S")] .unit [],
  main [.l true "s" none (lit "S" [("a", n 1)]), .s (call "c" [x "s"]), .s (asg (dot (pv "s") "a") (n 2))]])
  = "REJECTED by checkProgram"
-- n02: a local hides the function   rustc: E0618
#guard pipe [fn "f" [] (.int .i32) [] (some (n 1)), main [.l false "f" none (n 2), .s (pr (call "f" []))]]
  = "REJECTED by elaborate"
-- use after move, and use after a move in one branch
#guard pipe (structD ++ [consumeD, main [.l false "x" none (D 1), .s (call "consume" [x "x"]),
  .s (pr (pl (dot (pv "x") "id")))]]) = "REJECTED by checkProgram"
#guard pipe (structD ++ [consumeD, fn "t" [(false, "c", .bool)] .unit [.l false "x" none (D 1),
  .ns (.ifOnly (x "c") (blk [.s (call "consume" [x "x"])] none)), .s (call "consume" [x "x"])], main []])
  = "REJECTED by checkProgram"

/-! ## Names -/

-- n09, n10, n11, n12, n16, n17: rustc accepts all; so do the rules
#guard pipe [fn "Box" [] (.int .i32) [] (some (n 7)),
  main [.l false "b" none (boxNew (call "Box" [])), .s (pr (pl (.deref (pv "b"))))]] = "exit 0   out: 7"
#guard pipe [fn "i32" [] (.int .i32) [] (some (n 7)),
  main [.l false "x" (some (.int .i32)) (call "i32" []), .s (pr (x "x"))]] = "exit 0   out: 7"
#guard pipe [fn "Some" [(false, "x", .int .i32)] (.int .i32) [] (some (add (x "x") (n 1))),
  main [.s (pr (call "Some" [n 1]))]] = "exit 0   out: 2"
#guard pipe [.struct "f" [("a", .int .i32)], fn "f" [] (.int .i32) [] (some (n 1)),
  main [.l false "s" none (lit "f" [("a", n 2)]), .s (pr (add (call "f" []) (pl (dot (pv "s") "a"))))]]
  = "exit 0   out: 3"
#guard pipe [.struct "S" [("a", .int .i32)],
  main [.l false "S" none (n 5), .l false "t" none (lit "S" [("a", x "S")]), .s (pr (pl (dot (pv "t") "a")))]]
  = "exit 0   out: 5"
-- g01..g09: struct literal and item errors   rustc: E0063 E0560 E0062 E0428 E0124 E0415 E0425 E0317 E0119
#guard pipe [.struct "S" [("a", .int .i32), ("b", .int .i32)], main [.l false "s" none (lit "S" [("a", n 1)])]]
  = "REJECTED by elaborate"
#guard pipe [.struct "S" [("a", .int .i32)], main [.l false "s" none (lit "S" [("a", n 1), ("c", n 2)])]]
  = "REJECTED by elaborate"
#guard pipe [.struct "S" [("a", .int .i32)], main [.l false "s" none (lit "S" [("a", n 1), ("a", n 2)])]]
  = "REJECTED by elaborate"
#guard pipe [fn "f" [] .unit [], fn "f" [] .unit [], main []] = "REJECTED by elaborate"
#guard pipe [.struct "S" [("a", .int .i32), ("a", .int .i32)], main []] = "REJECTED by elaborate"
#guard pipe [fn "f" [(false, "a", .int .i32), (false, "a", .int .i32)] .unit [], main []] = "REJECTED by elaborate"
#guard pipe [fn "f" [(false, "a", .named "T")] .unit [], main []] = "REJECTED by elaborate"
#guard pipe [main [.l false "x" none (.ifOnly (.bool true) (blk [] (n 5)))]] = "REJECTED by elaborate"
#guard pipe [.struct "S" [], .dropImpl "S" .nil, .dropImpl "S" .nil, main []] = "REJECTED by elaborate"

-- x09: `struct u8 { .. }` is accepted by rustc, rejected by `reserved` (allowed)
#guard pipe [.struct "u8" [("a", .int .i32)], main []] = "REJECTED by elaborate"

end W8P
