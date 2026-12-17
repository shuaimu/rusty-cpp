import RustSpec.Spec.Typing
/-!
# The checker: types and use after move

`checkProgram P` decides `Core.WTProgram P`.

## Design

`Check.expr P k Γ e` does not take the state before `e`. It returns the type of `e` and a
**summary** (`Flow`) of what `e` does to the state, whatever the state is:

* `out`: what holds a value after `e`, as a function of what held one before;
* `need`: the variables that must hold a value before `e`, or it is rejected;
* `brk`, `cont`: what holds a value at the `break`s and `continue`s of `e` that leave the
  innermost loop around it. If there are several, the summary describes the intersection.

`k : Can` says which early exits are allowed, as the spec's `Ctl` does, but without the
states.

**Why a summary works.** Every rule changes each variable on its own, in one of three ways:
it takes its value away (`Eff.kill`: a move, the end of a scope), leaves it as it was
(`keep`), or gives it a value (`gen`: `let`, assignment, and after code that never
finishes, every variable). Two paths meet by taking the smaller effect, and running one
piece of code after another composes the effects. A transfer function is a default effect
and a finite list of exceptions (`Tf`). `Inits.all` is the default `gen`, so states after
code that never finishes, and states built from them, need nothing special. Every check
that depends on the state asks "does `x` hold a value here?". Pulled back through the code
before it, that becomes nothing (`gen`), a rejection (`kill`), or a requirement on the
state at the start (`keep`). So the requirements are a list of variables (`need`), and
`expr` succeeds or fails independently of the state.

**Loops.** `HasTy.loop` asks for some `L` within the state `I` before the loop, within the
state after the body and within every `continue` state, all run from `L`. Write `f` and `c`
for the body's `out` and `cont`. A variable that `f` or `c` kills cannot be in `L`, because
starting from `L` it would not hold a value at the end or at a `continue`. Every other
variable of `I` can be: `keep` and `gen` both leave it holding a value. So the largest `L`
is `I` without the variables killed by `f ⊓ c`: the summary `Lt = (f ⊓ c).weaken`, which
turns `gen` into `keep`. The body's needs are pulled back through `Lt`, and the state after
the loop is the body's `brk` after `Lt`. No iteration, no fuel: `expr` is structurally
recursive, and its running time is about the size of the expression times the number of
variables, also for nested loops.

## The proofs, on paper (phase B)

Write `f.app I` for the state after a summary `f` from `I` (`Tf.app`), and `N ≤ I` for
"every variable of `N` holds a value in `I`".

* **Algebra.** `(f.seq g).app I = g.app (f.app I)`, `(f.meet g).app I = (f.app I).both
  (g.app I)`, `app` is monotone in `I`, and `pull f N = some M` with `M ≤ I` holds exactly
  when `N ≤ f.app I`. Pointwise, by cases on three effects; then funext.
* **Soundness**, by structural recursion on `e`: if `expr P k Γ e = some (T, F)`,
  `F.need ≤ I`, `K.ret = k.ret`, `k.brk → K.brk = some B` with `B ≤ F.brk.app I`, and the
  same for `cont`, then `HasTy P K Γ I e T (F.out.app I)`. For a loop take
  `L := Lt.app I` and `B := brk.app L`: `L` is within `I` because `Lt` only keeps or
  kills, and within `f.app L` and `c.app L` because `Lt` kills everything those kill.
* **Completeness**, by structural recursion on `e`, inverting the derivation (the rules are
  syntax directed): if `HasTy P K Γ I e T I'`, then `expr P (Can.of K) Γ e = some (T, F)`
  with `F.need ≤ I`, `I' ≤ F.out.app I`, `B ≤ F.brk.app I` if `K.brk = some B`, and the
  same for `cont`. The induction hypothesis is used at the derivation's own intermediate
  states, and monotonicity of `app` carries it to the checker's. For a loop with the
  rule's `L`: the hypothesis for the body gives `L ≤ f.app L` and `L ≤ c.app L`, so neither
  `f` nor `c` kills a variable of `L`. Hence `L ≤ Lt.app I`, the body's needs (within
  `L`) pull back through `Lt` into `I`, and `B ≤ brk.app L ≤ brk.app (Lt.app I)`.
