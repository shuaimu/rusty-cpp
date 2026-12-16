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

/-! ## Evaluation keeps the invariant and never gets stuck -/

mutual
theorem eval_safe (hH : HSafe P H) : ∀ (e : Expr) {Γ : Ctx} {I : Inits} {T : Ty} {I' : Inits},
    HasTy P Γ I e T I' →
    Triple (Inv P Γ I) (eval H e) (fun v ρ => ValTy P v T ∧ Inv P Γ I' ρ)
  | .int _ _, _, _, _, _, h => by
    cases h; exact Triple.pure fun _ hρ => ⟨.int, hρ⟩
  | .bool _, _, _, _, _, h => by
    cases h; exact Triple.pure fun _ hρ => ⟨.bool, hρ⟩
  | .unit, _, _, _, _, h => by
    cases h; exact Triple.pure fun _ hρ => ⟨.unit, hρ⟩
  | .copy _, _, _, _, _, h => by
    cases h with
    | copy hΓ hI hp hc => exact readCopy_safe hΓ hI hp hc
  | .move _, _, _, _, _, h => by
    cases h with
    | move hΓ hI _ => exact takeSlot_safe hΓ hI
  | .un _ e, _, _, _, _, h => by
    cases h with
    | neg he hs =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he) fun _ => Triple.intro fun hv => evalUn_neg_safe hv hs
    | not he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he) fun _ => Triple.intro fun hv => evalUn_not_safe hv
  | .bin _ a b, _, _, _, _, h => by
    cases h with
    | bin ha hb hop =>
      simp only [eval]
      exact Triple.bind (eval_safe hH a ha) fun _ => Triple.bind (eval_safe hH b hb).frame fun _ =>
        Triple.intro fun hv => Triple.intro fun hw => evalBin_safe hop hv hw
  | .mkStruct _ _ args, _, _, _, _, h => by
    cases h with
    | mkStruct hd hnd hlen hmap hargs =>
      simp only [eval]
      exact Triple.bind (evalArgs_safe hH args hargs) fun _ =>
        Triple.intro fun hvs => buildStruct_safe hd hnd hlen hmap hvs
  | .boxNew e, _, _, _, _, h => by
    cases h with
    | boxNew he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he) fun _ =>
        Triple.intro fun hv => Triple.pure fun _ hρ => ⟨.box hv, hρ⟩
  | .call f args, _, _, _, _, h => by
    cases h with
    | call hf hargs =>
      simp only [eval]
      exact Triple.bind (evalArgs_safe hH args hargs) fun vs =>
        Triple.intro fun hvs => Triple.lift fun tr => hH.call f _ vs tr hf hvs
  | .ite c t e, _, _, _, _, h => by
    cases h with
    | ite hc ht he =>
      simp only [eval]
      refine Triple.bind (eval_safe hH c hc) fun v => Triple.intro fun hv => ?_
      obtain ⟨b, rfl⟩ := hv.bool_inv
      cases b
      · exact (eval_safe hH e he).weaken (fun _ h => h) fun _ _ h => ⟨h.1, h.2.both_right⟩
      · exact (eval_safe hH t ht).weaken (fun _ h => h) fun _ _ h => ⟨h.1, h.2.both_left⟩
  | .letE _ _ init body, _, _, _, _, h => by
    cases h with
    | letE hΓ hinit hbody =>
      simp only [eval]
      exact Triple.bind (eval_safe hH init hinit) fun _ => Triple.bind (declare_safe hΓ) fun _ =>
        Triple.bind (eval_safe hH body hbody) fun _ => Triple.intro fun hr =>
          Triple.bind (endScope_safe hH hΓ) fun _ => Triple.pure fun _ hρ => ⟨hr, hρ⟩
  | .seq a b, _, _, _, _, h => by
    cases h with
    | seq ha hb =>
      simp only [eval]
      exact Triple.bind (eval_safe hH a ha) fun _ => Triple.intro fun hv =>
        Triple.bind (drop_safe hH hv) fun _ => eval_safe hH b hb
  | .assign _ e, _, _, _, _, h => by
    cases h with
    | assignVar hΓ he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he) fun _ => Triple.bind (assignVar_safe hH hΓ) fun _ =>
        Triple.pure fun _ hρ => ⟨.unit, hρ⟩
    | assignPath hΓ _ hp he hI =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he) fun _ =>
        Triple.bind (assignPath_safe hH hΓ hp hI) fun _ => Triple.pure fun _ hρ => ⟨.unit, hρ⟩
  | .print e, _, _, _, _, h => by
    cases h with
    | print he hT =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he) fun _ => Triple.intro fun hv =>
        Triple.bind (printVal_safe hT hv) fun _ => Triple.pure fun _ hρ => ⟨.unit, hρ⟩
