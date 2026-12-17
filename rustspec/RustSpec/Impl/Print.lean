import RustSpec.Spec.Surface
/-!
# Printer: Surface trees back to Rust source

`RustSpec.printProgram` writes a program as ordinary Rust, with few
parentheses: `parseProgram (printProgram p) = .ok p` for every tree the parser
can produce (see "Canonical trees" below). The forms that the parser reads as
something else are printed as what they mean: `if let` and `while let` as the
`match` and `loop` they stand for.

`RustSpec.printProgramExplicit` is for tests against rustc. It writes the same
program with every operator parenthesized and every statement in a form whose
reading does not depend on rustc's statement rules: `e;` becomes `(e);`, a
statement without `;` becomes `let _: () = e;`, a block's tail is `(e)`, and
the body of a `match` arm is `(e),`. Compiled with rustc, it must behave
exactly like the source it came from.

## Where parentheses are needed

* Precedence: 0 `=` and `op=`, 1 `||`, 2 `&&`, 3 comparisons, 4 `+ -`,
  5 `* / %`, 6 unary, 7 everything else.
* `break`, `continue` and `return` are parenthesized wherever something may
  follow them that rustc would read as their operand or value: as an operand of
  any operator, and in a condition, scrutinee or `for` bound.
* In a condition, scrutinee or `for` bound, a struct literal is parenthesized.
* The end of a `for` range is parenthesized if it starts with `{`: rustc would
  read `a.. {` as a range without an end, followed by the body.
* A statement or the body of a `match` arm that starts with a block-like
  expression without being one (`{1} - 1`) is parenthesized.

## Canonical trees