* The type is unique (each rule fixes it from the parts; `HasArms.nil` fits any type,
  but `covers` rules out a `match` without arms). The state after `e` is not unique:
  `HasTy.loop` allows any `B` below the `break` states. So completeness gives `≤`, not `=`.
-/
namespace RustSpec
open Core

namespace Check

/-! ## Effects on one variable -/

/-- What a piece of code does to whether one variable holds a value. -/
inductive Eff | kill | keep | gen
deriving DecidableEq, Repr, Inhabited

namespace Eff
/-- The bit after, given the bit before. -/
def app : Eff → Bool → Bool
  | kill, _ => false
  | keep, b => b
  | gen, _ => true

/-- `e`, then `g`. -/
def andThen (e g : Eff) : Eff :=
  match g with
  | keep => e
  | g => g

/-- Either path may have been taken: the smaller effect. -/
def meet : Eff → Eff → Eff
  | gen, e => e
  | e, gen => e
  | kill, _ => kill
  | _, kill => kill
  | keep, keep => keep

/-- Only the bits that already held a value survive: `gen` becomes `keep`. -/
def weaken : Eff → Eff
  | kill => kill
  | _ => keep
end Eff

/-! ## Transfer functions -/

/-- The first entry for `v`. -/
def look (v : Nat) : List (Nat × Eff) → Option Eff
  | [] => none
  | (w, e) :: r => if w = v then some e else look v r

/-- An effect on every variable: `dflt`, except where `ex` has an entry (the first one
counts). -/
structure Tf where
  dflt : Eff
  ex : List (Nat × Eff)
deriving Repr, Inhabited

namespace Tf
def get (t : Tf) (v : Nat) : Eff := (look v t.ex).getD t.dflt

/-- The state after, given the state before. (Only used to state the proofs.) -/
def app (t : Tf) (I : Inits) : Inits := fun v => (t.get v).app (I v)

/-- Nothing changes. -/
def id : Tf := ⟨.keep, []⟩
/-- After code that never finishes: every variable counts as holding a value. -/
def top : Tf := ⟨.gen, []⟩
/-- Only `x` changes. -/
def one (x : Nat) (e : Eff) : Tf := ⟨.keep, [(x, e)]⟩

/-- `f`, then `g`. -/
def seq (f g : Tf) : Tf :=
  ⟨f.dflt.andThen g.dflt,
   g.ex.map (fun (v, e) => (v, (f.get v).andThen e)) ++
   (if g.dflt = .keep then f.ex.filter (fun (v, _) => (look v g.ex).isNone) else [])⟩

/-- `f` or `g`. -/
def meet (f g : Tf) : Tf :=
  ⟨f.dflt.meet g.dflt,
   f.ex.map (fun (v, e) => (v, e.meet (g.get v))) ++
   (g.ex.filter (fun (v, _) => (look v f.ex).isNone)).map (fun (v, e) => (v, f.dflt.meet e))⟩

def weaken (t : Tf) : Tf := ⟨t.dflt.weaken, t.ex.map fun (v, e) => (v, e.weaken)⟩

/-- `Inits.enter x moves bs`: the pattern's variables get a value, and if it moves, `x`
loses its own. -/
def enter (x : Nat) (moves : Bool) (bs : Binds) : Tf :=
  ⟨.keep, bs.map (fun b => (b.2, .gen)) ++ (if moves then [(x, .kill)] else [])⟩

/-- `Inits.leave bs`. -/
def leave (bs : Binds) : Tf := ⟨.keep, bs.map fun b => (b.2, .kill)⟩
end Tf

