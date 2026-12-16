import RustSpec.Spec.Drops
/-!
# Writing out the drops: Core → Drops

Deliberately simple, with no static analysis. Every variable has a drop flag
that is kept equal to "the slot holds a value":

* it is set after a variable is declared or a whole variable is stored,
* it is cleared after a variable is moved out,
* at the end of a scope, the variable is dropped if its flag is set.

`after e c` gives the value of `e` after running `c`, so no temporaries are
needed: `p = e` becomes `store p (after e <drop the old content>)`.
-/
namespace RustSpec
open RustSpec

namespace LowerDrops

/-- Drop variable `x` if its flag says it holds a value. -/
def dropIfLive (x : Nat) : Drops.Expr := .ifFlag x (.drop ⟨x, []⟩)

mutual
def lowerE : Core.Expr → Drops.Expr
  | .int t i => .int t i
  | .bool b => .bool b
  | .unit => .unit
  | .copy p => .copy p
  | .move x => .after (.move x) (.setFlag x false)
  | .un op e => .un op (lowerE e)
  | .bin op a b => .bin op (lowerE a) (lowerE b)
  | .mkStruct sid order args => .mkStruct sid order (lowerArgs args)
  | .boxNew e => .boxNew (lowerE e)
  | .call f args => .call f (lowerArgs args)
  | .ite c t e => .ite (lowerE c) (lowerE t) (lowerE e)
  | .letE x _ init body =>
      .letE x (lowerE init) (.seq (.setFlag x true) (.after (lowerE body) (dropIfLive x)))
  | .seq a b => .seq (.discard (lowerE a)) (lowerE b)
  | .assign ⟨x, []⟩ e =>
      .seq (.store ⟨x, []⟩ (.after (lowerE e) (dropIfLive x))) (.setFlag x true)
  | .assign ⟨x, pr :: ps⟩ e =>
      .store ⟨x, pr :: ps⟩ (.after (lowerE e) (.drop ⟨x, pr :: ps⟩))
  | .print e => .print (lowerE e)
def lowerArgs : Core.Args → Drops.Args
  | .nil => .nil
  | .cons e rest => .cons (lowerE e) (lowerArgs rest)
end

/-- Set the flags of the parameters `0 .. n-1`. -/
def setParamFlags : Nat → Drops.Expr → Drops.Expr
  | 0, e => e
  | n + 1, e => .seq (.setFlag n true) (setParamFlags n e)

/-- Drop the parameters that still hold a value, last one first. -/
def dropParams : Nat → Drops.Expr
  | 0 => .unit
  | n + 1 => .seq (dropIfLive n) (dropParams n)

def lowerFn (d : Core.FnDef) : Drops.FnDef where
  nparams := d.params.length
  body := setParamFlags d.params.length (.after (lowerE d.body) (dropParams d.params.length))

/-- A `Drop` impl takes `self` in slot 0 and gives it back at the end. -/
def lowerDropImpl (body : Core.Expr) : Drops.FnDef where
  nparams := 1
  body := .seq (.setFlag 0 true) (.seq (.discard (lowerE body)) (.move 0))

end LowerDrops

open LowerDrops in
def lowerDrops (P : Core.Program) : Drops.Program where
  dropImpls := P.structs.map fun s => s.dropImpl.map lowerDropImpl
  fns := P.fns.map lowerFn
  main := P.main

end RustSpec
