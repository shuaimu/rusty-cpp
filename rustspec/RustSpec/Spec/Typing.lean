import RustSpec.Spec.Core
/-!
# Which Core programs are well formed

SPEC FILE. Frozen: see docs/milestone-1.md, "Changing the spec".

`HasTy P Γ I e T I'` reads: in program `P`, where variable `x` has type `Γ x`
and certainly holds a value if `I x`, expression `e` has type `T`, and after it
the variables that certainly hold a value are `I'`. A variable with `I x = false`
may still hold one, for example after being moved on only one side of an `if`.
This one judgement is both the type checker and the use-after-move checker.
-/
namespace RustSpec.Core
open RustSpec

abbrev Ctx := Nat → Option Ty
abbrev Inits := Nat → Bool

def Ctx.set (Γ : Ctx) (x : Nat) (T : Ty) : Ctx := fun y => if y = x then some T else Γ y
def Inits.set (I : Inits) (x : Nat) (b : Bool) : Inits := fun y => if y = x then b else I y
/-- After an `if`, a variable is usable only if it is usable on both sides. -/
def Inits.both (I J : Inits) : Inits := fun y => I y && J y

/-- The type of the place reached from a value of type `T` along a path. -/
inductive PathTy (P : Program) : Ty → List Proj → Ty → Prop
  | nil : PathTy P T [] T
  | field {d : StructDef} : P.structs[sid]? = some d → d.fields[i]? = some F →
      PathTy P F ps T → PathTy P (.struct sid) (.field i :: ps) T
  | deref : PathTy P B ps T → PathTy P (.box B) (.deref :: ps) T

/-- The types of an operator's result. -/
inductive BinTy : BinOp → Ty → Ty → Prop
  | arith : op.isArith = true → BinTy op (.int t) (.int t)
  | cmpInt : op.isArith = false → BinTy op (.int t) .bool
  | eqBool : BinTy .eq .bool .bool
  | neBool : BinTy .ne .bool .bool

mutual
inductive HasTy (P : Program) : Ctx → Inits → Expr → Ty → Inits → Prop
  | int : t.inRange i = true → HasTy P Γ I (.int t i) (.int t) I
  | bool : HasTy P Γ I (.bool b) .bool I
  | unit : HasTy P Γ I .unit .unit I
  | copy : Γ p.slot = some R → I p.slot = true → PathTy P R p.path T → T.isCopy = true →
      HasTy P Γ I (.copy p) T I
  | move : Γ x = some T → I x = true → T.isCopy = false →
      HasTy P Γ I (.move x) T (I.set x false)
  | neg : HasTy P Γ I e (.int t) I' → t.signed = true → HasTy P Γ I (.un .neg e) (.int t) I'
  | not : HasTy P Γ I e .bool I' → HasTy P Γ I (.un .not e) .bool I'
  | bin : HasTy P Γ I a A I₁ → HasTy P Γ I₁ b A I₂ → BinTy op A R →
      HasTy P Γ I (.bin op a b) R I₂
  | mkStruct {d : StructDef} : P.structs[sid]? = some d →
      order.Nodup → order.length = d.fields.length →
      order.mapM (d.fields[·]?) = some Ts →
      HasTys P Γ I args Ts I' → HasTy P Γ I (.mkStruct sid order args) (.struct sid) I'
  | boxNew : HasTy P Γ I e T I' → HasTy P Γ I (.boxNew e) (.box T) I'
  | call {d : FnDef} : P.fns[f]? = some d → HasTys P Γ I args d.params I' →
      HasTy P Γ I (.call f args) d.ret I'
  | ite : HasTy P Γ I c .bool I₀ → HasTy P Γ I₀ t T I₁ → HasTy P Γ I₀ e T I₂ →
      HasTy P Γ I (.ite c t e) T (I₁.both I₂)
  /-- The body sees `x`. Afterwards `x` is out of scope, so it no longer counts as
  holding a value. -/
  | letE : Γ x = none → HasTy P Γ I init T I₁ →
      HasTy P (Γ.set x T) (I₁.set x true) body R I₂ →
      HasTy P Γ I (.letE x T init body) R (I₂.set x false)
  | seq : HasTy P Γ I a A I₁ → HasTy P Γ I₁ b B I₂ → HasTy P Γ I (.seq a b) B I₂
  /-- A whole variable can be assigned even if it was moved out; then it holds a value
  again. -/
  | assignVar : Γ x = some T → HasTy P Γ I e T I' →
      HasTy P Γ I (.assign ⟨x, []⟩ e) .unit (I'.set x true)
  /-- Part of a variable (`x.f = e`, `*x = e`) can be assigned only if `x` still holds a
  value after `e` has run. -/
  | assignPath : Γ x = some R → ps ≠ [] → PathTy P R ps T → HasTy P Γ I e T I' →
      I' x = true → HasTy P Γ I (.assign ⟨x, ps⟩ e) .unit I'
  | print : HasTy P Γ I e T I' → T = .bool ∨ (∃ t, T = .int t) →
      HasTy P Γ I (.print e) .unit I'
inductive HasTys (P : Program) : Ctx → Inits → Args → List Ty → Inits → Prop
  | nil : HasTys P Γ I .nil [] I
  | cons : HasTy P Γ I e T I₁ → HasTys P Γ I₁ rest Ts I₂ →
      HasTys P Γ I (.cons e rest) (T :: Ts) I₂
end

def Ctx.ofParams (Ts : List Ty) : Ctx := fun x => Ts[x]?
def Inits.ofParams (Ts : List Ty) : Inits := fun x => decide (x < Ts.length)

mutual
/-- In a `Drop` impl, `self` is only borrowed: it may not be moved out of, nor
replaced as a whole. `self` is slot 0, so the two cases to look at are `move` and
`assign`: no `move 0`, and no assignment to slot 0 with an empty path. -/
def keepsSelf : Expr → Bool
  | .int _ _ | .bool _ | .unit | .copy _ => true
  | .move x => x != 0
  | .un _ e | .boxNew e | .print e => keepsSelf e
  | .bin _ a b | .seq a b | .letE _ _ a b => keepsSelf a && keepsSelf b
  | .mkStruct _ _ args | .call _ args => keepsSelfs args
  | .ite c t e => keepsSelf c && keepsSelf t && keepsSelf e
  | .assign p e => (p.slot != 0 || !p.path.isEmpty) && keepsSelf e
def keepsSelfs : Args → Bool
  | .nil => true
  | .cons e rest => keepsSelf e && keepsSelfs rest
end

structure WTFn (P : Program) (d : FnDef) : Prop where
  typed : ∃ I, HasTy P (.ofParams d.params) (.ofParams d.params) d.body d.ret I

structure WTDropImpl (P : Program) (sid : Nat) (body : Expr) : Prop where
  typed : ∃ I, HasTy P (.ofParams [.struct sid]) (.ofParams [.struct sid]) body .unit I
  keeps : keepsSelf body = true

structure WTProgram (P : Program) : Prop where
  fns : ∀ d ∈ P.fns, WTFn P d
  drops : ∀ (sid : Nat) (d : StructDef) (b : Expr),
    P.structs[sid]? = some d → d.dropImpl = some b → WTDropImpl P sid b
  main : ∃ d, P.fns[P.main]? = some d ∧ d.params = [] ∧ d.ret = .unit

end RustSpec.Core
