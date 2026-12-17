import RustSpec.Impl.Parser
import RustSpec.Impl.Print
/-!
# Parser and printer tests

Run through `tests/parser/run.sh`, or directly:

```
lake env lean --run tests/parser/Tests.lean unit [ROUNDS]
lake env lean --run tests/parser/Tests.lean explicit OUTDIR FILE.rs...
lake env lean --run tests/parser/Tests.lean gen SEED COUNT OUTDIR
```

* `unit`: expressions and blocks whose tree is given (written in the explicit
  form of the printer, which parenthesizes every operator), programs whose tree
  is given in full, sources that must be rejected (with a piece of the
  expected message), names that must be refused or accepted in every place a
  name is written, and `parse (print p) = p` on random trees.
* `explicit`: for each file, writes `NAME.print.rs` (printed back) and
  `NAME.explicit.rs` (explicit form), or `NAME.error` with the parse error.
* `gen`: random programs over `i64`, `bool` and an enum, with blocks, `if`,
  `match`, `if let`, `while let`, loops, `break`, `continue`, `return` and
  compound assignment, and the output a small evaluator of our tree expects:
  `genN.rs` (printed with few parentheses), `genN.explicit.rs`, `genN.expected`.
-/
open RustSpec Surface

/-! ## Helpers -/

deriving instance Inhabited for STy, SBinOp, UnOp, BinOp, SPat, SBind
instance : Inhabited SExpr := ⟨.unit⟩
instance : Inhabited SBlock := ⟨.nil⟩
instance : Inhabited SArgs := ⟨.nil⟩
instance : Inhabited SFields := ⟨.nil⟩
instance : Inhabited SArms := ⟨.nil⟩

def collapse (s : String) : String :=
  " ".intercalate ((s.splitOn "\n").map String.trimAscii |>.map (·.toString) |>.filter (· ≠ ""))

def explicitExpr (e : SExpr) : String := collapse (Print.expr true 0 false 0 e)
def explicitBlock (b : SBlock) : String := collapse (Print.stmts true 0 b)

def bodyOf (src : String) : Except String SBlock := do
  match ← parseProgram s!"fn t() \{\n{src}\n}" with
  | [.fn _ _ _ b] => pure b
  | _ => throw "not one function"

def exprOf (src : String) : Except String SExpr := do
  match ← bodyOf s!"let r = {src}\n;" with
  | .letS _ _ _ e .nil => pure e
  | _ => throw "not one let"

structure Failures where
  msgs : Array String := #[]
  count : Nat := 0

abbrev T := StateT Failures IO

def check (ok : Bool) (msg : String) : T Unit := do
  modify fun f => { f with count := f.count + 1 }
  unless ok do modify fun f => { f with msgs := f.msgs.push msg }

/-! ## Expressions: source and the expected tree in explicit form -/

def exprCases : List (String × String) := [
  ("1 + 2 * 3", "(1 + (2 * 3))"),
  ("1 * 2 + 3", "((1 * 2) + 3)"),
  ("a - b - c", "((a - b) - c)"),
  ("a - (b - c)", "(a - (b - c))"),
  ("a + b - c + d", "(((a + b) - c) + d)"),
  ("a / b * c", "((a / b) * c)"),
  ("a % b % c", "((a % b) % c)"),
  ("a * b / c % d", "(((a * b) / c) % d)"),
  ("a + b * c - d / e", "((a + (b * c)) - (d / e))"),
  ("-a * b", "((-a) * b)"),
  ("-5 * b", "((-5) * b)"),
  ("- 5", "(-5)"),
  ("-5i64", "(-5i64)"),
  ("-(5)", "(-(5))"),
  ("--5", "(-(-5))"),
  ("- - 5", "(-(-5))"),
  ("-(-5)", "(-(-5))"),
  ("-x.f", "(-(x.f))"),
  ("-x.f.g", "(-(x.f.g))"),
  ("*b.x", "(*(b.x))"),
  ("*b.x.y", "(*(b.x.y))"),
  ("(*b).x", "((*b).x)"),
  ("(*b.c).d", "((*(b.c)).d)"),
  ("**b", "(*(*b))"),
  ("*(*b).x", "(*((*b).x))"),
  ("-*b", "(-(*b))"),
  ("!*b", "(!(*b))"),
  ("a * *b", "(a * (*b))"),
  ("*a * *b", "((*a) * (*b))"),
  ("a-*b", "(a - (*b))"),
  ("!a && b", "((!a) && b)"),
  ("!!p", "(!(!p))"),
  ("-!p", "(-(!p))"),
  ("!-5", "(!(-5))"),
  ("a || b && c", "(a || (b && c))"),
  ("a && b || c", "((a && b) || c)"),
  ("a || b || c", "((a || b) || c)"),
  ("a && b && c", "((a && b) && c)"),
  ("a == b && c != d", "((a == b) && (c != d))"),
  ("a < b || c >= d && e", "((a < b) || ((c >= d) && e))"),
  ("a < b + 1", "(a < (b + 1))"),
  ("a + 1 <= b * 2", "((a + 1) <= (b * 2))"),
  ("!a == b", "((!a) == b)"),
  ("-a < -5", "((-a) < (-5))"),
  ("a< -1", "(a < (-1))"),
  ("a - -5", "(a - (-5))"),
  ("a--5", "(a - (-5))"),
  ("a-5", "(a - 5)"),
  ("a * -b", "(a * (-b))"),
  ("(a < b) == c", "((a < b) == c)"),
  ("a == (b == c)", "(a == (b == c))"),
  ("(((a)))", "a"),
  ("(a + b) * c", "((a + b) * c)"),
  ("(x).f", "(x.f)"),
  ("x.f.g", "(x.f.g)"),
  ("a + if p { 1 } else { 2 }", "(a + if p { (1) } else { (2) })"),
  ("if p { 1 } else { 2 } + a", "(if p { (1) } else { (2) } + a)"),
  ("{ 1 } - 1", "({ (1) } - 1)"),
  ("{ 1 } * x", "({ (1) } * x)"),
  ("-{ 1 } - 1", "((-{ (1) }) - 1)"),
  ("if p {} else {}", "if p {} else {}"),
  ("if a == b { 1 } else if c { 2 } else { 3 }",
   "if (a == b) { (1) } else if c { (2) } else { (3) }"),
  ("if a { 1 } else { if c { 2 } else { 3 } }", "if a { (1) } else if c { (2) } else { (3) }"),
  ("if { p } { 1 } else { 2 }", "if { (p) } { (1) } else { (2) }"),
  ("if { p } == q { 1 } else { 2 }", "if ({ (p) } == q) { (1) } else { (2) }"),
  ("if if p { q } else { r } { 1 } else { 2 }",
   "if if p { (q) } else { (r) } { (1) } else { (2) }"),
  ("if f(S { a: 1 }) { 1 } else { 2 }", "if f(S { a: 1 }) { (1) } else { (2) }"),
  ("if x == (S {}) {}", "if (x == S {}) {}"),
  ("if x = 1 {}", "if (x = 1) {}"),
  ("if p { let s = S { a: 1 }; 1 } else { 2 }",
   "if p { let s = S { a: 1 }; (1) } else { (2) }"),
  ("x = y = 3", "(x = (y = 3))"),
  ("x.f = *b = 3", "(x.f = (*b = 3))"),
  ("(x) = 1", "(x = 1)"),
  ("(*b).x = a || b", "((*b).x = (a || b))"),
  ("f()", "f()"),
  ("f(a, b,)", "f(a, b)"),
  ("f(x = 1)", "f((x = 1))"),
  ("f(g(1), -2)", "f(g(1), (-2))"),
  ("Box::new(5,)", "Box::new(5)"),
  ("Box::new(Box::new(S {}))", "Box::new(Box::new(S {}))"),
  ("S { a, b: 1, }", "S { a: a, b: 1 }"),
  ("S {}", "S {}"),
  ("S { a: S { b: 2 } }", "S { a: S { b: 2 } }"),
  ("1_000u8 + 5_i32 + 007 + 0 + 1__0_u64", "((((1000u8 + 5i32) + 7) + 0) + 10u64)"),
  ("18446744073709551615u64", "18446744073709551615u64"),
  ("println!(\"{}\", a + 1,)", "println!(\"{}\", (a + 1))"),
  ("println!(\"{}\", (x = 1))", "println!(\"{}\", (x = 1))"),
  ("println ! ( \"{}\" , x . f )", "println!(\"{}\", (x.f))"),
  ("println!(\"{}\", S { a: 1 }.a == 1)", "ERR"),
  ("true && false", "(true && false)"),
  ("()", "()"),
  ("i32 + u8", "(i32 + u8)"),
  ("Box + Box(Box) + Box.Box", "((Box + Box(Box)) + (Box.Box))"),
  ("Box::new(Box)", "Box::new(Box)"),
  ("println", "println"),
  ("println(1)", "println(1)"),
  ("a /* c */ + /* d /* nested */ */ b // e", "(a + b)"),
  ("a ///b\n", "ERR"),
  -- compound assignment: as loose as `=`, right associative
  ("x += 1", "(x += 1)"),
  ("x -= y * 2", "(x -= (y * 2))"),
  ("x *= -1", "(x *= (-1))"),
  ("x /= a + b", "(x /= (a + b))"),
  ("x.f %= 3", "(x.f %= 3)"),
  ("*b += 1", "(*b += 1)"),
  ("(*b).x -= 1", "((*b).x -= 1)"),
  ("a = b += c", "(a = (b += c))"),
  ("a += b = c", "(a += (b = c))"),
  ("a += b += c", "(a += (b += c))"),
  ("x += { 5 } - 1", "(x += ({ (5) } - 1))"),
  ("x += if p { 1 } else { 2 } * 10", "(x += (if p { (1) } else { (2) } * 10))"),
  ("f(x += 1)", "f((x += 1))"),
  ("a + b += 1", "ERR"),
  ("x ^= 1", "ERR"),
  ("x <<= 1", "ERR"),
  ("E::A += 1", "ERR"),
  -- variants
  ("E::A", "E::A"),
  ("E::B(1, x + 1,)", "E::B(1, (x + 1))"),
  ("E::B(E::A, S { a: 1 })", "E::B(E::A, S { a: 1 })"),
  ("E::A == E::A", "(E::A == E::A)"),
  ("Some::None", "Some::None"),
  ("E :: B ( 1 )", "E::B(1)"),
  ("E::B()", "ERR"),
  ("E::A { }", "ERR"),
  ("E::A { x: 1 }", "ERR"),
  ("E::A::B", "ERR"),
  ("E::<i32>::A", "ERR"),
  ("Self::A", "ERR"),
  ("E::B(1).x", "ERR"),
  -- `match`
  ("match x { 1 => 2, _ => 3 }", "match x { 1 => (2), _ => (3), }"),
  ("match x { 1 => 2, _ => 3, }", "match x { 1 => (2), _ => (3), }"),
  ("match x {}", "match x {}"),
  ("match x { _ => {} }", "match x { _ => ({}), }"),
  ("match x { 1 => {10} -5 => 2, _ => 0 }", "match x { 1 => ({ (10) }), -5 => (2), _ => (0), }"),
  ("match x { 1 => {10}, - 5 => 2 }", "match x { 1 => ({ (10) }), -5 => (2), }"),
  ("match x { 1 => if c { 1 } else { 2 } 2 => 3, _ => 4 }",
   "match x { 1 => (if c { (1) } else { (2) }), 2 => (3), _ => (4), }"),
  ("match x { 1 => match y { _ => 7 } 3 => 3, _ => 0 }",
   "match x { 1 => (match y { _ => (7), }), 3 => (3), _ => (0), }"),
  ("match x { 1 => loop {} _ => 0 }", "match x { 1 => (loop {}), _ => (0), }"),
  ("match x { 1 => ({10} - 1), _ => 0 }", "match x { 1 => ({ (10) } - 1), _ => (0), }"),
  ("match x { 1 => return, 2 => return 5, _ => break }",
   "match x { 1 => (return), 2 => (return 5), _ => (break), }"),
  ("match x { E::B(a, mut b, _,) => a, E::A => 0 }",
   "match x { E::B(a, mut b, _) => (a), E::A => (0), }"),
  ("match x { E::B(_) => 1, _ => 0 }", "match x { E::B(_) => (1), _ => (0), }"),
  ("match x { -0 => 1, 0 => 2 }", "match x { -0 => (1), 0 => (2), }"),
  ("match x { 1_000 => 1 }", "match x { 1000 => (1), }"),
  ("match a + b { _ => 1 }", "match (a + b) { _ => (1), }"),
  ("match x = 5 { _ => 1 }", "match (x = 5) { _ => (1), }"),
  ("match E::B(1) { _ => 1 }", "match E::B(1) { _ => (1), }"),
  ("match E::A { _ => 1 }", "match E::A { _ => (1), }"),
  ("match (S {}) { _ => 1 }", "match (S {}) { _ => (1), }"),
  ("match f(S {}) { _ => 1 }", "match f(S {}) { _ => (1), }"),
  ("match { S {} } { _ => 1 }", "match { (S {}) } { _ => (1), }"),
  ("match x { _ => S { a: 1 } }", "match x { _ => (S { a: 1 }), }"),
  ("match x { 1 => {10} - 1, _ => 0 }", "ERR"),
  ("match x { 1 => 2 _ => 3 }", "ERR"),
  ("match x { 1 => {}.f }", "ERR"),
  ("match S {} { _ => 1 }", "ERR"),
  ("match x { _ if c => 1 }", "ERR"),
  ("match x { 1 | 2 => 1 }", "ERR"),
  ("match x { 1u8 => 1 }", "ERR"),
  ("match x { x => 1 }", "ERR"),
  ("match x { true => 1 }", "ERR"),
  ("match x { E::B(E::A) => 1 }", "ERR"),
  ("match x { E::B() => 1 }", "ERR"),
  ("match x { Some(y) => 1 }", "ERR"),
  -- `if let` is a `match`
  ("if let E::B(x) = y { 1 } else { 2 }", "match y { E::B(x) => ({ (1) }), _ => ({ (2) }), }"),
  ("if let E::A = y {}", "match y { E::A => ({}), _ => ({}), }"),
  ("if let 5 = y { 1 } else { 2 }", "match y { 5 => ({ (1) }), _ => ({ (2) }), }"),
  ("if let -5 = y {}", "match y { -5 => ({}), _ => ({}), }"),
  ("if let _ = y {}", "match y { _ => ({}), _ => ({}), }"),
  ("if let E::A = a == b {}", "match (a == b) { E::A => ({}), _ => ({}), }"),
  ("if let E::A = a + b * c {}", "match (a + (b * c)) { E::A => ({}), _ => ({}), }"),
  ("if let E::A = E::B(1) {}", "match E::B(1) { E::A => ({}), _ => ({}), }"),
  ("if let E::A = -x {}", "match (-x) { E::A => ({}), _ => ({}), }"),
  ("if let E::A = y { 1 } else if c { 2 } else { 3 }",
   "match y { E::A => ({ (1) }), _ => ({ (if c { (2) } else { (3) }) }), }"),
  ("if let E::A = y { 1 } else if let E::B(z) = w { z } else { 3 }",
   "match y { E::A => ({ (1) }), _ => ({ (match w { E::B(z) => ({ (z) }), _ => ({ (3) }), }) }), }"),
  ("if c { 1 } else if let E::A = y { 2 } else { 3 }",
   "if c { (1) } else { (match y { E::A => ({ (2) }), _ => ({ (3) }), }) }"),
  ("if let E::A = y { 1 } else { 2 } + 1",
   "(match y { E::A => ({ (1) }), _ => ({ (2) }), } + 1)"),
  ("if let E::A = y && c {}", "ERR"),
  ("if let E::A = y || c {}", "ERR"),
  ("if c && let E::A = y {}", "ERR"),
  ("if let E::A = S {} {}", "ERR"),
  ("if let E::A = x = y {}", "ERR"),
  ("if let x = y {}", "ERR"),
  ("if let E::A = y else {}", "ERR"),
  ("if let E::A = y {} else }", "ERR"),
  -- loops
  ("loop {}", "loop {}"),
  ("loop { x += 1; break; }", "loop { (x += 1); (break); }"),
  ("loop { continue }", "loop { (continue) }"),
  ("loop {} + 1", "(loop {} + 1)"),
  ("while x < 3 { x += 1 }", "while (x < 3) { (x += 1) }"),
  ("while { p } {}", "while { (p) } {}"),
  ("while x == (S {}) {}", "while (x == S {}) {}"),
  ("while E::A == E::A {}", "while (E::A == E::A) {}"),
  ("while S {} {}", "ERR"),
  ("while let E::B(x) = y { f(x); }",
   "loop { (match y { E::B(x) => ({ (f(x)); }), _ => (break), }) }"),
  ("while let E::A = { loop { break; } y } {}",
   "loop { (match { let _: () = loop { (break); }; (y) } { E::A => ({}), _ => (break), }) }"),
  ("while let E::A = { while c { break; } y } {}",
   "loop { (match { let _: () = while c { (break); }; (y) } { E::A => ({}), _ => (break), }) }"),
  ("while let E::A = { for i in 0..3 { continue; } y } {}",
   "loop { (match { let _: () = for i in (0)..(3) { (continue); }; (y) } { E::A => ({}), _ => (break), }) }"),
  ("while let E::A = y && c {}", "ERR"),
  ("while let E::A = { break; } {}", "ERR"),
  ("while let E::A = { continue; } {}", "ERR"),
  ("while let E::A = f(break) {}", "ERR"),
  ("while let E::A = match x { _ => break } {}", "ERR"),
  ("while let E::A = if c { continue } else { y } {}", "ERR"),
  ("while let E::A = { while break {} y } {}", "ERR"),
  ("while let E::A = { for i in 0..break {} y } {}", "ERR"),
  ("for i in 0..n {}", "for i in (0)..(n) {}"),
  ("for mut i in -5..5 { i += 1; }", "for mut i in (-5)..(5) { (i += 1); }"),
  ("for _ in a + 1..b * 2 {}", "for _ in (a + 1)..(b * 2) {}"),
  ("for i in a || b..c && d {}", "for i in (a || b)..(c && d) {}"),
  -- rustc reads `{0}..` as a range without an end, then the body `{ n }`
  ("for i in {0}..{ n } - 1 {}", "ERR"),
  ("for i in {0}..({ n } - 1) {}", "for i in ({ (0) })..({ (n) } - 1) {}"),
  ("for i in 0..if c { 1 } else { 2 } {}", "for i in (0)..(if c { (1) } else { (2) }) {}"),
  ("for i in 0..E::A {}", "for i in (0)..(E::A) {}"),
  ("for i in 0..(S {}) {}", "for i in (0)..(S {}) {}"),
  ("for i in 0..S {} {}", "ERR"),
  ("for i in 0.. {}", "ERR"),
  ("for i in 0..{3} {}", "ERR"),
  ("for i in ..3 {}", "ERR"),
  ("for i in 0..=3 {}", "ERR"),
  ("for i in (0..3) {}", "ERR"),
  ("for i in 0..3..4 {}", "ERR"),
  ("for i in v {}", "ERR"),
  ("for i in x = 0..3 {}", "ERR"),
  ("for mut _ in 0..3 {}", "ERR"),
  ("for E::A in 0..3 {}", "ERR"),
  -- exits
  ("return", "(return)"),
  ("return 5", "(return 5)"),
  ("return a + b * c", "(return (a + (b * c)))"),
  ("return - 1", "(return (-1))"),
  ("return x = 1", "(return (x = 1))"),
  ("return if c { 1 } else { 2 } - 1", "(return (if c { (1) } else { (2) } - 1))"),
  ("return { 1 } - 1", "(return ({ (1) } - 1))"),
  ("return S { a: 1 }", "(return S { a: 1 })"),
  ("return return", "(return (return))"),
  ("1 + return 5", "(1 + (return 5))"),
  ("1 + return 5 + 2", "(1 + (return (5 + 2)))"),
  ("(return 5) + 1", "((return 5) + 1)"),
  ("(return) + 1", "((return) + 1)"),
  ("-return 1", "(-(return 1))"),
  ("x = return", "(x = (return))"),
  ("x = return 1", "(x = (return 1))"),
  ("f(return, return 1)", "f((return), (return 1))"),
  ("S { a: return }", "S { a: (return) }"),
  ("Box::new(return)", "Box::new((return))"),
  ("println!(\"{}\", return)", "println!(\"{}\", (return))"),
  ("if return {} {}", "if (return {}) {}"),
  ("if return S {} {}", "if (return S {}) {}"),
  ("if break {}", "if (break) {}"),
  ("if continue {}", "if (continue) {}"),
  ("match break {}", "match (break) {}"),
  ("break", "(break)"),
  ("continue", "(continue)"),
  ("continue - 1", "((continue) - 1)"),
  ("(break) - 1", "((break) - 1)"),
  ("x = break", "(x = (break))"),
  ("break - 1", "ERR"),
  ("break 1", "ERR"),
  ("break x", "ERR"),
  ("break ()", "ERR"),
  ("break {}", "ERR"),
  ("break ..", "ERR"),
  ("break 'a", "ERR"),
  ("continue 'a", "ERR")
]