/-! ## Requirements -/

def ins (x : Nat) (xs : List Nat) : List Nat := if x ∈ xs then xs else x :: xs

def union (xs ys : List Nat) : List Nat := xs.foldr ins ys

/-- What must hold a value before `f` so that every variable of `N` holds one after it.
`none` if `f` takes the value of one of them away. -/
def pull (f : Tf) : List Nat → Option (List Nat)
  | [] => some []
  | v :: N => do
    let M ← pull f N
    match f.get v with
    | .kill => none
    | .keep => some (ins v M)
    | .gen => some M

/-! ## Summaries -/

/-- What a piece of code does to the state (see the top of the file). -/
structure Flow where
  out : Tf
  need : List Nat
  brk : Tf
  cont : Tf
deriving Repr, Inhabited

namespace Flow
/-- Code without early exits. -/
def plain (f : Tf) (need : List Nat) : Flow := ⟨f, need, .top, .top⟩

/-- The effect `f`, which needs nothing, then `b`. -/
def after (f : Tf) (b : Flow) : Option Flow := do
  let N ← pull f b.need
  pure ⟨f.seq b.out, N, f.seq b.brk, f.seq b.cont⟩

/-- `a`, then `b`. -/
def andThen (a b : Flow) : Option Flow := do
  let b' ← after a.out b
  pure ⟨b'.out, union a.need b'.need, a.brk.meet b'.brk, a.cont.meet b'.cont⟩

/-- `a` or `b`, from the same state. -/
def both (a b : Flow) : Flow :=
  ⟨a.out.meet b.out, union a.need b.need, a.brk.meet b.brk, a.cont.meet b.cont⟩

/-- `a` and then the end of `x`'s scope (which is neither a `break` nor a `continue`). -/
def thenOut (a : Flow) (f : Tf) : Flow := { a with out := a.out.seq f }
end Flow

/-- Which early exits are allowed: the spec's `Ctl` without the states. -/
structure Can where
  ret : Option Ty
  brk : Bool
  cont : Bool

/-- Operands, arguments and field initializers. -/
def Can.none : Can := ⟨.none, false, false⟩

def Can.of (K : Ctl) : Can := ⟨K.ret, K.brk.isSome, K.cont.isSome⟩

/-! ## Types -/

/-- The type reached from a value of type `T` along a path (`PathTy`). -/
def pathTy (P : Program) : Ty → List Proj → Option Ty
  | T, [] => some T
  | .struct sid, .field i :: ps => match P.structs[sid]? with
    | some d => match d.fields[i]? with
      | some F => pathTy P F ps
      | none => none
    | none => none
  | .box B, .deref :: ps => pathTy P B ps
  | _, _ :: _ => none

/-- The result type of a binary operator (`BinTy`). -/
def binTy (op : BinOp) : Ty → Option Ty
  | .int t => if op.isArith then some (.int t) else some .bool
  | .bool => match op with
    | .eq | .ne => some .bool
    | _ => none
  | _ => none

/-- What `println!` accepts. -/
def printable : Ty → Bool
  | .bool | .int _ => true
  | _ => false

/-- `ArmOk`, decided. -/
def armOk (Γ : Ctx) (p : Place) (Fs : List Ty) (moves : Bool) (bs : Binds) : Bool :=
  bs.all (fun b => decide (b.1 < Fs.length) && (Γ b.2).isNone) &&
  decide (bs.map (·.2)).Nodup &&
  (moves || bs.all fun b => Fs[b.1]?.all Ty.isCopy) &&
  (!moves || (p.path.isEmpty && decide (bs.map (·.1)).Nodup &&
    (List.range Fs.length).all fun i =>
      Fs[i]?.all fun F => F.isCopy || (bs.map (·.1)).contains i))

/-! ## The checker -/

