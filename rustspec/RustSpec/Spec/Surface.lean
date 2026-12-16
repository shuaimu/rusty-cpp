import RustSpec.Spec.Basic
/-!
# Surface Rust: the syntax tree of what the programmer writes

SPEC FILE. Frozen: see docs/milestone-1.md, "Changing the spec".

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
  | boxNew (e : SExpr)
  | call (f : String) (args : SArgs)
  | ite (c : SExpr) (t e : SBlock)          -- `else if` is an `else` block holding an `if`
  | ifOnly (c : SExpr) (t : SBlock)         -- no `else`
  | block (b : SBlock)
  | assign (p : SPlace) (e : SExpr)
  | print (e : SExpr)                       -- `println!("{}", e)`
inductive SFields
  | nil | cons (f : String) (e : SExpr) (rest : SFields)
inductive SArgs
  | nil | cons (e : SExpr) (rest : SArgs)
inductive SBlock
  | nil                                     -- ends without a value
  | tail (e : SExpr)                        -- ends with the value of `e`
  | stmt (semi : Bool) (e : SExpr) (rest : SBlock)   -- `e;`, or `if`/block without `;`
  | letS (mutable : Bool) (x : String) (ty : Option STy) (e : SExpr) (rest : SBlock)
end
deriving instance Repr for SExpr, SFields, SArgs, SBlock

/-- Expressions that may stand as a statement without a `;`. -/
def SExpr.isBlockLike : SExpr → Bool
  | .ite _ _ _ | .ifOnly _ _ | .block _ => true
  | _ => false

structure SParam where
  mutable : Bool
  name : String
  ty : STy
deriving Repr

inductive SItem
  | struct (name : String) (fields : List (String × STy))
  | dropImpl (name : String) (body : SBlock)      -- `impl Drop for S { fn drop(&mut self) {..} }`
  | fn (name : String) (params : List SParam) (ret : STy) (body : SBlock)
deriving Repr

abbrev SProgram := List SItem

end RustSpec.Surface
