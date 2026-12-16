import RustSpec.Proofs.SafetyFuel
/-!
# A well-typed Core program never gets stuck

* `ValTy P v T`: value `v` has type `T` (a `hole` never has a type).
* `Inv P Γ I ρ`: the frame `ρ` agrees with the typing context: a slot is
  `absent` exactly when `Γ` does not know it; a slot with `I x` is `live` with a
  typed value; any other known slot is `moved` or `live` with a typed value.
* `HSafe P H`: calls with typed arguments and drops of typed values never get
  stuck, and calls give typed results.

`eval_safe` shows that with safe handlers, `eval` never gets stuck and keeps the
invariant; `handlers_safe` shows by induction on fuel that `handlers P n` is safe.
-/
namespace RustSpec.SafetyProof
open RustSpec RustSpec.Core

variable {α β σ : Type} {P : Program}

/-! ## Typed values -/

inductive ValTy (P : Program) : Val → Ty → Prop
  | int : ValTy P (.int t i) (.int t)
  | bool : ValTy P (.bool b) .bool
  | unit : ValTy P .unit .unit
  | struct {d : StructDef} : P.structs[sid]? = some d → fs.length = d.fields.length →
      (∀ (i : Nat) (v : Val) (T : Ty), fs[i]? = some v → d.fields[i]? = some T → ValTy P v T) →
      ValTy P (.struct sid fs) (.struct sid)
  | box : ValTy P v T → ValTy P (.box v) (.box T)

def ValTys (P : Program) (vs : List Val) (Ts : List Ty) : Prop :=
  vs.length = Ts.length ∧
    ∀ (i : Nat) (v : Val) (T : Ty), vs[i]? = some v → Ts[i]? = some T → ValTy P v T

theorem ValTys.nil : ValTys P [] [] := ⟨rfl, fun _ _ _ h => by simp at h⟩

theorem ValTys.cons (hv : ValTy P v T) (hs : ValTys P vs Ts) : ValTys P (v :: vs) (T :: Ts) := by
  refine ⟨by simp [hs.1], fun i w U h1 h2 => ?_⟩
  cases i with
  | zero => simp at h1 h2; subst h1; subst h2; exact hv
  | succ i => simp at h1 h2; exact hs.2 i w U h1 h2

theorem ValTys.get {i : Nat} (h : ValTys P vs Ts) (hv : vs[i]? = some v) :
    ∃ T, Ts[i]? = some T ∧ ValTy P v T := by
  have hi : i < Ts.length := by
    rw [← h.1]; exact (List.getElem?_eq_some_iff.1 hv).1
  exact ⟨Ts[i], List.getElem?_eq_getElem hi, h.2 i v _ hv (List.getElem?_eq_getElem hi)⟩

theorem ValTys.set {i : Nat} (h : ValTys P vs Ts) (hT : Ts[i]? = some T) (hw : ValTy P w T) :
    ValTys P (vs.set i w) Ts := by
  refine ⟨by simp [h.1], fun j u U hu hU => ?_⟩
  rw [List.getElem?_set] at hu
  by_cases hij : i = j
  · subst hij
    simp only [ite_true] at hu
    split at hu
    · cases hu; rw [hT] at hU; cases hU; exact hw
    · cases hu
  · simp only [hij, ite_false] at hu; exact h.2 j u U hu hU

theorem ValTy.struct' {d : StructDef} (hd : P.structs[sid]? = some d) (h : ValTys P fs d.fields) :
    ValTy P (.struct sid fs) (.struct sid) := .struct hd h.1 h.2

theorem ValTy.struct_inv (h : ValTy P (.struct sid fs) T) :
    T = .struct sid ∧ ∃ d, P.structs[sid]? = some d ∧ ValTys P fs d.fields := by
  cases h with
  | struct hd hl hf => exact ⟨rfl, _, hd, hl, hf⟩

theorem ValTy.not_hole : ¬ ValTy P .hole T := by intro h; cases h

theorem ValTy.isCopy (h : ValTy P v T) (hc : T.isCopy = true) : v.isCopy = true := by
  cases h <;> first | rfl | simp [Ty.isCopy] at hc

theorem ValTy.int_inv (h : ValTy P v (.int t)) : ∃ i, v = .int t i := by
  cases h; exact ⟨_, rfl⟩

