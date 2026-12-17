import RustSpec.Spec.Core
/-!
# Which Core programs are well formed

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

`HasTy P K Γ I e T I'` reads: in program `P`, where variable `x` has type `Γ x`
and certainly holds a value if `I x`, expression `e` has type `T`, and after it
the variables that certainly hold a value are `I'`. A variable with `I x = false`
may still hold one, for example after being moved on only one side of an `if`.
This one judgement is both the type checker and the use-after-move checker.

`K` says which early exits are allowed here: whether there is a function to return from
and a loop to leave, and which variables must hold a value when that happens.

An expression that never finishes, like `return`, has type `never`. Nothing runs after it,
so there every variable counts as holding a value.

What an `Inits` says about `x` means something only while `x` is in scope. After a loop, for
example, it may say that a variable declared inside the loop holds a value.
-/
namespace RustSpec.Core
open RustSpec

abbrev Ctx := Nat → Option Ty
abbrev Inits := Nat → Bool

def Ctx.set (Γ : Ctx) (x : Nat) (T : Ty) : Ctx := fun y => if y = x then some T else Γ y
def Inits.set (I : Inits) (x : Nat) (b : Bool) : Inits := fun y => if y = x then b else I y
/-- After an `if`, a variable is usable only if it is usable on both sides. -/
def Inits.both (I J : Inits) : Inits := fun y => I y && J y

/-- After code that never finishes: nothing can go wrong there. -/
def Inits.all : Inits := fun _ => true
/-- Every variable that holds a value by `I` also does by `J`. -/
def Inits.within (I J : Inits) : Prop := ∀ x, I x = true → J x = true

/-- The early exits that are allowed. (`Surface.Ctl` in `Elab.lean` is the simpler version
without `Inits`.) -/
structure Ctl where
  /-- The result type of the function, if `return` is allowed. -/
  ret : Option Ty := none
  /-- Inside a loop: what must hold a value at every `break`, so also after the loop. -/
  brk : Option Inits := none
  /-- Inside a loop: what must hold a value at every `continue`, so also at the start of
  every round. -/
  cont : Option Inits := none

/-! ### `match` -/

/-- The type of a variable inside an arm whose variant has field types `Fs`. -/
def Ctx.bind (Γ : Ctx) (Fs : List Ty) (bs : Binds) : Ctx := fun y =>
  match bs.find? (·.2 == y) with
  | some (i, _) => Fs[i]?
  | none => Γ y
/-- What holds a value inside an arm: its own variables, and if it moves, no longer `x`. -/
def Inits.enter (I : Inits) (x : Nat) (moves : Bool) (bs : Binds) : Inits := fun y =>
  bs.any (·.2 == y) || (I y && !(moves && y == x))
/-- After the arm, its variables are out of scope. -/
def Inits.leave (I : Inits) (bs : Binds) : Inits := fun y => I y && !bs.any (·.2 == y)

/-- A pattern for a variant with field types `Fs`, matched against place `p`. -/
structure ArmOk (Γ : Ctx) (p : Place) (Fs : List Ty) (moves : Bool) (bs : Binds) : Prop where
  fields : ∀ b ∈ bs, b.1 < Fs.length
  fresh : ∀ b ∈ bs, Γ b.2 = none
  distinct : (bs.map (·.2)).Nodup
  /-- Without moving, only `Copy` fields can be bound. -/
  copies : moves = false → ∀ b ∈ bs, ∀ F, Fs[b.1]? = some F → F.isCopy = true
  /-- Only a whole variable can be taken apart, and all of it: no field that is not `Copy`
  is left behind, and none is bound twice. -/
  takes : moves = true → p.path = [] ∧ (bs.map (·.1)).Nodup ∧
    ∀ (i : Nat) (F : Ty), Fs[i]? = some F → F.isCopy = false → i ∈ bs.map (·.1)

def Arms.hasWild : Arms → Bool
  | .nil => false | .wild _ => true | .cons _ _ _ _ rest => rest.hasWild
def Arms.variants : Arms → List Nat
  | .cons k _ _ _ rest => k :: rest.variants | _ => []