mutual
/-- The type of an expression and its summary, following `HasTy`. -/
def expr (P : Program) (k : Can) (Γ : Ctx) : Expr → Option (Ty × Flow)
  | .int t i => if t.inRange i then some (.int t, .plain .id []) else none
  | .bool _ => some (.bool, .plain .id [])
  | .unit => some (.unit, .plain .id [])
  | .copy p => match Γ p.slot with
    | some R => match pathTy P R p.path with
      | some T => if T.isCopy then some (T, .plain .id [p.slot]) else none
      | none => none
    | none => none
  | .move x => match Γ x with
    | some T => if T.isCopy then none else some (T, .plain (.one x .kill) [x])
    | none => none
  | .un .neg e => match expr P k Γ e with
    | some (.int t, F) => if t.signed then some (.int t, F) else none
    | _ => none
  | .un .not e => match expr P k Γ e with
    | some (.bool, F) => some (.bool, F)
    | _ => none
  | .bin op a b => match expr P .none Γ a, expr P .none Γ b with
    | some (A, Fa), some (B, Fb) =>
      if A = B then
        match binTy op A, Fa.andThen Fb with
        | some R, some F => some (R, .plain F.out F.need)
        | _, _ => none
      else none
    | _, _ => none
  | .mkStruct sid order args => match P.structs[sid]? with
    | some d =>
      if order.Nodup ∧ order.length = d.fields.length then
        match order.mapM (d.fields[·]?), exprs P Γ args with
        | some Ts, some (Us, F) => if Us = Ts then some (.struct sid, F) else none
        | _, _ => none
      else none
    | none => none
  | .mkEnum eid j args => match P.enums[eid]? with
    | some vs => match vs[j]?, exprs P Γ args with
      | some Ts, some (Us, F) => if Us = Ts then some (.enum eid, F) else none
      | _, _ => none
    | none => none
  | .boxNew e => match expr P k Γ e with
    | some (T, F) => some (.box T, F)
    | none => none
  | .unbox e => match expr P k Γ e with
    | some (.box T, F) => some (T, F)
    | _ => none
  | .call f args => match P.fns[f]?, exprs P Γ args with
    | some d, some (Us, F) => if Us = d.params then some (d.ret, F) else none
    | _, _ => none
  | .ite c t e => match expr P k Γ c, expr P k Γ t, expr P k Γ e with
    | some (C, Fc), some (T₁, Ft), some (T₂, Fe) =>
      if C = .bool ∧ T₁ = T₂ then (Fc.andThen (Ft.both Fe)).map (T₁, ·) else none
    | _, _, _ => none
  | .letE x T init body =>
    if Γ x = none then
      match expr P k Γ init, expr P k (Γ.set x T) body with
      | some (U, Fi), some (R, Fb) =>
        if U = T then
          match Flow.after (.one x .gen) (Fb.thenOut (.one x .kill)) with
          | some F => (Fi.andThen F).map (R, ·)
          | none => none
        else none
      | _, _ => none
    else none
  | .seq a b => match expr P k Γ a, expr P k Γ b with
    | some (_, Fa), some (B, Fb) => (Fa.andThen Fb).map (B, ·)
    | _, _ => none
  | .assign ⟨x, []⟩ e => match Γ x, expr P k Γ e with
    | some T, some (U, F) => if U = T then some (.unit, F.thenOut (.one x .gen)) else none
    | _, _ => none
  | .assign ⟨x, q :: qs⟩ e => match Γ x with
    | some R => match pathTy P R (q :: qs), expr P k Γ e with
      | some T, some (U, F) =>
        if U = T then
          match pull F.out [x] with
          | some N => some (.unit, { F with need := union F.need N })
          | none => none
        else none
      | _, _ => none
    | none => none
  | .print e => match expr P k Γ e with
    | some (T, F) => if printable T then some (.unit, F) else none
    | none => none
  | .matchE p as => match Γ p.slot with
    | some R => match pathTy P R p.path with
      | some (.enum eid) => match P.enums[eid]? with
        | some vs =>
          if as.covers vs.length then
            match arms P k Γ p vs as with
            | some (some T, F) => some (T, { F with need := ins p.slot F.need })
            | _ => none
          else none
        | none => none
      | _ => none
    | none => none
  | .loop true body => match expr P ⟨k.ret, true, true⟩ Γ body with
    | some (.unit, F) =>
      let L := (F.out.meet F.cont).weaken
      match pull L F.need with
      | some N => some (.unit, .plain (L.seq F.brk) N)
      | none => none
    | _ => none
  | .loop false body => match expr P ⟨k.ret, false, true⟩ Γ body with
    | some (.unit, F) =>
      let L := (F.out.meet F.cont).weaken
      match pull L F.need with
      | some N => some (.never, .plain .top N)
      | none => none
    | _ => none
  | .brk => if k.brk then some (.never, ⟨.top, [], .id, .top⟩) else none
  | .cont => if k.cont then some (.never, ⟨.top, [], .top, .id⟩) else none
  | .ret e => match k.ret, expr P k Γ e with
    | some R, some (T, F) => if T = R then some (.never, { F with out := .top }) else none
    | _, _ => none
  | .coerce T e => match expr P k Γ e with
    | some (.never, F) => some (T, F)
    | _ => none