theorem ValTy.bool_inv (h : ValTy P v .bool) : ∃ b, v = .bool b := by
  cases h; exact ⟨_, rfl⟩

/-! ## Reading and writing along a typed path -/

theorem read_typed (hp : PathTy P R ps T) :
    ∀ {v}, ValTy P v R → ∃ w, v.read ps = some w ∧ ValTy P w T := by
  induction hp with
  | nil => intro v hv; exact ⟨v, by simp [Val.read], hv⟩
  | @field sid i F ps T d hd hF _ ih =>
    intro v hv
    cases hv with
    | struct hd' hlen hfs =>
      rw [hd] at hd'; cases hd'
      obtain ⟨u, hu⟩ : ∃ u, _ = some u := ⟨_, List.getElem?_eq_getElem
        (by rw [hlen]; exact (List.getElem?_eq_some_iff.1 hF).1)⟩
      obtain ⟨w, hw, hwT⟩ := ih (hfs i u F hu hF)
      exact ⟨w, by simp [Val.read, hu, hw], hwT⟩
  | deref _ ih =>
    intro v hv
    cases hv with
    | box hv => obtain ⟨w, hw, hwT⟩ := ih hv; exact ⟨w, by simp [Val.read, hw], hwT⟩

theorem write_typed (hp : PathTy P R ps T) (hw : ValTy P w T) :
    ∀ {v}, ValTy P v R → ∃ new, v.write ps w = some new ∧ ValTy P new R := by
  induction hp with
  | nil => intro v _; exact ⟨w, by simp [Val.write], hw⟩
  | @field sid i F ps T d hd hF _ ih =>
    intro v hv
    cases hv with
    | @struct _ fs d' hd' hlen hfs =>
      rw [hd] at hd'; cases hd'
      obtain ⟨u, hu⟩ : ∃ u, fs[i]? = some u := ⟨_, List.getElem?_eq_getElem
        (by rw [hlen]; exact (List.getElem?_eq_some_iff.1 hF).1)⟩
      obtain ⟨u', hu', hu'T⟩ := ih hw (hfs i u F hu hF)
      exact ⟨.struct sid (fs.set i u'), by simp [Val.write, hu, hu'],
        ValTy.struct' hd (ValTys.set ⟨hlen, hfs⟩ hF hu'T)⟩
  | deref _ ih =>
    intro v hv
    cases hv with
    | box hv =>
      obtain ⟨u, hu, huT⟩ := ih hw hv
      exact ⟨.box u, by simp [Val.write, hu], .box huT⟩

/-! ## Triples over the monad -/

/-- A result that is not `stuck`, and satisfies `Q` if it is `ok`. -/
def Good (Q : α → σ → Prop) : Res (α × σ) → Prop
  | .ok p _ => Q p.1 p.2
  | .stuck => False
  | _ => True

def GoodV (Q : α → Prop) : Res α → Prop
  | .ok a _ => Q a
  | .stuck => False
  | _ => True

def Triple (pre : σ → Prop) (m : M σ α) (Q : α → σ → Prop) : Prop :=
  ∀ s tr, pre s → Good Q (m s tr)

theorem Good.ok (h : Q a s) : Good Q (.ok (a, s) tr) := h
theorem Good.panic : Good Q (.panic tr : Res (α × σ)) := trivial
theorem Good.timeout : Good Q (.timeout tr : Res (α × σ)) := trivial

theorem Triple.bind {m : M σ α} {f : α → M σ β} (hm : Triple pre m Q)
    (hf : ∀ a, Triple (Q a) (f a) R) : Triple pre (m >>= f) R := by
  intro s tr hs
  have h := hm s tr hs
  rw [bind_apply]
  revert h
  cases m s tr with
  | ok p tr' => obtain ⟨a, s'⟩ := p; exact hf a s' tr'
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => intro h; exact h

theorem Triple.pure (h : ∀ s, pre s → Q a s) : Triple pre (Pure.pure a : M σ α) Q :=
  fun s _ hs => h s hs

