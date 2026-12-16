import RustSpec.Impl.Parser
import RustSpec.Impl.Print
/-!
# Parser and printer tests

Run through `tests/parser/run.sh`, or directly:

```
lake env lean --run tests/parser/Tests.lean unit
lake env lean --run tests/parser/Tests.lean explicit OUTDIR FILE.rs...
lake env lean --run tests/parser/Tests.lean gen SEED COUNT OUTDIR
```

* `unit`: expressions and blocks whose tree is given (written in the explicit
  form of the printer, which parenthesizes every operator), programs whose tree
  is given in full, sources that must be rejected (with a piece of the
  expected message), and `parse (print p) = p` on random trees.
* `explicit`: for each file, writes `NAME.print.rs` (printed back) and
  `NAME.explicit.rs` (explicit form), or `NAME.error` with the parse error.
* `gen`: random programs over `i64` and `bool` arithmetic, blocks and `if`, with
  the output a small evaluator expects: `genN.rs`, `genN.expected`.
-/
open RustSpec Surface

/-! ## Helpers -/

deriving instance Inhabited for STy, SBinOp, UnOp
instance : Inhabited SExpr := ⟨.unit⟩
instance : Inhabited SBlock := ⟨.nil⟩
instance : Inhabited SArgs := ⟨.nil⟩
instance : Inhabited SFields := ⟨.nil⟩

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
  ("a ///b\n", "ERR")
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
  ("x = 5 y = 6", "ERR")
]

/-! ## Whole programs with their tree -/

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
  ("", [])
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
  (wrapMain "x += 1;", "compound"),
  (wrapMain "x -= 1;", "compound"),
  (wrapMain "x *= 1;", "compound"),
  (wrapMain "x <<= 1;", "compound"),
  (wrapMain "1 + 2 << 3;", "shift"),
  (wrapMain "a >> 1;", "shift"),
  (wrapMain "a & b;", "bitwise"),
  (wrapMain "a | b;", "bitwise"),
  (wrapMain "a ^ b;", "bitwise"),
  (wrapMain "1..2;", "range"),
  (wrapMain "a..=b;", "range"),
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
  ("fn f(x: _) {}", "expected a type"),
  ("impl Drop for _ { fn drop(&mut self) {} }", "`_`"),
  (wrapMain "let _x = 1; let __ = _x; let x_ = __;", "ERR-NONE"),
  -- out of the subset
  (wrapMain "let x;", "without a value"),
  (wrapMain "let x: i32;", "without a value"),
  (wrapMain "let (a, b) = (1, 2);", "patterns"),
  (wrapMain "let _ = 1;", "`_`"),
  (wrapMain "let mut mut x = 1;", "keyword"),
  (wrapMain "let ref x = 1;", "keyword"),
  (wrapMain "let x = 1 else { return; };", "let ... else"),
  (wrapMain "loop {}", "`loop`"),
  (wrapMain "while true {}", "`while`"),
  (wrapMain "for i in 0..3 {}", "`for`"),
  (wrapMain "match x { _ => 1 };", "`match`"),
  (wrapMain "return;", "`return`"),
  (wrapMain "return 1", "`return`"),
  (wrapMain "break;", "`break`"),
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
  (wrapMain "let x: _ = 1;", "expected a type"),
  (wrapMain "let x: ! = 1;", "expected a type"),
  (wrapMain "let x: fn() = f;", "keyword"),
  (wrapMain "let x: dyn T = f;", "keyword"),
  (wrapMain "let x: Self = f;", "keyword"),
  (wrapMain "let x: i8 = 1;", "`i8` is not supported"),
  (wrapMain "let x: usize = 1;", "`usize` is not supported"),
  (wrapMain "let x: String = 1;", "`String` is not supported"),
  (wrapMain "let x: char = 1;", "`char` is not supported"),
  (wrapMain "let x: Vec<i32> = 1;", "generics"),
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
  (wrapMain "S::new();", "paths"),
  (wrapMain "f::<i32>();", "paths"),
  ("fn f<T>(x: T) {}", "generics"),
  ("struct S<T> { a: T }", "generics"),
  ("enum E { A }", "expected `fn`"),
  ("trait T {}", "expected `fn`"),
  ("impl S {}", "only `impl Drop"),
  ("impl Clone for S {}", "only `impl Drop"),
  ("impl<T> Drop for S {}", "generics"),
  ("impl Drop for S<T> {}", "generics"),
  ("mod m {}", "expected `fn`"),
  ("use std::mem;", "expected `fn`"),
  ("const X: i32 = 1;", "expected `fn`"),
  ("static X: i32 = 1;", "expected `fn`"),
  ("type T = i32;", "expected `fn`"),
  ("unsafe fn f() {}", "expected `fn`"),
  ("extern \"C\" fn f() {}", "expected `fn`"),
  ("pub fn main() {}", "expected `fn`"),
  ("async fn main() {}", "expected `fn`"),
  ("const fn f() {}", "expected `fn`"),
  ("fn main() {} ;", "expected `fn`"),
  ("struct S {};", "expected `fn`"),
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
  (wrapMain "use std::mem;", "items inside"),
  (wrapMain "'a: {}", "lifetimes"),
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
  (wrapMain "if let x = 1 {}", "`if let`"),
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
  ("#[derive(Debug)] struct S {}", "attributes"),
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
  (wrapMain "loop_(1); while_ = for_;", "ERR-NONE")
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
`n` a name, `t` a type, `e` an expression. -/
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
  ('t', s!"fn main() \{ let x: {k} = 1; }"),
  ('t', s!"fn main() \{ let x: Box<{k}> = 1; }"),
  ('t', s!"fn f(x: {k}) \{}"),
  ('t', s!"fn f() -> {k} \{}"),
  ('n', s!"fn main() \{ let s = S \{ {k}: 1 }; }"),
  ('n', s!"fn main() \{ let s = S \{ {k} }; }"),
  ('n', s!"fn main() \{ let s = {k} \{ a: 1 }; }"),
  ('n', s!"fn main() \{ let y = x.{k}; }"),
  ('n', s!"fn main() \{ x.{k} = 1; }"),
  ('n', s!"fn main() \{ {k}(1); }"),
  ('e', s!"fn main() \{ {k} = 1; }"),
  ('e', s!"fn main() \{ let y = {k} + 1; }"),
  ('n', s!"impl Drop for S \{ fn drop(&mut self) \{ let {k} = 1; } }"),
  ('n', s!"impl Drop for S \{ fn drop(&mut self) \{ self.{k} = 1; } }")]

