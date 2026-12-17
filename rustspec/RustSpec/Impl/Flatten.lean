import RustSpec.Spec.Flat
/-!
# Flattening: from `Drops` to `Flat`

Every subexpression gets its own variable for its result: a *temporary*,
numbered above every slot the function itself mentions (parameters and the
variables of `let` and of patterns included). An operator then reads its
operands with `move` from their temporaries, so the left-to-right order of
evaluation becomes the order of the statements. In `x + { x = 5; x }` the old
value of `x` is copied into a temporary before the block runs.

`expr e dst k` stores the value of `e` in the variable `dst` and may use every
temporary from `k` on. The temporaries form a stack: the `i`-th operand of an
operator goes to `k + i`, and its own subexpressions use the temporaries above
it. Every arm of an `if` or a `match` stores its result in the same `dst`.
Once `dst` is written, only `.dead` statements follow, and in `after e c` the
statements of `c`, which `Drops` does not allow to exit.

Loops, `match` and the exits `break`, `continue`, `return` stay structured.
`break` and `continue` never write `dst`; `return e` puts the value of `e` in a
temporary and returns it from there.

## Why nothing is lost

Temporaries are declared again in every round of a loop, and an early exit
skips the `.dead` statements on its way out, so a variable may still hold a
value when it is declared again. `Flat.declare` allows that if the value needs
no dropping. The pass keeps this invariant:

* Before `expr e dst k` runs, `dst` and every temporary from `k` on hold
  nothing that needs dropping ("clean").
* When it finishes normally, `dst` holds the value of `e`, every temporary from
  `k` on is clean again, and the temporaries below `k` other than `dst` are
  unchanged. When it is left early (`break`, `continue`, `return`), `dst` too is
  unchanged.
* A temporary holds a value that needs dropping while later code runs only in
  three places: the first operand of a binary operator, the earlier arguments of
  a call or constructor, and `dst` in `after e c`. In all three, `Drops` calls
  the later code under `M.noExit`, so an exit there is `stuck` in `Drops`. All
  other temporaries that wait hold `()` (a statement, a loop body, `c` in
  `after e c`), or have been moved out (the condition of an `if`, the
  initializer of a `let`).
* A variable of the function itself holds in `Flat` what it holds in `Drops`,
  except when an exit skipped its `.dead`: then it is `absent` in `Drops` and
  clean in `Flat`. The only operation of `Drops` that succeeds on an `absent`
  variable is `declare`, and `Flat.declare` accepts a clean one.

In `Drops`, a variable that a function declares is `absent` again when the
function returns, because `let` and arms end their variables also when they are
left early. So at the end of a function, also after `return`, every slot is
clean in `Flat`, and `Flat.allClean` succeeds wherever `Drops.endParams` does.

Performance is not a goal: the translation is meant to be easy to prove.
-/
namespace RustSpec
namespace Flatten
open Flat (Operand Rvalue Stmt)

/-- One more than the largest variable a pattern binds (`0` if none). -/
def bindsBound (bs : Core.Binds) : Nat := bs.foldr (fun b n => max (b.2 + 1) n) 0

mutual
/-- One more than the largest slot an expression mentions (`0` if none). Drop
flags are not slots: they live in their own map, and temporaries need none. -/
def slotBound : Drops.Expr → Nat
  | .int .. | .bool _ | .unit | .setFlag .. | .brk | .cont => 0
  | .copy p => p.slot + 1
  | .move x => x + 1
  | .un _ e | .boxNew e | .unbox e | .discard e | .ifFlag _ e | .print e | .loop e
  | .ret e => slotBound e
  | .bin _ a b | .seq a b | .after a b => max (slotBound a) (slotBound b)
  | .mkStruct _ _ as | .mkEnum _ _ as | .call _ as => slotBoundArgs as
  | .ite c t e => max (slotBound c) (max (slotBound t) (slotBound e))
  | .letE x i b => max (x + 1) (max (slotBound i) (slotBound b))
  | .store p e => max (p.slot + 1) (slotBound e)
  | .drop p => p.slot + 1
  | .matchE p arms => max (p.slot + 1) (slotBoundArms arms)
termination_by structural e => e
def slotBoundArgs : Drops.Args → Nat
  | .nil => 0
  | .cons e rest => max (slotBound e) (slotBoundArgs rest)
termination_by structural as => as
def slotBoundArms : Drops.Arms → Nat
  | .nil => 0
  | .wild body => slotBound body
  | .cons _ _ bs body rest => max (bindsBound bs) (max (slotBound body) (slotBoundArms rest))