theorem Triple.weaken (hm : Triple pre m Q) (hpre : ∀ s, pre' s → pre s)
    (hQ : ∀ a s, Q a s → Q' a s) : Triple pre' m Q' := by
  intro s tr hs
  have h := hm s tr (hpre s hs)
  revert h
  cases m s tr with
  | ok p tr' => exact hQ p.1 p.2
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => intro h; exact h

theorem Triple.lift {f : Trace → Res α} (h : ∀ tr, GoodV Q (f tr)) :
    Triple pre (M.lift f : M σ α) (fun a s => Q a ∧ pre s) := by
  intro s tr hs
  rw [lift_apply]
  have := h tr
  revert this
  cases f tr with
  | ok a tr' => exact fun h => ⟨h, hs⟩
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => intro h; exact h

theorem Triple.frame (hm : Triple pre m Q) :
    Triple (fun s => c ∧ pre s) m (fun a s => c ∧ Q a s) := by
  intro s tr ⟨hc, hs⟩
  have h := hm s tr hs
  revert h
  cases m s tr with
  | ok p tr' => exact fun h => ⟨hc, h⟩
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => intro h; exact h

theorem Triple.panic : Triple pre (M.panic : M σ α) Q := fun _ _ _ => trivial

/-- A pure fact in the precondition. -/
theorem Triple.intro (h : c → Triple pre m Q) : Triple (fun s => c ∧ pre s) m Q :=
  fun s tr ⟨hc, hs⟩ => h hc s tr hs

/-! ## The handlers -/

structure HSafe (P : Program) (H : Handlers) : Prop where
  call : ∀ f d vs tr, P.fns[f]? = some d → ValTys P vs d.params →
    GoodV (fun v => ValTy P v d.ret) (H.call f vs tr)
  drop : ∀ v T tr, ValTy P v T → GoodV (fun _ => True) (H.drop v tr)

theorem drop_safe (hH : HSafe P H) (hv : ValTy P v T) :
    Triple pre (M.lift (H.drop v) : M σ Unit) (fun _ s => pre s) :=
  (Triple.lift (Q := fun _ => True) fun tr => hH.drop v T tr hv).weaken
    (fun _ h => h) fun _ _ h => h.2

/-! ## The invariant between typing context and frame -/

structure Inv (P : Program) (Γ : Ctx) (I : Inits) (ρ : Env) : Prop where
  absent : ∀ x, Γ x = none → ρ x = .absent
  typed : ∀ x T, Γ x = some T →
    (∃ v, ρ x = .live v ∧ ValTy P v T) ∨ (I x = false ∧ ρ x = .moved)

theorem Inv.live (h : Inv P Γ I ρ) (hΓ : Γ x = some T) (hI : I x = true) :
    ∃ v, ρ x = .live v ∧ ValTy P v T := by
  rcases h.typed x T hΓ with h | ⟨h, _⟩
  · exact h
  · rw [hI] at h; cases h

theorem Inv.weaken (h : Inv P Γ I ρ) (hJ : ∀ x, J x = true → I x = true) : Inv P Γ J ρ := by
  refine ⟨h.absent, fun x T hΓ => ?_⟩
  rcases h.typed x T hΓ with h | ⟨h1, h2⟩
  · exact Or.inl h
  · refine Or.inr ⟨?_, h2⟩
    cases e : J x
    · rfl
    · rw [hJ x e] at h1; cases h1

theorem Inv.setLive (h : Inv P Γ I ρ) (hΓ : Γ x = some T) (hv : ValTy P v T) :
    Inv P Γ (I.set x b) (ρ.set x (.live v)) := by
  constructor
  · intro y hy
    simp only [Env.set]
    split
    · subst y; rw [hΓ] at hy; cases hy
    · exact h.absent y hy
  · intro y U hy
    simp only [Env.set, Inits.set]
    split
    · subst y; rw [hΓ] at hy; cases hy; exact Or.inl ⟨v, rfl, hv⟩
    · exact h.typed y U hy

theorem Inv.setLive' (h : Inv P Γ I ρ) (hΓ : Γ x = some T) (hv : ValTy P v T) :
    Inv P Γ I (ρ.set x (.live v)) := by
  have := h.setLive (b := I x) hΓ hv
  have e : I.set x (I x) = I := by funext y; simp only [Inits.set]; split <;> simp_all
  rw [e] at this; exact this

theorem Inv.setMoved (h : Inv P Γ I ρ) (hΓ : Γ x = some T) :
    Inv P Γ (I.set x false) (ρ.set x .moved) := by
  constructor
  · intro y hy
    simp only [Env.set]
    split
    · subst y; rw [hΓ] at hy; cases hy
    · exact h.absent y hy
  · intro y U hy
    simp only [Env.set, Inits.set]
    split
    · exact Or.inr ⟨rfl, rfl⟩
    · exact h.typed y U hy

theorem Inv.declare (h : Inv P Γ I ρ) (_hΓ : Γ x = none) (hv : ValTy P v T) :
    Inv P (Γ.set x T) (I.set x b) (ρ.set x (.live v)) := by
  constructor
  · intro y hy
    simp only [Env.set]
    simp only [Ctx.set] at hy
    split at hy
    · cases hy
    · rw [ite_eq_right ‹¬y = x›]; exact h.absent y hy
  · intro y U hy
    simp only [Env.set, Inits.set]
    simp only [Ctx.set] at hy
    split at hy
    · cases hy; rw [ite_eq_left ‹y = x›]; exact Or.inl ⟨v, rfl, hv⟩
    · rw [ite_eq_right ‹¬y = x›, ite_eq_right ‹¬y = x›]; exact h.typed y U hy

theorem Inv.endScope (h : Inv P (Γ.set x T) J ρ) (hΓ : Γ x = none) :
    Inv P Γ (J.set x false) (ρ.set x .absent) := by
  constructor
  · intro y hy
    simp only [Env.set]
    split
    · rfl
    · have := h.absent y (by simp only [Ctx.set]; rw [ite_eq_right ‹¬y = x›]; exact hy)
      exact this
  · intro y U hy
    simp only [Env.set, Inits.set]
    split
    · subst y; rw [hΓ] at hy; cases hy
    · exact h.typed y U (by simp only [Ctx.set]; rw [ite_eq_right ‹¬y = x›]; exact hy)

theorem Inv.both_left (h : Inv P Γ I ρ) : Inv P Γ (Inits.both I J) ρ :=
  h.weaken fun x hx => by simp only [Inits.both, Bool.and_eq_true] at hx; exact hx.1

theorem Inv.both_right (h : Inv P Γ J ρ) : Inv P Γ (Inits.both I J) ρ :=
  h.weaken fun x hx => by simp only [Inits.both, Bool.and_eq_true] at hx; exact hx.2

/-! ## The primitives -/

theorem good_lift {f : Trace → Res α} (h : GoodV R (f tr)) (hq : ∀ a, R a → Q a s) :
    Good Q ((M.lift f : M σ α) s tr) := by
  rw [lift_apply]
  revert h
  cases f tr with
  | ok a tr' => exact hq a
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => intro h; exact h

theorem good_lift_bind {f : Trace → Res α} {k : α → M σ β} (h : GoodV R (f tr))
    (hk : ∀ a tr', R a → Good Q (k a s tr')) : Good Q ((M.lift f >>= k) s tr) := by
  rw [bind_apply, lift_apply]
  revert h
  cases f tr with
  | ok a tr' => exact hk a tr'
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => intro h; exact h

theorem readCopy_safe (hΓ : Γ p.slot = some R) (hI : I p.slot = true)
    (hp : PathTy P R p.path T) (hc : T.isCopy = true) :
    Triple (Inv P Γ I) (readCopy p) (fun v ρ => ValTy P v T ∧ Inv P Γ I ρ) := by
  intro ρ tr hinv
  obtain ⟨v, hv, hvT⟩ := hinv.live hΓ hI
  obtain ⟨w, hw, hwT⟩ := read_typed hp hvT
  simp only [readCopy, bind_apply, get_apply, hv, hw, hwT.isCopy hc, ite_true]
  exact Good.ok ⟨hwT, hinv⟩

theorem takeSlot_safe (hΓ : Γ x = some T) (hI : I x = true) :
    Triple (Inv P Γ I) (takeSlot x) (fun v ρ => ValTy P v T ∧ Inv P Γ (I.set x false) ρ) := by
  intro ρ tr hinv
  obtain ⟨v, hv, hvT⟩ := hinv.live hΓ hI
  simp only [takeSlot, bind_apply, get_apply, hv, put_apply, pure_apply]
  exact Good.ok ⟨hvT, hinv.setMoved hΓ⟩

theorem declare_safe (hΓ : Γ x = none) :
    Triple (fun ρ => ValTy P v T ∧ Inv P Γ I ρ) (declare x v)
      (fun _ ρ => Inv P (Γ.set x T) (I.set x true) ρ) := by
  intro ρ tr ⟨hvT, hinv⟩
  simp only [declare, bind_apply, get_apply, hinv.absent x hΓ, put_apply]
  exact Good.ok (hinv.declare hΓ hvT)

theorem endScope_safe (hH : HSafe P H) (hΓ : Γ x = none) :
    Triple (Inv P (Γ.set x T) J) (endScope H x) (fun _ ρ => Inv P Γ (J.set x false) ρ) := by
  intro ρ tr hinv
  rcases hinv.typed x T (by simp [Ctx.set]) with ⟨v, hv, hvT⟩ | ⟨_, hm⟩
  · simp only [endScope, bind_apply, get_apply, hv, put_apply]
    exact good_lift (hH.drop v T tr hvT) fun _ _ => hinv.endScope hΓ
  · simp only [endScope, bind_apply, get_apply, hm, put_apply]
    exact Good.ok (hinv.endScope hΓ)

theorem assignVar_safe (hH : HSafe P H) (hΓ : Γ x = some T) :
    Triple (fun ρ => ValTy P v T ∧ Inv P Γ I ρ) (assignTo H ⟨x, []⟩ v)
      (fun _ ρ => Inv P Γ (I.set x true) ρ) := by
  intro ρ tr ⟨hvT, hinv⟩
  rcases hinv.typed x T hΓ with ⟨old, hold, holdT⟩ | ⟨_, hm⟩
  · simp only [assignTo, bind_apply, get_apply, hold, Val.read]
    exact good_lift_bind (hH.drop old T tr holdT) fun _ _ _ => by
      simp only [Val.write, bind_apply, get_apply, put_apply]
      exact Good.ok (hinv.setLive hΓ hvT)
  · simp only [assignTo, bind_apply, get_apply, hm, put_apply]
    exact Good.ok (hinv.setLive hΓ hvT)

theorem assignPath_safe (hH : HSafe P H) (hΓ : Γ x = some R) (hp : PathTy P R ps T)
    (hI : I x = true) :
    Triple (fun ρ => ValTy P v T ∧ Inv P Γ I ρ) (assignTo H ⟨x, ps⟩ v)
      (fun _ ρ => Inv P Γ I ρ) := by
  intro ρ tr ⟨hvT, hinv⟩
  obtain ⟨old, hold, holdT⟩ := hinv.live hΓ hI
  obtain ⟨w, hw, hwT⟩ := read_typed hp holdT
  obtain ⟨new, hnew, hnewT⟩ := write_typed hp hvT holdT
  simp only [assignTo, bind_apply, get_apply, hold, hw]
  exact good_lift_bind (hH.drop w T tr hwT) fun _ _ _ => by
    simp only [hnew, bind_apply, get_apply, put_apply]
    exact Good.ok (hinv.setLive' hΓ hnewT)

theorem checked_safe : Triple pre (checked t i : M σ Val) (fun r s => ValTy P r (.int t) ∧ pre s) := by
  intro s tr hs
  unfold checked
  split
  · exact Good.ok ⟨.int, hs⟩
  · trivial

theorem evalInt_safe (hb : BinTy op (.int t) R) :
    Triple pre (evalInt op t a b : M σ Val) (fun r s => ValTy P r R ∧ pre s) := by
  cases hb with
  | arith h =>
    cases op <;> simp only [BinOp.isArith] at h <;> (try cases h) <;> simp only [evalInt]
    · exact checked_safe
    · exact checked_safe
    · exact checked_safe
    · split
      · exact Triple.panic
      · exact checked_safe
    · split
      · exact Triple.panic
      · split
        · exact checked_safe
        · exact Triple.panic
  | cmpInt h =>
    cases op <;> simp only [BinOp.isArith] at h <;> (try cases h) <;> simp only [evalInt] <;>
      exact Triple.pure fun s hs => ⟨.bool, hs⟩

theorem evalBin_safe (hb : BinTy op A R) (hv : ValTy P v A) (hw : ValTy P w A) :
    Triple pre (evalBin op v w : M σ Val) (fun r s => ValTy P r R ∧ pre s) := by
  cases hb with
  | arith h =>
    obtain ⟨a, rfl⟩ := hv.int_inv
    obtain ⟨b, rfl⟩ := hw.int_inv
    simp only [evalBin, ite_true]
    exact evalInt_safe (.arith h)
  | cmpInt h =>
    obtain ⟨a, rfl⟩ := hv.int_inv
    obtain ⟨b, rfl⟩ := hw.int_inv
    simp only [evalBin, ite_true]
    exact evalInt_safe (.cmpInt h)
  | eqBool =>
    obtain ⟨a, rfl⟩ := hv.bool_inv
    obtain ⟨b, rfl⟩ := hw.bool_inv
    exact Triple.pure fun s hs => ⟨.bool, hs⟩
  | neBool =>
    obtain ⟨a, rfl⟩ := hv.bool_inv
    obtain ⟨b, rfl⟩ := hw.bool_inv
    exact Triple.pure fun s hs => ⟨.bool, hs⟩

theorem evalUn_neg_safe (hv : ValTy P v (.int t)) (hs : t.signed = true) :
    Triple pre (evalUn .neg v : M σ Val) (fun r s => ValTy P r (.int t) ∧ pre s) := by
  obtain ⟨i, rfl⟩ := hv.int_inv
  simp only [evalUn, hs, ite_true]
  exact checked_safe

theorem evalUn_not_safe (hv : ValTy P v .bool) :
    Triple pre (evalUn .not v : M σ Val) (fun r s => ValTy P r .bool ∧ pre s) := by
  obtain ⟨b, rfl⟩ := hv.bool_inv
  exact Triple.pure fun s hs => ⟨.bool, hs⟩

theorem printVal_safe (hT : T = .bool ∨ ∃ t, T = .int t) (hv : ValTy P v T) :
    Triple pre (printVal v : M σ Unit) (fun _ s => pre s) := by
  rcases hT with rfl | ⟨t, rfl⟩
  · obtain ⟨b, rfl⟩ := hv.bool_inv
    exact fun s tr hs => Good.ok hs
  · obtain ⟨i, rfl⟩ := hv.int_inv
    exact fun s tr hs => Good.ok hs


/-! ## Building a struct: `order` lists every field exactly once -/

theorem nodup_length_le : ∀ (l s : List Nat), l.Nodup → (∀ x ∈ l, x ∈ s) → l.length ≤ s.length
  | [], _, _, _ => Nat.zero_le _
  | a :: l, s, hnd, hsub => by
    rw [List.nodup_cons] at hnd
    have ha : a ∈ s := hsub a (by simp)
    have ih := nodup_length_le l (s.erase a) hnd.2 fun x hx => by
      have hxa : x ≠ a := fun e => hnd.1 (e ▸ hx)
      exact (List.mem_erase_of_ne hxa).2 (hsub x (by simp [hx]))
    rw [List.length_erase_of_mem ha] at ih
    have := List.length_pos_of_mem ha
    simp only [List.length_cons]
    omega

/-- A duplicate-free list of `n` numbers below `n` contains every number below `n`. -/
theorem mem_of_nodup {l : List Nat} {n i : Nat} (hnd : l.Nodup) (hlt : ∀ x ∈ l, x < n)
    (hlen : l.length = n) (hi : i < n) : i ∈ l := by
  apply Classical.byContradiction
  intro hni
  have := nodup_length_le l ((List.range n).erase i) hnd fun x hx => by
    have hxi : x ≠ i := fun e => hni (e ▸ hx)
    exact (List.mem_erase_of_ne hxi).2 (List.mem_range.2 (hlt x hx))
  rw [List.length_erase_of_mem (List.mem_range.2 hi), List.length_range] at this
  omega

theorem mapM_some {f : α → Option β} : ∀ {l : List α} {l' : List β}, l.mapM f = some l' →
    l'.length = l.length ∧ ∀ k : Nat, l'[k]? = (l[k]?).bind f
  | [], l', h => by
    simp only [List.mapM_nil] at h; cases h; exact ⟨rfl, fun k => by simp⟩
  | a :: l, l', h => by
    simp only [List.mapM_cons] at h
    cases hfa : f a with
    | none => rw [hfa] at h; cases h
    | some b =>
      rw [hfa] at h
      cases hl : l.mapM f with
      | none => rw [hl] at h; cases h
      | some bs =>
        rw [hl] at h
        cases h
        obtain ⟨h1, h2⟩ := mapM_some hl
        refine ⟨by simp [h1], fun k => ?_⟩
        cases k with
        | zero => simp [hfa]
        | succ k => simp [h2 k]

theorem mapM_isSome {f : α → Option β} : ∀ {l : List α}, (∀ a ∈ l, (f a).isSome) →
    ∃ l', l.mapM f = some l'
  | [], _ => ⟨[], by simp⟩
  | a :: l, h => by
    obtain ⟨b, hb⟩ := Option.isSome_iff_exists.1 (h a (by simp))
    obtain ⟨bs, hbs⟩ := mapM_isSome (l := l) fun x hx => h x (by simp [hx])
    exact ⟨b :: bs, by simp [List.mapM_cons, hb, hbs]⟩

theorem buildStruct_safe {d : StructDef} {order : List Nat} {vs : List Val} {Ts : List Ty}
    (hd : P.structs[sid]? = some d) (hnd : order.Nodup)
    (hlen : order.length = d.fields.length) (hmap : order.mapM (d.fields[·]?) = some Ts)
    (hvs : ValTys P vs Ts) :
    Triple pre (buildStruct sid order vs : M σ Val)
      (fun v s => ValTy P v (.struct sid) ∧ pre s) := by
  obtain ⟨hTs, hTsk⟩ := mapM_some hmap
  have hn : order.length = vs.length := by rw [hvs.1, hTs]
  have hfl : d.fields.length = vs.length := by rw [← hlen, hn]
  have hlt : ∀ x ∈ order, x < vs.length := fun x hx => by
    obtain ⟨k, hk⟩ := List.mem_iff_getElem?.1 hx
    have hkl : k < Ts.length := by rw [hTs]; exact (List.getElem?_eq_some_iff.1 hk).1
    have := hTsk k
    rw [hk, List.getElem?_eq_getElem hkl] at this
    simp only [Option.bind_some] at this
    rw [← hfl]; exact (List.getElem?_eq_some_iff.1 this.symm).1
  have hidx : ∀ i, i < vs.length →
      ∃ j v, order.idxOf? i = some j ∧ vs[j]? = some v ∧ order[j]? = some i := by
    intro i hi
    have him := mem_of_nodup hnd hlt hn hi
    obtain ⟨j, hj⟩ := Option.isSome_iff_exists.1 (List.isSome_idxOf?.2 him)
    obtain ⟨hjl, hji, _⟩ := List.idxOf?_eq_some_iff.1 hj
    exact ⟨j, vs[j]'(hn ▸ hjl), hj, List.getElem?_eq_getElem _,
      by rw [List.getElem?_eq_getElem hjl, hji]⟩
  obtain ⟨fs, hfs⟩ := mapM_isSome (f := fun i => (order.idxOf? i).bind (vs[·]?))
    (l := List.range vs.length) fun i hi => by
      obtain ⟨j, v, hj, hv, _⟩ := hidx i (List.mem_range.1 hi)
      simp [hj, hv]
  obtain ⟨hfsl, hfsk⟩ := mapM_some hfs
  intro s tr hs
  rw [buildStruct, ite_eq_left hn, hfs]
  refine Good.ok ⟨ValTy.struct' hd ⟨?_, fun k v T hv hT => ?_⟩, hs⟩
  · rw [hfsl, List.length_range, hfl]
  · have hk : k < vs.length := by
      rw [← List.length_range (n := vs.length), ← hfsl]
      exact (List.getElem?_eq_some_iff.1 hv).1
    rw [hfsk k, List.getElem?_range hk] at hv
    obtain ⟨j, w, hj, hw, hoj⟩ := hidx k hk
    simp only [Option.bind_some, hj, hw] at hv
    cases hv
    obtain ⟨U, hU, hwU⟩ := hvs.get hw
    rw [hTsk j, hoj] at hU
    simp only [Option.bind_some] at hU
    rw [hT] at hU; cases hU; exact hwU

end RustSpec.SafetyProof
