import RustSpec.Spec.Surface
import RustSpec.Spec.Core
/-!
# From Surface to Core: which Core program does a source program mean?

SPEC FILE. Frozen: see docs/milestone-1.md, "Changing the spec".

`ElabE G Δ expected s c T` reads: with globals `G` and local variables `Δ`, where the
context expects type `expected` (if it expects anything), source expression `s` means
Core expression `c`, of type `T`.

**Inference rule of milestone 1:** information flows only left to right. A type
comes from an annotation, a signature, or the expression itself, never from a
later use. A literal without suffix takes the expected type if that is an integer
type, and is `i32` otherwise. Where we accept a program rustc accepts too, this
gives rustc's types: if reading a literal as `i32` satisfies all constraints,
then rustc's answer is `i32`, either because a constraint says so or by its own
fallback.
-/
namespace RustSpec.Surface
open RustSpec

/-! ## Globals -/

structure GStruct where
  name : String
  fields : List (String × Ty)

structure GFn where
  name : String
  params : List Ty
  ret : Ty

structure Globals where
  structs : List GStruct
  fns : List GFn

def Globals.struct? (G : Globals) (s : String) : Option Nat := G.structs.findIdx? (·.name = s)
def Globals.fn? (G : Globals) (f : String) : Option Nat := G.fns.findIdx? (·.name = f)

/-- Names that cannot name a struct, because they already name a type here. -/
def notStructNames : List String :=
  ["Box", "Drop", "bool", "u8", "i32", "i64", "u64", "i8", "i16", "u16", "u32",
   "i128", "u128", "isize", "usize", "f32", "f64", "str", "char", "String", "Self", "self"]

/-- Names that cannot name a variable. In a pattern, `_` binds nothing (so
`let _ = e;` drops the value at once), and the others are the prelude's enum
variants, which a pattern would match instead of binding. -/
def notVariables : List String := ["self", "_", "Some", "None", "Ok", "Err"]

def resolveTy (structNames : List String) : STy → Option Ty
  | .int t => some (.int t) | .bool => some .bool | .unit => some .unit
  | .named s => (structNames.findIdx? (· = s)).map .struct
  | .box t => (resolveTy structNames t).map .box

def SItem.structName? : SItem → Option String | .struct n _ => some n | _ => none
def SItem.fnName? : SItem → Option String | .fn n _ _ _ => some n | _ => none
def SItem.dropName? : SItem → Option String | .dropImpl n _ => some n | _ => none

/-- The struct types a type mentions, also under `Box`. -/
def mentions : Ty → Option Nat
  | .struct s => some s | .box t => mentions t | _ => none

/-- Milestone 1 rejects all recursive structs, also through `Box` (without enums
no value of such a type can be built). With `n` structs, following `n` fields
without stopping means going around a cycle. `reachesLeaf k s` says that every path of
fields starting at struct `s` ends within `k` steps. -/
def acyclic (structs : List GStruct) : Bool :=
  let rec reachesLeaf : Nat → Nat → Bool
    | 0, _ => false
    | k + 1, s => match structs[s]? with
      | none => true
      | some d => d.fields.all fun (_, t) => match mentions t with
        | none => true
        | some s' => reachesLeaf k s'
  (List.range structs.length).all (reachesLeaf (structs.length + 1))