/-! ## Blocks: body and the expected statements in explicit form -/

def blockCases : List (String × String) := [
  ("{1} - 1", "let _: () = { (1) }; (-1)"),
  ("{1}; - 1", "({ (1) }); (-1)"),
  ("{1};; - 1;", "({ (1) }); (-1);"),
  ("if p {1} else {2} - 1", "let _: () = if p { (1) } else { (2) }; (-1)"),
  ("if p {} else {} ;", "(if p {} else {});"),
  ("if p {}", "(if p {})"),
  ("if p {} x", "let _: () = if p {}; (x)"),
  ("if p {} else if q {} x", "let _: () = if p {} else if q {}; (x)"),
  ("{} {}", "let _: () = {}; ({})"),
  ("{1} (2)", "let _: () = { (1) }; (2)"),
  ("{1} * x", "let _: () = { (1) }; (*x)"),
  ("{} !p", "let _: () = {}; (!p)"),
  ("if p {} -x.f;", "let _: () = if p {}; (-(x.f));"),
  ("let x = 5; x", "let x = 5; (x)"),
  ("let mut x: Box<Box<i32>>= Box::new(Box::new(1)); x", "let mut x: Box<Box<i32>> = Box::new(Box::new(1)); (x)"),
  ("let x: Box<Box<Box<u8>>>= 1;", "let x: Box<Box<Box<u8>>> = 1;"),
  ("let x: Box<u8>= 1;", "let x: Box<u8> = 1;"),
  ("x = 5", "(x = 5)"),
  ("x = 5;", "(x = 5);"),
  (";;; x", "(x)"),
  ("", ""),
  (";", ""),
  ("println!(\"{}\", 1)", "(println!(\"{}\", 1))"),
  ("println!(\"{}\", 1); 2", "(println!(\"{}\", 1)); (2)"),
  ("{ {1} }", "({ ({ (1) }) })"),
  ("let x = {1} - 1;", "let x = ({ (1) } - 1);"),
  ("x = {1} - 1;", "(x = ({ (1) } - 1));"),
  ("-{1} - 1", "((-{ (1) }) - 1)"),
  ("({1}) - 1", "({ (1) } - 1)"),
  ("({1} - 1);", "({ (1) } - 1);"),
  ("S { a: 1 }; S {}", "(S { a: 1 }); (S {})"),
  ("S {} + 1", "(S {} + 1)"),
  ("let y = if c {} + 1;", "let y = (if c {} + 1);"),
  ("if p {1} else {2}.f", "ERR"),
  ("{1}.f", "ERR"),
  ("{1} = 2", "ERR"),
  ("{1} == 2", "ERR"),
  ("{1} && p", "ERR"),
  ("5 6", "ERR"),
  ("let x = 5", "ERR"),
  ("let x = 5 x", "ERR"),
  ("x = 5 y = 6", "ERR"),
  -- the new block-like expressions follow the same statement rules
  ("match x { _ => {} } - 1", "let _: () = match x { _ => ({}), }; (-1)"),
  ("match x { _ => {} }; - 1", "(match x { _ => ({}), }); (-1)"),
  ("match x { _ => {} }", "(match x { _ => ({}), })"),
  ("match x {} x", "let _: () = match x {}; (x)"),
  ("loop {} - 1", "let _: () = loop {}; (-1)"),
  ("loop {}", "(loop {})"),
  ("loop {};", "(loop {});"),
  ("while c {} -1", "let _: () = while c {}; (-1)"),
  ("while c {}", "(while c {})"),
  ("for i in 0..3 {} - 1", "let _: () = for i in (0)..(3) {}; (-1)"),
  ("for i in 0..3 {}", "(for i in (0)..(3) {})"),
  ("if let E::A = x {} x", "let _: () = match x { E::A => ({}), _ => ({}), }; (x)"),
  ("if let E::A = x {}", "(match x { E::A => ({}), _ => ({}), })"),
  ("while let E::A = x {} x",
   "let _: () = loop { (match x { E::A => ({}), _ => (break), }) }; (x)"),
  ("while let E::A = x {}", "(loop { (match x { E::A => ({}), _ => (break), }) })"),
  ("match x {} * y", "let _: () = match x {}; (*y)"),
  ("loop {} (2)", "let _: () = loop {}; (2)"),
  ("return 5", "(return 5)"),
  ("return", "(return)"),
  ("return;", "(return);"),
  ("return; 5", "(return); (5)"),
  ("break", "(break)"),
  ("break;", "(break);"),
  ("continue", "(continue)"),
  ("x += 1", "(x += 1)"),
  ("x += 1;", "(x += 1);"),
  ("let mut x = 0; x -= 1; x", "let mut x = 0; (x -= 1); (x)"),
  ("match x {}.f", "ERR"),
  ("loop {}.f", "ERR"),
  ("loop {}?", "ERR"),
  ("match x {} = 1", "ERR"),
  ("loop {} += 1", "ERR"),
  ("return 5 6", "ERR"),
  ("break 5;", "ERR"),
  ("let E::A(x) = e;", "ERR"),
  ("let E::A = e;", "ERR"),
  ("let x @ E::A = e;", "ERR")
]

/-! ## Whole programs with their tree -/

def v (x : String) : SExpr := .place (.var x)
def lit (n : Nat) : SExpr := .int false n none
def b (x : String) : SBind := ⟨false, some x⟩

