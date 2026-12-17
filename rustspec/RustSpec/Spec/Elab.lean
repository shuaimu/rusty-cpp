import RustSpec.Spec.Surface
import RustSpec.Spec.Core
/-!
# From Surface to Core: which Core program does a source program mean?

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

`ElabE G K Δ expected s c T` reads: with globals `G` and local variables `Δ`, where the
context expects type `expected` (if it expects anything), source expression `s` means
Core expression `c`, of type `T`. `K` says whether `return`, `break` and `continue` are
allowed here.

Every expression has one type. Where Rust lets an expression that never finishes stand for
a value of another type, `fit` makes that explicit in Core.

**Inference rule:** information flows only left to right. A type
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

structure GEnum where
  name : String
  variants : List (String × List Ty)

structure GFn where
  name : String
  params : List Ty
  ret : Ty

structure Globals where
  structs : List GStruct
  enums : List GEnum
  fns : List GFn

def Globals.struct? (G : Globals) (s : String) : Option Nat := G.structs.findIdx? (·.name = s)
def Globals.fn? (G : Globals) (f : String) : Option Nat := G.fns.findIdx? (·.name = f)

/-- Names that cannot name a struct or enum, because they already name a type here. -/
def notTypeNames : List String :=
  ["Box", "Drop", "bool", "u8", "i32", "i64", "u64", "i8", "i16", "u16", "u32",
   "i128", "u128", "isize", "usize", "f32", "f64", "str", "char", "String", "Self", "self"]

/-- Names that cannot name a variable. In a pattern, `_` binds nothing (so
`let _ = e;` drops the value at once), and the others are the prelude's enum
variants, which a pattern would match instead of binding. -/
def notVariables : List String := ["self", "_", "Some", "None", "Ok", "Err"]

/-- The type a name stands for, given the names of the structs and enums. -/
def namedTy (structs enums : List String) (s : String) : Option Ty :=
  match structs.findIdx? (· = s) with
  | some i => some (.struct i)
  | none => (enums.findIdx? (· = s)).map .enum

def resolveTy (named : String → Option Ty) : STy → Option Ty
  | .int t => some (.int t) | .bool => some .bool | .unit => some .unit
  | .named s => named s
  | .box t => (resolveTy named t).map .box

def Globals.named (G : Globals) : String → Option Ty :=
  namedTy (G.structs.map (·.name)) (G.enums.map (·.name))

def SItem.structName? : SItem → Option String | .struct n _ => some n | _ => none
def SItem.enumName? : SItem → Option String | .enum n _ => some n | _ => none
def SItem.fnName? : SItem → Option String | .fn n _ _ _ => some n | _ => none
def SItem.dropName? : SItem → Option String | .dropImpl n _ => some n | _ => none

/-- A type may contain itself only through a `Box`; otherwise its values would be infinitely
large. `ends k T` says that going from `T` into the fields of structs and enums, but not
into boxes, always stops within `k` steps. With `n` structs and enums, more than `n` steps
mean going around a cycle. -/
def sized (structs enums : List (List Ty)) : Bool :=
  let rec ends : Nat → Ty → Bool
    | k + 1, .struct s => (structs[s]?.getD []).all (ends k)
    | k + 1, .enum e => (enums[e]?.getD []).all (ends k)
    | 0, .struct _ | 0, .enum _ => false
    | _, _ => true
  let n := structs.length + enums.length
  (structs ++ enums).all (·.all (ends n))