/-- The types of arguments, evaluated left to right (`HasTys`). No early exit. -/
def exprs (P : Program) (Γ : Ctx) : Args → Option (List Ty × Flow)
  | .nil => some ([], .plain .id [])
  | .cons e rest => match expr P .none Γ e, exprs P Γ rest with
    | some (T, Fe), some (Ts, Fr) => match Fe.andThen Fr with
      | some F => some (T :: Ts, .plain F.out F.need)
      | none => none
    | _, _ => none

/-- The arms of a `match` on place `p` (`HasArms`). The type is `none` if there are no
arms: then any type fits. -/
def arms (P : Program) (k : Can) (Γ : Ctx) (p : Place) (vs : List (List Ty)) :
    Arms → Option (Option Ty × Flow)
  | .nil => some (none, .plain .top [])
  | .wild body => match expr P k Γ body with
    | some (T, F) => some (some T, F)
    | none => none
  | .cons j moves bs body rest => match vs[j]? with
    | some Fs =>
      if armOk Γ p Fs moves bs then
        match expr P k (Γ.bind Fs bs) body, arms P k Γ p vs rest with
        | some (T, Fb), some (T', Fr) =>
          if T'.all (· = T) then
            match Flow.after (.enter p.slot moves bs) (Fb.thenOut (.leave bs)) with
            | some F => some (some T, F.both Fr)
            | none => none
          else none
        | _, _ => none
      else none
    | none => none
end

/-- A body whose parameters have types `Ts` has type `ret`, and needs only the
parameters. -/
def body (P : Program) (Ts : List Ty) (b : Expr) (ret : Ty) : Bool :=
  match expr P ⟨some ret, false, false⟩ (.ofParams Ts) b with
  | some (T, F) => decide (T = ret) && F.need.all (· < Ts.length)
  | none => false

/-- The `Drop` impl of struct `sid`, if it has one. -/
def dropOf (P : Program) (sid : Nat) : Bool :=
  match P.structs[sid]? with
  | some d => match d.dropImpl with
    | some b => keepsSelf b && body P [.struct sid] b .unit
    | none => true
  | none => true

def main (P : Program) : Bool :=
  match P.fns[P.main]? with
  | some d => decide (d.params = [] ∧ d.ret = .unit)
  | none => false

end Check

/-- Decides `Core.WTProgram`. -/
def checkProgram (P : Program) : Bool :=
  P.fns.all (fun d => Check.body P d.params d.body d.ret) &&
  (List.range P.structs.length).all (Check.dropOf P) &&
  Check.main P

end RustSpec