def treeCases : List (String × SProgram) := [
  ("fn main() {}", [.fn "main" [] .unit .nil]),
  ("fn main() -> () {}", [.fn "main" [] .unit .nil]),
  ("struct S {} struct T { a: i32, b: Box<S>, }",
   [.struct "S" [], .struct "T" [("a", .int .i32), ("b", .box (.named "S"))]]),
  ("struct S { a: i32 } impl Drop for S { fn drop(&mut self) { println!(\"{}\", self.a); } }",
   [.struct "S" [("a", .int .i32)],
    .dropImpl "S" (.stmt true (.print (.place (.field (.var "self") "a"))) .nil)]),
  ("impl Drop for S { fn drop( & mut self , ) { self.b.c = *self.d; } }",
   [.dropImpl "S" (.stmt true (.assign (.field (.field (.var "self") "b") "c")
      (.place (.deref (.field (.var "self") "d")))) .nil)]),
  ("fn f(mut x: u8, y: Box<S>,) -> Box<Box<i64>> { x }",
   [.fn "f" [⟨true, "x", .int .u8⟩, ⟨false, "y", .box (.named "S")⟩] (.box (.box (.int .i64)))
     (.tail (.place (.var "x")))]),
  ("fn f(a: bool, b: (), c: u64) -> bool { a }",
   [.fn "f" [⟨false, "a", .bool⟩, ⟨false, "b", .unit⟩, ⟨false, "c", .int .u64⟩] .bool
     (.tail (.place (.var "a")))]),
  ("fn main() { if a {} else if b {} else {} }",
   [.fn "main" [] .unit (.tail (.ite (.place (.var "a")) .nil
     (.tail (.ite (.place (.var "b")) .nil .nil))))]),
  ("fn main() { let mut x: u64 = 5_u64; let y = -3; }",
   [.fn "main" [] .unit (.letS true "x" (some (.int .u64)) (.int false 5 (some .u64))
     (.letS false "y" none (.int true 3 none) .nil))]),
  ("fn main() { if p { 1 } else { 2 }; {} if q {} x }",
   [.fn "main" [] .unit
     (.stmt true (.ite (.place (.var "p")) (.tail (.int false 1 none)) (.tail (.int false 2 none)))
     (.stmt false (.block .nil)
     (.stmt false (.ifOnly (.place (.var "q")) .nil)
     (.tail (.place (.var "x"))))))]),
  ("fn main() { x = S { a, b: Box::new(f(1, y)) }; }",
   [.fn "main" [] .unit (.stmt true (.assign (.var "x") (.structLit "S"
     (.cons "a" (.place (.var "a")) (.cons "b" (.boxNew (.call "f"
       (.cons (.int false 1 none) (.cons (.place (.var "y")) .nil)))) .nil)))) .nil)]),
  ("/**/ fn /* c /* nested */ */ main() { // line\n} /***/ //// not doc\n// end",
   [.fn "main" [] .unit .nil]),
  ("fn main() { x / *y; a /*c*/ / b }",
   [.fn "main" [] .unit
     (.stmt true (.bin (.op .div) (.place (.var "x")) (.place (.deref (.var "y"))))
     (.tail (.bin (.op .div) (.place (.var "a")) (.place (.var "b")))))]),
  ("fn _f() { let _x = r; let i32 = u8; let union_ = gen_; }",
   [.fn "_f" [] .unit (.letS false "_x" none (.place (.var "r"))
     (.letS false "i32" none (.place (.var "u8"))
     (.letS false "union_" none (.place (.var "gen_")) .nil)))]),
  ("", []),
  -- milestone 2
  ("enum E { A, B(i32, Box<E>), } enum F {} enum G { X(bool,) }",
   [.enum "E" [("A", []), ("B", [.int .i32, .box (.named "E")])], .enum "F" [],
    .enum "G" [("X", [.bool])]]),
  ("fn main() { if let E::B(x, _) = e { x } }",
   [.fn "main" [] .unit (.tail (.matchE (v "e")
     (.cons (.variant "E" "B" [b "x", ⟨false, none⟩]) (.block (.tail (v "x")))
     (.cons .wild (.block .nil) .nil))))]),
  ("fn main() { if let E::A = e { 1 } else if c { 2 } else { 3 } }",
   [.fn "main" [] .unit (.tail (.matchE (v "e")
     (.cons (.variant "E" "A" []) (.block (.tail (lit 1)))
     (.cons .wild (.block (.tail (.ite (v "c") (.tail (lit 2)) (.tail (lit 3))))) .nil))))]),
  ("fn main() { if c {} else if let E::A = e {} x }",
   [.fn "main" [] .unit (.stmt false (.ite (v "c") .nil (.tail (.matchE (v "e")
     (.cons (.variant "E" "A" []) (.block .nil) (.cons .wild (.block .nil) .nil)))))
     (.tail (v "x")))]),
  ("fn main() { while let E::B(mut k) = f() { g(k); } }",
   [.fn "main" [] .unit (.tail (.loop (.tail (.matchE (.call "f" .nil)
     (.cons (.variant "E" "B" [⟨true, some "k"⟩])
       (.block (.stmt true (.call "g" (.cons (v "k") .nil)) .nil))
     (.cons .wild .brk .nil))))))]),
  ("fn main() { for mut i in 0..n { i += 2; } for _ in -1..x.f {} }",
   [.fn "main" [] .unit (.stmt false (.forE ⟨true, some "i"⟩ (lit 0) (v "n")
       (.stmt true (.opAssign .add (.var "i") (lit 2)) .nil))
     (.tail (.forE ⟨false, none⟩ (.int true 1 none) (.place (.field (.var "x") "f")) .nil)))]),
  ("fn main() { match x { -5 => 1, 7 => {} _ => return } }",
   [.fn "main" [] .unit (.tail (.matchE (v "x")
     (.cons (.int true 5) (lit 1) (.cons (.int false 7) (.block .nil)
     (.cons .wild .retUnit .nil)))))]),
  ("fn f() -> i32 { return 5 }", [.fn "f" [] (.int .i32) (.tail (.ret (lit 5)))]),
  ("fn f() { loop { break; continue } while c { x *= 2 } }",
   [.fn "f" [] .unit (.stmt false (.loop (.stmt true .brk (.tail .cont)))
     (.tail (.whileE (v "c") (.tail (.opAssign .mul (.var "x") (lit 2))))))]),
  ("fn f() { let e = E::B(1, E::A); x = Some::None; }",
   [.fn "f" [] .unit (.letS false "e" none
     (.variant "E" "B" (.cons (lit 1) (.cons (.variant "E" "A" .nil) .nil)))
     (.stmt true (.assign (.var "x") (.variant "Some" "None" .nil)) .nil))]),
  ("fn f() { match x { 1 => {10} - 1 => 2, _ => 0 } }",
   [.fn "f" [] .unit (.tail (.matchE (v "x")
     (.cons (.int false 1) (.block (.tail (lit 10))) (.cons (.int true 1) (lit 2)
     (.cons .wild (lit 0) .nil)))))])
]

/-! ## Rejected sources, with a piece of the expected message -/

def wrapMain (s : String) : String := s!"fn main() \{ {s} }"

