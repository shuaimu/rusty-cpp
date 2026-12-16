import RustSpec.Spec.Typing
/-!
# The checker: types and use after move

`checkProgram P` decides `Core.WTProgram P` (see `RustSpec/Proofs/Check.lean`).

The heart is `Check.expr P Γ xs e`: in program `P`, with variable types `Γ` and
the variables that certainly hold a value listed in `xs`, it returns the type of
`e` and the list after `e`, or `none` if `e` is ill-formed. It follows the rules
of `Core.HasTy` one by one; the rules are syntax directed and give each
expression at most one type and one final state, so no search is needed.

**Representation.** The spec's `Inits` is a function. Building the state after
an `if` as `I₁.both I₂` makes every later lookup evaluate both sides, so a
lookup after `k` sequential `if`s costs `2^k` steps (measured: 5 s for `k = 22`).
Here the state is the list of slots that certainly hold a value, read as the
function `Check.den xs`. Every operation keeps the list free of duplicates, so
its length is at most the number of variables in scope. The context `Γ` stays
the spec's function: it is only extended with `Ctx.set`, never merged, so a
lookup costs at most the nesting depth of `let`s.
-/
namespace RustSpec
open Core

namespace Check

/-- The `Inits` function a list stands for. -/
def den (xs : List Nat) : Inits := fun y => decide (y ∈ xs)

/-- `Inits.set · x true`. -/
def ins (x : Nat) (xs : List Nat) : List Nat := if x ∈ xs then xs else x :: xs

/-- `Inits.set · x false`. -/
def del (x : Nat) (xs : List Nat) : List Nat := xs.filter fun y => decide (y ≠ x)

/-- `Inits.both`. -/
def meet (xs ys : List Nat) : List Nat := xs.filter fun y => decide (y ∈ ys)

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

mutual
/-- The type of an expression and the state after it, following `HasTy`. -/
def expr (P : Program) (Γ : Ctx) (xs : List Nat) : Expr → Option (Ty × List Nat)
  | .int t i => if t.inRange i then some (.int t, xs) else none
  | .bool _ => some (.bool, xs)
  | .unit => some (.unit, xs)
  | .copy p => match Γ p.slot with
    | some R =>
      if p.slot ∈ xs then
        match pathTy P R p.path with
        | some T => if T.isCopy then some (T, xs) else none
        | none => none
      else none
    | none => none
  | .move x => match Γ x with
    | some T => if x ∈ xs ∧ T.isCopy = false then some (T, del x xs) else none
    | none => none
  | .un .neg e => match expr P Γ xs e with
    | some (.int t, ys) => if t.signed then some (.int t, ys) else none
    | _ => none
  | .un .not e => match expr P Γ xs e with
    | some (.bool, ys) => some (.bool, ys)
    | _ => none
  | .bin op a b => match expr P Γ xs a with
    | some (A, ys) => match expr P Γ ys b with
      | some (B, zs) =>
        if A = B then
          match binTy op A with
          | some R => some (R, zs)
          | none => none
        else none
      | none => none
    | none => none
  | .mkStruct sid order args => match P.structs[sid]? with
    | some d =>
      if order.Nodup ∧ order.length = d.fields.length then
        match order.mapM (d.fields[·]?) with
        | some Ts => match exprs P Γ xs args with
          | some (Us, ys) => if Us = Ts then some (.struct sid, ys) else none
          | none => none
        | none => none
      else none
    | none => none
  | .boxNew e => match expr P Γ xs e with
    | some (T, ys) => some (.box T, ys)
    | none => none
  | .call f args => match P.fns[f]? with
    | some d => match exprs P Γ xs args with
      | some (Us, ys) => if Us = d.params then some (d.ret, ys) else none
      | none => none
    | none => none
  | .ite c t e => match expr P Γ xs c with
    | some (C, ys) =>
      if C = .bool then
        match expr P Γ ys t, expr P Γ ys e with
        | some (T₁, zs₁), some (T₂, zs₂) =>
          if T₁ = T₂ then some (T₁, meet zs₁ zs₂) else none
        | _, _ => none
      else none
    | none => none
  | .letE x T init body =>
    if Γ x = none then
      match expr P Γ xs init with
      | some (U, ys) =>
        if U = T then
          match expr P (Γ.set x T) (ins x ys) body with
          | some (R, zs) => some (R, del x zs)
          | none => none
        else none
      | none => none
    else none
  | .seq a b => match expr P Γ xs a with
    | some (_, ys) => expr P Γ ys b
    | none => none
  | .assign ⟨x, []⟩ e => match Γ x with
    | some T => match expr P Γ xs e with
      | some (U, ys) => if U = T then some (.unit, ins x ys) else none
      | none => none
    | none => none
  | .assign ⟨x, q :: qs⟩ e => match Γ x with
    | some R => match pathTy P R (q :: qs) with
      | some T => match expr P Γ xs e with
        | some (U, ys) => if U = T ∧ x ∈ ys then some (.unit, ys) else none
        | none => none
      | none => none
    | none => none
  | .print e => match expr P Γ xs e with
    | some (T, ys) => if printable T then some (.unit, ys) else none
    | none => none

/-- The types of arguments, evaluated left to right (`HasTys`). -/
def exprs (P : Program) (Γ : Ctx) (xs : List Nat) : Args → Option (List Ty × List Nat)
  | .nil => some ([], xs)
  | .cons e rest => match expr P Γ xs e with
    | some (T, ys) => match exprs P Γ ys rest with
      | some (Ts, zs) => some (T :: Ts, zs)
      | none => none
    | none => none
end

/-- A body whose parameters have types `Ts` has type `ret`. -/
def body (P : Program) (Ts : List Ty) (b : Expr) (ret : Ty) : Bool :=
  match expr P (.ofParams Ts) (List.range Ts.length) b with
  | some (T, _) => decide (T = ret)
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