/-- `true` and `false` are expressions, so only their use as a name is wrong. -/
def nameRejects : List String :=
  (rustKeywords2021 ++ ["r#x", "r#true", "r#self", "r #x", "_"]).flatMap fun k =>
    (namePositions k).filterMap fun (kind, p) =>
      if kind == 'e' && (k == "true" || k == "false") then none else some p

/-- The same places with ordinary names, which must be accepted (a name that
is a type in Rust is not used as a type). -/
def nameAccepts : List String :=
  ["x", "_x", "x_", "__", "r", "raw", "safe", "u8", "i32", "Drop", "Some", "println", "new",
   "selfie", "trueish", "r_x", "fn_", "Box"].flatMap fun k =>
    (namePositions k).filterMap fun (kind, p) =>
      if kind == 't' && ["u8", "i32", "Drop", "Box"].contains k then none else some p

/-! ## Random trees for the round trip

Only canonical trees: what the parser can produce (see `RustSpec/Impl/Print.lean`). -/

abbrev G := StateM StdGen

def rnd (n : Nat) : G Nat := modifyGet fun g => randNat g 0 (n - 1)
def pick {α} [Inhabited α] (xs : List α) : G α := do return xs[← rnd xs.length]!
def chance (pct : Nat) : G Bool := return (← rnd 100) < pct

def varNames : List String :=
  ["a", "b", "x", "y1", "_z", "foo_bar", "r", "i32", "u8", "println", "new", "drop", "Drop",
   "S", "self_", "iff", "letx", "ab_cd", "__", "mut_", "Box"]
def structNames : List String := ["S", "T", "Node", "Pair", "a_b", "Drop_", "Boxed"]
def fnNames : List String := ["f", "g", "main", "println", "new", "id_", "i64", "Box"]
def fieldNames : List String := ["a", "b", "f", "next", "u8", "len", "x0", "Box"]

def genTy : Nat → G STy
  | 0 => do pick [.int .u8, .int .i32, .int .i64, .int .u64, .bool, .unit]
  | d + 1 => do
    match ← rnd 9 with
    | 0 | 1 => return .box (← genTy d)
    | 2 | 3 => return .named (← pick structNames)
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

mutual
partial def genExpr (inDrop : Bool) : Nat → G SExpr
  | 0 => do
    match ← rnd 6 with
    | 0 | 1 => genInt
    | 2 => return .bool (← chance 50)
    | 3 => return .unit
    | _ => return .place (← genPlace inDrop 2)
  | d + 1 => do
    match ← rnd 22 with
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
    | _ => genExpr inDrop 0