def rejectCases : List (String × String) := [
  -- operators and precedence
  (wrapMain "a < b < c;", "chained"),
  (wrapMain "a == b == c;", "chained"),
  (wrapMain "a < b > c;", "chained"),
  (wrapMain "a <= b >= c;", "chained"),
  (wrapMain "a < b == c;", "chained"),
  (wrapMain "x<-1;", "`<-`"),
  (wrapMain "x ^= 1;", "compound"),
  (wrapMain "x &= 1;", "compound"),
  (wrapMain "x |= 1;", "compound"),
  (wrapMain "x <<= 1;", "compound"),
  (wrapMain "x >>= 1;", "compound"),
  (wrapMain "x += 1; x -= 1; x *= 1; x /= 1; x %= 1;", "ERR-NONE"),
  (wrapMain "a + b += 1;", "left side of a compound"),
  (wrapMain "x += 1 += 2;", "left side of a compound"),
  (wrapMain "f() += 1;", "left side of a compound"),
  (wrapMain "1 + 2 << 3;", "shift"),
  (wrapMain "a >> 1;", "shift"),
  (wrapMain "a & b;", "bitwise"),
  (wrapMain "a | b;", "bitwise"),
  (wrapMain "a ^ b;", "bitwise"),
  (wrapMain "1..2;", "range"),
  (wrapMain "a..=b;", "range"),
  (wrapMain "let r = ..;", "expected an expression"),
  (wrapMain "!;", "expected an expression"),
  (wrapMain "x = -;", "expected an expression"),
  (wrapMain "+5;", "expected an expression"),
  (wrapMain "x => 1;", "expected"),
  (wrapMain "a + b = c;", "left side of `=`"),
  (wrapMain "a = 1 = 2;", "left side of `=`"),
  (wrapMain "a || b = c;", "left side of `=`"),
  (wrapMain "x == y = z;", "left side of `=`"),
  (wrapMain "-x = 1;", "left side of `=`"),
  (wrapMain "S { a } = s;", "left side of `=`"),
  (wrapMain "E::A = e;", "left side of `=`"),
  -- `_` is not an identifier (spec change 1)
  (wrapMain "_ = 5;", "`_`"),
  (wrapMain "let x = _;", "`_`"),
  (wrapMain "let mut _ = 1;", "`_`"),
  (wrapMain "f(_);", "`_`"),
  (wrapMain "_(1);", "`_`"),
  (wrapMain "let y = x._;", "expected a field name"),
  (wrapMain "let s = S { _: 1 };", "expected a field name"),
  (wrapMain "let s = _ { a: 1 };", "`_`"),
  (wrapMain "let x: _ = 1;", "expected a type"),
  (wrapMain "let b: Box<_> = Box::new(1);", "expected a type"),
  ("fn _() {}", "`_`"),
  ("fn f(_: i32) {}", "`_`"),
  ("fn f(mut _: i32) {}", "`_`"),
  ("struct _ {}", "`_`"),
  ("struct S { _: i32 }", "`_`"),
  ("enum _ { A }", "`_`"),
  ("enum E { _ }", "`_`"),
  (wrapMain "let e = _::A;", "`_`"),
  (wrapMain "let e = E::_;", "`_`"),
  (wrapMain "match e { _::A => 1 }", "expected `=>`"),
  (wrapMain "match e { E::_ => 1 }", "`_`"),
  ("fn f(x: _) {}", "expected a type"),
  ("impl Drop for _ { fn drop(&mut self) {} }", "`_`"),
  (wrapMain "let _x = 1; let __ = _x; let x_ = __;", "ERR-NONE"),
  (wrapMain "match e { E::A(_x, __) => 1, _ => 2 }", "ERR-NONE"),
  -- out of the subset
  (wrapMain "let x;", "without a value"),
  (wrapMain "let x: i32;", "without a value"),
  (wrapMain "let (a, b) = (1, 2);", "patterns"),
  (wrapMain "let E::A(x) = e;", "patterns"),
  (wrapMain "let _ = 1;", "`_`"),
  (wrapMain "let mut mut x = 1;", "keyword"),
  (wrapMain "let ref x = 1;", "keyword"),
  (wrapMain "let x = 1 else { return; };", "let ... else"),
  (wrapMain "let f = |x| x;", "closures"),
  (wrapMain "let f = || 1;", "closures"),
  (wrapMain "let f = move || 1;", "`move`"),
  (wrapMain "let r = &x;", "references"),
  (wrapMain "let r = &mut x;", "references"),
  (wrapMain "let r = &&x;", "references"),
  ("fn f(x: &i32) {}", "references"),
  ("fn f(x: &mut i32) {}", "references"),
  (wrapMain "let x = 5 as u8;", "casts"),
  (wrapMain "let t = (1, 2);", "tuples"),
  (wrapMain "let t = (1,);", "tuples"),
  (wrapMain "let t: (i32, i32) = 1;", "tuple"),
  (wrapMain "let t: (i32) = 1;", "parenthesized types"),
  (wrapMain "let x: [i32; 2] = 1;", "expected a type"),
  (wrapMain "let x: ! = 1;", "expected a type"),
  (wrapMain "let x: fn() = f;", "keyword"),
  (wrapMain "let x: dyn T = f;", "keyword"),
  (wrapMain "let x: Self = f;", "keyword"),
  (wrapMain "let x: i8 = 1;", "`i8` is not supported"),
  (wrapMain "let x: usize = 1;", "`usize` is not supported"),
  (wrapMain "let x: String = 1;", "`String` is not supported"),
  (wrapMain "let x: char = 1;", "`char` is not supported"),
  (wrapMain "let x: Vec<i32> = 1;", "generics"),
  (wrapMain "let x: E<i32> = 1;", "generics"),
  (wrapMain "let x: Option<i32> = None;", "generics"),
  (wrapMain "let x: std::X = 1;", "paths"),
  (wrapMain "let b: Box<i32,> = Box::new(1);", "expected `>`"),
  (wrapMain "let b: Box<<i32>> = 1;", "expected `<`"),
  (wrapMain "let b: Box = 1;", "expected `<`"),
  (wrapMain "let x = Box::;", "only `Box::new`"),
  (wrapMain "let x = Box::from(1);", "only `Box::new`"),
  (wrapMain "let x = Box::<i32>::new(1);", "only `Box::new`"),
  (wrapMain "let x = Box::new::<i32>(1);", "generics"),
  (wrapMain "Box::new(1, 2);", "expected `)`"),
  (wrapMain "Box::new();", "expected an expression"),
  (wrapMain "std::process::exit(1);", "paths"),
  (wrapMain "S::new();", "empty parentheses"),
  (wrapMain "f::<i32>();", "generics"),
  (wrapMain "let x = ::E::A;", "paths"),
  (wrapMain "let x = crate::E::A;", "`crate`"),
  (wrapMain "let x = self::E::A;", "`self`"),
  (wrapMain "let x = super::E::A;", "`super`"),
  ("fn f<T>(x: T) {}", "generics"),
  ("struct S<T> { a: T }", "generics"),
  ("trait T {}", "expected `fn`"),
  ("impl S {}", "only `impl Drop"),
  ("impl E {}", "only `impl Drop"),
  ("impl Clone for S {}", "only `impl Drop"),
  ("impl<T> Drop for S {}", "generics"),
  ("impl Drop for S<T> {}", "generics"),
  ("mod m {}", "expected `fn`"),
  ("use std::mem;", "`use` is not supported"),
  ("use E::*;", "`use` is not supported"),
  ("const X: i32 = 1;", "expected `fn`"),
  ("static X: i32 = 1;", "expected `fn`"),
  ("type T = i32;", "expected `fn`"),
  ("union U { a: i32 }", "expected `fn`"),
  ("unsafe fn f() {}", "expected `fn`"),
  ("extern \"C\" fn f() {}", "expected `fn`"),
  ("pub fn main() {}", "expected `fn`"),
  ("pub enum E { A }", "expected `fn`"),
  ("async fn main() {}", "expected `fn`"),
  ("const fn f() {}", "expected `fn`"),
  ("fn main() {} ;", "expected `fn`"),
  ("struct S {};", "expected `fn`"),
  ("enum E {};", "expected `fn`"),
  ("fn main();", "expected `{`"),
  ("fn main() -> ! {}", "expected a type"),
  ("fn main() -> impl T {}", "keyword"),
  ("fn main() where {}", "`where`"),
  (wrapMain "unsafe {}", "`unsafe` is not supported"),
  (wrapMain "async {}", "`async` is not supported"),
  (wrapMain "const X: i32 = 1;", "items inside"),
  (wrapMain "static X: i32 = 1;", "items inside"),
  (wrapMain "fn inner() {}", "items inside"),
  (wrapMain "struct T {}", "items inside"),
  (wrapMain "enum T { A }", "items inside"),
  (wrapMain "use std::mem;", "items inside"),
  (wrapMain "use E::*;", "items inside"),
  -- enums
  ("enum E { A, B(i32, Box<E>), C, }", "ERR-NONE"),
  ("enum E {}", "ERR-NONE"),
  ("enum E { A, A }", "ERR-NONE"),
  ("enum Box { A }", "ERR-NONE"),
  ("impl Drop for E { fn drop(&mut self) {} }", "ERR-NONE"),
  ("enum E { A } impl Drop for E { fn drop(&mut self) {} }", "1:28: `impl Drop` for an enum"),
  ("impl Drop for E { fn drop(&mut self) {} } struct S {} enum E { A }", "1:15: `impl Drop` for an enum"),
  ("struct E {} impl Drop for E { fn drop(&mut self) {} }", "ERR-NONE"),
  ("fn main() {\n    x ^= 1;\n}\n", "2:7: this compound assignment is not supported"),
  ("enum E { B() }", "empty parentheses"),
  ("enum E { A { x: i32 } }", "struct variants"),
  ("enum E { A {} }", "struct variants"),
  ("enum E { A = 1 }", "discriminants"),
  ("enum E<T> { A(T) }", "generics"),
  ("enum E where { A }", "`where`"),
  ("enum E { A(pub i32) }", "expected a type"),
  ("enum E { pub A }", "`pub`"),
  ("enum E { A B }", "expected `,` or `}`"),
  ("enum E { A(i32 i32) }", "expected `,` or `)`"),
  ("enum E { A(i32,,) }", "expected a type"),
  ("enum E { A(,) }", "expected a type"),
  ("enum E { A(&i32) }", "references"),
  ("enum E { A(i32, (i32, i32)) }", "tuple"),
  ("enum E;", "expected `{`"),
  ("enum E(i32);", "expected `{`"),
  ("#[derive(Clone)] enum E { A }", "attributes"),
  ("#[derive(Debug)] struct S {}", "attributes"),
  ("enum E { #[default] A }", "attributes"),
  (wrapMain "let e = E::B();", "empty parentheses"),
  (wrapMain "let e = E::A { x: 1 };", "struct variants"),
  (wrapMain "let e = E::A {};", "struct variants"),
  (wrapMain "let e = E::A::B;", "paths"),
  (wrapMain "let e = E::<i32>::A;", "generics"),
  (wrapMain "let e = E::A::<i32>;", "paths"),
  (wrapMain "let e = E::A(1)(2);", "only a function name"),
  (wrapMain "let e = E::A.x;", "temporaries"),
  (wrapMain "let e = E::A!();", "macros"),
  (wrapMain "let e = Self::A;", "`Self::V`"),
  ("impl Drop for S { fn drop(&mut self) { let e = Self::A; } }", "`Self::V`"),
  (wrapMain "let e = Self;", "`Self` is not supported"),
  (wrapMain "let e = Some(1);", "ERR-NONE"),
  (wrapMain "let e = None;", "ERR-NONE"),
  -- patterns
  (wrapMain "match x { 1 => 2, -3 => 4, E::A => 5, E::B(a, mut b, _) => 6, _ => 7 }", "ERR-NONE"),
  (wrapMain "match x { 5u8 => 1, _ => 0 }", "suffix"),
  (wrapMain "match x { -5i32 => 1, _ => 0 }", "suffix"),
  (wrapMain "match x { - x => 1 }", "integer literal after `-`"),
  (wrapMain "match x { --5 => 1 }", "integer literal after `-`"),
  (wrapMain "match x { y => 1 }", "variable"),
  (wrapMain "match x { mut y => 1 }", "variable"),
  (wrapMain "match x { ref y => 1 }", "variable"),
  (wrapMain "match x { None => 1 }", "variable"),
  (wrapMain "match x { Some(y) => 1 }", "unqualified"),
  (wrapMain "match x { Ok(y) => 1, Err(e) => 2 }", "unqualified"),
  (wrapMain "match x { A(y) => 1 }", "unqualified"),
  (wrapMain "match x { true => 1, false => 0 }", "`bool` patterns"),
  (wrapMain "match x { Self::A => 1 }", "`Self::V`"),
  (wrapMain "match x { _ if c => 1 }", "guards"),
  (wrapMain "match x { E::A if c => 1 }", "guards"),
  (wrapMain "match x { 1 | 2 => 1, _ => 0 }", "`|`"),
  (wrapMain "match x { | 1 => 1, _ => 0 }", "`|`"),
  (wrapMain "match x { E::A | E::B(_) => 1 }", "`|`"),
  (wrapMain "match x { E::B(a | b) => 1 }", "`|`"),
  (wrapMain "match x { y @ 1 => 1 }", "`@`"),
  (wrapMain "match x { E::B(y @ _) => 1 }", "`@`"),
  (wrapMain "match x { 1..=5 => 1, _ => 0 }", "range patterns"),
  (wrapMain "match x { 1..5 => 1, _ => 0 }", "range patterns"),
  (wrapMain "match x { 1... => 1, _ => 0 }", "range patterns"),
  (wrapMain "match x { ..5 => 1, _ => 0 }", "range patterns"),
  (wrapMain "match x { E::B(E::A) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(5) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(-5) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(true) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B((a, b)) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(a(b)) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(S { a }) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(Self::A) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(&a) => 1 }", "nested patterns"),
  (wrapMain "match x { E::B(..) => 1 }", "`..` in patterns"),
  (wrapMain "match x { E::B(a, ..) => 1 }", "`..` in patterns"),
  (wrapMain "match x { E::B(ref a) => 1 }", "`ref`"),
  (wrapMain "match x { E::B(mut _) => 1 }", "`mut` must be followed by a name"),
  (wrapMain "match x { E::B(mut mut a) => 1 }", "keyword"),
  (wrapMain "match x { E::B() => 1 }", "empty parentheses"),
  (wrapMain "match x { E::A { x } => 1 }", "struct variants"),
  (wrapMain "match x { E::A {} => 1 }", "struct variants"),
  (wrapMain "match x { S { a } => 1 }", "struct patterns"),
  (wrapMain "match x { E::A::B => 1 }", "paths"),
  (wrapMain "match x { E::<i32>::A => 1 }", "generics"),
  (wrapMain "match x { (a, b) => 1 }", "tuple patterns"),
  (wrapMain "match x { &a => 1 }", "references"),
  (wrapMain "match x { [a] => 1 }", "slice patterns"),
  (wrapMain "match x { \"a\" => 1 }", "expected a pattern"),
  (wrapMain "match x { #[cfg(x)] _ => 1 }", "attributes"),
  (wrapMain "match x { _ => 1 2 => 3 }", "expected `,` or `}`"),
  (wrapMain "match x { _ = 1 }", "expected `=>`"),
  (wrapMain "match x { _ -> 1 }", "expected `=>`"),
  (wrapMain "match x { 1 => {10} - 1, _ => 0 };", "expected `=>`"),
  (wrapMain "match x { 1 => {}.f }", "block-like"),
  (wrapMain "match x { 1 => {}? }", "`?`"),
  (wrapMain "match x { _ => 1 }.f;", "block-like"),
  (wrapMain "match x 1", "expected `{`"),
  (wrapMain "if let x = e {}", "variable"),
  (wrapMain "if let Some(x) = e {}", "unqualified"),
  (wrapMain "if let E::A | E::B = e {}", "`|`"),
  (wrapMain "if let E::A: E = e {}", "type annotations"),
  (wrapMain "if let E::A = e && c {}", "`let` chains"),
  (wrapMain "if let E::A = e || c {}", "`let` chains"),
  (wrapMain "if c && let E::A = e {}", "`let` is only allowed"),
  (wrapMain "if let E::A = e {} else if let x = e {}", "variable"),
  (wrapMain "if let E::A = e {} else let E::A = e {}", "after `else`"),
  (wrapMain "while let x = e {}", "variable"),
  (wrapMain "while let E::A = e && c {}", "`let` chains"),
  (wrapMain "while c && let E::A = e {}", "`let` is only allowed"),
  -- loops and exits
  (wrapMain "loop {} while c {} for i in 0..3 {} for _ in a..b {}", "ERR-NONE"),
  (wrapMain "while let E::A = { break; } {}", "E0590"),
  (wrapMain "loop { while let E::A = { continue; } {} }", "E0590"),
  (wrapMain "loop { while let E::A = f(1 + { break; 2 }) {} }", "E0590"),
  (wrapMain "while let E::A = { loop { break; } e } {}", "ERR-NONE"),
  (wrapMain "while let E::A = { while let E::B(x) = e { break; } e } {}", "ERR-NONE"),
  (wrapMain "while let E::A = { for i in 0..3 { continue; } e } {}", "ERR-NONE"),
  (wrapMain "while let E::A = return {} {}", "ERR-NONE"),
  (wrapMain "while let E::A = return {}", "expected `{`"),
  (wrapMain "loop { break 5; }", "`break` with a value"),
  (wrapMain "loop { break x; }", "`break` with a value"),
  (wrapMain "loop { break - 1; }", "`break` with a value"),
  (wrapMain "loop { break (); }", "`break` with a value"),
  (wrapMain "loop { break {}; }", "`break` with a value"),
  (wrapMain "loop { break E::A; }", "`break` with a value"),
  (wrapMain "loop { break loop {}; }", "`break` with a value"),
  (wrapMain "loop { break 'a; }", "labels"),
  (wrapMain "loop { continue 'a; }", "labels"),
  (wrapMain "'a: loop {}", "labels"),
  (wrapMain "'a: {}", "lifetimes"),
  (wrapMain "loop { break; } continue; return; return 1;", "ERR-NONE"),
  (wrapMain "for i in 0..=3 {}", "`..=`"),
  (wrapMain "for i in 0...3 {}", "`..=`"),
  (wrapMain "for i in 0.. {}", "without an end"),
  (wrapMain "for i in 0..{3} {}", "without an end"),
  (wrapMain "for i in 0..; {}", "without an end"),
  (wrapMain "for i in ..3 {}", "without a start"),
  (wrapMain "for i in v {}", "only `for x in a..b`"),
  (wrapMain "for i in (0..3) {}", "range"),
  (wrapMain "for i in 0..3..4 {}", "chained"),
  (wrapMain "for i in 0..3 = 4 {}", "expected `{`"),
  (wrapMain "for (a, b) in 0..3 {}", "loop variable"),
  (wrapMain "for E::A in 0..3 {}", "only a variable"),
  (wrapMain "for x @ _ in 0..3 {}", "only a variable"),
  (wrapMain "for mut _ in 0..3 {}", "`mut` must be followed by a name"),
  (wrapMain "for ref x in 0..3 {}", "`ref`"),
  (wrapMain "for 5 in 0..3 {}", "loop variable"),
  (wrapMain "for i 0..3 {}", "expected `in`"),
  (wrapMain "for i in 0..3", "expected `{`"),
  (wrapMain "while c", "expected `{`"),
  (wrapMain "loop", "expected `{`"),
  (wrapMain "do {} while c;", "`do` is not supported"),
  -- places inside temporaries, calls and fields
  (wrapMain "f().x;", "temporaries"),
  (wrapMain "f().x = 1;", "temporaries"),
  (wrapMain "*f() = 1;", "temporaries"),
  (wrapMain "*f();", "temporaries"),
  (wrapMain "(a + b).x;", "temporaries"),
  (wrapMain "let y = (S { a: 1 }).a;", "temporaries"),
  (wrapMain "let y = S { a: 1 }.a;", "temporaries"),
  (wrapMain "let y = Box::new(S { a: 1 }).a;", "temporaries"),
  (wrapMain "let y = *Box::new(1);", "temporaries"),
  (wrapMain "let y = 5.f;", "temporaries"),
  (wrapMain "let y = -5.f;", "temporaries"),
  (wrapMain "let y = { s }.a;", "temporaries"),
  (wrapMain "let y = *E::A;", "temporaries"),
  (wrapMain "let y = (return).f;", "temporaries"),
  (wrapMain "x.f();", "method calls"),
  (wrapMain "x.f.g();", "method calls"),
  (wrapMain "x.0;", "tuple fields"),
  (wrapMain "x[0];", "indexing"),
  (wrapMain "x?;", "`?`"),
  (wrapMain "x.await;", "expected a field name"),
  (wrapMain "x.self;", "expected a field name"),
  (wrapMain "(f)(1);", "only a function name"),
  (wrapMain "f(1)(2);", "only a function name"),
  (wrapMain "let x = 5 (3);", "only a function name"),
  (wrapMain "let s = S { ..s };", "struct update"),
  (wrapMain "let s = S { a: 1, ..s };", "struct update"),
  (wrapMain "let s = S { 0: 1 };", "numbered fields"),
  (wrapMain "let s = S { self };", "keyword"),
  (wrapMain "if x == S { a: 1 } {}", "expected `;` or `}`"),
  (wrapMain "if p {} else }", "after `else`"),
  (wrapMain "if p {} else if }", "expected an expression"),
  (wrapMain "if p 1", "expected `{`"),
  -- macros and literals
  (wrapMain "vec![1];", "macros"),
  (wrapMain "assert!(true);", "macros"),
  (wrapMain "print!(\"{}\", 1);", "macros"),
  (wrapMain "eprintln!(\"{}\", 1);", "macros"),
  (wrapMain "println!(\"{:?}\", 1);", "format string"),
  (wrapMain "println!(\"{x}\");", "format string"),
  (wrapMain "println!(\"{} {}\", 1, 2);", "format string"),
  (wrapMain "println!(\"{}\");", "expected `,`"),
  (wrapMain "println!(\"{}\", 1, 2);", "expected `)`"),
  (wrapMain "println!(\"{}\", x = 1);", "named arguments"),
  (wrapMain "println!(\"{}\", self = 1);", "named arguments"),
  (wrapMain "println![\"{}\", 1];", "parentheses"),
  (wrapMain "println!{\"{}\", 1};", "parentheses"),
  (wrapMain "println!(\"hello\");", "format string"),
  (wrapMain "println!();", "format string"),
  (wrapMain "println!(\"{}\", 1) x", "expected `;`"),
  (wrapMain "let x = 5i8;", "suffix `i8`"),
  (wrapMain "let x = 5u32;", "suffix `u32`"),
  (wrapMain "let x = 5usize;", "suffix `usize`"),
  (wrapMain "let x = 5f64;", "suffix `f64`"),
  (wrapMain "let x = 5_x;", "suffix `x`"),
  (wrapMain "let x = 1.5;", "floating"),
  (wrapMain "let x = 1.;", "floating"),
  (wrapMain "let x = 1e3;", "suffix `e3`"),
  (wrapMain "let x = 0x10;", "suffix `x10`"),
  (wrapMain "let x = 0b1;", "suffix `b1`"),
  (wrapMain "let x = 0o7;", "suffix `o7`"),
  (wrapMain "let x = 'a';", "character literals"),
  (wrapMain "let x = 'ab';", "labels and lifetimes"),
  (wrapMain "let s = \"hi\";", "string literals"),
  (wrapMain "let s = b\"hi\";", "expected `;`"),
  (wrapMain "let s = r\"hi\";", "expected `;`"),
  (wrapMain "let s = \"a\\nb\";", "escapes"),
  -- comments and characters
  ("/// doc\nfn main() {}", "doc comments"),
  ("//! doc\nfn main() {}", "doc comments"),
  ("/** doc */ fn main() {}", "doc comments"),
  ("/*! doc */ fn main() {}", "doc comments"),
  (wrapMain "let x = 1; /// trailing\n", "doc comments"),
  ("fn main() { /* unterminated }", "unterminated"),
  ("fn main() { /* /* */ }", "unterminated"),
  ("#![allow(unused)] fn main() {}", "attributes"),
  (wrapMain "#[allow(unused)] let x = 1;", "attributes"),
  (wrapMain "é;", "unexpected character"),
  (wrapMain "let é = 1;", "unexpected character"),
  (wrapMain "let x = 1 ~ 2;", "expected `;`"),
  (wrapMain "$x;", "expected an expression"),
  ("fn main() { let x = 1;", "end of input"),
  ("fn main() { let x = 1; } }", "expected `fn`"),
  -- items
  ("struct S;", "unit structs"),
  ("struct S(i32);", "tuple structs"),
  ("struct S { pub a: i32 }", "`pub`"),
  ("struct S { a: i32 b: i32 }", "expected `}`"),
  ("struct S { a }", "expected `:`"),
  ("struct Box {}", "ERR-NONE"),
  ("fn f(self) {}", "`self`"),
  ("fn f(&self) {}", "expected a parameter name"),
  ("fn f(x) {}", "expected `:`"),
  ("fn f(_: i32) {}", "`_`"),
  ("fn f((a, b): (i32, i32)) {}", "expected a parameter name"),
  ("fn f(mut self: i32) {}", "`self`"),
  ("fn f() { self.a = 1; }", "`self` is only allowed"),
  ("fn f() { let x = self; }", "`self` is only allowed"),
  ("impl Drop for S { fn drop(&self) {} }", "expected `mut`"),
  ("impl Drop for S { fn drop(self) {} }", "expected `&mut self`"),
  ("impl Drop for S { fn drop(&mut self, x: i32) {} }", "expected `)`"),
  ("impl Drop for S { fn drop(&mut self) -> () {} }", "no return type"),
  ("impl Drop for S { fn drop(&mut self) {} fn other() {} }", "only `fn drop`"),
  ("impl Drop for S { fn foo(&mut self) {} }", "fn drop"),
  ("impl Drop for S {}", "fn drop"),
  ("impl Drop for Box<S> { fn drop(&mut self) {} }", "generics"),
  ("impl Drop for S { fn drop(mut self: &mut Self) {} }", "expected `&mut self`"),
  ("impl Drop for S { fn drop(&mut self) { let self = 1; } }", "keyword"),
  ("impl Drop for S { fn drop(&mut self) { match self.e { E::A => return, _ => {} } } }",
   "ERR-NONE"),
  -- keywords as names
  (wrapMain "let fn = 1;", "keyword"),
  (wrapMain "let match = 1;", "keyword"),
  (wrapMain "let async = 1;", "keyword"),
  (wrapMain "let await = 1;", "keyword"),
  (wrapMain "let dyn = 1;", "keyword"),
  (wrapMain "let try = 1;", "keyword"),
  (wrapMain "let yield = 1;", "keyword"),
  (wrapMain "let abstract = 1;", "keyword"),
  (wrapMain "let become = 1;", "keyword"),
  (wrapMain "let box = 1;", "keyword"),
  (wrapMain "let do = 1;", "keyword"),
  (wrapMain "let final = 1;", "keyword"),
  (wrapMain "let macro = 1;", "keyword"),
  (wrapMain "let override = 1;", "keyword"),
  (wrapMain "let priv = 1;", "keyword"),
  (wrapMain "let typeof = 1;", "keyword"),
  (wrapMain "let unsized = 1;", "keyword"),
  (wrapMain "let virtual = 1;", "keyword"),
  (wrapMain "let Self = 1;", "keyword"),
  (wrapMain "let super = 1;", "keyword"),
  (wrapMain "let crate = 1;", "keyword"),
  (wrapMain "let union = 1;", "keyword"),
  (wrapMain "let r#x = 1;", "expected `=`"),
  ("fn match() {}", "keyword"),
  ("fn f(in: i32) {}", "keyword"),
  ("struct S { type: i32 }", "keyword"),
  ("struct loop {}", "keyword"),
  ("impl Drop for enum {}", "keyword"),
  (wrapMain "let s = S { as: 1 };", "keyword"),
  (wrapMain "x.as;", "expected a field name"),
  (wrapMain "loop_(1); while_ = for_; match_ += return_;", "ERR-NONE")
]