theorem evalArgs_safe (hH : HSafe P H) :
    ∀ (as : Args) {Γ : Ctx} {I : Inits} {Ts : List Ty} {I' : Inits},
    HasTys P Γ I as Ts I' →
    Triple (Inv P Γ I) (evalArgs H as) (fun vs ρ => ValTys P vs Ts ∧ Inv P Γ I' ρ)
  | .nil, _, _, _, _, h => by
    cases h; exact Triple.pure fun _ hρ => ⟨ValTys.nil, hρ⟩
  | .cons e rest, _, _, _, _, h => by
    cases h with
    | cons he hrest =>
      simp only [evalArgs]
      exact Triple.bind (eval_safe hH e he) fun _ => Triple.bind (evalArgs_safe hH rest hrest).frame
        fun _ => Triple.intro fun hv => Triple.intro fun hvs =>
          Triple.pure fun _ hρ => ⟨ValTys.cons hv hvs, hρ⟩
end

/-! ## In a `Drop` impl, `self` (slot 0) stays initialized -/

mutual
theorem keeps_zero : ∀ (e : Expr) {Γ : Ctx} {I : Inits} {T : Ty} {I' : Inits},
    HasTy P Γ I e T I' → keepsSelf e = true → Γ 0 ≠ none → I 0 = true → I' 0 = true
  | .int _ _, _, _, _, _, h, _, _, hI => by cases h; exact hI
  | .bool _, _, _, _, _, h, _, _, hI => by cases h; exact hI
  | .unit, _, _, _, _, h, _, _, hI => by cases h; exact hI
  | .copy _, _, _, _, _, h, _, _, hI => by cases h; exact hI
  | .move x, _, _, _, _, h, hk, _, hI => by
    cases h
    simp only [keepsSelf, bne_iff_ne, ne_eq] at hk
    simp only [Inits.set]
    rw [ite_eq_right (Ne.symm hk)]; exact hI
  | .un _ e, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf] at hk
    cases h with
    | neg he _ => exact keeps_zero e he hk hΓ hI
    | not he => exact keeps_zero e he hk hΓ hI
  | .bin _ a b, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf, Bool.and_eq_true] at hk
    cases h with
    | bin ha hb _ => exact keeps_zero b hb hk.2 hΓ (keeps_zero a ha hk.1 hΓ hI)
  | .mkStruct _ _ args, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf] at hk
    cases h with
    | mkStruct _ _ _ _ hargs => exact keeps_zeros args hargs hk hΓ hI
  | .boxNew e, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf] at hk
    cases h with
    | boxNew he => exact keeps_zero e he hk hΓ hI
  | .call _ args, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf] at hk
    cases h with
    | call _ hargs => exact keeps_zeros args hargs hk hΓ hI
  | .ite c t e, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf, Bool.and_eq_true] at hk
    cases h with
    | ite hc ht he =>
      have h0 := keeps_zero c hc hk.1.1 hΓ hI
      simp only [Inits.both, Bool.and_eq_true]
      exact ⟨keeps_zero t ht hk.1.2 hΓ h0, keeps_zero e he hk.2 hΓ h0⟩
  | .letE x _ init body, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf, Bool.and_eq_true] at hk
    cases h with
    | letE hx hinit hbody =>
      have hx0 : x ≠ 0 := fun e => hΓ (e ▸ hx)
      have h1 := keeps_zero init hinit hk.1 hΓ hI
      have h2 := keeps_zero body hbody hk.2
        (by simp only [Ctx.set]; split <;> simp_all)
        (by simp only [Inits.set]; split <;> simp_all)
      simp only [Inits.set]
      rw [ite_eq_right (Ne.symm hx0)]; exact h2
  | .seq a b, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf, Bool.and_eq_true] at hk
    cases h with
    | seq ha hb => exact keeps_zero b hb hk.2 hΓ (keeps_zero a ha hk.1 hΓ hI)
  | .assign _ e, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf, Bool.and_eq_true] at hk
    cases h with
    | assignVar _ he =>
      have := keeps_zero e he hk.2 hΓ hI
      simp only [Inits.set]; split <;> simp_all
    | assignPath _ _ _ he _ => exact keeps_zero e he hk.2 hΓ hI
  | .print e, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelf] at hk
    cases h with
    | print he _ => exact keeps_zero e he hk hΓ hI