The parser never produces, and the printer cannot write back faithfully:
* `stmt false e rest` where `e` is not block-like (`SExpr.isBlockLike`), or where
  `rest` is `.nil` (a final block-like expression is the block's tail);
* `opAssign op ..` where `op` is not arithmetic;
* a variable bound as `mut _` (`⟨true, none⟩`);
* an expression `E::V(..)` with `E` = `Box` (it would print as `Box::new(..)`
  or be refused);
* names that are keywords, `_`, or not identifiers; `self` outside a `Drop`
  impl; a type named `u8`, `i32`, `i64`, `u64`, `bool`, `Box`, or like another
  primitive type.
-/
namespace RustSpec
open Surface

namespace Print

def intTyName : IntTy → String
  | .u8 => "u8" | .i32 => "i32" | .i64 => "i64" | .u64 => "u64"

def tyStr : STy → String
  | .int t => intTyName t
  | .bool => "bool"
  | .unit => "()"
  | .named s => s
  | .box t => "Box<" ++ tyStr t ++ ">"

/-- A place. In explicit form, the operand of `*` is parenthesized unless it is
a variable. -/
def placeStr (x : Bool) : SPlace → String
  | .var v => v
  | .field p f =>
    (match p with
     | .deref _ => "(" ++ placeStr x p ++ ")"
     | _ => placeStr x p) ++ "." ++ f
  | .deref p =>
    "*" ++ (match p with
     | .var _ => placeStr x p
     | _ => if x then "(" ++ placeStr x p ++ ")" else placeStr x p)

/-- Operator text and precedence: 0 `=`, 1 `||`, 2 `&&`, 3 comparisons,
4 `+ -`, 5 `* / %`, 6 unary, 7 everything that binds tighter. -/
def binInfo : SBinOp → String × Nat
  | .or => ("||", 1)
  | .and => ("&&", 2)
  | .op .eq => ("==", 3) | .op .ne => ("!=", 3)
  | .op .lt => ("<", 3) | .op .le => ("<=", 3)
  | .op .gt => (">", 3) | .op .ge => (">=", 3)
  | .op .add => ("+", 4) | .op .sub => ("-", 4)
  | .op .mul => ("*", 5) | .op .div => ("/", 5) | .op .rem => ("%", 5)

def prec : SExpr → Nat
  | .assign .. | .opAssign .. => 0
  | .bin op _ _ => (binInfo op).2
  | .un .. | .int true .. | .place (.deref _) => 6
  | _ => 7

/-- Does the written expression start with a block-like expression? Then, as a
statement or the body of a `match` arm, rustc would end it right after that
part. -/
def startsBlockLike : SExpr → Bool
  | .bin _ a _ => startsBlockLike a
  | e => e.isBlockLike

/-- Does the written expression start with `{`? -/
def startsWithBrace : SExpr → Bool
  | .bin _ a _ => startsWithBrace a
  | .block _ => true
  | _ => false

/-- `-` followed by a literal would make a negative literal. -/
def negNeedsParens : SExpr → Bool
  | .int .. | .un .neg _ => true
  | _ => false

def isVar : SPlace → Bool
  | .var _ => true
  | _ => false

def paren (b : Bool) (s : String) : String := if b then "(" ++ s ++ ")" else s

def indent (n : Nat) : String := "".pushn ' ' (4 * n)

def litStr (neg : Bool) (n : Nat) (suf : Option IntTy) : String :=
  (if neg then "-" else "") ++ toString n ++ (match suf with | some t => intTyName t | none => "")

def isIf : SExpr → Bool
  | .ite .. | .ifOnly .. => true
  | _ => false

def blockIsNil : SBlock → Bool
  | .nil => true
  | _ => false

def fieldsIsNil : SFields → Bool
  | .nil => true
  | _ => false

def argsIsNil : SArgs → Bool
  | .nil => true
  | _ => false

def armsIsNil : SArms → Bool
  | .nil => true
  | _ => false

def wrapBlock (ind : Nat) (isNil : Bool) (body : String) : String :=
  if isNil then "{}" else "{\n" ++ body ++ indent ind ++ "}"

def bindStr (b : SBind) : String :=
  (if b.mutable then "mut " else "") ++ b.name.getD "_"

def patStr : SPat → String
  | .wild => "_"
  | .int neg n => (if neg then "-" else "") ++ toString n
  | .variant e v [] => e ++ "::" ++ v
  | .variant e v bs => e ++ "::" ++ v ++ "(" ++ ", ".intercalate (bs.map bindStr) ++ ")"

/-- `break`, `continue`, `return`. -/
def isJump : SExpr → Bool
  | .brk | .cont | .ret _ | .retUnit => true
  | _ => false

/-- Does the explicit form put this expression in parentheses by itself? -/
def explicitParens : SExpr → Bool
  | .un .. | .bin .. | .assign .. | .opAssign .. | .int true .. => true
  | .place p => !isVar p
  | e => isJump e

/-- A statement, tail expression or `match` arm body: parenthesized if it
starts with a block-like expression without being one (`({1} - 1)`), or always
in explicit form. -/
def stmtParens (x : Bool) (e : SExpr) : Bool :=
  if x then !explicitParens e else !e.isBlockLike && startsBlockLike e

mutual
/-- `x`: explicit form; `ind`: indentation; `ns`: in a condition, scrutinee or
`for` bound, so a struct literal needs parentheses; `ctx`: the precedence the
context requires. -/
def expr (x : Bool) (ind : Nat) (ns : Bool) (ctx : Nat) : SExpr → String
  | .int neg n suf => paren ((x && neg) || prec (.int neg n suf) < ctx) (litStr neg n suf)
  | .bool b => if b then "true" else "false"
  | .unit => "()"
  | .place p => paren ((x && !isVar p) || prec (.place p) < ctx) (placeStr x p)
  | .un op e =>
    let par := x || 6 < ctx
    let ectx := if op == .neg && negNeedsParens e then 8 else 6
    paren par ((if op == .neg then "-" else "!") ++ expr x ind (ns && !par) ectx e)
  | .bin op a b =>
    let (s, p) := binInfo op
    let par := x || p < ctx
    let ns' := ns && !par
    let (lc, rc) := if p == 3 then (4, 4) else (p, p + 1)
    paren par (expr x ind ns' lc a ++ " " ++ s ++ " " ++ expr x ind ns' rc b)
  | .structLit s fs =>
    paren ns (if fieldsIsNil fs then s ++ " {}" else s ++ " { " ++ fields x ind fs ++ " }")
  | .variant e v as => e ++ "::" ++ v ++ (if argsIsNil as then "" else "(" ++ args x ind as ++ ")")
  | .boxNew e => "Box::new(" ++ expr x ind false 0 e ++ ")"
  | .call f as => f ++ "(" ++ args x ind as ++ ")"
  | .ite c t e =>
    -- a thunk, so that an `else if` chain is not printed twice at every level
    let asBlock := fun (_ : Unit) => wrapBlock ind (blockIsNil e) (stmts x (ind + 1) e)
    "if " ++ expr x ind true 0 c ++ " " ++ wrapBlock ind (blockIsNil t) (stmts x (ind + 1) t) ++
    " else " ++ (match e with
      | .tail i => if isIf i then expr x ind false 0 i else asBlock ()
      | _ => asBlock ())
  | .ifOnly c t =>
    "if " ++ expr x ind true 0 c ++ " " ++ wrapBlock ind (blockIsNil t) (stmts x (ind + 1) t)
  | .block b => wrapBlock ind (blockIsNil b) (stmts x (ind + 1) b)
  | .assign p e =>
    let par := x || 0 < ctx
    paren par (placeStr x p ++ " = " ++ expr x ind (ns && !par) 0 e)
  | .opAssign op p e =>
    let par := x || 0 < ctx
    paren par (placeStr x p ++ " " ++ (binInfo (.op op)).1 ++ "= " ++ expr x ind (ns && !par) 0 e)
  | .print e =>
    -- `println!("{}", x = 1)` would be a named argument
    "println!(\"{}\", " ++ expr x ind false 1 e ++ ")"
  | .matchE s as =>
    "match " ++ expr x ind true 0 s ++ " " ++
    (if armsIsNil as then "{}" else "{\n" ++ arms x (ind + 1) as ++ indent ind ++ "}")
  | .loop b => "loop " ++ wrapBlock ind (blockIsNil b) (stmts x (ind + 1) b)
  | .whileE c b =>
    "while " ++ expr x ind true 0 c ++ " " ++ wrapBlock ind (blockIsNil b) (stmts x (ind + 1) b)
  | .forE v a b body =>
    -- rustc reads `a.. {` as a range without an end
    let pa := x && !explicitParens a
    let pe := if x then !explicitParens b else startsWithBrace b
    "for " ++ bindStr v ++ " in " ++ paren pa (expr x ind (!pa) 1 a) ++ ".." ++
    paren pe (expr x ind (!pe) 1 b) ++ " " ++
    wrapBlock ind (blockIsNil body) (stmts x (ind + 1) body)
  | .brk => paren (x || ns || 0 < ctx) "break"
  | .cont => paren (x || ns || 0 < ctx) "continue"
  | .retUnit => paren (x || ns || 0 < ctx) "return"
  | .ret e =>
    -- the operand of `return` may contain a struct literal
    paren (x || ns || 0 < ctx) ("return " ++ expr x ind false 0 e)

def fields (x : Bool) (ind : Nat) : SFields → String
  | .nil => ""
  | .cons f e rest =>
    f ++ ": " ++ expr x ind false 0 e ++ (if fieldsIsNil rest then "" else ", " ++ fields x ind rest)

def args (x : Bool) (ind : Nat) : SArgs → String
  | .nil => ""
  | .cons e rest =>
    expr x ind false 0 e ++ (if argsIsNil rest then "" else ", " ++ args x ind rest)

/-- The arms of a `match`, one per line, at indentation `ind`. After a
block-like body the `,` is left out. -/
def arms (x : Bool) (ind : Nat) : SArms → String
  | .nil => ""
  | .cons p e rest =>
    indent ind ++ patStr p ++ " => " ++
    (if !x && e.isBlockLike then expr x ind false 0 e
     else paren (stmtParens x e) (expr x ind false 0 e) ++ ",") ++ "\n" ++ arms x ind rest

/-- The statements of a block, one per line, at indentation `ind`. -/
def stmts (x : Bool) (ind : Nat) : SBlock → String
  | .nil => ""
  | .tail e => indent ind ++ paren (stmtParens x e) (expr x ind false 0 e) ++ "\n"
  | .stmt true e rest =>
    indent ind ++ paren (stmtParens x e) (expr x ind false 0 e) ++ ";\n" ++ stmts x ind rest
  | .stmt false e rest =>
    indent ind ++
    (if x then "let _: () = " ++ expr x ind false 0 e ++ ";"
     else if e.isBlockLike then expr x ind false 0 e
     -- not canonical: the closest thing rustc reads the same way
     else paren (stmtParens x e) (expr x ind false 0 e) ++ ";") ++
    "\n" ++ stmts x ind rest
  | .letS m v ty e rest =>
    indent ind ++ "let " ++ (if m then "mut " else "") ++ v ++
    (match ty with | some t => ": " ++ tyStr t | none => "") ++
    " = " ++ expr x ind false 0 e ++ ";\n" ++ stmts x ind rest
end

def param (p : SParam) : String :=
  (if p.mutable then "mut " else "") ++ p.name ++ ": " ++ tyStr p.ty

def variant (v : String × List STy) : String :=
  v.1 ++ (if v.2.isEmpty then "" else "(" ++ ", ".intercalate (v.2.map tyStr) ++ ")")

def item (x : Bool) : SItem → String
  | .struct n [] => "struct " ++ n ++ " {}\n"
  | .struct n fs =>
    "struct " ++ n ++ " {\n" ++
    String.join (fs.map fun (f, t) => indent 1 ++ f ++ ": " ++ tyStr t ++ ",\n") ++ "}\n"
  | .enum n [] => "enum " ++ n ++ " {}\n"
  | .enum n vs =>
    "enum " ++ n ++ " {\n" ++ String.join (vs.map fun v => indent 1 ++ variant v ++ ",\n") ++ "}\n"
  | .dropImpl n b =>
    "impl Drop for " ++ n ++ " {\n" ++ indent 1 ++ "fn drop(&mut self) " ++
    wrapBlock 1 (blockIsNil b) (stmts x 2 b) ++ "\n}\n"
  | .fn n ps r b =>
    "fn " ++ n ++ "(" ++ ", ".intercalate (ps.map param) ++ ")" ++
    (if r = .unit then "" else " -> " ++ tyStr r) ++ " " ++
    wrapBlock 0 (blockIsNil b) (stmts x 1 b) ++ "\n"

end Print

/-- The program as Rust source, with as few parentheses as possible. -/
def printProgram (p : Surface.SProgram) : String := "\n".intercalate (p.map (Print.item false))

/-- The program with every operator parenthesized and every statement written
so that its reading does not depend on rustc's statement rules. For tests. -/
def printProgramExplicit (p : Surface.SProgram) : String :=
  "\n".intercalate (p.map (Print.item true))

/-! ## Equality of trees

The spec derives no equality for the mutual Surface types, so here is one,
for the round-trip tests. -/

namespace SurfaceEq

mutual
def expr : SExpr → SExpr → Bool
  | .int n1 k1 s1, .int n2 k2 s2 => n1 == n2 && k1 == k2 && s1 == s2
  | .bool a, .bool b => a == b
  | .unit, .unit => true
  | .place p, .place q => p == q
  | .un o1 e1, .un o2 e2 => o1 == o2 && expr e1 e2
  | .bin o1 a1 b1, .bin o2 a2 b2 => o1 == o2 && expr a1 a2 && expr b1 b2
  | .structLit s1 f1, .structLit s2 f2 => s1 == s2 && fields f1 f2
  | .variant e1 v1 a1, .variant e2 v2 a2 => e1 == e2 && v1 == v2 && args a1 a2
  | .boxNew e1, .boxNew e2 => expr e1 e2
  | .call f1 a1, .call f2 a2 => f1 == f2 && args a1 a2
  | .ite c1 t1 e1, .ite c2 t2 e2 => expr c1 c2 && block t1 t2 && block e1 e2
  | .ifOnly c1 t1, .ifOnly c2 t2 => expr c1 c2 && block t1 t2
  | .block b1, .block b2 => block b1 b2
  | .assign p1 e1, .assign p2 e2 => p1 == p2 && expr e1 e2
  | .opAssign o1 p1 e1, .opAssign o2 p2 e2 => o1 == o2 && p1 == p2 && expr e1 e2
  | .print e1, .print e2 => expr e1 e2
  | .matchE s1 a1, .matchE s2 a2 => expr s1 s2 && arms a1 a2
  | .loop b1, .loop b2 => block b1 b2
  | .whileE c1 b1, .whileE c2 b2 => expr c1 c2 && block b1 b2
  | .forE x1 a1 b1 c1, .forE x2 a2 b2 c2 => x1 == x2 && expr a1 a2 && expr b1 b2 && block c1 c2
  | .brk, .brk => true
  | .cont, .cont => true
  | .ret e1, .ret e2 => expr e1 e2
  | .retUnit, .retUnit => true
  | _, _ => false
def fields : SFields → SFields → Bool
  | .nil, .nil => true
  | .cons f1 e1 r1, .cons f2 e2 r2 => f1 == f2 && expr e1 e2 && fields r1 r2
  | _, _ => false
def args : SArgs → SArgs → Bool
  | .nil, .nil => true
  | .cons e1 r1, .cons e2 r2 => expr e1 e2 && args r1 r2
  | _, _ => false
def arms : SArms → SArms → Bool
  | .nil, .nil => true
  | .cons p1 e1 r1, .cons p2 e2 r2 => p1 == p2 && expr e1 e2 && arms r1 r2
  | _, _ => false
def block : SBlock → SBlock → Bool
  | .nil, .nil => true
  | .tail e1, .tail e2 => expr e1 e2
  | .stmt s1 e1 r1, .stmt s2 e2 r2 => s1 == s2 && expr e1 e2 && block r1 r2
  | .letS m1 x1 t1 e1 r1, .letS m2 x2 t2 e2 r2 =>
    m1 == m2 && x1 == x2 && t1 == t2 && expr e1 e2 && block r1 r2
  | _, _ => false
end

def param (p q : SParam) : Bool := p.mutable == q.mutable && p.name == q.name && p.ty == q.ty

def item : SItem → SItem → Bool
  | .struct n1 f1, .struct n2 f2 => n1 == n2 && f1 == f2
  | .enum n1 v1, .enum n2 v2 => n1 == n2 && v1 == v2
  | .dropImpl n1 b1, .dropImpl n2 b2 => n1 == n2 && block b1 b2
  | .fn n1 p1 r1 b1, .fn n2 p2 r2 b2 =>
    n1 == n2 && p1.length == p2.length && (p1.zip p2).all (fun (a, b) => param a b) &&
    r1 == r2 && block b1 b2
  | _, _ => false

def program (p q : SProgram) : Bool :=
  p.length == q.length && (p.zip q).all fun (a, b) => item a b

end SurfaceEq

end RustSpec