/-! ## Names that are not identifiers

The spec takes names as strings, so only the parser makes sure that each is a
real Rust identifier. Every keyword of edition 2021 (strict and reserved, from
the Rust Reference; this list is independent of the parser's) and every raw
identifier must be refused in every place where a name is written. -/

def rustKeywords2021 : List String :=
  ["as", "break", "const", "continue", "crate", "else", "enum", "extern", "false", "fn", "for",
   "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return",
   "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use",
   "where", "while", "async", "await", "dyn",
   "abstract", "become", "box", "do", "final", "macro", "override", "priv", "typeof",
   "unsized", "virtual", "yield", "try"]

/-- Programs that write `k` where a name belongs, tagged with the kind of place:
`n` a name, `b` a variable in a pattern (where `_` is allowed), `t` a type, `e` an
expression, `c` a called function (`return(1)` returns `(1)`), `p` the enum of an
expression `E::V` (where `Box` means the standard `Box`). -/
def namePositions (k : String) : List (Char × String) := [
  ('n', s!"fn main() \{ let {k} = 1; }"),
  ('n', s!"fn main() \{ let mut {k} = 1; }"),
  ('n', s!"fn main() \{ let {k}: i32 = 1; }"),
  ('n', s!"fn f({k}: i32) \{}"),
  ('n', s!"fn f(mut {k}: i32) \{}"),
  ('n', s!"fn f(a: i32, {k}: i32) \{}"),
  ('n', s!"fn {k}() \{}"),
  ('n', s!"struct {k} \{}"),
  ('n', s!"struct S \{ {k}: i32 }"),
  ('n', s!"struct S \{ a: i32, {k}: i32 }"),
  ('n', s!"impl Drop for {k} \{ fn drop(&mut self) \{} }"),
  ('n', s!"enum {k} \{ A }"),
  ('n', s!"enum E \{ {k} }"),
  ('n', s!"enum E \{ A, {k}(i32) }"),
  ('t', s!"fn main() \{ let x: {k} = 1; }"),
  ('t', s!"fn main() \{ let x: Box<{k}> = 1; }"),
  ('t', s!"fn f(x: {k}) \{}"),
  ('t', s!"fn f() -> {k} \{}"),
  ('t', s!"enum E \{ A({k}) }"),
  ('t', s!"enum E \{ A(i32, Box<{k}>) }"),
  ('n', s!"fn main() \{ let s = S \{ {k}: 1 }; }"),
  ('n', s!"fn main() \{ let s = S \{ {k} }; }"),
  ('n', s!"fn main() \{ let s = {k} \{ a: 1 }; }"),
  ('n', s!"fn main() \{ let y = x.{k}; }"),
  ('n', s!"fn main() \{ x.{k} = 1; }"),
  ('n', s!"fn main() \{ x.{k} += 1; }"),
  ('c', s!"fn main() \{ {k}(1); }"),
  ('p', s!"fn main() \{ let e = {k}::A; }"),
  ('p', s!"fn main() \{ let e = {k}::A(1); }"),
  ('n', s!"fn main() \{ let e = E::{k}; }"),
  ('n', s!"fn main() \{ let e = E::{k}(1); }"),
  ('n', s!"fn main() \{ match e \{ {k}::A => 1 } }"),
  ('n', s!"fn main() \{ match e \{ E::{k} => 1 } }"),
  ('n', s!"fn main() \{ match e \{ E::{k}(x) => 1 } }"),
  ('b', s!"fn main() \{ match e \{ E::A({k}) => 1 } }"),
  ('b', s!"fn main() \{ match e \{ E::A(x, {k}) => 1 } }"),
  ('n', s!"fn main() \{ match e \{ E::A(mut {k}) => 1 } }"),
  ('b', s!"fn main() \{ if let E::A({k}) = e \{} }"),
  ('b', s!"fn main() \{ while let E::A({k}) = e \{} }"),
  ('b', s!"fn main() \{ for {k} in 0..3 \{} }"),
  ('n', s!"fn main() \{ for mut {k} in 0..3 \{} }"),
  ('e', s!"fn main() \{ {k} = 1; }"),
  ('e', s!"fn main() \{ {k} += 1; }"),
  ('e', s!"fn main() \{ let y = {k} + 1; }"),
  ('e', s!"fn main() \{ match {k} \{ _ => 1 } }"),
  ('e', s!"fn main() \{ for i in {k}..3 \{} }"),
  ('n', s!"impl Drop for S \{ fn drop(&mut self) \{ let {k} = 1; } }"),
  ('n', s!"impl Drop for S \{ fn drop(&mut self) \{ self.{k} = 1; } }")]

/-- `true`, `false`, `break`, `continue` and `return` are expressions (`break + 1`
is `(break) + 1`, as in rustc), and `_` is a pattern, so those uses are right. -/
def nameRejects : List String :=
  (rustKeywords2021 ++ ["r#x", "r#true", "r#self", "r #x", "_"]).flatMap fun k =>
    (namePositions k).filterMap fun (kind, p) =>
      if kind == 'e' && ["true", "false", "break", "continue", "return"].contains k then none
      else if kind == 'c' && k == "return" then none
      else if kind == 'b' && k == "_" then none
      else some p

/-- The same places with ordinary names, which must be accepted (a name that
is a type in Rust is not used as a type, and `Box::` is the standard `Box`). -/
def nameAccepts : List String :=
  ["x", "_x", "x_", "__", "r", "raw", "safe", "u8", "i32", "Drop", "Some", "None", "println",
   "new", "selfie", "trueish", "r_x", "fn_", "Box"].flatMap fun k =>
    (namePositions k).filterMap fun (kind, p) =>
      if kind == 't' && ["u8", "i32", "Drop", "Box"].contains k then none
      else if kind == 'p' && k == "Box" then none
      else some p

/-! ## Random trees for the round trip

Only canonical trees: what the parser can produce (see `RustSpec/Impl/Print.lean`). -/

abbrev G := StateM StdGen

def rnd (n : Nat) : G Nat := modifyGet fun g => randNat g 0 (n - 1)
def pick {α} [Inhabited α] (xs : List α) : G α := do return xs[← rnd xs.length]!
def chance (pct : Nat) : G Bool := return (← rnd 100) < pct

def varNames : List String :=
  ["a", "b", "x", "y1", "_z", "foo_bar", "r", "i32", "u8", "println", "new", "drop", "Drop",
   "S", "self_", "iff", "letx", "ab_cd", "__", "mut_", "Box", "Some", "None", "match_"]
def structNames : List String := ["S", "T", "Node", "Pair", "a_b", "Drop_", "Boxed"]
def enumNames : List String := ["E", "List", "Shape", "Option_", "Some", "i32", "None"]
def variantNames : List String := ["A", "B", "Nil", "Cons", "Some", "None", "new", "Box", "x"]
def fnNames : List String := ["f", "g", "main", "println", "new", "id_", "i64", "Box"]
def fieldNames : List String := ["a", "b", "f", "next", "u8", "len", "x0", "Box"]

def genTy : Nat → G STy
  | 0 => do pick [.int .u8, .int .i32, .int .i64, .int .u64, .bool, .unit]
  | d + 1 => do
    match ← rnd 9 with
    | 0 | 1 => return .box (← genTy d)
    | 2 | 3 => return .named (← pick (structNames ++ enumNames.filter (· != "i32")))
    | _ => genTy 0

def genPlace (inDrop : Bool) : Nat → G SPlace
  | 0 => do
    if inDrop && (← chance 40) then return .var "self"
    return .var (← pick varNames)
  | d + 1 => do
    match ← rnd 5 with
    | 0 | 1 => return .field (← genPlace inDrop d) (← pick fieldNames)
    | 2 => return .deref (← genPlace inDrop d)
    | _ => genPlace inDrop 0

def genInt : G SExpr := do
  let n ← match ← rnd 4 with
    | 0 => rnd 10
    | 1 => rnd 1000
    | 2 => pure (2 ^ 63 + (← rnd 5))
    | _ => rnd 100000
  let suf ← pick [none, none, none, some .u8, some .i32, some .i64, some .u64]
  return .int (← chance 30) n suf

/-- A variable in a pattern; never `mut _`. -/
def genBind : G SBind := do
  if ← chance 25 then return ⟨false, none⟩
  return ⟨← chance 30, some (← pick varNames)⟩

def genPat : G SPat := do
  match ← rnd 6 with
  | 0 => return .wild
  | 1 => return .int (← chance 40) (← rnd 1000)
  | 2 => return .variant (← pick (enumNames ++ ["Box"])) (← pick variantNames) []
  | _ =>
    let n ← rnd 4
    return .variant (← pick (enumNames ++ ["Box"])) (← pick variantNames)
      (← (List.range n).mapM fun _ => genBind)

mutual
partial def genExpr (inDrop : Bool) : Nat → G SExpr
  | 0 => do
    match ← rnd 9 with
    | 0 | 1 => genInt
    | 2 => return .bool (← chance 50)
    | 3 => return .unit
    | 4 => return .variant (← pick enumNames) (← pick variantNames) .nil
    | 5 => pick [.brk, .cont, .retUnit]
    | _ => return .place (← genPlace inDrop 2)
  | d + 1 => do
    match ← rnd 32 with
    | 0 => return .un (← pick [.neg, .not]) (← genExpr inDrop d)
    | 1 | 2 | 3 | 4 =>
      let op ← pick [.or, .and, .op .eq, .op .ne, .op .lt, .op .le, .op .gt, .op .ge,
        .op .add, .op .sub, .op .mul, .op .div, .op .rem]
      return .bin op (← genExpr inDrop d) (← genExpr inDrop d)
    | 5 => return .structLit (← pick structNames) (← genFields inDrop d (← rnd 4))
    | 6 => return .boxNew (← genExpr inDrop d)
    | 7 => return .call (← pick fnNames) (← genArgs inDrop d (← rnd 4))
    | 8 => return .ite (← genExpr inDrop d) (← genBlock inDrop d) (← genElse inDrop d)
    | 9 => return .ifOnly (← genExpr inDrop d) (← genBlock inDrop d)
    | 10 => return .block (← genBlock inDrop d)
    | 11 | 12 => return .assign (← genPlace inDrop 2) (← genExpr inDrop d)
    | 13 => return .print (← genExpr inDrop d)
    | 14 => return .un .neg (← genInt)
    | 15 => return .variant (← pick enumNames) (← pick variantNames)
              (← genArgs inDrop d (← rnd 3))
    | 16 => return .opAssign (← pick [.add, .sub, .mul, .div, .rem]) (← genPlace inDrop 2)
              (← genExpr inDrop d)
    | 17 | 18 => return .matchE (← genExpr inDrop d) (← genArms inDrop d (← rnd 4))
    | 19 => return .loop (← genBlock inDrop d)
    | 20 => return .whileE (← genExpr inDrop d) (← genBlock inDrop d)
    | 21 => return .forE (← genBind) (← genExpr inDrop d) (← genExpr inDrop d) (← genBlock inDrop d)
    | 22 => return .ret (← genExpr inDrop d)
    | 23 => pick [.brk, .cont, .retUnit]
    | _ => genExpr inDrop 0

partial def genElse (inDrop : Bool) (d : Nat) : G SBlock := do
  match ← rnd 5 with
  | 0 => return .tail (.ite (← genExpr inDrop d) (← genBlock inDrop d) (← genElse inDrop d))
  | 1 => return .tail (.ifOnly (← genExpr inDrop d) (← genBlock inDrop d))
  | 2 => return .tail (.matchE (← genExpr inDrop d) (← genArms inDrop d (← rnd 3)))
  | _ => genBlock inDrop d

partial def genFields (inDrop : Bool) (d : Nat) : Nat → G SFields
  | 0 => return .nil
  | k + 1 => return .cons (← pick fieldNames) (← genExpr inDrop d) (← genFields inDrop d k)

partial def genArgs (inDrop : Bool) (d : Nat) : Nat → G SArgs
  | 0 => return .nil
  | k + 1 => return .cons (← genExpr inDrop d) (← genArgs inDrop d k)

partial def genArms (inDrop : Bool) (d : Nat) : Nat → G SArms
  | 0 => return .nil
  | k + 1 => do
    let body ← if ← chance 30 then genBlockLike inDrop d else genExpr inDrop d
    return .cons (← genPat) body (← genArms inDrop d k)

partial def genBlockLike (inDrop : Bool) (d : Nat) : G SExpr := do
  match ← rnd 7 with
  | 0 => return .ite (← genExpr inDrop d) (← genBlock inDrop d) (← genElse inDrop d)
  | 1 => return .ifOnly (← genExpr inDrop d) (← genBlock inDrop d)
  | 2 => return .matchE (← genExpr inDrop d) (← genArms inDrop d (← rnd 3))
  | 3 => return .loop (← genBlock inDrop d)
  | 4 => return .whileE (← genExpr inDrop d) (← genBlock inDrop d)
  | 5 => return .forE (← genBind) (← genExpr inDrop d) (← genExpr inDrop d) (← genBlock inDrop d)
  | _ => return .block (← genBlock inDrop d)

/-- A block of up to a few statements; `rest` must not be `.nil` after a
statement without `;`. -/
partial def genStmts (inDrop : Bool) (d : Nat) : Nat → G SBlock
  | 0 => do
    match ← rnd 4 with
    | 0 => return .nil
    | 1 => return .tail (← genBlockLike inDrop d)
    | _ => return .tail (← genExpr inDrop d)
  | k + 1 => do
    match ← rnd 4 with
    | 0 => return .letS (← chance 50) (← pick varNames)
             (← if ← chance 50 then some <$> genTy 2 else pure none)
             (← genExpr inDrop d) (← genStmts inDrop d k)
    | 1 => return .stmt true (← genExpr inDrop d) (← genStmts inDrop d k)
    | 2 =>
      let e ← genBlockLike inDrop d
      let rest ← genStmts inDrop d k
      match rest with
      | .nil => return .stmt true e .nil
      | _ => return .stmt false e rest
    | _ => return .stmt true (← genExpr inDrop d) (← genStmts inDrop d k)

partial def genBlock (inDrop : Bool) (d : Nat) : G SBlock := do
  if d == 0 then return .nil
  genStmts inDrop (d - 1) (← rnd 4)
end

def genItem : G SItem := do
  match ← rnd 5 with
  | 0 =>
    let n ← rnd 4
    let fs ← (List.range n).mapM fun _ => do return (← pick fieldNames, ← genTy 2)
    return .struct (← pick structNames) fs
  | 1 =>
    let n ← rnd 4
    let vs ← (List.range n).mapM fun _ => do
      let k ← rnd 3
      return (← pick variantNames, ← (List.range k).mapM fun _ => genTy 2)
    return .enum (← pick enumNames) vs
  | 2 => return .dropImpl (← pick structNames) (← genBlock true 4)
  | _ =>
    let n ← rnd 4
    let ps ← (List.range n).mapM fun _ => do
      return ({ mutable := ← chance 30, name := ← pick varNames, ty := ← genTy 2 } : SParam)
    let r ← if ← chance 40 then pure .unit else genTy 2
    return .fn (← pick fnNames) ps r (← genBlock false 4)

def genProgram : G SProgram := do
  let n ← rnd 4
  (List.range (n + 1)).mapM fun _ => genItem

/-! ## The unit tests -/

/-- The first line where `a` and `b` differ. -/
def firstDiff (a b : String) : String :=
  let rec go : List String → List String → String
    | x :: xs, y :: ys => if x == y then go xs ys else s!"\n  was `{x.trimAscii}`\n  now `{y.trimAscii}`"
    | x :: _, [] => s!"\n  was `{x.trimAscii}`, now nothing"
    | [], y :: _ => s!"\n  now `{y.trimAscii}`"
    | [], [] => "(same explicit print)"
  go (a.splitOn "\n") (b.splitOn "\n")

def runUnit (rounds : Nat) : IO UInt32 := do
  let ((), f) ← (do
    for (src, want) in exprCases do
      match exprOf src with
      | .ok e =>
        let got := explicitExpr e
        check (got == want) s!"expr `{src}`: got `{got}`, want `{want}`"
        -- the printed form reads back as the same tree
        let printed := collapse (Print.expr false 0 false 0 e)
        match exprOf printed with
        | .ok e' => check (SurfaceEq.expr e e') s!"expr `{src}`: reprint `{printed}` differs"
        | .error err => check false s!"expr `{src}`: reprint `{printed}` fails: {err}"
      | .error err => check (want == "ERR") s!"expr `{src}`: error {err}, want `{want}`"
    for (src, want) in blockCases do
      match bodyOf src with
      | .ok b =>
        let got := explicitBlock b
        check (got == want) s!"block `{src}`: got `{got}`, want `{want}`"
        let printed := Print.stmts false 1 b
        match bodyOf printed with
        | .ok b' => check (SurfaceEq.block b b') s!"block `{src}`: reprint `{printed}` differs"
        | .error err => check false s!"block `{src}`: reprint `{printed}` fails: {err}"
      | .error err => check (want == "ERR") s!"block `{src}`: error {err}, want `{want}`"
    for (src, want) in treeCases do
      match parseProgram src with
      | .ok p =>
        check (SurfaceEq.program p want) s!"tree `{src}`: got {repr p}"
        match parseProgram (printProgram p) with
        | .ok p' => check (SurfaceEq.program p p') s!"tree `{src}`: reprint differs"
        | .error err => check false s!"tree `{src}`: reprint fails: {err}"
      | .error err => check false s!"tree `{src}`: error {err}"
    for (src, want) in rejectCases do
      match parseProgram src with
      | .ok p => check (want == "ERR-NONE") s!"reject `{src}`: accepted as {repr p}"
      | .error err =>
        check (want == "ERR-ANY" || (err.splitOn want).length > 1)
          s!"reject `{src}`: message `{err}` lacks `{want}`"
    for src in nameRejects do
      match parseProgram src with
      | .ok p => check false s!"name `{src}`: accepted as {repr p}"
      | .error _ => check true ""
    for src in nameAccepts do
      match parseProgram src with
      | .ok _ => check true ""
      | .error err => check false s!"name `{src}`: refused: {err}"
    -- random round trip
    let mut g := mkStdGen 2026
    for i in [0:rounds] do
      let (p, g') := genProgram.run g
      g := g'
      let text := printProgram p
      match parseProgram text with
      | .ok p' =>
        check (SurfaceEq.program p p')
          s!"round trip {i} changed the tree: {firstDiff (printProgramExplicit p) (printProgramExplicit p')}\n{text}"
        check (printProgram p' == text) s!"round trip {i}: printing is not stable"
      | .error err => check false s!"round trip {i}: {err}\n{text}"
    : T Unit).run {}
  for m in f.msgs do IO.eprintln s!"FAIL {m}"
  IO.println s!"parser unit tests: {f.count - f.msgs.size} of {f.count} checks passed \
    ({exprCases.length} expressions, {blockCases.length} blocks, {treeCases.length} trees, \
    {rejectCases.length} rejects, {nameRejects.length} non-names, {nameAccepts.length} names, \
    {rounds} random round trips)"
  return if f.msgs.isEmpty then 0 else 1

/-! ## Random programs with known output, for rustc

A small evaluator of our tree: values are `i64` (also unsuffixed literals; the
generator keeps those small enough to be `i32` too), `bool` and the variants of
`enum E { A, B(i64), C(i64, bool) }`. -/

inductive V | int (i : Int) | bool (b : Bool) | unit | enum (k : String) (fs : List V)
deriving BEq, Inhabited

def V.text : V → String
  | .int i => toString i
  | .bool b => if b then "true" else "false"
  | _ => "?"

def inI64 (i : Int) : Bool := -(2 ^ 63) ≤ i && i < 2 ^ 63

/-- How a piece of code is left other than normally. `fail`: a panic, or something
outside the generated language; the generator then tries another program. -/
inductive Flow | brk | cont | ret | fail
deriving BEq, Inhabited

/-- Evaluation state: variables (innermost first), output (newest first), and
the rounds of loops run so far. -/
structure ES where
  vars : List (String × V)
  out : List String
  steps : Nat := 0

abbrev EM := ExceptT Flow (StateM ES)

def stop : EM α := throw .fail

def lookup (k : String) : EM V := do
  match (← get).vars.find? (·.1 == k) with
  | some (_, v) => pure v
  | none => stop

def replaceFirst (x : String) (v : V) : List (String × V) → Option (List (String × V))
  | [] => none
  | (k, w) :: rest => if k == x then some ((k, v) :: rest) else (replaceFirst x v rest).map ((k, w) :: ·)

/-- Assign to the innermost variable called `x`. -/
def setVar (x : String) (v : V) : EM Unit := do
  match replaceFirst x v (← get).vars with
  | some vs => modify fun s => { s with vars := vs }
  | none => stop

def pushVar (x : String) (v : V) : EM Unit := modify fun s => { s with vars := (x, v) :: s.vars }

/-- Run `m`; afterwards, also when it is left early, forget the variables it declared. -/
def inScope (m : EM α) : EM α := do
  let n := (← get).vars.length
  let restore : EM Unit := modify fun s => { s with vars := s.vars.drop (s.vars.length - n) }
  try
    let r ← m
    restore
    pure r
  catch f =>
    restore
    throw f

/-- One round of a loop. Programs that loop too long are useless for the test. -/
def tick : EM Unit := do
  modify fun s => { s with steps := s.steps + 1 }
  if (← get).steps > 2000 then stop

def num (i : Int) : EM V := if inI64 i then pure (.int i) else stop

def evalBinV : BinOp → V → V → EM V
  | .add, .int a, .int b => num (a + b)
  | .sub, .int a, .int b => num (a - b)
  | .mul, .int a, .int b => num (a * b)
  | .div, .int a, .int b => if b == 0 then stop else num (a.tdiv b)
  | .rem, .int a, .int b => if b == 0 || !inI64 (a.tdiv b) then stop else num (a.tmod b)
  | .eq, a, b => pure (.bool (a == b))
  | .ne, a, b => pure (.bool (a != b))
  | .lt, .int a, .int b => pure (.bool (decide (a < b)))
  | .le, .int a, .int b => pure (.bool (decide (a ≤ b)))
  | .gt, .int a, .int b => pure (.bool (decide (a > b)))
  | .ge, .int a, .int b => pure (.bool (decide (a ≥ b)))
  | _, _, _ => stop

/-- The functions of the prelude, written in Lean. -/
def callV : String → List V → EM V
  | "id", [v] => pure v
  | "add", [.int a, .int b] => num (a + b)
  | "mk", [.int n] =>
    pure (if n > 0 then .enum "B" [.int n] else if n < 0 then .enum "C" [.int n, .bool (n < -5)]
          else .enum "A" [])
  | "find", [.int n] =>
    pure (.int ((((List.range 10).map Int.ofNat).find? fun i => i * i ≥ n).getD (-1)))
  | "sum_to", [.int n] =>
    if n > 10000 then stop
    else num ((((List.range n.toNat).filter (· % 3 != 2)).map Int.ofNat).foldl (· + ·) 0)
  | "depth", [.enum "A" []] => pure (.int 0)
  | "depth", [.enum "B" [.int x]] => pure (.int x)
  | "depth", [.enum "C" [.int x, .bool b]] => num (if b then -x else x)
  | _, _ => stop

def litVal (neg : Bool) (n : Nat) : Int := if neg then -(n : Int) else n

/-- The variables a pattern binds, if it fits the value. -/
def matchPat : SPat → V → Option (List (String × V))
  | .wild, _ => some []
  | .int neg n, .int i => if i == litVal neg n then some [] else none
  | .variant _ v bs, .enum k fs =>
    if v == k && bs.length == fs.length then
      some ((bs.zip fs).filterMap fun (b, w) => b.name.map (·, w))
    else none
  | _, _ => none

/-- Run `round` until it breaks. `continue` starts the next round. -/
partial def loopV (round : EM Bool) : EM Unit := do
  tick
  let again ← tryCatch round fun f => match f with
    | .brk => pure false
    | .cont => pure true
    | f => throw f
  if again then loopV round

mutual
partial def evalE : SExpr → EM V
  | .int neg n _ => num (litVal neg n)
  | .bool b => pure (.bool b)
  | .unit => pure .unit
  | .place p => lookup (Print.placeStr false p)
  | .un .neg e => do
    match ← evalE e with
    | .int i => num (-i)
    | _ => stop
  | .un .not e => do
    match ← evalE e with
    | .bool b => pure (.bool !b)
    | _ => stop
  | .bin .and a b => do
    match ← evalE a with
    | .bool true => evalE b
    | .bool false => pure (.bool false)
    | _ => stop
  | .bin .or a b => do
    match ← evalE a with
    | .bool true => pure (.bool true)
    | .bool false => evalE b
    | _ => stop
  | .bin (.op op) a b => do
    let v ← evalE a
    let w ← evalE b
    evalBinV op v w
  | .variant _ k as => do return .enum k (← evalArgs as)
  | .call f as => do callV f (← evalArgs as)
  | .ite c t e => do
    match ← evalE c with
    | .bool true => evalB t
    | .bool false => evalB e
    | _ => stop
  | .ifOnly c t => do
    match ← evalE c with
    | .bool true => do let _ ← evalB t; pure .unit
    | .bool false => pure .unit
    | _ => stop
  | .block b => evalB b
  | .assign (.var x) e => do
    let v ← evalE e
    setVar x v
    pure .unit
  | .opAssign op (.var x) e => do
    let v ← evalE e
    let old ← lookup x
    setVar x (← evalBinV op old v)
    pure .unit
  | .print e => do
    let v ← evalE e
    modify fun s => { s with out := v.text :: s.out }
    if (← get).out.length > 600 then stop
    pure .unit
  | .matchE s arms => do evalArms (← evalE s) arms
  | .loop b => do
    loopV (do let _ ← evalB b; pure true)
    pure .unit
  | .whileE c b => do
    loopV (do
      match ← evalE c with
      | .bool true => do let _ ← evalB b; pure true
      | .bool false => pure false
      | _ => stop)
    pure .unit
  | .forE x a b body => do
    let .int lo ← evalE a | stop
    let .int hi ← evalE b | stop
    forV x lo hi body
    pure .unit
  | .brk => throw .brk
  | .cont => throw .cont
  | .ret e => do let _ ← evalE e; throw .ret
  | .retUnit => throw .ret
  | _ => stop

/-- `for x in i..hi { body }`. -/
partial def forV (x : SBind) (i hi : Int) (body : SBlock) : EM Unit := do
  if i ≥ hi then return
  tick
  let again ← tryCatch (do
      inScope (do
        if let some n := x.name then pushVar n (.int i)
        let _ ← evalB body)
      pure true) fun f => match f with
    | .brk => pure false
    | .cont => pure true
    | f => throw f
  if again then forV x (i + 1) hi body

partial def evalArgs : SArgs → EM (List V)
  | .nil => pure []
  | .cons e rest => do
    let v ← evalE e
    return v :: (← evalArgs rest)

partial def evalArms (v : V) : SArms → EM V
  | .nil => stop
  | .cons p e rest =>
    match matchPat p v with
    | some bs => inScope (do
        for (x, w) in bs do pushVar x w
        evalE e)
    | none => evalArms v rest

/-- A block: its value, and the variables it declared are forgotten after it. -/
partial def evalB (b : SBlock) : EM V := inScope (evalStmts b)

partial def evalStmts : SBlock → EM V
  | .nil => pure .unit
  | .tail e => evalE e
  | .stmt _ e rest => do let _ ← evalE e; evalStmts rest
  | .letS _ x _ e rest => do
    let v ← evalE e
    pushVar x v
    evalStmts rest
end

/-! ### The generator

It builds `main` one statement at a time, runs each statement at once from the
state the ones before left, and keeps it only if it runs without a panic and
without looping long. A `return` ends the program. -/

/-- Randomness, and a counter for fresh names. -/
abbrev R := StateM (StdGen × Nat)

def rr (n : Nat) : R Nat := modifyGet fun (g, k) => let (x, g') := randNat g 0 (n - 1); (x, (g', k))
def rpick {α} [Inhabited α] (xs : List α) : R α := do return xs[← rr xs.length]!
def rchance (pct : Nat) : R Bool := return (← rr 100) < pct
def freshName (base : String) : R String := modifyGet fun (g, k) => (s!"{base}{k}", (g, k + 1))

def iv (x : String) : SExpr := .place (.var x)
def ilit (n : Nat) : SExpr := .int false n none

/-- What the generated code may use. -/
structure GC where
  /-- `i64` expressions without side effects. -/
  ints : List SExpr
  bools : List SExpr
  /-- Loop variables whose type may be `i32`: only printed or matched on. -/
  loose : List SExpr := []
  /-- `i64` variables that may be assigned. -/
  muts : List String
  inLoop : Bool := false

/-- Leaves with a fixed value, for loop bounds. -/
def boundLeaves : List SExpr :=
  [iv "a", iv "b", iv "c", .place (.field (.var "s") "x"), .place (.deref (.field (.var "s") "y")),
   .place (.deref (.var "bx")), .place (.field (.var "bs") "x"),
   .place (.field (.deref (.var "bs")) "x"), .place (.deref (.field (.var "bs") "y"))]

def topGC : GC := { ints := iv "m" :: boundLeaves, bools := [iv "p", iv "q"], muts := ["m"] }

/-- A statement without `;` if it may stand so, as a function of the rest. -/
def stmtBL (e : SExpr) (semi : Bool) (rest : SBlock) : SBlock := .stmt (semi || rest.isNil) e rest

def intPat (i : Int) : SPat := .int (i < 0) i.natAbs

mutual
partial def gI (gc : GC) : Nat → R SExpr
  | 0 => do
    match ← rr 4 with
    | 0 => return .int false (← rr 10) none
    | 1 => return .int true (← rr 10) none
    | _ => rpick gc.ints
  | d + 1 => do
    match ← rr 26 with
    | 0 | 1 | 2 | 3 | 4 | 5 =>
      let op ← rpick [.op .add, .op .sub, .op .mul, .op .div, .op .rem, .op .sub]
      return .bin op (← gI gc d) (← gI gc d)
    | 6 => return .un .neg (← gI gc d)
    | 7 => return .ite (← gB gc d) (.tail (← gI gc d)) (.tail (← gI gc d))
    | 8 => return .ite (← gB gc d) (.tail (← gI gc d))
             (.tail (.ite (← gB gc d) (.tail (← gI gc d)) (.tail (← gI gc d))))
    | 9 => return .block (.tail (← gI gc d))
    | 10 =>
      let t ← freshName "t"
      let init ← gI gc d
      return .block (.letS false t none init
        (.tail (.bin (← rpick [.op .add, .op .mul, .op .sub]) (iv t)
          (← gI { gc with ints := iv t :: gc.ints } d))))
    | 11 => return .call "id" (.cons (← gI gc d) .nil)
    | 12 => return .call "add" (.cons (← gI gc d) (.cons (← gI gc d) .nil))
    | 13 => return .bin (.op .sub) (.block (.tail (← gI gc d))) (← gI gc d)
    | 14 | 15 => gMatchInt gc d (gI · d)
    | 16 | 17 => gMatchEnum gc d (gI · d)
    | 18 => gIfLet gc d (gI · d)
    | 19 =>
      -- compound assignment to a variable of the block
      let t ← freshName "t"
      let init ← gI gc d
      let op ← rpick [.add, .sub, .mul, .div, .rem]
      return .block (.letS true t none init
        (.stmt true (.opAssign op (.var t) (← gI gc d)) (.tail (iv t))))
    | 20 =>
      -- a sum over a range
      let t ← freshName "t"
      let i ← freshName "i"
      let (lo, hi) ← gBounds
      let e ← gI { gc with ints := iv i :: gc.ints } d
      return .block (.letS true t (some (.int .i64)) (ilit 0)
        (.stmt false (.forE ⟨false, some i⟩ lo hi
            (.stmt true (.opAssign .add (.var t) (.bin (.op .mul) (iv i) e)) .nil))
        (.tail (iv t))))
    | 21 => return .call "find" (.cons (← gI gc d) .nil)
    | 22 => return .call "sum_to" (.cons (← gI gc d) .nil)
    | 23 => return .call "depth" (.cons (← gTemp gc d) .nil)
    | _ => gI gc 0

partial def gB (gc : GC) : Nat → R SExpr
  | 0 => rpick ([.bool true, .bool false] ++ gc.bools)
  | d + 1 => do
    match ← rr 15 with
    | 0 | 1 | 2 | 3 =>
      let op ← rpick [.op .eq, .op .ne, .op .lt, .op .le, .op .gt, .op .ge]
      return .bin op (← gI gc d) (← gI gc d)
    | 4 | 5 => return .bin (← rpick [.and, .or]) (← gB gc d) (← gB gc d)
    | 6 => return .un .not (← gB gc d)
    | 7 => return .bin (← rpick [.op .eq, .op .ne]) (← gB gc d) (← gB gc d)
    | 8 => return .ite (← gB gc d) (.tail (← gB gc d)) (.tail (← gB gc d))
    | 9 => return .block (.tail (← gB gc d))
    | 10 => gMatchInt gc d (gB · d)
    | 11 => gMatchEnum gc d (gB · d)
    | 12 => gIfLet gc d (gB · d)
    | _ => gB gc 0

/-- Bounds of a `for`: from -3 to at most 15. -/
partial def gBounds : R (SExpr × SExpr) := do
  let lo : SExpr := .int (← rchance 30) (← rr 4) none
  let hi ← match ← rr 3 with
    | 0 => pure (ilit (← rr 8))
    | 1 => pure (.bin (.op .add) (← rpick boundLeaves) (ilit (← rr 4)))
    | _ => pure (.bin (.op .sub) (← rpick boundLeaves) (ilit (← rr 4)))
  return (lo, hi)

/-- An enum value that is not in a place. -/
partial def gTemp (gc : GC) (d : Nat) : R SExpr := do
  match ← rr 4 with
  | 0 => return .call "mk" (.cons (← gI gc d) .nil)
  | 1 => return .variant "E" "B" (.cons (← gI gc d) .nil)
  | 2 => return .variant "E" "C" (.cons (← gI gc d) (.cons (← gB gc d) .nil))
  | _ => return .variant "E" "A" .nil

/-- What a `match` on an enum looks at: a variable or a temporary. Arms bind only
`Copy` fields, so a variable is not moved. -/
partial def gScrut (gc : GC) (d : Nat) : R SExpr := do
  if ← rchance 40 then rpick [iv "ea", iv "eb", iv "ec"] else gTemp gc d

/-- A pattern for variant `k`, and what its arm may use. -/
partial def gPatFor (gc : GC) (k : String) : R (SPat × GC × List String) := do
  match k with
  | "B" =>
    if ← rchance 25 then return (.variant "E" "B" [⟨false, none⟩], gc, [])
    let x ← freshName "x"
    let m ← rchance 25
    return (.variant "E" "B" [⟨m, some x⟩], { gc with ints := iv x :: gc.ints },
      if m then [x] else [])
  | "C" =>
    let x ← freshName "x"
    let y ← freshName "y"
    let bx ← rchance 75
    let byy ← rchance 75
    let m ← rchance 20
    return (.variant "E" "C" [if bx then ⟨m && bx, some x⟩ else ⟨false, none⟩,
                              if byy then ⟨false, some y⟩ else ⟨false, none⟩],
      { gc with ints := if bx then iv x :: gc.ints else gc.ints,
                bools := if byy then iv y :: gc.bools else gc.bools },
      if m && bx then [x] else [])
  | _ => return (.variant "E" "A" [], gc, [])

/-- The body of an arm. A variable bound as `mut` is changed first. -/
partial def gArmBody (gc : GC) (d : Nat) (muts : List String) (body : GC → R SExpr) : R SExpr := do
  let e ← body gc
  match muts with
  | x :: _ =>
    return .block (.stmt true (.opAssign (← rpick [.add, .sub, .mul]) (.var x) (← gI gc d))
      (.tail e))
  | [] => if ← rchance 25 then return .block (.tail e) else return e

partial def gMatchEnum (gc : GC) (d : Nat) (body : GC → R SExpr) : R SExpr := do
  let s ← gScrut gc d
  let order ← rpick [["A", "B", "C"], ["A", "C", "B"], ["B", "A", "C"], ["B", "C", "A"],
                      ["C", "A", "B"], ["C", "B", "A"]]
  let k ← rr 4
  let mut arms : Array (SPat × SExpr) := #[]
  for v in order.take k do
    let (p, gc', ms) ← gPatFor gc v
    arms := arms.push (p, ← gArmBody gc' d ms body)
  if k < 3 then arms := arms.push (.wild, ← gArmBody gc d [] body)
  return .matchE s (arms.foldr (fun (p, e) rest => .cons p e rest) .nil)

partial def gMatchInt (gc : GC) (d : Nat) (body : GC → R SExpr) : R SExpr := do
  let s ← gI gc d
  let n ← rr 4
  let mut seen : List Int := []
  let mut arms : Array (SPat × SExpr) := #[]
  for _ in [0:n] do
    let i : Int := (← rr 9 : Nat) - 3
    unless seen.contains i do
      seen := i :: seen
      arms := arms.push (intPat i, ← gArmBody gc d [] body)
  arms := arms.push (.wild, ← gArmBody gc d [] body)
  return .matchE s (arms.foldr (fun (p, e) rest => .cons p e rest) .nil)

/-- `if let P = s { .. } else { .. }`, or `else if ..`. -/
partial def gIfLet (gc : GC) (d : Nat) (body : GC → R SExpr) : R SExpr := do
  let s ← gScrut gc d
  let (p, gc', _) ← gPatFor gc (← rpick ["A", "B", "C"])
  let thn ← body gc'
  let els ← match ← rr 4 with
    | 0 => pure (.tail (.ite (← gB gc d) (.tail (← body gc)) (.tail (← body gc))))
    | 1 => pure (.tail (← gIfLet gc d body))
    | _ => pure (.tail (← body gc))
  return .matchE s (.cons p (.block (.tail thn)) (.cons .wild (.block els) .nil))

/-- A few statements. -/
partial def gBody (gc : GC) (d : Nat) : R SBlock := do
  let n ← rr 3
  let mut ss : Array (SBlock → SBlock) := #[]
  for _ in [0:n + 1] do
    ss := ss.push (← gStmt gc d)
  return ss.foldr (fun s rest => s rest) .nil

/-- A jump out of the loop around, or of the function. -/
partial def gJump (gc : GC) (k : Nat) : R (SBlock → SBlock) := do
  let j ← if gc.inLoop then rpick [SExpr.brk, .cont] else pure .retUnit
  match ← rr 3 with
  | 0 => return stmtBL (.ifOnly (← gB gc k) (.stmt true j .nil)) (← rchance 50)
  | 1 => return stmtBL (.ifOnly (← gB gc k) (.tail j)) (← rchance 50)
  | _ =>
    let s ← if gc.loose.isEmpty || (← rchance 30) then gI gc k else rpick gc.loose
    let i : Int := (← rr 9 : Nat) - 3
    return stmtBL (.matchE s (.cons (intPat i) j (.cons .wild (.block .nil) .nil))) (← rchance 50)

/-- One statement, as a function of the statements after it. `d` bounds the
nesting of statements. -/
partial def gStmt (gc : GC) (d : Nat) : R (SBlock → SBlock) := do
  let k := 1 + (← rr 3)
  let printI : R (SBlock → SBlock) := do return .stmt true (.print (← gI gc k))
  match ← rr 26 with
  | 0 | 1 | 2 => printI
  | 3 | 4 => return .stmt true (.print (← gB gc k))
  | 5 =>
    if gc.loose.isEmpty then printI else return .stmt true (.print (← rpick gc.loose))
  | 6 =>
    let x ← rpick gc.muts
    let e ← gI gc k
    return fun rest => .stmt true (.assign (.var x) e) (.stmt true (.print (iv x)) rest)
  | 7 | 8 =>
    let x ← rpick gc.muts
    let op ← rpick [.add, .sub, .mul, .div, .rem]
    let e ← gI gc k
    return fun rest => .stmt true (.opAssign op (.var x) e) (.stmt true (.print (iv x)) rest)
  | 9 =>
    let x ← freshName "v"
    let e ← gI gc k
    return fun rest => .letS false x none e (.stmt true (.print (iv x)) rest)
  | 10 | 11 =>
    if d == 0 then printI else
    let c ← gB gc k
    let thn ← gBody gc (d - 1)
    let e ← if ← rchance 50 then pure (.ite c thn (← gBody gc (d - 1))) else pure (.ifOnly c thn)
    return stmtBL e (← rchance 50)
  | 12 | 13 =>
    if d == 0 then printI else
    let i ← freshName "i"
    let (lo, hi) ← gBounds
    let typed := match hi with | .int .. => false | _ => true
    let gc' := { gc with inLoop := true, loose := iv i :: gc.loose,
                         ints := if typed then iv i :: gc.ints else gc.ints }
    let body ← gBody gc' (d - 1)
    return stmtBL (.forE ⟨← rchance 15, some i⟩ lo hi body) (← rchance 30)
  | 14 =>
    if d == 0 then printI else
    let w ← freshName "w"
    let n ← rr 6
    let body ← gBody { gc with inLoop := true, ints := iv w :: gc.ints } (d - 1)
    let e := SExpr.whileE (.bin (.op .lt) (iv w) (ilit n))
      (.stmt true (.opAssign .add (.var w) (ilit 1)) body)
    let semi ← rchance 30
    return fun rest => .letS true w (some (.int .i64)) (ilit 0) (stmtBL e semi rest)
  | 15 =>
    if d == 0 then printI else
    let l ← freshName "l"
    let n ← rr 6
    let body ← gBody { gc with inLoop := true, ints := iv l :: gc.ints } (d - 1)
    let stop ← if ← rchance 50 then pure (SBlock.stmt true .brk .nil) else pure (.tail .brk)
    let e := SExpr.loop (.stmt true (.opAssign .add (.var l) (ilit 1))
      (stmtBL (.ifOnly (.bin (.op .gt) (iv l) (ilit n)) stop) false body))
    let semi ← rchance 30
    return fun rest => .letS true l (some (.int .i64)) (ilit 0) (stmtBL e semi rest)
  | 16 =>
    -- `while let E::B(x) = mk(w) { w -= 1; .. }`
    if d == 0 then printI else
    let w ← freshName "w"
    let x ← freshName "x"
    let n ← rr 6
    let body ← gBody { gc with inLoop := true, ints := iv x :: iv w :: gc.ints } (d - 1)
    let e := SExpr.loop (.tail (.matchE (.call "mk" (.cons (iv w) .nil))
      (.cons (.variant "E" "B" [⟨false, some x⟩])
        (.block (.stmt true (.opAssign .sub (.var w) (ilit 1)) body))
      (.cons .wild .brk .nil))))
    let semi ← rchance 30
    return fun rest => .letS true w (some (.int .i64)) (ilit n) (stmtBL e semi rest)
  | 17 =>
    -- `match` with statements in its arms
    if d == 0 then printI else
    let s ← if gc.loose.isEmpty || (← rchance 50) then gI gc k else rpick gc.loose
    let n ← rr 3
    let mut seen : List Int := []
    let mut arms : Array (SPat × SExpr) := #[]
    for _ in [0:n + 1] do
      let i : Int := (← rr 9 : Nat) - 3
      unless seen.contains i do
        seen := i :: seen
        let body ← match ← rr 3 with
          | 0 => pure (.print (← gI gc k))
          | _ => pure (.block (← gBody gc (d - 1)))
        arms := arms.push (intPat i, body)
    arms := arms.push (.wild, ← if ← rchance 50 then pure (.block .nil) else
      pure (.block (← gBody gc (d - 1))))
    return stmtBL (.matchE s (arms.foldr (fun (p, e) rest => .cons p e rest) .nil)) (← rchance 50)
  | 18 =>
    -- `if let` with statements
    if d == 0 then printI else
    let s ← gScrut gc k
    let (p, gc', _) ← gPatFor gc (← rpick ["A", "B", "C"])
    let thn ← gBody gc' (d - 1)
    let els ← if ← rchance 50 then pure .nil else gBody gc (d - 1)
    return stmtBL (.matchE s (.cons p (.block thn) (.cons .wild (.block els) .nil))) (← rchance 50)
  | 19 | 20 => if gc.inLoop then gJump gc k else printI
  | 21 => if ← rchance 15 then gJump { gc with inLoop := false } k else printI
  -- a value that is dropped: `({ 1 } - m);`, `-m;`, `match x { .. };`
  | 22 => return .stmt true (← gI gc k)
  | 23 => return .stmt true (← gB gc k)
  | _ =>
    if d == 0 then printI else return stmtBL (.block (← gBody gc (d - 1))) (← rchance 50)
end

/-- The variables the generated programs start with, as written in Rust. -/
def preludeVars : List (String × V) :=
  [("a", .int 7), ("b", .int (-3)), ("c", .int 12), ("m", .int 5), ("p", .bool true),
   ("q", .bool false), ("s.x", .int 5), ("*s.y", .int 9), ("*bx", .int 4), ("bs.x", .int 6),
   ("(*bs).x", .int 6), ("*bs.y", .int 2), ("ea", .enum "A" []), ("eb", .enum "B" [.int 4]),
   ("ec", .enum "C" [.int (-2), .bool true])]

def preludeText : String :=
  "enum E {\n    A,\n    B(i64),\n    C(i64, bool),\n}\n\n" ++
  "struct S {\n    x: i64,\n    y: Box<i64>,\n}\n\n" ++
  "fn id(x: i64) -> i64 {\n    x\n}\n\n" ++
  "fn add(x: i64, y: i64) -> i64 {\n    x + y\n}\n\n" ++
  "fn mk(n: i64) -> E {\n    if n > 0 {\n        E::B(n)\n    } else if n < 0 {\n" ++
  "        E::C(n, n < -5)\n    } else {\n        E::A\n    }\n}\n\n" ++
  "fn find(n: i64) -> i64 {\n    let mut i: i64 = 0;\n    while i < 10 {\n" ++
  "        if i * i >= n {\n            return i;\n        }\n        i += 1;\n    }\n" ++
  "    return -1\n}\n\n" ++
  "fn sum_to(n: i64) -> i64 {\n    let mut s: i64 = 0;\n    for i in 0..n {\n" ++
  "        if i % 3 == 2 {\n            continue;\n        }\n        s += i;\n    }\n    s\n}\n\n" ++
  "fn depth(e: E) -> i64 {\n    match e {\n        E::A => 0,\n        E::B(x) => x,\n" ++
  "        E::C(x, b) => if b { -x } else { x },\n    }\n}\n\n" ++
  "fn main() {\n    let a: i64 = 7;\n    let b: i64 = -3;\n    let c: i64 = 12;\n" ++
  "    let mut m: i64 = 5;\n    let p = true;\n    let q = false;\n" ++
  "    let s = S { x: 5, y: Box::new(9) };\n    let bx: Box<i64> = Box::new(4);\n" ++
  "    let bs = Box::new(S { x: 6, y: Box::new(2) });\n" ++
  "    let ea = E::A;\n    let eb = E::B(4);\n    let ec = E::C(-2, true);\n"

/-- Run one statement from state `st`. -/
def runStmt (s : SBlock) (st : ES) : Except Flow V × ES :=
  Id.run ((evalStmts s).run.run st)

/-- The statements of `main` after the prelude's, and the output they give. -/
def genRustcProgram (n : Nat) : R (SBlock × String) := do
  let mut st : ES := { vars := preludeVars, out := [] }
  let mut body : Array (SBlock → SBlock) := #[]
  let mut ended := false
  for _ in [0:n] do
    if ended then break
    let mut tries := 0
    let mut done := false
    while !done && tries < 200 do
      tries := tries + 1
      let s ← gStmt topGC 2
      match runStmt (s .nil) { st with steps := 0 } with
      | (.ok _, st') => body := body.push s; st := st'; done := true
      | (.error .ret, st') => body := body.push s; st := st'; done := true; ended := true
      | _ => pure ()
  return (body.foldr (fun s rest => s rest) .nil, String.join (st.out.reverse.map (· ++ "\n")))

/-- `a` followed by `b`, where `a` ends with `let`s or statements with `;`. -/
def appendB : SBlock → SBlock → SBlock
  | .nil, b => b
  | .letS m x t e r, b => .letS m x t e (appendB r b)
  | .stmt s e r, b => .stmt s e (appendB r b)
  | .tail e, b => .stmt true e b

def runGen (seed count : Nat) (dir : String) : IO UInt32 := do
  let prelude ← match parseProgram (preludeText ++ "}\n") with
    | .ok p => pure p
    | .error e => IO.eprintln s!"the prelude does not parse: {e}"; return 1
  let mut g : StdGen × Nat := (mkStdGen seed, 0)
  for i in [0:count] do
    let ((blk, expected), g') := (genRustcProgram 30).run g
    g := g'
    let prog := prelude.map fun
      | .fn "main" [] .unit lets => .fn "main" [] .unit (appendB lets blk)
      | it => it
    let text := printProgram prog
    -- the printed text must read back as the tree it came from
    match parseProgram text with
    | .ok p =>
      unless SurfaceEq.program p prog && printProgram p == text do
        IO.eprintln s!"generated program {i} does not read back as itself:\n{text}"
        return 1
    | .error e =>
      IO.eprintln s!"generated program {i} does not parse: {e}\n{text}"
      return 1
    IO.FS.writeFile s!"{dir}/gen{i}.rs" text
    IO.FS.writeFile s!"{dir}/gen{i}.explicit.rs" (printProgramExplicit prog)
    IO.FS.writeFile s!"{dir}/gen{i}.expected" expected
  return 0

def runExplicit (dir : String) (files : List String) : IO UInt32 := do
  for f in files do
    let name := ((f.splitOn "/").getLast!.splitOn ".rs").head!
    match parseProgram (← IO.FS.readFile f) with
    | .ok p =>
      IO.FS.writeFile s!"{dir}/{name}.print.rs" (printProgram p)
      IO.FS.writeFile s!"{dir}/{name}.explicit.rs" (printProgramExplicit p)
    | .error e => IO.FS.writeFile s!"{dir}/{name}.error" (e ++ "\n")
  return 0

def main (args : List String) : IO UInt32 := do
  match args with
  | ["unit"] => runUnit 3000
  | ["unit", n] => runUnit n.toNat!
  | "explicit" :: dir :: files => runExplicit dir files
  | ["gen", seed, count, dir] => runGen seed.toNat! count.toNat! dir
  | _ =>
    IO.eprintln "usage: Tests.lean unit [ROUNDS] | explicit DIR FILE... | gen SEED COUNT DIR"
    return 1