/-- Collect the declarations, and check what needs no function bodies: no name is
declared twice, every `Drop` impl belongs to a struct, every type exists, and no struct
is recursive. (`filterMapM` goes through the items; `some none` means "not this kind of
item, skip it", and `none` rejects the program.) -/
def globals (prog : SProgram) : Option Globals := do
  let sn := prog.filterMap SItem.structName?
  let fnNames := prog.filterMap SItem.fnName?
  let drops := prog.filterMap SItem.dropName?
  guard (sn.Nodup ∧ fnNames.Nodup ∧ drops.Nodup)
  guard (∀ s ∈ sn, s ∉ notStructNames)
  guard (∀ d ∈ drops, d ∈ sn)
  let structs ← prog.filterMapM fun
    | .struct name fields => do
      guard (fields.map (·.1)).Nodup
      return some ⟨name, ← fields.mapM fun (f, t) => return (f, ← resolveTy sn t)⟩
    | _ => some none
  let fns ← prog.filterMapM fun
    | .fn name params ret _ => do
      guard (params.map (·.name)).Nodup
      return some ⟨name, ← params.mapM (resolveTy sn ·.ty), ← resolveTy sn ret⟩
    | _ => some none
  guard (acyclic structs)
  return ⟨structs, fns⟩

/-! ## Locals -/

structure Local where
  name : String
  slot : Nat
  ty : Ty
  mutable : Bool

/-- Variables in scope, innermost first. The next free slot is the length, so a slot
is used again once its variable's scope has ended: in `let x = { let y = 1; y };` both
`x` and `y` get slot 0. `HasTy.letE` checks that this never clashes. -/
abbrev Locals := List Local

def Locals.find (Δ : Locals) (x : String) : Option Local := List.find? (·.name = x) Δ
def Locals.push (Δ : Locals) (x : String) (T : Ty) (m : Bool) : Locals :=
  ⟨x, Δ.length, T, m⟩ :: Δ

/-! ## Places -/

/-- Field lookup: try the type itself, and while it is a box, what it derefs to. -/
inductive FieldOf (G : Globals) (f : String) : Ty → List Proj → Ty → Prop
  | here {d : GStruct} : G.structs[sid]? = some d →
      d.fields.findIdx? (·.1 = f) = some i → d.fields[i]? = some (g, T) →
      FieldOf G f (.struct sid) [.field i] T
  | deref : FieldOf G f B ps T → FieldOf G f (.box B) (.deref :: ps) T

/-- `ElabP G Δ sp v p T`: source place `sp` is Core place `p`, of type `T`, inside
local variable `v`. -/
inductive ElabP (G : Globals) (Δ : Locals) : SPlace → Local → Place → Ty → Prop
  | var : Δ.find x = some v → ElabP G Δ (.var x) v ⟨v.slot, []⟩ v.ty
  | field : ElabP G Δ sp v p S → FieldOf G f S ps T →
      ElabP G Δ (.field sp f) v ⟨p.slot, p.path ++ ps⟩ T
  | deref : ElabP G Δ sp v p (.box T) → ElabP G Δ (.deref sp) v ⟨p.slot, p.path ++ [.deref]⟩ T

/-! ## Expressions -/

/-- The type of an integer literal. -/
def litTy (suffix : Option IntTy) (expected : Option Ty) : IntTy :=
  match suffix, expected with
  | some t, _ => t
  | none, some (.int t) => t
  | none, _ => .i32

def litVal (neg : Bool) (n : Nat) : Int := if neg then -(n : Int) else n

def expBox : Option Ty → Option Ty | some (.box T) => some T | _ => none

mutual
inductive ElabE (G : Globals) : Locals → Option Ty → SExpr → Core.Expr → Ty → Prop
  | int : litTy suf expected = t → t.inRange (litVal neg n) = true → (neg = true → t.signed = true) →
      ElabE G Δ expected (.int neg n suf) (.int t (litVal neg n)) (.int t)
  | bool : ElabE G Δ expected (.bool b) (.bool b) .bool
  | unit : ElabE G Δ expected .unit .unit .unit
  | copy : ElabP G Δ sp v p T → T.isCopy = true → ElabE G Δ expected (.place sp) (.copy p) T
  /-- Milestone 1 moves whole variables only, not parts of them. -/
  | move : ElabP G Δ sp v ⟨x, []⟩ T → T.isCopy = false → v.name ≠ "self" →
      ElabE G Δ expected (.place sp) (.move x) T
  | neg : ElabE G Δ expected s c (.int t) → t.signed = true →
      ElabE G Δ expected (.un .neg s) (.un .neg c) (.int t)
  | not : ElabE G Δ (some .bool) s c .bool → ElabE G Δ expected (.un .not s) (.un .not c) .bool
  | arith : op.isArith = true → ElabE G Δ expected a ca (.int t) →
      ElabE G Δ (some (.int t)) b cb (.int t) →
      ElabE G Δ expected (.bin (.op op) a b) (.bin op ca cb) (.int t)
  | cmpInt : op.isArith = false → ElabE G Δ none a ca (.int t) →
      ElabE G Δ (some (.int t)) b cb (.int t) →
      ElabE G Δ expected (.bin (.op op) a b) (.bin op ca cb) .bool
  | cmpBool : op = .eq ∨ op = .ne → ElabE G Δ none a ca .bool →
      ElabE G Δ (some .bool) b cb .bool →
      ElabE G Δ expected (.bin (.op op) a b) (.bin op ca cb) .bool
  /-- `&&` and `||` evaluate their right side only if needed. -/
  | and : ElabE G Δ (some .bool) a ca .bool → ElabE G Δ (some .bool) b cb .bool →
      ElabE G Δ expected (.bin .and a b) (.ite ca cb (.bool false)) .bool
  | or : ElabE G Δ (some .bool) a ca .bool → ElabE G Δ (some .bool) b cb .bool →
      ElabE G Δ expected (.bin .or a b) (.ite ca (.bool true) cb) .bool
  | structLit {d : GStruct} : G.struct? s = some sid → G.structs[sid]? = some d →
      ElabFs G Δ d fields order args → order.Nodup → order.length = d.fields.length →
      ElabE G Δ expected (.structLit s fields) (.mkStruct sid order args) (.struct sid)
  | boxNew : ElabE G Δ (expBox expected) s c T → ElabE G Δ expected (.boxNew s) (.boxNew c) (.box T)
  /-- A local variable named `f` hides the function. -/
  | call {d : GFn} : Δ.find f = none → G.fn? f = some i → G.fns[i]? = some d →
      ElabAs G Δ d.params args cargs →
      ElabE G Δ expected (.call f args) (.call i cargs) d.ret
  /-- The `else` side expects what the whole `if` expects, or if that is nothing, the
  type of the first side. -/
  | ite : ElabE G Δ (some .bool) c cc .bool → ElabB G Δ expected t ct T →
      ElabB G Δ (expected <|> some T) e ce T → ElabE G Δ expected (.ite c t e) (.ite cc ct ce) T
  | ifOnly : ElabE G Δ (some .bool) c cc .bool → ElabB G Δ (some .unit) t ct .unit →
      ElabE G Δ expected (.ifOnly c t) (.ite cc ct .unit) .unit
  | block : ElabB G Δ expected b c T → ElabE G Δ expected (.block b) c T
  | assign : ElabP G Δ sp v p T → v.mutable = true → ¬(v.name = "self" ∧ p.path = []) →
      ElabE G Δ (some T) s c T → ElabE G Δ expected (.assign sp s) (.assign p c) .unit
  | print : ElabE G Δ none s c T → T = .bool ∨ (∃ t, T = .int t) →
      ElabE G Δ expected (.print s) (.print c) .unit
/-- Field initializers, in the order written; `order` gives their indices. -/
inductive ElabFs (G : Globals) : Locals → GStruct → SFields → List Nat → Core.Args → Prop
  | nil : ElabFs G Δ d .nil [] .nil
  | cons {d : GStruct} : d.fields.findIdx? (·.1 = f) = some i → d.fields[i]? = some (g, T) →
      ElabE G Δ (some T) s c T → ElabFs G Δ d rest order args →
      ElabFs G Δ d (.cons f s rest) (i :: order) (.cons c args)
inductive ElabAs (G : Globals) : Locals → List Ty → SArgs → Core.Args → Prop
  | nil : ElabAs G Δ [] .nil .nil
  | cons : ElabE G Δ (some T) s c T → ElabAs G Δ Ts rest args →
      ElabAs G Δ (T :: Ts) (.cons s rest) (.cons c args)
inductive ElabB (G : Globals) : Locals → Option Ty → SBlock → Core.Expr → Ty → Prop
  | nil : ElabB G Δ expected .nil .unit .unit
  | tail : ElabE G Δ expected s c T → ElabB G Δ expected (.tail s) c T
  | stmt : ElabE G Δ none s c A → ElabB G Δ expected rest cr T →
      ElabB G Δ expected (.stmt true s rest) (.seq c cr) T
  /-- Only an `if` or a block may stand without `;`, and its type must be `()`. -/
  | stmtNoSemi : s.isBlockLike = true → ElabE G Δ (some .unit) s c .unit → ElabB G Δ expected rest cr T →
      ElabB G Δ expected (.stmt false s rest) (.seq c cr) T
  | letS : x ∉ notVariables → ElabE G Δ none s c A → ElabB G (Δ.push x A m) expected rest cr T →
      ElabB G Δ expected (.letS m x none s rest) (.letE Δ.length A c cr) T
  | letTy : x ∉ notVariables → resolveTy (G.structs.map (·.name)) ann = some A →
      ElabE G Δ (some A) s c A → ElabB G (Δ.push x A m) expected rest cr T →
      ElabB G Δ expected (.letS m x (some ann) s rest) (.letE Δ.length A c cr) T
end

/-! ## Programs -/

/-- The parameters as locals: the last one is innermost. -/
def paramLocals (ps : List (SParam × Ty)) : Locals :=
  ps.foldl (fun Δ (p, T) => Δ.push p.name T p.mutable) []

def selfLocals (sid : Nat) : Locals := [⟨"self", 0, .struct sid, true⟩]

inductive ElabFn (G : Globals) : SItem → Core.FnDef → Prop
  | mk : ps.mapM (fun p => resolveTy (G.structs.map (·.name)) p.ty) = some Ts →
      resolveTy (G.structs.map (·.name)) sret = some R →
      (∀ p ∈ ps, p.name ∉ notVariables) →
      ElabB G (paramLocals (ps.zip Ts)) (some R) body c R →
      ElabFn G (.fn name ps sret body) ⟨Ts, R, c⟩

/-- A struct with its `Drop` impl, if the program has one. -/
inductive ElabStruct (G : Globals) (prog : SProgram) : Nat → GStruct → Core.StructDef → Prop
  | plain {d : GStruct} : (∀ b, .dropImpl d.name b ∉ prog) →
      ElabStruct G prog sid d ⟨d.fields.map (·.2), none⟩
  | drop {d : GStruct} : .dropImpl d.name b ∈ prog →
      ElabB G (selfLocals sid) (some .unit) b c .unit →
      ElabStruct G prog sid d ⟨d.fields.map (·.2), some c⟩

/-- Two lists match element by element. -/
inductive Pairwise₂ (R : α → β → Prop) : List α → List β → Prop
  | nil : Pairwise₂ R [] []
  | cons : R a b → Pairwise₂ R as bs → Pairwise₂ R (a :: as) (b :: bs)

/-- Source program `prog` means Core program `P`. -/
structure ElabProg (prog : SProgram) (P : Core.Program) : Prop where
  globals : ∃ G, globals prog = some G ∧
    -- every struct, in order, with its `Drop` impl
    P.structs.length = G.structs.length ∧
    (∀ (i : Nat) (d : GStruct) (c : Core.StructDef),
      G.structs[i]? = some d → P.structs[i]? = some c → ElabStruct G prog i d c) ∧
    -- every function, in order
    Pairwise₂ (ElabFn G) (prog.filter (·.fnName?.isSome)) P.fns ∧
    -- there is a `fn main()` without parameters or result
    G.fn? "main" = some P.main ∧
    (∃ m, G.fns[P.main]? = some m ∧ m.params = [] ∧ m.ret = .unit)

end RustSpec.Surface