theorem keeps_zeros : ∀ (as : Args) {Γ : Ctx} {I : Inits} {Ts : List Ty} {I' : Inits},
    HasTys P Γ I as Ts I' → keepsSelfs as = true → Γ 0 ≠ none → I 0 = true → I' 0 = true
  | .nil, _, _, _, _, h, _, _, hI => by cases h; exact hI
  | .cons e rest, _, _, _, _, h, hk, hΓ, hI => by
    simp only [keepsSelfs, Bool.and_eq_true] at hk
    cases h with
    | cons he hrest => exact keeps_zeros rest hrest hk.2 hΓ (keeps_zero e he hk.1 hΓ hI)
end

/-! ## Functions and `Drop` impls -/

theorem inv_ofParams (hvs : ValTys P vs Ts) :
    Inv P (Ctx.ofParams Ts) (Inits.ofParams Ts) (Env.ofArgs vs) := by
  constructor
  · intro x hx
    simp only [Ctx.ofParams] at hx
    have : vs[x]? = none := List.getElem?_eq_none (by
      rw [hvs.1]; exact (List.getElem?_eq_none_iff.1 hx))
    simp only [Env.ofArgs, this]
  · intro x T hx
    simp only [Ctx.ofParams] at hx
    have hl : x < vs.length := by rw [hvs.1]; exact (List.getElem?_eq_some_iff.1 hx).1
    refine Or.inl ⟨vs[x], by simp only [Env.ofArgs, List.getElem?_eq_getElem hl], ?_⟩
    exact hvs.2 x _ T (List.getElem?_eq_getElem hl) hx

/-- What `endParams` needs: every slot below `k` holds a typed value or nothing. -/
def EndOk (P : Program) (k : Nat) (ρ : Env) : Prop :=
  ∀ x, x < k → ρ x = .moved ∨ ∃ v T, ρ x = .live v ∧ ValTy P v T

theorem endParams_safe (hH : HSafe P H) :
    ∀ k, Triple (EndOk P k) (endParams H k) (fun _ _ => True)
  | 0 => Triple.pure fun _ _ => trivial
  | k + 1 => by
    simp only [endParams]
    refine Triple.bind (Q := fun _ ρ => EndOk P k ρ) ?_ fun _ => endParams_safe hH k
    intro ρ tr h
    have hrest : EndOk P k (ρ.set k .absent) := fun x hx => by
      simp only [Env.set, ite_eq_right (Nat.ne_of_lt hx)]
      exact h x (Nat.lt_succ_of_lt hx)
    rcases h k (Nat.lt_succ_self k) with hm | ⟨v, T, hv, hvT⟩
    · simp only [endScope, bind_apply, get_apply, hm, put_apply]
      exact Good.ok hrest
    · simp only [endScope, bind_apply, get_apply, hv, put_apply]
      exact good_lift (hH.drop v T tr hvT) fun _ _ => hrest

theorem good_runIn {m : M σ α} (h : Good (fun a _ => Q a) (m s tr)) :
    GoodV Q (M.runIn m s tr) := by
  rw [runIn_apply]
  revert h
  cases m s tr with
  | ok p tr' => exact id
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => intro h; exact h

theorem runFn_safe (hH : HSafe P H) (hwt : WTFn P d) (hvs : ValTys P vs d.params) :
    GoodV (fun v => ValTy P v d.ret) (runFn H d vs tr) := by
  obtain ⟨I', hbody⟩ := hwt.typed
  unfold runFn
  rw [ite_eq_left hvs.1]
  apply good_runIn
  refine (Triple.bind (eval_safe hH d.body hbody) fun _ => Triple.intro fun hr =>
    Triple.bind ((endParams_safe hH d.params.length).weaken (pre' := Inv P _ I') ?_ fun _ _ h => h)
      fun _ => Triple.pure fun _ _ => hr) _ tr (inv_ofParams hvs)
  intro ρ hinv x hx
  have hΓ : Ctx.ofParams d.params x = some d.params[x] := by
    simp only [Ctx.ofParams, List.getElem?_eq_getElem hx]
  rcases hinv.typed x _ hΓ with ⟨v, hv, hvT⟩ | ⟨_, hm⟩
  · exact Or.inr ⟨v, _, hv, hvT⟩
  · exact Or.inl hm

theorem runDropImpl_safe (hH : HSafe P H) (hwt : WTDropImpl P sid body)
    (hself : ValTy P self (.struct sid)) :
    GoodV (fun v => ValTy P v (.struct sid)) (runDropImpl H body self tr) := by
  obtain ⟨I', hbody⟩ := hwt.typed
  have h0 : I' 0 = true := keeps_zero body hbody hwt.keeps
    (by simp [Ctx.ofParams]) (by simp [Inits.ofParams])
  unfold runDropImpl
  apply good_runIn
  refine (Triple.bind (eval_safe hH body hbody) fun _ => Triple.intro fun hr =>
    Triple.bind (drop_safe hH hr) fun _ =>
      (takeSlot_safe (T := .struct sid) (by simp [Ctx.ofParams]) h0).weaken (fun _ h => h)
        fun _ _ h => h.1) _ tr (inv_ofParams (ValTys.cons hself ValTys.nil))

theorem dropAll_safe (hH : HSafe P H) :
    ∀ {vs : List Val} {Ts : List Ty} (tr : Trace), ValTys P vs Ts →
      GoodV (fun _ => True) (dropAll H vs tr)
  | [], _, _, _ => trivial
  | v :: vs, Ts, tr, h => by
    cases Ts with
    | nil => cases h.1
    | cons T Ts =>
      have hv : ValTy P v T := h.2 0 v T rfl rfl
      have hvs : ValTys P vs Ts := ⟨by simpa using h.1, fun i w U h1 h2 => h.2 (i + 1) w U h1 h2⟩
      simp only [dropAll]
      have := hH.drop v T tr hv
      revert this
      cases H.drop v tr with
      | ok _ tr' => exact fun _ => dropAll_safe hH tr' hvs
      | panic _ => intro; trivial
      | timeout _ => intro; trivial
      | stuck => intro h; exact h

/-! ## The handlers are safe, for any fuel -/

theorem outOfFuel_safe : HSafe P Handlers.outOfFuel := by
  constructor
  · intro _ _ _ _ _ _; trivial
  · intro v T tr hv
    cases hv <;> trivial

theorem handlers_safe (hwt : WTProgram P) : ∀ n, HSafe P (handlers P n)
  | 0 => outOfFuel_safe
  | n + 1 => by
    have ih := handlers_safe hwt n
    constructor
    · intro f d vs tr hf hvs
      show GoodV _ ((match P.fns[f]? with
          | some d => runFn (handlers P n) d vs
          | none => fun _ => .stuck) tr)
      rw [hf]
      exact runFn_safe ih (hwt.fns d (List.mem_of_getElem? hf)) hvs
    · intro v T tr hv
      show GoodV _ (dropGlue (handlers P n) (fun sid =>
        (P.structs[sid]?.bind (·.dropImpl)).map (runDropImpl (handlers P n))) v tr)
      cases hv with
      | int => trivial
      | bool => trivial
      | unit => trivial
      | box hv => exact ih.drop _ _ tr hv
      | @struct sid fs d hd hlen hfs =>
        simp only [dropGlue, hd, Option.bind_some]
        cases hdi : d.dropImpl with
        | none => exact dropAll_safe ih tr ⟨hlen, hfs⟩
        | some body =>
          simp only [Option.map_some]
          have := runDropImpl_safe (tr := tr) ih (hwt.drops sid d body hd hdi)
            (ValTy.struct hd hlen hfs)
          revert this
          cases runDropImpl (handlers P n) body (.struct sid fs) tr with
          | ok v tr' =>
            intro hv
            cases hv with
            | struct hd' hlen' hfs' =>
              rw [hd] at hd'; cases hd'
              exact dropAll_safe ih tr' ⟨hlen', hfs'⟩
          | panic _ => intro; trivial
          | timeout _ => intro; trivial
          | stuck => intro h; exact h

end RustSpec.SafetyProof

namespace RustSpec.Theorems
open RustSpec RustSpec.SafetyProof

theorem safety : Statements.Safety := by
  intro P hwt n
  obtain ⟨d, hd, hparams, _⟩ := hwt.main
  have := (handlers_safe hwt n).call P.main d [] [] hd (by rw [hparams]; exact ValTys.nil)
  unfold Core.run
  revert this
  cases (Core.handlers P n).call P.main [] [] with
  | ok _ _ => intro; simp [Res.obs]
  | panic _ => intro; simp [Res.obs]
  | timeout _ => intro; simp [Res.obs]
  | stuck => intro h; exact h.elim

end RustSpec.Theorems
