import RustSpec.Spec.Flat
/-!
# Flattening: from `Drops` to `Flat`

Every subexpression gets its own variable for its result: a *temporary*,
numbered above every slot the function itself mentions (parameters included).
An operator then reads its operands with `move` from their temporaries, so the
left-to-right order of evaluation becomes the order of the statements. In
`x + { x = 5; x }` the old value of `x` is copied into a temporary before the
block runs.

`expr e dst k` stores the value of `e` in the variable `dst`, and uses the
temporaries `k, k+1, ..., k + size e - 1` for its subexpressions. Both branches
of an `if` store their result in the same `dst`. No temporary is ever reused,
and a temporary still holds a value at the end only if that value needs no
dropping (a `()`, or the `bool` of an `if`), so `Flat.allClean` succeeds.

Performance is not a goal: the translation is meant to be easy to prove.
-/
namespace RustSpec
namespace Flatten
open Flat (Operand Rvalue Stmt)

mutual
/-- One more than the largest slot an expression mentions (`0` if none). Drop
flags are not slots: they live in their own map, and temporaries need none. -/
def slotBound : Drops.Expr → Nat
  | .int .. | .bool _ | .unit | .setFlag .. => 0
  | .copy p => p.slot + 1
  | .move x => x + 1
  | .un _ e | .boxNew e | .discard e | .ifFlag _ e | .print e => slotBound e
  | .bin _ a b | .seq a b | .after a b => max (slotBound a) (slotBound b)
  | .mkStruct _ _ as | .call _ as => slotBoundArgs as
  | .ite c t e => max (slotBound c) (max (slotBound t) (slotBound e))
  | .letE x i b => max (x + 1) (max (slotBound i) (slotBound b))
  | .store p e => max (p.slot + 1) (slotBound e)
  | .drop p => p.slot + 1
def slotBoundArgs : Drops.Args → Nat
  | .nil => 0
  | .cons e rest => max (slotBound e) (slotBoundArgs rest)
end

mutual
/-- How many temporaries `expr e dst k` uses (not counting `dst`). -/
def size : Drops.Expr → Nat
  | .int .. | .bool _ | .unit | .copy _ | .move _ | .drop _ | .setFlag .. => 0
  | .un _ e | .boxNew e | .store _ e | .discard e | .ifFlag _ e | .print e => size e + 1
  | .bin _ a b => size a + size b + 2
  | .mkStruct _ _ as | .call _ as => sizeArgs as
  | .ite c t e => size c + size t + size e + 1
  | .letE _ i b | .seq i b | .after i b => size i + size b + 1
def sizeArgs : Drops.Args → Nat
  | .nil => 0
  | .cons e rest => size e + 1 + sizeArgs rest
end

/-- The operands that read the values of the arguments, stored by `args as k`. -/
def argOps : Drops.Args → Nat → List Operand
  | .nil, _ => []
  | .cons e rest, k => .move k :: argOps rest (k + 1 + size e)

/-- Shorthand: declare `dst` with the value `()`. -/
def unitTo (dst : Nat) : Stmt := .letS dst (.use .unit)

mutual
/-- Store the value of `e` in `dst`, using temporaries from `k` on. -/
def expr : Drops.Expr → Nat → Nat → Stmt
  | .int t i, dst, _ => .letS dst (.use (.int t i))
  | .bool b, dst, _ => .letS dst (.use (.bool b))
  | .unit, dst, _ => .letS dst (.use .unit)
  | .copy p, dst, _ => .letS dst (.use (.copy p))
  | .move x, dst, _ => .letS dst (.use (.move x))
  | .un op e, dst, k => .seq (expr e k (k + 1)) (.letS dst (.un op (.move k)))
  | .bin op a b, dst, k =>
      .seq (expr a k (k + 1))
        (.seq (expr b (k + 1 + size a) (k + 2 + size a))
          (.letS dst (.bin op (.move k) (.move (k + 1 + size a)))))
  | .mkStruct sid order as, dst, k =>
      .seq (args as k) (.letS dst (.mkStruct sid order (argOps as k)))
  | .boxNew e, dst, k => .seq (expr e k (k + 1)) (.letS dst (.boxNew (.move k)))
  | .call f as, dst, k => .seq (args as k) (.call dst f (argOps as k))
  | .ite c t e, dst, k =>
      .seq (expr c k (k + 1))
        (.ite (.move k) (expr t dst (k + 1 + size c)) (expr e dst (k + 1 + size c + size t)))
  | .letE x i b, dst, k =>
      .seq (expr i k (k + 1))
        (.seq (.letS x (.use (.move k))) (.seq (expr b dst (k + 1 + size i)) (.dead x)))
  | .seq a b, dst, k => .seq (expr a k (k + 1)) (expr b dst (k + 1 + size a))
  | .after e c, dst, k => .seq (expr e dst k) (expr c (k + size e) (k + size e + 1))
  | .store p e, dst, k =>
      .seq (expr e k (k + 1)) (.seq (.store p (.move k)) (unitTo dst))
  | .drop p, dst, _ => .seq (.drop p) (unitTo dst)
  | .discard e, dst, k =>
      .seq (expr e k (k + 1)) (.seq (.drop ⟨k, []⟩) (unitTo dst))
  | .setFlag x b, dst, _ => .seq (.setFlag x b) (unitTo dst)
  | .ifFlag x e, dst, k => .seq (.ifFlag x (expr e k (k + 1))) (unitTo dst)
  | .print e, dst, k => .seq (expr e k (k + 1)) (.seq (.print (.move k)) (unitTo dst))
/-- Store the value of each argument in its own temporary, from `k` on: the
first in `k`, the next one after the temporaries of the first, and so on. -/
def args : Drops.Args → Nat → Stmt
  | .nil, _ => .skip
  | .cons e rest, k => .seq (expr e k (k + 1)) (args rest (k + 1 + size e))
end

/-- The first temporary of a function: above its parameters and every slot it mentions. -/
def base (d : Drops.FnDef) : Nat := max d.nparams (slotBound d.body)

/-- The body's value goes to the first temporary and is moved out on return. -/
def fn (d : Drops.FnDef) : Flat.FnDef where
  nparams := d.nparams
  slots := base d + 1 + size d.body
  body := expr d.body (base d) (base d + 1)
  ret := .move (base d)

end Flatten

def flatten (D : Drops.Program) : Flat.Program where
  dropImpls := D.dropImpls.map (Option.map Flatten.fn)
  fns := D.fns.map Flatten.fn
  main := D.main

end RustSpec
