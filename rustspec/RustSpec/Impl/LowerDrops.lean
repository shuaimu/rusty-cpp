import RustSpec.Spec.Drops
/-!
# Writing out the drops: Core → Drops

Deliberately simple, with no static analysis. Every variable has a drop flag
that is kept equal to "the slot holds a value":

* it is set after a variable is declared (by `let` or by the pattern of an arm) or a whole
  variable is stored,
* it is cleared after a variable is moved out, also when an arm takes the variable it
  matches on apart,
* at the end of a scope, the variable is dropped if its flag is set.

`after e c` gives the value of `e` after running `c`, so no temporaries are
needed: `p = e` becomes `store p (after e <drop the old content>)`.

**Early exits.** In Core, `break`, `continue` and `return` end every scope they leave on the
way out. In Drops nothing is dropped implicitly, so the lowering writes those drops out
before the exit, innermost scope first. It keeps two lists of variables, innermost first:

* `brk`: the variables declared since the start of the innermost loop body, which `break`
  and `continue` leave. Outside every loop, it is the same as `ret`: there an exit leaves
  every scope of the function, before the run gets stuck.
* `ret`: the variables declared since the start of the function, then its parameters (last
  one first), which `return` leaves.

A `return` evaluates its value first, then drops. In a `Drop` impl (`self` set), `self` is
not on the lists; there `return e` drops the locals, then the value of `e`, and gives back
`self`, which is what Core's `runDropImpl` does.
-/
namespace RustSpec
open RustSpec

namespace LowerDrops

/-- Drop variable `x` if its flag says it holds a value. -/
def dropIfLive (x : Nat) : Drops.Expr := .ifFlag x (.drop ⟨x, []⟩)

/-- Drop the variables that still hold a value, in the order of the list. -/
def dropVars : List Nat → Drops.Expr
  | [] => .unit
  | x :: xs => .seq (dropIfLive x) (dropVars xs)

/-- Set the flags of the variables, then run `e`. -/
def setFlags : List Nat → Drops.Expr → Drops.Expr
  | [], e => e
  | x :: xs, e => .seq (.setFlag x true) (setFlags xs e)

/-- The variables bound by a pattern, the last one first: the order in which the end of the
arm drops them. -/
def armVars (bs : Core.Binds) : List Nat := (bs.map (·.2)).reverse

mutual
/-- `self`: in a `Drop` impl. `brk`, `ret`: what `break`/`continue` and `return` leave. -/
def lowerE (self : Bool) (brk ret : List Nat) : Core.Expr → Drops.Expr
  | .int t i => .int t i
  | .bool b => .bool b
  | .unit => .unit
  | .copy p => .copy p
  | .move x => .after (.move x) (.setFlag x false)
  | .un op e => .un op (lowerE self brk ret e)
  | .bin op a b => .bin op (lowerE self brk ret a) (lowerE self brk ret b)
  | .mkStruct sid order args => .mkStruct sid order (lowerArgs self brk ret args)
  | .mkEnum eid k args => .mkEnum eid k (lowerArgs self brk ret args)
  | .boxNew e => .boxNew (lowerE self brk ret e)
  | .unbox e => .unbox (lowerE self brk ret e)
  | .call f args => .call f (lowerArgs self brk ret args)
  | .ite c t e => .ite (lowerE self brk ret c) (lowerE self brk ret t) (lowerE self brk ret e)
  | .letE x _ init body =>
      .letE x (lowerE self brk ret init)
        (.seq (.setFlag x true) (.after (lowerE self (x :: brk) (x :: ret) body) (dropIfLive x)))
  | .seq a b => .seq (.discard (lowerE self brk ret a)) (lowerE self brk ret b)
  | .assign ⟨x, []⟩ e =>
      .seq (.store ⟨x, []⟩ (.after (lowerE self brk ret e) (dropIfLive x))) (.setFlag x true)
  | .assign ⟨x, pr :: ps⟩ e =>
      .store ⟨x, pr :: ps⟩ (.after (lowerE self brk ret e) (.drop ⟨x, pr :: ps⟩))
  | .print e => .print (lowerE self brk ret e)
  | .matchE p arms => .matchE p (lowerArms self brk ret p.slot arms)
  | .loop _ body => .loop (lowerE self [] ret body)
  | .brk => .seq (dropVars brk) .brk
  | .cont => .seq (dropVars brk) .cont
  | .ret e =>
      if self then .ret (.seq (.discard (.after (lowerE self brk ret e) (dropVars ret))) (.move 0))
      else .ret (.after (lowerE self brk ret e) (dropVars ret))
  -- Core is stuck if `e` finishes, so only its exits matter.
  | .coerce _ e => lowerE self brk ret e
def lowerArgs (self : Bool) (brk ret : List Nat) : Core.Args → Drops.Args
  | .nil => .nil
  | .cons e rest => .cons (lowerE self brk ret e) (lowerArgs self brk ret rest)
/-- The arms of a `match` on a place in variable `x`. An arm sets the flags of its
variables, and clears that of `x` if it takes `x` apart; at its end it drops its
variables, the last one first. -/
def lowerArms (self : Bool) (brk ret : List Nat) (x : Nat) : Core.Arms → Drops.Arms
  | .nil => .nil
  | .wild body => .wild (lowerE self brk ret body)
  | .cons k moves bs body rest =>
      let body' := setFlags (bs.map (·.2))
        (.after (lowerE self (armVars bs ++ brk) (armVars bs ++ ret) body) (dropVars (armVars bs)))
      .cons k moves bs (if moves then .seq (.setFlag x false) body' else body')
        (lowerArms self brk ret x rest)
end

/-- The parameters `0 .. n-1`, the last one first. -/
def params : Nat → List Nat
  | 0 => []
  | n + 1 => n :: params n

def lowerFn (d : Core.FnDef) : Drops.FnDef where
  nparams := d.params.length
  body := setFlags (params d.params.length)
    (.after (lowerE false (params d.params.length) (params d.params.length) d.body)
      (dropVars (params d.params.length)))

/-- A `Drop` impl takes `self` in slot 0 and gives it back at the end. -/
def lowerDropImpl (body : Core.Expr) : Drops.FnDef where
  nparams := 1
  body := .seq (.setFlag 0 true) (.seq (.discard (lowerE true [] [] body)) (.move 0))

end LowerDrops

open LowerDrops in
def lowerDrops (P : Core.Program) : Drops.Program where
  dropImpls := P.structs.map fun s => s.dropImpl.map lowerDropImpl
  fns := P.fns.map lowerFn
  main := P.main

end RustSpec