termination_by structural as => as
end

/-- The operands that read the values of the arguments, stored by `args as k`:
argument `i` is in temporary `k + i`. -/
def argOps : Drops.Args → Nat → List Operand
  | .nil, _ => []
  | .cons _ rest, k => .move k :: argOps rest (k + 1)

/-- Shorthand: declare `dst` with the value `()`. -/
def unitTo (dst : Nat) : Stmt := .letS dst (.use .unit)

/-- End the scopes of the variables of a pattern, the last one first, as
`Core.closeArm` does. -/
def deads : Core.Binds → Stmt
  | [] => .skip
  | (_, x) :: bs => .seq (deads bs) (.dead x)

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
        (.seq (expr b (k + 1) (k + 2)) (.letS dst (.bin op (.move k) (.move (k + 1)))))
  | .mkStruct sid order as, dst, k =>
      .seq (args as k) (.letS dst (.mkStruct sid order (argOps as k)))
  | .mkEnum eid v as, dst, k =>
      .seq (args as k) (.letS dst (.mkEnum eid v (argOps as k)))
  | .boxNew e, dst, k => .seq (expr e k (k + 1)) (.letS dst (.boxNew (.move k)))
  | .unbox e, dst, k => .seq (expr e k (k + 1)) (.letS dst (.unbox (.move k)))
  | .call f as, dst, k => .seq (args as k) (.call dst f (argOps as k))
  | .ite c t e, dst, k =>
      .seq (expr c k (k + 1)) (.ite (.move k) (expr t dst (k + 1)) (expr e dst (k + 1)))
  | .letE x i b, dst, k =>
      .seq (expr i k (k + 1))
        (.seq (.letS x (.use (.move k))) (.seq (expr b dst (k + 1)) (.dead x)))
  | .seq a b, dst, k => .seq (expr a k (k + 1)) (expr b dst (k + 1))
  | .after e c, dst, k => .seq (expr e dst k) (expr c k (k + 1))
  | .store p e, dst, k =>
      .seq (expr e k (k + 1)) (.seq (.store p (.move k)) (unitTo dst))
  | .drop p, dst, _ => .seq (.drop p) (unitTo dst)
  | .discard e, dst, k =>
      .seq (expr e k (k + 1)) (.seq (.drop ⟨k, []⟩) (unitTo dst))
  | .setFlag x b, dst, _ => .seq (.setFlag x b) (unitTo dst)
  | .ifFlag x e, dst, k => .seq (.ifFlag x (expr e k (k + 1))) (unitTo dst)
  | .print e, dst, k => .seq (expr e k (k + 1)) (.seq (.print (.move k)) (unitTo dst))
  | .matchE p as, dst, k => .matchS p (arms as dst k)
  | .loop body, dst, k => .seq (.loop (expr body k (k + 1))) (unitTo dst)
  | .brk, _, _ => .brk
  | .cont, _, _ => .cont
  | .ret e, _, k => .seq (expr e k (k + 1)) (.ret (.move k))
termination_by structural e => e
/-- Store the value of each argument in its own temporary: argument `i` in
`k + i`, using the temporaries above it while it is computed. -/
def args : Drops.Args → Nat → Stmt
  | .nil, _ => .skip
  | .cons e rest, k => .seq (expr e k (k + 1)) (args rest (k + 1))
termination_by structural as => as
/-- Every arm stores its result in `dst` and ends the scopes of its pattern's variables. -/
def arms : Drops.Arms → Nat → Nat → Flat.Arms
  | .nil, _, _ => .nil
  | .wild body, dst, k => .wild (expr body dst k)
  | .cons v moves bs body rest, dst, k =>
      .cons v moves bs (.seq (expr body dst k) (deads bs)) (arms rest dst k)
termination_by structural as => as
end

/-- The first temporary of a function: above its parameters and every slot it mentions. -/
def base (d : Drops.FnDef) : Nat := max d.nparams (slotBound d.body)

/-- The body's value goes to the first temporary and is moved out on return. -/
def fn (d : Drops.FnDef) : Flat.FnDef where
  nparams := d.nparams
  body := expr d.body (base d) (base d + 1)
  ret := .move (base d)

end Flatten

def flatten (D : Drops.Program) : Flat.Program where
  dropImpls := D.dropImpls.map (Option.map Flatten.fn)
  fns := D.fns.map Flatten.fn
  main := D.main

end RustSpec