/-- Collect the declarations, and check what needs no function bodies: no name is
declared twice, every `Drop` impl belongs to a struct, every type exists, and no type
contains itself. (`filterMapM` goes through the items; `some none` means "not this kind of
item, skip it", and `none` rejects the program.) -/
def globals (prog : SProgram) : Option Globals := do
  let sn := prog.filterMap SItem.structName?
  let en := prog.filterMap SItem.enumName?
  let fnNames := prog.filterMap SItem.fnName?
  let drops := prog.filterMap SItem.dropName?
  guard ((sn ++ en).Nodup ∧ fnNames.Nodup ∧ drops.Nodup)
  guard (∀ s ∈ sn ++ en, s ∉ notTypeNames)
  guard (∀ d ∈ drops, d ∈ sn)
  let named := namedTy sn en
  let structs ← prog.filterMapM fun
    | .struct name fields => do
      guard (fields.map (·.1)).Nodup
      return some ⟨name, ← fields.mapM fun (f, t) => return (f, ← resolveTy named t)⟩
    | _ => some none
  let enums ← prog.filterMapM fun
    | .enum name vs => do
      guard (vs ≠ [] ∧ (vs.map (·.1)).Nodup)
      return some ⟨name, ← vs.mapM fun (v, ts) => return (v, ← ts.mapM (resolveTy named))⟩
    | _ => some none
  let fns ← prog.filterMapM fun
    | .fn name params ret _ => do
      guard (params.map (·.name)).Nodup
      return some ⟨name, ← params.mapM (resolveTy named ·.ty), ← resolveTy named ret⟩
    | _ => some none
  guard (sized (structs.map (·.fields.map (·.2))) (enums.map (·.variants.flatMap (·.2))))
  return ⟨structs, enums, fns⟩

/-! ## Locals -/

structure Local where
  name : String
  slot : Nat
  ty : Ty
  mutable : Bool

/-- Variables in scope, innermost first. The next free slot is the length, so a slot
is used again once its variable's scope has ended: in `let x = { let y = 1; y };` both
`x` and `y` get slot 0. `HasTy.letE` checks that this never clashes.

Some rules need a variable that the program does not mention. Its name is empty, which no
identifier is. -/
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

def litOk (t : IntTy) (neg : Bool) (n : Nat) : Bool :=
  t.inRange (litVal neg n) && (!neg || t.signed)

def expBox : Option Ty → Option Ty | some (.box T) => some T | _ => none

/-- Which early exits are allowed, as in `Core.Ctl` but without the `Inits`. Nothing is allowed in `{}`, which is used for operands,
arguments and field initializers: leaving one of those would have to drop the values that
are already computed. -/
structure Ctl where
  ret : Option Ty := none       -- the result type of the function
  loop : Bool := false          -- inside a loop?

/-- Use `c`, of type `T`, where type `A` is needed. -/
def fit (T A : Ty) (c : Core.Expr) : Option Core.Expr :=
  if T = A then some c else if T = .never then some (.coerce A c) else none

/-- The common type of two branches. A branch that never finishes does not count. -/
def join (T₁ T₂ : Ty) : Ty := if T₁ = .never then T₂ else T₁

/-- What to expect of the next branch: what the context expects, or if that is nothing,
the type of the branch before. -/
def nextExpected (expected : Option Ty) (T : Ty) : Option Ty :=
  match expected with
  | some A => some A
  | none => if T = .never then none else some T

/-- Code that is never reached, because the statement before it never finishes. (Any
expression of type `never` would do.) -/
def unreachable : Core.Expr := .loop false .unit

/-- Take the content out of `n` nested boxes. -/
def unboxes : Nat → Core.Expr → Core.Expr
  | 0, c => c
  | n + 1, c => .unbox (unboxes n c)

/-! ## Patterns -/

/-- What a `match` looks at: an enum in a place, or an integer. -/
inductive Scrut
  /-- `owned`: the value is in a hidden variable. In Rust it would be a temporary that
  lives until the end of the surrounding *statement*, or, for `match *x`, still be in the
  box. To make that unobservable, every arm
  has to take all fields that are not `Copy`.
  `movable`: the place is a whole variable, so an arm may take it apart. -/
  | enum (eid : Nat) (owned movable : Bool)
  | int (t : IntTy)

inductive CPat
  | wild
  | variant (k : Nat) (moves : Bool) (bs : Core.Binds)
  | int (i : Int)
deriving DecidableEq

/-- An arm after elaboration. -/
structure CArm where
  pat : CPat
  body : Core.Expr
  ty : Ty

/-- Declare the variables of a pattern, for fields `i`, `i + 1`, ... of types `Ts`. -/
def bindFields (Δ : Locals) : Nat → List SBind → List Ty → Option (Core.Binds × Locals)
  | _, [], [] => some ([], Δ)
  | i, ⟨_, none⟩ :: bs, _ :: Ts => bindFields Δ (i + 1) bs Ts
  | i, ⟨m, some x⟩ :: bs, T :: Ts =>
    if x ∈ notVariables then none
    else (bindFields (Δ.push x T m) (i + 1) bs Ts).map fun (r, Δ') => ((i, Δ.length) :: r, Δ')
  | _, _, _ => none

/-- Does the pattern bind a field that is not `Copy`? Then it moves. -/
def moves (Ts : List Ty) (bs : Core.Binds) : Bool :=
  bs.any fun (i, _) => (Ts[i]?.map Ty.isCopy) == some false
/-- Does it bind every field that is not `Copy`? -/
def takesAll (Ts : List Ty) (bs : Core.Binds) : Bool :=
  (List.range Ts.length).all fun i =>
    bs.any (·.1 == i) || (Ts[i]?.map Ty.isCopy) == some true

def CPat.isVariant (k : Nat) : CPat → Bool | .variant k' _ _ => k' == k | _ => false

/-- A pattern, and the variables in scope in its arm. `seen` are the patterns of the arms
before: none may repeat one of them, and nothing may follow `_`. -/
def elabPat (G : Globals) (Δ : Locals) (sc : Scrut) (seen : List CPat) (p : SPat) :
    Option (CPat × Locals) := do
  guard (.wild ∉ seen)
  match sc, p with
  | .enum eid owned movable, .variant e v bs => do
    guard (G.named e = some (.enum eid))
    let d ← G.enums[eid]?
    let k ← d.variants.findIdx? (·.1 = v)
    let (_, Ts) ← d.variants[k]?
    guard (¬ seen.any (·.isVariant k) ∧ (bs.filterMap (·.name)).Nodup)
    let (cbs, Δ') ← bindFields Δ 0 bs Ts
    guard (moves Ts cbs = true → movable = true ∧ takesAll Ts cbs = true)
    guard (owned = true → takesAll Ts cbs = true)
    return (.variant k (moves Ts cbs) cbs, Δ')
  | .enum eid owned _, .wild => do
    let d ← G.enums[eid]?
    guard (owned = true → ∀ k < d.variants.length, ¬ seen.any (·.isVariant k) →
      takesAll (d.variants[k]?.map (·.2) |>.getD []) [])
    return (.wild, Δ)
  | .int t, .int neg n => do
    guard (litOk t neg n = true ∧ .int (litVal neg n) ∉ seen)
    return (.int (litVal neg n), Δ)
  | .int _, .wild => return (.wild, Δ)
  | _, _ => none

/-- Some arm fits every value. For integers that takes a `_`. -/
def covers (G : Globals) (sc : Scrut) (arms : List CArm) : Bool :=
  arms.any (·.pat = .wild) || match sc with
    | .enum eid _ _ => match G.enums[eid]? with
      | some d => (List.range d.variants.length).all fun k => arms.any (·.pat.isVariant k)
      | none => false
    | .int _ => false

/-- The type of a whole `match`: that of the first arm whose type is not `never`, or `never`
if there is none. -/
def joinArms (arms : List CArm) : Ty := arms.foldr (fun a T => join a.ty T) .never

def enumArms (T : Ty) : List CArm → Option Core.Arms
  | [] => some .nil
  | ⟨.wild, c, A⟩ :: _ => (fit A T c).map .wild
  | ⟨.variant k mv bs, c, A⟩ :: rest => do
    return .cons k mv bs (← fit A T c) (← enumArms T rest)
  | ⟨.int _, _, _⟩ :: _ => none

/-- A `match` on an integer, held by variable `x`, is a chain of `if`s. -/
def intArms (x : Nat) (t : IntTy) (T : Ty) : List CArm → Option Core.Expr
  | ⟨.int i, c, A⟩ :: rest => do
    return .ite (.bin .eq (.copy ⟨x, []⟩) (.int t i)) (← fit A T c) (← intArms x t T rest)
  | ⟨.wild, c, A⟩ :: _ => fit A T c
  | _ => none

/-- `for x in a..b`. Two hidden variables come first, `n` with value `c₁` and `n + 1` with
value `c₂`: one is the counter `i`, the other the end `e`. Then `n + 2` is `x`. The counter
goes up before the body runs, so `continue` needs no special care. It cannot overflow,
since it is below the end. -/
def forLoop (n i e : Nat) (t : IntTy) (c₁ c₂ body : Core.Expr) : Core.Expr :=
  .letE n (.int t) c₁ <| .letE (n + 1) (.int t) c₂ <| .loop true <|
    .ite (.bin .lt (.copy ⟨i, []⟩) (.copy ⟨e, []⟩))
      (.letE (n + 2) (.int t) (.copy ⟨i, []⟩) <|
        .seq (.assign ⟨i, []⟩ (.bin .add (.copy ⟨i, []⟩) (.int t 1))) body)
      (.coerce .unit .brk)

/-- The variables in scope in the body of a `for`. -/
def Locals.pushFor (Δ : Locals) (x : SBind) (t : IntTy) : Locals :=
  ((Δ.push "" (.int t) false).push "" (.int t) false).push (x.name.getD "") (.int t) x.mutable

/-! ## The rules -/

mutual
inductive ElabE (G : Globals) : Ctl → Locals → Option Ty → SExpr → Core.Expr → Ty → Prop
  | int : litTy suf expected = t → litOk t neg n = true →
      ElabE G K Δ expected (.int neg n suf) (.int t (litVal neg n)) (.int t)
  | bool : ElabE G K Δ expected (.bool b) (.bool b) .bool
  | unit : ElabE G K Δ expected .unit .unit .unit
  | copy : ElabP G Δ sp v p T → T.isCopy = true → ElabE G K Δ expected (.place sp) (.copy p) T
  /-- We move whole variables only, not parts of them. -/
  | move : ElabP G Δ sp v ⟨x, []⟩ T → T.isCopy = false → v.name ≠ "self" →
      ElabE G K Δ expected (.place sp) (.move x) T
  /-- `*x` takes the content out of a box. This uses up the whole variable `x`. -/
  | unbox : ElabP G Δ sp v ⟨x, ps⟩ T → T.isCopy = false → v.name ≠ "self" → ps ≠ [] →
      (∀ pr ∈ ps, pr = .deref) →
      ElabE G K Δ expected (.place sp) (unboxes ps.length (.move x)) T
  | neg : ElabE G K Δ expected s c (.int t) → t.signed = true →
      ElabE G K Δ expected (.un .neg s) (.un .neg c) (.int t)
  | not : ElabE G K Δ (some .bool) s c .bool → ElabE G K Δ expected (.un .not s) (.un .not c) .bool
  | arith : op.isArith = true → ElabE G {} Δ expected a ca (.int t) →
      ElabE G {} Δ (some (.int t)) b cb (.int t) →
      ElabE G K Δ expected (.bin (.op op) a b) (.bin op ca cb) (.int t)
  | cmpInt : op.isArith = false → ElabE G {} Δ none a ca (.int t) →
      ElabE G {} Δ (some (.int t)) b cb (.int t) →
      ElabE G K Δ expected (.bin (.op op) a b) (.bin op ca cb) .bool
  | cmpBool : op = .eq ∨ op = .ne → ElabE G {} Δ none a ca .bool →
      ElabE G {} Δ (some .bool) b cb .bool →
      ElabE G K Δ expected (.bin (.op op) a b) (.bin op ca cb) .bool
  /-- `&&` and `||` evaluate their right side only if needed. -/
  | and : ElabE G K Δ (some .bool) a ca .bool → ElabE G K Δ (some .bool) b cb .bool →
      ElabE G K Δ expected (.bin .and a b) (.ite ca cb (.bool false)) .bool
  | or : ElabE G K Δ (some .bool) a ca .bool → ElabE G K Δ (some .bool) b cb .bool →
      ElabE G K Δ expected (.bin .or a b) (.ite ca (.bool true) cb) .bool
  | structLit {d : GStruct} : G.struct? s = some sid → G.structs[sid]? = some d →
      ElabFs G Δ d fields order args → order.Nodup → order.length = d.fields.length →
      ElabE G K Δ expected (.structLit s fields) (.mkStruct sid order args) (.struct sid)
  | variant {d : GEnum} : G.named e = some (.enum eid) → G.enums[eid]? = some d →
      d.variants.findIdx? (·.1 = v) = some k → d.variants[k]? = some (w, Ts) →
      ElabAs G Δ Ts args cargs →
      ElabE G K Δ expected (.variant e v args) (.mkEnum eid k cargs) (.enum eid)
  | boxNew : ElabE G K Δ (expBox expected) s c T →
      T ≠ .never → ElabE G K Δ expected (.boxNew s) (.boxNew c) (.box T)
  /-- A local variable named `f` hides the function. -/
  | call {d : GFn} : Δ.find f = none → G.fn? f = some i → G.fns[i]? = some d →
      ElabAs G Δ d.params args cargs →
      ElabE G K Δ expected (.call f args) (.call i cargs) d.ret
  /-- The `else` side expects what the whole `if` expects, or if that is nothing, the
  type of the first side. -/
  | ite : ElabE G K Δ (some .bool) c cc .bool → ElabB G K Δ false expected t ct T₁ →
      ElabB G K Δ false (nextExpected expected T₁) e ce T₂ →
      fit T₁ (join T₁ T₂) ct = some ct' → fit T₂ (join T₁ T₂) ce = some ce' →
      ElabE G K Δ expected (.ite c t e) (.ite cc ct' ce') (join T₁ T₂)
  | ifOnly : ElabE G K Δ (some .bool) c cc .bool → ElabB G K Δ false (some .unit) t ct T →
      fit T .unit ct = some ct' → ElabE G K Δ expected (.ifOnly c t) (.ite cc ct' .unit) .unit
  | block : ElabB G K Δ false expected b c T → ElabE G K Δ expected (.block b) c T
  | assign : ElabP G Δ sp v p T → v.mutable = true → ¬(v.name = "self" ∧ p.path = []) →
      ElabE G K Δ (some T) s c T' → fit T' T c = some c' →
      ElabE G K Δ expected (.assign sp s) (.assign p c') .unit
  /-- `p += e`, for integers: `e` runs first, and only then is `p` read. Its value waits in
  a hidden variable. -/
  | opAssign : ElabP G Δ sp v p (.int t) → v.mutable = true → op.isArith = true →
      ElabE G K Δ (some (.int t)) s c (.int t) →
      ElabE G K Δ expected (.opAssign op sp s)
        (.letE Δ.length (.int t) c (.assign p (.bin op (.copy p) (.copy ⟨Δ.length, []⟩)))) .unit
  | print : ElabE G K Δ none s c T → T = .bool ∨ (∃ t, T = .int t) →
      ElabE G K Δ expected (.print s) (.print c) .unit
  /-- `match` on an enum in a place. The place is only used up by an arm that moves. -/
  | matchPlace : ElabP G Δ sp v p (.enum eid) →
      ElabArms G K Δ expected (.enum eid false (p.path.isEmpty && v.name != "self")) [] arms cs →
      covers G (.enum eid false false) cs = true → enumArms (joinArms cs) cs = some ca →
      ElabE G K Δ expected (.matchE (.place sp) arms) (.matchE p ca) (joinArms cs)
  /-- `match *x` where some arm moves: the content is taken out of the box first.
  So `x` is used up in every arm, also in one that does not move. -/
  | matchUnbox : ElabP G Δ sp v p (.enum eid) → p.path ≠ [] →
      ElabE G K Δ none (.place sp) c (.enum eid) →
      ElabArms G K (Δ.push "" (.enum eid) false) expected (.enum eid true true) [] arms cs →
      (∃ a ∈ cs, ∃ k bs, a.pat = .variant k true bs) →
      covers G (.enum eid true true) cs = true → enumArms (joinArms cs) cs = some ca →
      ElabE G K Δ expected (.matchE (.place sp) arms)
        (.letE Δ.length (.enum eid) c (.matchE ⟨Δ.length, []⟩ ca)) (joinArms cs)
  /-- `match` on an enum that is not in a place, such as the result of a call. -/
  | matchValue : s.isPlace = false → ElabE G K Δ none s c (.enum eid) →
      ElabArms G K (Δ.push "" (.enum eid) false) expected (.enum eid true true) [] arms cs →
      covers G (.enum eid true true) cs = true → enumArms (joinArms cs) cs = some ca →
      ElabE G K Δ expected (.matchE s arms)
        (.letE Δ.length (.enum eid) c (.matchE ⟨Δ.length, []⟩ ca)) (joinArms cs)
  | matchInt : ElabE G K Δ none s c (.int t) →
      ElabArms G K (Δ.push "" (.int t) false) expected (.int t) [] arms cs →
      covers G (.int t) cs = true → intArms Δ.length t (joinArms cs) cs = some ca →
      ElabE G K Δ expected (.matchE s arms) (.letE Δ.length (.int t) c ca) (joinArms cs)
  /-- A `loop` without a `break` of its own never finishes. -/
  | loop : ElabB G { K with loop := true } Δ false (some .unit) b c T → fit T .unit c = some c' →
      ElabE G K Δ expected (.loop b) (.loop b.breaks c') (if b.breaks then .unit else .never)
  /-- The condition of a `while` may not contain a `break` or `continue`, but a `return`. -/
  | whileE : ElabE G { K with loop := false } Δ (some .bool) c cc .bool →
      ElabB G { K with loop := true } Δ false (some .unit) b cb T → fit T .unit cb = some cb' →
      ElabE G K Δ expected (.whileE c b) (.loop true (.ite cc cb' (.coerce .unit .brk))) .unit
  /-- Here alone a type may come from the right: in `0..n`, the `0` has the type of `n`. So
  `n` is elaborated first. It also runs first, which makes no difference for a literal. The end is
  therefore in variable `Δ.length`, and the counter in the one after it. -/
  | forLit : a.isBareInt = true → ElabE G {} Δ none b cb (.int t) →
      ElabE G {} (Δ.push "" (.int t) false) (some (.int t)) a ca (.int t) → (∀ y, x.name = some y → y ∉ notVariables) →
      ElabB G { K with loop := true } (Δ.pushFor x t) false (some .unit) body c T →
      fit T .unit c = some c' →
      ElabE G K Δ expected (.forE x a b body) (forLoop Δ.length (Δ.length + 1) Δ.length t cb ca c') .unit
  | forE : a.isBareInt = false → ElabE G {} Δ none a ca (.int t) →
      ElabE G {} (Δ.push "" (.int t) false) (some (.int t)) b cb (.int t) →
      (∀ y, x.name = some y → y ∉ notVariables) →
      ElabB G { K with loop := true } (Δ.pushFor x t) false (some .unit) body c T →
      fit T .unit c = some c' →
      ElabE G K Δ expected (.forE x a b body) (forLoop Δ.length Δ.length (Δ.length + 1) t ca cb c') .unit
  | brk : K.loop = true → ElabE G K Δ expected .brk .brk .never
  | cont : K.loop = true → ElabE G K Δ expected .cont .cont .never
  | ret : K.ret = some R → ElabE G K Δ (some R) s c T → fit T R c = some c' →
      ElabE G K Δ expected (.ret s) (.ret c') .never
  | retUnit : K.ret = some .unit → ElabE G K Δ expected .retUnit (.ret .unit) .never
/-- Field initializers, in the order written; `order` gives their indices. -/
inductive ElabFs (G : Globals) : Locals → GStruct → SFields → List Nat → Core.Args → Prop
  | nil : ElabFs G Δ d .nil [] .nil
  | cons {d : GStruct} : d.fields.findIdx? (·.1 = f) = some i → d.fields[i]? = some (g, T) →
      ElabE G {} Δ (some T) s c T → ElabFs G Δ d rest order args →
      ElabFs G Δ d (.cons f s rest) (i :: order) (.cons c args)
inductive ElabAs (G : Globals) : Locals → List Ty → SArgs → Core.Args → Prop
  | nil : ElabAs G Δ [] .nil .nil
  | cons : ElabE G {} Δ (some T) s c T → ElabAs G Δ Ts rest args →
      ElabAs G Δ (T :: Ts) (.cons s rest) (.cons c args)
/-- The arms of a `match`, after the patterns `seen`. -/
inductive ElabArms (G : Globals) :
    Ctl → Locals → Option Ty → Scrut → List CPat → SArms → List CArm → Prop
  | nil : ElabArms G K Δ expected sc seen .nil []
  | cons : elabPat G Δ sc seen p = some (cp, Δ') → ElabE G K Δ' expected s c T →
      ElabArms G K Δ (nextExpected expected T) sc (cp :: seen) rest cs →
      ElabArms G K Δ expected sc seen (.cons p s rest) (⟨cp, c, T⟩ :: cs)
/-- A block. `dead` says that a statement before this point never finishes. A block without
a value then has type `never` instead of `()`. -/
inductive ElabB (G : Globals) : Ctl → Locals → Bool → Option Ty → SBlock → Core.Expr → Ty → Prop
  | nil : ElabB G K Δ false expected .nil .unit .unit
  | nilDead : ElabB G K Δ true expected .nil unreachable .never
  /-- The type of the last expression counts also after a statement that never finishes:
  `{ return; 5 }` has type `i32`. -/
  | tail : ElabE G K Δ expected s c T → ElabB G K Δ dead expected (.tail s) c T
  | stmt : ElabE G K Δ none s c A → ElabB G K Δ (dead || A = .never) expected rest cr T →
      ElabB G K Δ dead expected (.stmt true s rest) (.seq c cr) T
  /-- Only an `if`, a `match`, a loop or a block may stand without `;`, and it must give
  `()` or never finish. (At the end of a block it is not a statement but the value.) -/
  | stmtNoSemi : s.isBlockLike = true → rest.isNil = false →
      ElabE G K Δ (some .unit) s c A → A = .unit ∨ A = .never →
      ElabB G K Δ (dead || A = .never) expected rest cr T →
      ElabB G K Δ dead expected (.stmt false s rest) (.seq c cr) T
  | letS : x ∉ notVariables → ElabE G K Δ none s c A → A ≠ .never →
      ElabB G K (Δ.push x A m) dead expected rest cr T →
      ElabB G K Δ dead expected (.letS m x none s rest) (.letE Δ.length A c cr) T
  | letTy : x ∉ notVariables → resolveTy G.named ann = some A →
      ElabE G K Δ (some A) s c A' → fit A' A c = some c' →
      ElabB G K (Δ.push x A m) (dead || A' = .never) expected rest cr T →
      ElabB G K Δ dead expected (.letS m x (some ann) s rest) (.letE Δ.length A c' cr) T
end

/-! ## Programs -/

/-- The parameters as locals: the last one is innermost. -/
def paramLocals (ps : List (SParam × Ty)) : Locals :=
  ps.foldl (fun Δ (p, T) => Δ.push p.name T p.mutable) []

def selfLocals (sid : Nat) : Locals := [⟨"self", 0, .struct sid, true⟩]

inductive ElabFn (G : Globals) : SItem → Core.FnDef → Prop
  | mk : ps.mapM (fun p => resolveTy G.named p.ty) = some Ts →
      resolveTy G.named sret = some R →
      (∀ p ∈ ps, p.name ∉ notVariables) →
      ElabB G { ret := some R } (paramLocals (ps.zip Ts)) false (some R) body c T →
      fit T R c = some c' →
      ElabFn G (.fn name ps sret body) ⟨Ts, R, c'⟩

/-- A struct with its `Drop` impl, if the program has one. -/
inductive ElabStruct (G : Globals) (prog : SProgram) : Nat → GStruct → Core.StructDef → Prop
  | plain {d : GStruct} : (∀ b, .dropImpl d.name b ∉ prog) →
      ElabStruct G prog sid d ⟨d.fields.map (·.2), none⟩
  | drop {d : GStruct} : .dropImpl d.name b ∈ prog →
      ElabB G { ret := some .unit } (selfLocals sid) false (some .unit) b c T →
      fit T .unit c = some c' →
      ElabStruct G prog sid d ⟨d.fields.map (·.2), some c'⟩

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
    P.enums = G.enums.map (·.variants.map (·.2)) ∧
    -- every function, in order
    Pairwise₂ (ElabFn G) (prog.filter (·.fnName?.isSome)) P.fns ∧
    -- there is a `fn main()` without parameters or result
    G.fn? "main" = some P.main ∧
    (∃ m, G.fns[P.main]? = some m ∧ m.params = [] ∧ m.ret = .unit)

end RustSpec.Surface
