import RustSpec.Spec.Basic
/-!
# Surface Rust: the syntax tree of what the programmer writes

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

Names are strings, literals may have no type, and nothing says what moves.
Surface programs are ordinary Rust: rustc must accept them unchanged.
-/
namespace RustSpec.Surface
open RustSpec

inductive STy
  | int (t : IntTy) | bool | unit | named (s : String) | box (t : STy)
deriving Repr, DecidableEq

/-- `x`, `p.f`, `*p`. -/
inductive SPlace
  | var (x : String) | field (p : SPlace) (f : String) | deref (p : SPlace)
deriving Repr, DecidableEq

inductive SBinOp | op (o : BinOp) | and | or
deriving Repr, DecidableEq

/-- A variable in a pattern; `none` is `_`. -/
structure SBind where
  mutable : Bool
  name : Option String
deriving Repr, DecidableEq

inductive SPat
  | wild                                              -- `_`
  | variant (e v : String) (bs : List SBind)          -- `E::V(x, _)`, or `E::V`
  | int (neg : Bool) (n : Nat)                        -- `5`, `-5`
deriving Repr, DecidableEq

/-! Two forms are read by the parser as what they are defined to be in the Rust Reference:
`if let P = s {t} else {e}` is `match s { P => {t}, _ => {e} }`, and
`while let P = s {b}` is `loop { match s { P => {b}, _ => break } }`. In
`while let`, a `break` or `continue` inside `s` is an error in Rust, and the parser rejects
it. In `if let` it is allowed, and leaves the loop around the `if`. -/

mutual
inductive SExpr
  /-- An integer literal. `neg` is set if it is the operand of a minus, as in `-5`.
  That is the only way to write the smallest `i32`: 2147483648 alone is too large. -/
  | int (neg : Bool) (n : Nat) (suffix : Option IntTy)
  | bool (b : Bool) | unit
  | place (p : SPlace)
  | un (op : UnOp) (e : SExpr)
  | bin (op : SBinOp) (a b : SExpr)
  | structLit (s : String) (fields : SFields)
  | variant (e v : String) (args : SArgs)   -- `E::V(a, b)`, or `E::V`
  | boxNew (e : SExpr)
  | call (f : String) (args : SArgs)
  | ite (c : SExpr) (t e : SBlock)          -- `else if` is an `else` block holding an `if`
  | ifOnly (c : SExpr) (t : SBlock)         -- no `else`
  | block (b : SBlock)
  | assign (p : SPlace) (e : SExpr)
  | opAssign (op : BinOp) (p : SPlace) (e : SExpr)   -- `p += e`
  | print (e : SExpr)                       -- `println!("{}", e)`
  | matchE (s : SExpr) (arms : SArms)
  | loop (b : SBlock)
  | whileE (c : SExpr) (b : SBlock)
  | forE (x : SBind) (a b : SExpr) (body : SBlock)   -- `for x in a..b { body }`
  | brk | cont
  | ret (e : SExpr) | retUnit
inductive SFields
  | nil | cons (f : String) (e : SExpr) (rest : SFields)
inductive SArgs
  | nil | cons (e : SExpr) (rest : SArgs)
inductive SArms
  | nil | cons (p : SPat) (e : SExpr) (rest : SArms)
inductive SBlock
  | nil                                     -- ends without a value
  | tail (e : SExpr)                        -- ends with the value of `e`
  | stmt (semi : Bool) (e : SExpr) (rest : SBlock)   -- `e;`, or `if`/block without `;`
  | letS (mutable : Bool) (x : String) (ty : Option STy) (e : SExpr) (rest : SBlock)
end
deriving instance Repr for SExpr, SFields, SArgs, SArms, SBlock

/-- Expressions that may stand as a statement without a `;`. -/
def SExpr.isBlockLike : SExpr → Bool
  | .ite _ _ _ | .ifOnly _ _ | .block _ | .matchE _ _ | .loop _ | .whileE _ _
  | .forE _ _ _ _ => true
  | _ => false

def SBlock.isNil : SBlock → Bool | .nil => true | _ => false

def SExpr.isPlace : SExpr → Bool | .place _ => true | _ => false

/-- An integer literal without a type suffix. -/
def SExpr.isBareInt : SExpr → Bool | .int _ _ none => true | _ => false

mutual
/-- Is there a `break` that leaves the loop around this expression? A nested loop keeps
its own. -/
def SExpr.breaks : SExpr → Bool
  | .int _ _ _ | .bool _ | .unit | .place _ | .cont | .retUnit => false
  | .brk => true
  | .un _ e | .boxNew e | .assign _ e | .opAssign _ _ e | .print e | .ret e => e.breaks
  | .bin _ a b => a.breaks || b.breaks
  | .structLit _ fs => fs.breaks
  | .variant _ _ as | .call _ as => as.breaks
  | .ite c t e => c.breaks || t.breaks || e.breaks
  | .ifOnly c t => c.breaks || t.breaks
  | .block b => b.breaks
  | .matchE s arms => s.breaks || arms.breaks
  | .loop _ => false
  | .whileE c _ => c.breaks
  | .forE _ a b _ => a.breaks || b.breaks
def SFields.breaks : SFields → Bool
  | .nil => false | .cons _ e rest => e.breaks || rest.breaks
def SArgs.breaks : SArgs → Bool
  | .nil => false | .cons e rest => e.breaks || rest.breaks
def SArms.breaks : SArms → Bool
  | .nil => false | .cons _ e rest => e.breaks || rest.breaks
def SBlock.breaks : SBlock → Bool
  | .nil => false
  | .tail e => e.breaks
  | .stmt _ e rest | .letS _ _ _ e rest => e.breaks || rest.breaks
end

structure SParam where
  mutable : Bool
  name : String
  ty : STy
deriving Repr

inductive SItem
  | struct (name : String) (fields : List (String × STy))
  | enum (name : String) (variants : List (String × List STy))   -- `B(i32, Box<E>)`, or `A`
  | dropImpl (name : String) (body : SBlock)      -- `impl Drop for S { fn drop(&mut self) {..} }`
  | fn (name : String) (params : List SParam) (ret : STy) (body : SBlock)
deriving Repr

abbrev SProgram := List SItem

end RustSpec.Surface