partial def genElse (inDrop : Bool) (d : Nat) : G SBlock := do
  match ← rnd 4 with
  | 0 => return .tail (.ite (← genExpr inDrop d) (← genBlock inDrop d) (← genElse inDrop d))
  | 1 => return .tail (.ifOnly (← genExpr inDrop d) (← genBlock inDrop d))
  | _ => genBlock inDrop d

partial def genFields (inDrop : Bool) (d : Nat) : Nat → G SFields
  | 0 => return .nil
  | k + 1 => return .cons (← pick fieldNames) (← genExpr inDrop d) (← genFields inDrop d k)

partial def genArgs (inDrop : Bool) (d : Nat) : Nat → G SArgs
  | 0 => return .nil
  | k + 1 => return .cons (← genExpr inDrop d) (← genArgs inDrop d k)

partial def genBlockLike (inDrop : Bool) (d : Nat) : G SExpr := do
  match ← rnd 3 with
  | 0 => return .ite (← genExpr inDrop d) (← genBlock inDrop d) (← genElse inDrop d)
  | 1 => return .ifOnly (← genExpr inDrop d) (← genBlock inDrop d)
  | _ => return .block (← genBlock inDrop d)

/-- A block of up to a few statements; `rest` must not be `.nil` after a
statement without `;`. -/
partial def genStmts (inDrop : Bool) (d : Nat) : Nat → G SBlock
  | 0 => do
    match ← rnd 3 with
    | 0 => return .nil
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
  match ← rnd 4 with
  | 0 =>
    let n ← rnd 4
    let fs ← (List.range n).mapM fun _ => do return (← pick fieldNames, ← genTy 2)
    return .struct (← pick structNames) fs
  | 1 => return .dropImpl (← pick structNames) (← genBlock true 4)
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
      | .error err => check (want == "ERR") s!"block `{src}`: error {err}, want `{want}`"
    for (src, want) in treeCases do
      match parseProgram src with
      | .ok p => check (SurfaceEq.program p want) s!"tree `{src}`: got {repr p}"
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
        check (SurfaceEq.program p p') s!"round trip {i} changed the tree:\n{text}"
        check (printProgram p' == text) s!"round trip {i}: printing is not stable"
      | .error err => check false s!"round trip {i}: {err}\n{text}"
    : T Unit).run {}
  for m in f.msgs do IO.eprintln s!"FAIL {m}"
  IO.println s!"parser unit tests: {f.count - f.msgs.size} of {f.count} checks passed \
    ({exprCases.length} expressions, {blockCases.length} blocks, {treeCases.length} trees, \
    {rejectCases.length} rejects, {nameRejects.length} non-names, {rounds} random round trips)"
  return if f.msgs.isEmpty then 0 else 1

/-! ## Random programs with known output, for rustc -/

/-- Values of the generated programs: `i64` or `bool`. -/
inductive V | int (i : Int) | bool (b : Bool)
deriving BEq, Inhabited

def V.text : V → String
  | .int i => toString i
  | .bool b => if b then "true" else "false"

def inI64 (i : Int) : Bool := -(2 ^ 63) ≤ i && i < 2 ^ 63

/-- Evaluation state: variables (innermost first) and output (newest first).
`none` on a panic or on something outside the generated language. -/
structure ES where
  vars : List (String × V)
  out : List String

abbrev EM := StateT ES Option

def lookup (k : String) : EM V := do
  match (← get).vars.find? (·.1 == k) with
  | some (_, v) => pure v
  | none => failure

def evalBinV : SBinOp → V → V → Option V
  | .op .add, .int a, .int b => if inI64 (a + b) then some (.int (a + b)) else none
  | .op .sub, .int a, .int b => if inI64 (a - b) then some (.int (a - b)) else none
  | .op .mul, .int a, .int b => if inI64 (a * b) then some (.int (a * b)) else none
  | .op .div, .int a, .int b => if b == 0 then none else some (.int (a.tdiv b))
  | .op .rem, .int a, .int b => if b == 0 then none else some (.int (a.tmod b))
  | .op .eq, a, b => some (.bool (a == b))
  | .op .ne, a, b => some (.bool (a != b))
  | .op .lt, .int a, .int b => some (.bool (decide (a < b)))
  | .op .le, .int a, .int b => some (.bool (decide (a ≤ b)))
  | .op .gt, .int a, .int b => some (.bool (decide (a > b)))
  | .op .ge, .int a, .int b => some (.bool (decide (a ≥ b)))
  | _, _, _ => none

mutual
partial def evalE : SExpr → EM V
  | .int neg n _ => pure (.int (if neg then -(n : Int) else n))
  | .bool b => pure (.bool b)
  | .place p => lookup (Print.placeStr false p)
  | .un .neg e => do
    match ← evalE e with
    | .int i => pure (.int (-i))
    | _ => failure
  | .un .not e => do
    match ← evalE e with
    | .bool b => pure (.bool !b)
    | _ => failure
  | .bin .and a b => do
    match ← evalE a with
    | .bool true => evalE b
    | .bool false => pure (.bool false)
    | _ => failure
  | .bin .or a b => do
    match ← evalE a with
    | .bool true => pure (.bool true)
    | .bool false => evalE b
    | _ => failure
  | .bin op a b => do
    let v ← evalE a
    let w ← evalE b
    match evalBinV op v w with
    | some r => pure r
    | none => failure
  | .call "id" (.cons e .nil) => evalE e
  | .call "add" (.cons a (.cons b .nil)) => do
    match ← evalE a, ← evalE b with
    | .int x, .int y => if inI64 (x + y) then pure (.int (x + y)) else failure
    | _, _ => failure
  | .ite c t e => do
    match ← evalE c with
    | .bool true => evalB t
    | .bool false => evalB e
    | _ => failure
  | .ifOnly c t => do
    match ← evalE c with
    | .bool true => do let _ ← evalB t; pure (.int 0)
    | .bool false => pure (.int 0)
    | _ => failure
  | .block b => evalB b
  | .assign (.var x) e => do
    let v ← evalE e
    modify fun s => { s with vars := s.vars.map fun (k, w) => if k == x then (k, v) else (k, w) }
    pure (.int 0)
  | .print e => do
    let v ← evalE e
    modify fun s => { s with out := v.text :: s.out }
    pure (.int 0)
  | _ => failure

/-- A block: its value, and the variables it declared are forgotten after it. -/
partial def evalB (b : SBlock) : EM V := do
  let n := (← get).vars.length
  let r ← evalStmts b
  -- the block's own variables are the newest ones
  modify fun s => { s with vars := s.vars.drop (s.vars.length - n) }
  pure r

partial def evalStmts : SBlock → EM V
  | .nil => pure (.int 0)
  | .tail e => evalE e
  | .stmt _ e rest => do let _ ← evalE e; evalStmts rest
  | .letS _ x _ e rest => do
    let v ← evalE e
    modify fun s => { s with vars := (x, v) :: s.vars }
    evalStmts rest
end

/-- The variables the generated programs start with, as written in Rust. -/
def preludeVars : List (String × V) :=
  [("a", .int 7), ("b", .int (-3)), ("c", .int 12), ("m", .int 5), ("p", .bool true),
   ("q", .bool false), ("s.x", .int 5), ("*s.y", .int 9), ("*bx", .int 4), ("bs.x", .int 6),
   ("(*bs).x", .int 6), ("*bs.y", .int 2)]

def preludeText : String :=
  "struct S {\n    x: i64,\n    y: Box<i64>,\n}\n\n" ++
  "fn id(x: i64) -> i64 {\n    x\n}\n\n" ++
  "fn add(x: i64, y: i64) -> i64 {\n    x + y\n}\n\n" ++
  "fn main() {\n    let a: i64 = 7;\n    let b: i64 = -3;\n    let c: i64 = 12;\n" ++
  "    let mut m: i64 = 5;\n    let p = true;\n    let q = false;\n" ++
  "    let s = S { x: 5, y: Box::new(9) };\n    let bx: Box<i64> = Box::new(4);\n" ++
  "    let bs = Box::new(S { x: 6, y: Box::new(2) });\n"

def intLeaves : List SExpr :=
  [.place (.var "a"), .place (.var "b"), .place (.var "c"), .place (.var "m"),
   .place (.field (.var "s") "x"), .place (.deref (.field (.var "s") "y")),
   .place (.deref (.var "bx")), .place (.field (.var "bs") "x"),
   .place (.field (.deref (.var "bs")) "x"), .place (.deref (.field (.var "bs") "y"))]

mutual
/-- Integer expressions (`i64`, or unsuffixed literals). Depth 3 at most keeps
products of literals far from overflow, also as `i32`. -/
partial def gI (fresh : Nat) : Nat → G SExpr
  | 0 => do
    match ← rnd 4 with
    | 0 => return .int false (← rnd 10) none
    | 1 => return .int true (← rnd 10) none
    | _ => pick intLeaves
  | d + 1 => do
    match ← rnd 16 with
    | 0 | 1 | 2 | 3 | 4 | 5 =>
      let op ← pick [.op .add, .op .sub, .op .mul, .op .div, .op .rem, .op .sub]
      return .bin op (← gI fresh d) (← gI fresh d)
    | 6 => return .un .neg (← gI fresh d)
    | 7 => return .ite (← gB fresh d) (.tail (← gI fresh d)) (.tail (← gI fresh d))
    | 8 => return .ite (← gB fresh d) (.tail (← gI fresh d))
             (.tail (.ite (← gB fresh d) (.tail (← gI fresh d)) (.tail (← gI fresh d))))
    | 9 => return .block (.tail (← gI fresh d))
    | 10 =>
      let v := s!"t{fresh}"
      return .block (.letS false v none (← gI (fresh + 1) d)
        (.tail (.bin (← pick [.op .add, .op .mul, .op .sub]) (.place (.var v)) (← gI (fresh + 1) d))))
    | 11 => return .call "id" (.cons (← gI fresh d) .nil)
    | 12 => return .call "add" (.cons (← gI fresh d) (.cons (← gI fresh d) .nil))
    | 13 => return .bin (.op .sub) (.block (.tail (← gI fresh d))) (← gI fresh d)
    | _ => gI fresh 0

partial def gB (fresh : Nat) : Nat → G SExpr
  | 0 => pick [.bool true, .bool false, .place (.var "p"), .place (.var "q")]
  | d + 1 => do
    match ← rnd 12 with
    | 0 | 1 | 2 | 3 =>
      let op ← pick [.op .eq, .op .ne, .op .lt, .op .le, .op .gt, .op .ge]
      return .bin op (← gI fresh d) (← gI fresh d)
    | 4 | 5 => return .bin (← pick [.and, .or]) (← gB fresh d) (← gB fresh d)
    | 6 => return .un .not (← gB fresh d)
    | 7 => return .bin (← pick [.op .eq, .op .ne]) (← gB fresh d) (← gB fresh d)
    | 8 => return .ite (← gB fresh d) (.tail (← gB fresh d)) (.tail (← gB fresh d))
    | 9 => return .block (.tail (← gB fresh d))
    | _ => gB fresh 0
end

/-- One statement of `main`, or a few. -/
def gStmt (k : Nat) (rest : SBlock) : G SBlock := do
  let d := 1 + (← rnd 3)
  match ← rnd 8 with
  | 0 | 1 | 2 => return .stmt true (.print (← gI (10 * k) d)) rest
  | 3 | 4 => return .stmt true (.print (← gB (10 * k) d)) rest
  | 5 => return .stmt true (.assign (.var "m") (← gI (10 * k) d))
           (.stmt true (.print (.place (.var "m"))) rest)
  | 6 =>
    let v := s!"v{k}"
    return .letS false v none (← gI (10 * k) d) (.stmt true (.print (.place (.var v))) rest)
  | _ =>
    let thn := .stmt true (.print (← gI (10 * k) d)) .nil
    let els := .stmt true (.print (← gB (10 * k) d)) .nil
    let e ← if ← chance 50 then pure (.ite (← gB (10 * k) d) thn els)
            else pure (.ifOnly (← gB (10 * k) d) thn)
    return .stmt (← chance 50) e rest

def genRustcProgram (n : Nat) : G (String × String) := do
  let mut tries := 0
  repeat
    tries := tries + 1
    let mut body : SBlock := .nil
    for k in [0:n] do
      body ← gStmt (n - k) body
    let st : ES := { vars := preludeVars, out := [] }
    match (evalStmts body).run st with
    | some (_, st') =>
      let text := preludeText ++ Print.stmts false 1 body ++ "}\n"
      return (text, String.join (st'.out.reverse.map (· ++ "\n")))
    | none => if tries > 1000 then break
  return ("", "")

def runGen (seed count : Nat) (dir : String) : IO UInt32 := do
  let mut g := mkStdGen seed
  for i in [0:count] do
    let ((text, expected), g') := (genRustcProgram 40).run g
    g := g'
    if text.isEmpty then
      IO.eprintln "could not generate a program without panics"
      return 1
    -- the printed text must read back as the tree it came from
    match parseProgram text with
    | .ok p => IO.FS.writeFile s!"{dir}/gen{i}.explicit.rs" (printProgramExplicit p)
    | .error e =>
      IO.eprintln s!"generated program {i} does not parse: {e}"
      return 1
    IO.FS.writeFile s!"{dir}/gen{i}.rs" text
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