/-- Some arm fits every value of an enum with `n` variants. -/
def Arms.covers (arms : Arms) (n : Nat) : Bool :=
  arms.hasWild || (!arms.variants.isEmpty && (List.range n).all arms.variants.contains)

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
inductive HasTy (P : Program) : Ctl → Ctx → Inits → Expr → Ty → Inits → Prop
  | int : t.inRange i = true → HasTy P K Γ I (.int t i) (.int t) I
  | bool : HasTy P K Γ I (.bool b) .bool I
  | unit : HasTy P K Γ I .unit .unit I
  | copy : Γ p.slot = some R → I p.slot = true → PathTy P R p.path T → T.isCopy = true →
      HasTy P K Γ I (.copy p) T I
  | move : Γ x = some T → I x = true → T.isCopy = false →
      HasTy P K Γ I (.move x) T (I.set x false)
  | neg : HasTy P K Γ I e (.int t) I' → t.signed = true → HasTy P K Γ I (.un .neg e) (.int t) I'
  | not : HasTy P K Γ I e .bool I' → HasTy P K Γ I (.un .not e) .bool I'
  | bin : HasTy P {} Γ I a A I₁ → HasTy P {} Γ I₁ b A I₂ → BinTy op A R →
      HasTy P K Γ I (.bin op a b) R I₂
  | mkStruct {d : StructDef} : P.structs[sid]? = some d →
      order.Nodup → order.length = d.fields.length →
      order.mapM (d.fields[·]?) = some Ts →
      HasTys P Γ I args Ts I' → HasTy P K Γ I (.mkStruct sid order args) (.struct sid) I'
  | mkEnum : P.enums[eid]? = some vs → vs[k]? = some Ts → HasTys P Γ I args Ts I' →
      HasTy P K Γ I (.mkEnum eid k args) (.enum eid) I'
  | unbox : HasTy P K Γ I e (.box T) I' → HasTy P K Γ I (.unbox e) T I'
  | boxNew : HasTy P K Γ I e T I' → HasTy P K Γ I (.boxNew e) (.box T) I'
  | call {d : FnDef} : P.fns[f]? = some d → HasTys P Γ I args d.params I' →
      HasTy P K Γ I (.call f args) d.ret I'
  | ite : HasTy P K Γ I c .bool I₀ → HasTy P K Γ I₀ t T I₁ → HasTy P K Γ I₀ e T I₂ →
      HasTy P K Γ I (.ite c t e) T (I₁.both I₂)
  /-- The body sees `x`. Afterwards `x` is out of scope, so it no longer counts as
  holding a value. -/
  | letE : Γ x = none → HasTy P K Γ I init T I₁ →
      HasTy P K (Γ.set x T) (I₁.set x true) body R I₂ →
      HasTy P K Γ I (.letE x T init body) R (I₂.set x false)
  | seq : HasTy P K Γ I a A I₁ → HasTy P K Γ I₁ b B I₂ → HasTy P K Γ I (.seq a b) B I₂
  /-- A whole variable can be assigned even if it was moved out; then it holds a value
  again. -/
  | assignVar : Γ x = some T → HasTy P K Γ I e T I' →
      HasTy P K Γ I (.assign ⟨x, []⟩ e) .unit (I'.set x true)
  /-- Part of a variable (`x.f = e`, `*x = e`) can be assigned only if `x` still holds a
  value after `e` has run. -/
  | assignPath : Γ x = some R → ps ≠ [] → PathTy P R ps T → HasTy P K Γ I e T I' →
      I' x = true → HasTy P K Γ I (.assign ⟨x, ps⟩ e) .unit I'
  | print : HasTy P K Γ I e T I' → T = .bool ∨ (∃ t, T = .int t) →
      HasTy P K Γ I (.print e) .unit I'
  | matchE : Γ p.slot = some R → I p.slot = true → PathTy P R p.path (.enum eid) →
      P.enums[eid]? = some vs → arms.covers vs.length = true →
      HasArms P K Γ I p vs arms T I' → HasTy P K Γ I (.matchE p arms) T I'
  /-- A loop that can be left by `break`. `L` is what holds a value at the start of every
  round: before the first one, and again whenever a round ends. `B` is what holds a value
  at every `break`. -/
  | loop : L.within I → HasTy P { K with brk := some B, cont := some L } Γ L body .unit I' →
      L.within I' → HasTy P K Γ I (.loop true body) .unit B
  /-- A loop without `break` never finishes. -/
  | forever : L.within I → HasTy P { K with brk := none, cont := some L } Γ L body .unit I' →
      L.within I' → HasTy P K Γ I (.loop false body) .never Inits.all
  | brk : K.brk = some B → B.within I → HasTy P K Γ I .brk .never Inits.all
  | cont : K.cont = some L → L.within I → HasTy P K Γ I .cont .never Inits.all
  | ret : K.ret = some R → HasTy P K Γ I e R I' → HasTy P K Γ I (.ret e) .never Inits.all
  | coerce : HasTy P K Γ I e .never I' → HasTy P K Γ I (.coerce T e) T I'
/-- Arguments and field initializers. No early exit may leave them. -/
inductive HasTys (P : Program) : Ctx → Inits → Args → List Ty → Inits → Prop
  | nil : HasTys P Γ I .nil [] I
  | cons : HasTy P {} Γ I e T I₁ → HasTys P Γ I₁ rest Ts I₂ →
      HasTys P Γ I (.cons e rest) (T :: Ts) I₂
/-- The arms of a `match` on place `p`, whose enum has variants with field types `vs`. All
arms have the same type. -/
inductive HasArms (P : Program) :
    Ctl → Ctx → Inits → Place → List (List Ty) → Arms → Ty → Inits → Prop
  /-- A run gets here only if no arm fits, which `Arms.covers` rules out. So any type and any
  state will do. -/
  | nil : HasArms P K Γ I p vs .nil T Inits.all
  | wild : HasTy P K Γ I body T I' → HasArms P K Γ I p vs (.wild body) T I'
  | cons : vs[k]? = some Fs → ArmOk Γ p Fs moves bs →
      HasTy P K (Γ.bind Fs bs) (I.enter p.slot moves bs) body T I₁ →
      HasArms P K Γ I p vs rest T I₂ →
      HasArms P K Γ I p vs (.cons k moves bs body rest) T ((I₁.leave bs).both I₂)
end

def Ctx.ofParams (Ts : List Ty) : Ctx := fun x => Ts[x]?
def Inits.ofParams (Ts : List Ty) : Inits := fun x => decide (x < Ts.length)

mutual
/-- In a `Drop` impl, `self` is only borrowed: it may not be moved out of, nor
replaced as a whole. `self` is slot 0, so the cases to look at are `move` and
`assign`: no `move 0`, and no assignment to slot 0 with an empty path. Nor may an arm of
a `match` on slot 0 move. -/
def keepsSelf : Expr → Bool
  | .int _ _ | .bool _ | .unit | .copy _ | .brk | .cont => true
  | .move x => x != 0
  | .un _ e | .boxNew e | .unbox e | .print e | .loop _ e | .ret e | .coerce _ e => keepsSelf e
  | .bin _ a b | .seq a b | .letE _ _ a b => keepsSelf a && keepsSelf b
  | .mkStruct _ _ args | .mkEnum _ _ args | .call _ args => keepsSelfs args
  | .ite c t e => keepsSelf c && keepsSelf t && keepsSelf e
  | .assign p e => (p.slot != 0 || !p.path.isEmpty) && keepsSelf e
  | .matchE p arms => keepsSelfArms p.slot arms
def keepsSelfs : Args → Bool
  | .nil => true
  | .cons e rest => keepsSelf e && keepsSelfs rest
def keepsSelfArms (x : Nat) : Arms → Bool
  | .nil => true
  | .wild body => keepsSelf body
  | .cons _ moves _ body rest => !(moves && x == 0) && keepsSelf body && keepsSelfArms x rest
end

structure WTFn (P : Program) (d : FnDef) : Prop where
  typed : ∃ I, HasTy P { ret := some d.ret } (.ofParams d.params) (.ofParams d.params) d.body d.ret I

structure WTDropImpl (P : Program) (sid : Nat) (body : Expr) : Prop where
  typed : ∃ I, HasTy P { ret := some .unit } (.ofParams [.struct sid]) (.ofParams [.struct sid]) body .unit I
  keeps : keepsSelf body = true

structure WTProgram (P : Program) : Prop where
  fns : ∀ d ∈ P.fns, WTFn P d
  drops : ∀ (sid : Nat) (d : StructDef) (b : Expr),
    P.structs[sid]? = some d → d.dropImpl = some b → WTDropImpl P sid b
  main : ∃ d, P.fns[P.main]? = some d ∧ d.params = [] ∧ d.ret = .unit

end RustSpec.Core
