import RustSpec.Proofs.SafetyFuel
/-!
# A well-typed Core program never gets stuck

`stuck` is undefined behaviour: a use after move, a value of the wrong kind, a variable
that is not there, an early exit where none is allowed, a `match` that no arm fits. This
file shows that a run of a well-typed program never gets there.

## The invariant, in words

The typing rules (`Spec/Typing.lean`) describe a piece of code `e` with a context `Γ` (the
type of every variable in scope), the set `I` of variables that certainly hold a value
before `e`, and the set `I'` after it. The invariant `Inv P kp Γ I ρ` ties them to the frame
`ρ` of the running function:

1. A variable that `Γ` does not know is `absent` in `ρ`.
2. A variable `x` that `Γ` knows, with type `T`, holds a value of type `T`, or it holds
   nothing (`moved`). The second is allowed only if `I x` is false. So `I x` means "holds a
   value of type `T`". `I` is read only for the variables that `Γ` knows: what it says about
   others (after a loop, say, about a variable declared inside it) means nothing.
3. In a `Drop` impl (when `kp` holds), `self` (slot 0) holds a value. This is a fact about
   the run, not about the typing. The typing may forget that `self` holds a value (a loop
   may promise less after it than holds at its `break`), but `keepsSelf` forbids every way
   of taking it.

`ValTy P v T` says that the value `v` has type `T`. No value has type `never`.

## What running a piece of code guarantees

`eval_safe`: if `e` has type `T`, with the early exits `K`, from `I` to `I'`, and the frame
satisfies `Inv Γ I`, then running `e` does not get stuck, and

- if it ends normally with a value `v`, then `v` has type `T` and the frame satisfies
  `Inv Γ I'`. For code of type `never` this cannot happen, since no value has that type; so
  the `Inits.all` that the rules give after such code is never used;
- if it is left by `break`, then `K.brk = some B` and the frame satisfies `Inv Γ B`;
- if it is left by `continue`, then `K.cont = some L` and the frame satisfies `Inv Γ L`;
- if it is left by `return v`, then `K.ret = some R`, `v` has type `R`, and the frame
  satisfies `Inv Γ J` for some `J` (every variable that `Γ` knows holds a typed value or
  nothing).

The exits are described with the `Γ` of `e` itself. On the way out, every scope that is left
removes its variables (`M.ensure`), and removing variables that `Γ` does not know keeps the
invariant at `Γ` (by 2., `B` may say anything about them).

So a loop with the invariant `L` of its typing rule is an induction on its rounds: every round
starts with `Inv Γ L`, ends normally or by `continue` with `Inv Γ L` again, and the loop ends
by `break` with `Inv Γ B`. A loop without `break` never ends normally. Operands, arguments and
field initializers are typed without exits, so `M.noExit` never fires. A `match` finds an arm
because its arms cover every variant (`Arms.covers`), and `ArmOk` gives exactly what
`openArm` checks.

`HSafe P H` says that calls with typed arguments give typed results and never get stuck, and
that drops of typed values never get stuck. `handlers_safe` shows by induction on fuel that
`handlers P n` is safe, using `eval_safe` for function bodies and `Drop` impls.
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
  /-- Variant `k` of enum `eid`, whose fields have the types `Ts`. -/
  | enum {vs : List (List Ty)} {Ts : List Ty} : P.enums[eid]? = some vs → vs[k]? = some Ts →
      fs.length = Ts.length →
      (∀ (i : Nat) (v : Val) (T : Ty), fs[i]? = some v → Ts[i]? = some T → ValTy P v T) →
      ValTy P (.enum eid k fs) (.enum eid)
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

theorem ValTy.enum' (he : P.enums[eid]? = some vs) (hk : vs[k]? = some Ts) (h : ValTys P fs Ts) :
    ValTy P (.enum eid k fs) (.enum eid) := .enum he hk h.1 h.2

theorem ValTy.not_hole : ¬ ValTy P .hole T := by intro h; cases h

theorem ValTy.not_never : ¬ ValTy P v .never := by intro h; cases h

theorem ValTy.isCopy (h : ValTy P v T) (hc : T.isCopy = true) : v.isCopy = true := by
  cases h <;> first | rfl | simp [Ty.isCopy] at hc

theorem ValTy.needsDrop (h : ValTy P v T) (hc : T.isCopy = true) : v.needsDrop = false := by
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

/-! ## Triples over the monad

`Triple pre m Q X`: started in a state that satisfies `pre`, `m` does not get stuck; if it
ends normally with `a` in state `s`, then `Q a s`; if it is left early by `x` in state `s`,
then `X x s`. -/

def Good (Q : α → σ → Prop) (X : Exit → σ → Prop) : Out σ α → Prop
  | .ok p _ => Q p.1 p.2
  | .exit x s _ => X x s
  | .stuck => False
  | _ => True

def GoodV (Q : α → Prop) : Res α → Prop
  | .ok a _ => Q a
  | .stuck => False
  | _ => True

def Triple (pre : σ → Prop) (m : M σ α) (Q : α → σ → Prop) (X : Exit → σ → Prop) : Prop :=
  ∀ s tr, pre s → Good Q X (m s tr)

theorem Good.ok (h : Q a s) : Good Q X (.ok (a, s) tr) := h

theorem Triple.bind {m : M σ α} {f : α → M σ β} (hm : Triple pre m Q X)
    (hf : ∀ a, Triple (Q a) (f a) R X) : Triple pre (M.bind m f) R X := by
  intro s tr hs
  have h := hm s tr hs
  rw [bind_apply']
  revert h
  cases m s tr with
  | ok p tr' => obtain ⟨a, s'⟩ := p; exact hf a s' tr'
  | exit _ _ _ => exact id
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

theorem Triple.pure (h : ∀ s, pre s → Q a s) : Triple pre (Pure.pure a : M σ α) Q X :=
  fun s _ hs => h s hs

theorem Triple.pure' (h : ∀ s, pre s → Q a s) : Triple pre (M.pure a : M σ α) Q X :=
  fun s _ hs => h s hs

theorem Triple.exit (h : ∀ s, pre s → X x s) : Triple pre (M.exit x : M σ α) Q X :=
  fun s _ hs => h s hs

theorem Triple.panic : Triple pre (M.panic : M σ α) Q X := fun _ _ _ => trivial

/-- A precondition that cannot hold. -/
theorem Triple.absurd (h : ∀ s, pre s → False) : Triple pre m Q X :=
  fun s _ hs => (h s hs).elim

theorem Triple.weaken (hm : Triple pre m Q X) (hpre : ∀ s, pre' s → pre s)
    (hQ : ∀ a s, Q a s → Q' a s) (hX : ∀ x s, X x s → X' x s) : Triple pre' m Q' X' := by
  intro s tr hs
  have h := hm s tr (hpre s hs)
  revert h
  cases m s tr with
  | ok p _ => exact hQ p.1 p.2
  | exit x s' _ => exact hX x s'
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

theorem Triple.post (hm : Triple pre m Q X) (hQ : ∀ a s, Q a s → Q' a s) : Triple pre m Q' X :=
  hm.weaken (fun _ h => h) hQ (fun _ _ h => h)

theorem Triple.lift {f : Trace → Res α} (h : ∀ tr, GoodV Q (f tr)) :
    Triple pre (M.lift f : M σ α) (fun a s => Q a ∧ pre s) X := by
  intro s tr hs
  rw [lift_apply]
  have := h tr
  revert this
  cases f tr with
  | ok a tr' => exact fun h => ⟨h, hs⟩
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

/-- Carry a fact along. -/
theorem Triple.frame (hm : Triple pre m Q X) :
    Triple (fun s => c ∧ pre s) m (fun a s => c ∧ Q a s) X := by
  intro s tr ⟨hc, hs⟩
  have h := hm s tr hs
  revert h
  cases m s tr with
  | ok p tr' => exact fun h => ⟨hc, h⟩
  | exit _ _ _ => exact id
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

/-- A pure fact in the precondition. -/
theorem Triple.intro (h : c → Triple pre m Q X) : Triple (fun s => c ∧ pre s) m Q X :=
  fun s tr ⟨hc, hs⟩ => h hc s tr hs

/-- A fact that follows from the precondition. -/
theorem Triple.fact (hc : ∀ s, pre s → c) (h : c → Triple pre m Q X) : Triple pre m Q X :=
  fun s tr hs => h (hc s hs) s tr hs

/-- The end of a scope runs `c` on a normal end and on an exit. -/
theorem Triple.ensure {m : M σ α} {c : M σ Unit} (hm : Triple pre m Q X)
    (hok : ∀ a, Triple (Q a) c (fun _ => Q' a) X')
    (hex : ∀ x, Triple (X x) c (fun _ => X' x) X') : Triple pre (M.ensure m c) Q' X' := by
  intro s tr hs
  have h := hm s tr hs
  rw [ensure_apply]
  revert h
  cases m s tr with
  | ok p tr' =>
    obtain ⟨a, s'⟩ := p
    exact (Triple.bind (hok a) fun _ => Triple.pure' fun _ h => h) s' tr'
  | exit x s' tr' => exact (Triple.bind (hex x) fun _ => Triple.exit fun _ h => h) s' tr'
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

theorem Triple.catchReturn {m : M σ Val} (hm : Triple pre m Q X)
    (hr : ∀ v s, X (.ret v) s → Q v s) (hb : ∀ s, X .brk s → X' .brk s)
    (hc : ∀ s, X .cont s → X' .cont s) : Triple pre (M.catchReturn m) Q X' := by
  intro s tr hs
  have h := hm s tr hs
  rw [catchReturn_apply]
  revert h
  cases m s tr with
  | ok _ _ => exact id
  | exit x s' _ =>
    cases x with
    | brk => exact hb s'
    | cont => exact hc s'
    | ret v => exact hr v s'
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

/-- Code that cannot be left early. -/
theorem Triple.noExit (hm : Triple pre m Q X) (hX : ∀ x s, X x s → False) :
    Triple pre (M.noExit m) Q X' := by
  intro s tr hs
  have h := hm s tr hs
  rw [noExit_apply]
  revert h
  cases m s tr with
  | ok _ _ => exact id
  | exit x s' _ => exact fun h => hX x s' h
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

/-- A loop: every round starts in `pre` and ends normally or by `continue` in `pre`
again; a `break` ends the loop. -/
theorem Triple.rounds {body : M σ Unit} (hb : Triple pre body (fun _ => pre) X)
    (hc : ∀ s, X .cont s → pre s) (hbrk : ∀ s, X .brk s → Q () s)
    (hret : ∀ v s, X (.ret v) s → X' (.ret v) s) : ∀ n, Triple pre (M.rounds body n) Q X'
  | 0 => fun s tr _ => by rw [rounds_zero]; trivial
  | n + 1 => by
    intro s tr hs
    rw [rounds_succ]
    have h := hb s tr hs
    revert h
    cases body s tr with
    | ok p tr' => obtain ⟨_, s'⟩ := p; exact Triple.rounds hb hc hbrk hret n s' tr'
    | exit x s' tr' =>
      cases x with
      | brk => exact hbrk s'
      | cont => exact fun h => Triple.rounds hb hc hbrk hret n s' tr' (hc s' h)
      | ret v => exact hret v s'
    | panic _ => intro; trivial
    | timeout _ => intro; trivial
    | stuck => exact id

/-! ## The handlers -/

structure HSafe (P : Program) (H : Handlers) : Prop where
  call : ∀ f d vs tr, P.fns[f]? = some d → ValTys P vs d.params →
    GoodV (fun v => ValTy P v d.ret) (H.call f vs tr)
  drop : ∀ v T tr, ValTy P v T → GoodV (fun _ => True) (H.drop v tr)

theorem drop_safe (hH : HSafe P H) (hv : ValTy P v T) :
    Triple pre (M.lift (H.drop v) : M σ Unit) (fun _ s => pre s) X :=
  (Triple.lift (Q := fun _ => True) fun tr => hH.drop v T tr hv).post fun _ _ h => h.2

/-! ## The invariant between the typing and the frame -/

/-- See the top of the file. `kp`: this is a `Drop` impl, whose `self` (slot 0) is kept. -/
structure Inv (P : Program) (kp : Prop) (Γ : Ctx) (I : Inits) (ρ : Env) : Prop where
  absent : ∀ x, Γ x = none → ρ x = .absent
  typed : ∀ x T, Γ x = some T →
    (∃ v, ρ x = .live v ∧ ValTy P v T) ∨ (I x = false ∧ ρ x = .moved)
  keep : kp → ∃ v, ρ 0 = .live v

theorem Inv.live (h : Inv P kp Γ I ρ) (hΓ : Γ x = some T) (hI : I x = true) :
    ∃ v, ρ x = .live v ∧ ValTy P v T := by
  rcases h.typed x T hΓ with h | ⟨h, _⟩
  · exact h
  · rw [hI] at h; cases h

/-- `I` is read only where `Γ` knows the variable. -/
theorem Inv.weaken (h : Inv P kp Γ I ρ) (hJ : ∀ x, Γ x ≠ none → J x = true → I x = true) :
    Inv P kp Γ J ρ := by
  refine ⟨h.absent, fun x T hΓ => ?_, h.keep⟩
  rcases h.typed x T hΓ with h | ⟨h1, h2⟩
  · exact Or.inl h
  · refine Or.inr ⟨?_, h2⟩
    cases e : J x
    · rfl
    · rw [hJ x (by rw [hΓ]; simp) e] at h1; cases h1

theorem Inv.within (h : Inv P kp Γ I ρ) (hJ : J.within I) : Inv P kp Γ J ρ :=
  h.weaken fun x _ hx => hJ x hx

theorem Inv.forget (h : Inv P kp Γ I ρ) : Inv P kp Γ (fun _ => false) ρ :=
  h.within fun _ h => Bool.noConfusion h

theorem Inv.both_left (h : Inv P kp Γ I ρ) : Inv P kp Γ (Inits.both I J) ρ :=
  h.within fun x hx => by simp only [Inits.both, Bool.and_eq_true] at hx; exact hx.1

theorem Inv.both_right (h : Inv P kp Γ J ρ) : Inv P kp Γ (Inits.both I J) ρ :=
  h.within fun x hx => by simp only [Inits.both, Bool.and_eq_true] at hx; exact hx.2

/-- In a `Drop` impl, a variable that `Γ` does not know is not `self`. -/
theorem Inv.ne_zero (h : Inv P kp Γ I ρ) (hx : Γ x = none) (hk : kp) : x ≠ 0 := by
  rintro rfl
  obtain ⟨v, hv⟩ := h.keep hk
  rw [h.absent 0 hx] at hv; cases hv

theorem keep_setLive {ρ : Env} {x : Nat} {w : Val} (h : kp → ∃ v, ρ 0 = .live v) :
    kp → ∃ v, (ρ.set x (.live w)) 0 = .live v := fun hk => by
  obtain ⟨v, hv⟩ := h hk
  simp only [Env.set]
  split
  · exact ⟨w, rfl⟩
  · exact ⟨v, hv⟩

theorem keep_set {ρ : Env} {x : Nat} {s : Slot} (h : kp → ∃ v, ρ 0 = .live v) (h0 : kp → x ≠ 0) :
    kp → ∃ v, (ρ.set x s) 0 = .live v := fun hk => by
  obtain ⟨v, hv⟩ := h hk
  simp only [Env.set]
  rw [ite_eq_right (Ne.symm (h0 hk))]
  exact ⟨v, hv⟩

theorem Inv.setLive (h : Inv P kp Γ I ρ) (hΓ : Γ x = some T) (hv : ValTy P v T) :
    Inv P kp Γ (I.set x b) (ρ.set x (.live v)) := by
  refine ⟨fun y hy => ?_, fun y U hy => ?_, keep_setLive h.keep⟩
  · simp only [Env.set]
    split
    · subst y; rw [hΓ] at hy; cases hy
    · exact h.absent y hy
  · simp only [Env.set, Inits.set]
    split
    · subst y; rw [hΓ] at hy; cases hy; exact Or.inl ⟨v, rfl, hv⟩
    · exact h.typed y U hy

theorem Inv.setLive' (h : Inv P kp Γ I ρ) (hΓ : Γ x = some T) (hv : ValTy P v T) :
    Inv P kp Γ I (ρ.set x (.live v)) := by
  have := h.setLive (b := I x) hΓ hv
  have e : I.set x (I x) = I := by funext y; simp only [Inits.set]; split <;> simp_all
  rw [e] at this; exact this

theorem Inv.setMoved (h : Inv P kp Γ I ρ) (hΓ : Γ x = some T) (h0 : kp → x ≠ 0) :
    Inv P kp Γ (I.set x false) (ρ.set x .moved) := by
  refine ⟨fun y hy => ?_, fun y U hy => ?_, keep_set h.keep h0⟩
  · simp only [Env.set]
    split
    · subst y; rw [hΓ] at hy; cases hy
    · exact h.absent y hy
  · simp only [Env.set, Inits.set]
    split
    · exact Or.inr ⟨rfl, rfl⟩
    · exact h.typed y U hy

theorem Inv.declare (h : Inv P kp Γ I ρ) (_hΓ : Γ x = none) (hv : ValTy P v T) :
    Inv P kp (Γ.set x T) (I.set x b) (ρ.set x (.live v)) := by
  refine ⟨fun y hy => ?_, fun y U hy => ?_, keep_setLive h.keep⟩
  · simp only [Env.set]
    simp only [Ctx.set] at hy
    split at hy
    · cases hy
    · rw [ite_eq_right ‹¬y = x›]; exact h.absent y hy
  · simp only [Env.set, Inits.set]
    simp only [Ctx.set] at hy
    split at hy
    · cases hy; rw [ite_eq_left ‹y = x›]; exact Or.inl ⟨v, rfl, hv⟩
    · rw [ite_eq_right ‹¬y = x›, ite_eq_right ‹¬y = x›]; exact h.typed y U hy

theorem Inv.endScope (h : Inv P kp (Γ.set x T) J ρ) (hΓ : Γ x = none) (h0 : kp → x ≠ 0) :
    Inv P kp Γ (J.set x false) (ρ.set x .absent) := by
  refine ⟨fun y hy => ?_, fun y U hy => ?_, keep_set h.keep h0⟩
  · simp only [Env.set]
    split
    · rfl
    · exact h.absent y (by simp only [Ctx.set]; rw [ite_eq_right ‹¬y = x›]; exact hy)
  · simp only [Env.set, Inits.set]
    split
    · subst y; rw [hΓ] at hy; cases hy
    · exact h.typed y U (by simp only [Ctx.set]; rw [ite_eq_right ‹¬y = x›]; exact hy)

/-! ## Early exits -/

/-- What an exit `x` from code with the exits `K` promises, with `J` holding a value. -/
def Allowed (P : Program) (K : Ctl) : Exit → Inits → Prop
  | .brk, J => K.brk = some J
  | .cont, J => K.cont = some J
  | .ret v, _ => ∃ R, K.ret = some R ∧ ValTy P v R

/-- The state at an exit `x` from code with the exits `K`, in context `Γ`. -/
def ExitOk (P : Program) (kp : Prop) (K : Ctl) (Γ : Ctx) (x : Exit) (ρ : Env) : Prop :=
  ∃ J, Allowed P K x J ∧ Inv P kp Γ J ρ

/-- Operands and arguments allow no exit. -/
theorem ExitOk.noExit : ¬ ExitOk P kp {} Γ x ρ := by
  rintro ⟨J, hA, _⟩
  cases x with
  | brk => cases (show (none : Option Inits) = some J from hA)
  | cont => cases (show (none : Option Inits) = some J from hA)
  | ret v => obtain ⟨R, hR, _⟩ := hA; cases (show (none : Option Ty) = some R from hR)

/-- Leaving a scope keeps what an exit promises, if it keeps the invariant for every `J`. -/
theorem ExitOk.scope {c : M Env Unit}
    (h : ∀ J, Triple (Inv P kp Γ₁ J) c (fun _ ρ => Inv P kp Γ₂ J ρ) X') :
    Triple (ExitOk P kp K Γ₁ x) c (fun _ ρ => ExitOk P kp K Γ₂ x ρ) X' := by
  intro ρ tr ⟨J, hA, hinv⟩
  exact (h J).post (fun _ _ h => ⟨J, hA, h⟩) ρ tr hinv

/-- A loop: its body, with `break` and `continue` allowed, run again and again. -/
theorem Triple.loop {body : M Env Unit}
    (hb : Triple (Inv P kp Γ L) body (fun _ => Inv P kp Γ L)
      (ExitOk P kp { K with brk := some B, cont := some L } Γ)) :
    ∀ n, Triple (Inv P kp Γ L) (M.rounds body n) (fun _ => Inv P kp Γ B) (ExitOk P kp K Γ) :=
  Triple.rounds hb (fun _ ⟨J, hA, h⟩ => by cases hA; exact h)
    (fun _ ⟨J, hA, h⟩ => by cases hA; exact h) (fun _ _ ⟨J, hA, h⟩ => ⟨J, hA, h⟩)

/-- A loop without `break` never ends normally. -/
theorem Triple.forever {body : M Env Unit}
    (hb : Triple (Inv P kp Γ L) body (fun _ => Inv P kp Γ L)
      (ExitOk P kp { K with brk := none, cont := some L } Γ)) :
    ∀ n, Triple (Inv P kp Γ L) (M.rounds body n) (fun _ _ => False) (ExitOk P kp K Γ) :=
  Triple.rounds hb (fun _ ⟨J, hA, h⟩ => by cases hA; exact h)
    (fun _ ⟨J, hA, _⟩ => by cases (show (none : Option Inits) = some J from hA)) (fun _ _ ⟨J, hA, h⟩ => ⟨J, hA, h⟩)

/-! ## The primitives -/

theorem good_lift {f : Trace → Res α} (h : GoodV R (f tr)) (hq : ∀ a, R a → Q a s) :
    Good Q X ((M.lift f : M σ α) s tr) := by
  rw [lift_apply]
  revert h
  cases f tr with
  | ok a tr' => exact hq a
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

theorem good_lift_bind {f : Trace → Res α} {k : α → M σ β} (h : GoodV R (f tr))
    (hk : ∀ a tr', R a → Good Q X (k a s tr')) : Good Q X ((M.lift f >>= k) s tr) := by
  rw [bind_apply, lift_apply]
  revert h
  cases f tr with
  | ok a tr' => exact hk a tr'
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

theorem readCopy_safe (hΓ : Γ p.slot = some R) (hI : I p.slot = true)
    (hp : PathTy P R p.path T) (hc : T.isCopy = true) :
    Triple (Inv P kp Γ I) (readCopy p) (fun v ρ => ValTy P v T ∧ Inv P kp Γ I ρ) X := by
  intro ρ tr hinv
  obtain ⟨v, hv, hvT⟩ := hinv.live hΓ hI
  obtain ⟨w, hw, hwT⟩ := read_typed hp hvT
  simp only [readCopy, bind_apply, get_apply, hv, hw, hwT.isCopy hc, ite_true]
  exact Good.ok ⟨hwT, hinv⟩

theorem takeSlot_safe (hΓ : Γ x = some T) (hI : I x = true) (h0 : kp → x ≠ 0) :
    Triple (Inv P kp Γ I) (takeSlot x)
      (fun v ρ => ValTy P v T ∧ Inv P kp Γ (I.set x false) ρ) X := by
  intro ρ tr hinv
  obtain ⟨v, hv, hvT⟩ := hinv.live hΓ hI
  simp only [takeSlot, bind_apply, get_apply, hv, put_apply, pure_apply]
  exact Good.ok ⟨hvT, hinv.setMoved hΓ h0⟩

theorem declare_safe (hΓ : Γ x = none) (hv : ValTy P v T) :
    Triple (Inv P kp Γ I) (declare x v)
      (fun _ ρ => Inv P kp (Γ.set x T) (I.set x true) ρ) X := by
  intro ρ tr hinv
  simp only [declare, bind_apply, get_apply, hinv.absent x hΓ, put_apply]
  exact Good.ok (hinv.declare hΓ hv)

theorem endScope_safe (hH : HSafe P H) (hΓ : Γ x = none) (h0 : kp → x ≠ 0) :
    Triple (Inv P kp (Γ.set x T) J) (endScope H x)
      (fun _ ρ => Inv P kp Γ (J.set x false) ρ) X := by
  intro ρ tr hinv
  rcases hinv.typed x T (by simp [Ctx.set]) with ⟨v, hv, hvT⟩ | ⟨_, hm⟩
  · simp only [endScope, bind_apply, get_apply, hv, put_apply]
    exact good_lift (hH.drop v T tr hvT) fun _ _ => hinv.endScope hΓ h0
  · simp only [endScope, bind_apply, get_apply, hm, put_apply]
    exact Good.ok (hinv.endScope hΓ h0)

/-- On an exit: the variable is gone, and `Γ` does not know it. -/
theorem endScope_keep (hH : HSafe P H) (hΓ : Γ x = none) (h0 : kp → x ≠ 0) (J : Inits) :
    Triple (Inv P kp (Γ.set x T) J) (endScope H x) (fun _ ρ => Inv P kp Γ J ρ) X :=
  (endScope_safe hH hΓ h0).post fun _ _ h => h.weaken fun y hy hJ => by
    simp only [Inits.set]
    split
    · subst y; exact absurd hΓ hy
    · exact hJ

theorem assignVar_safe (hH : HSafe P H) (hΓ : Γ x = some T) (hv : ValTy P v T) :
    Triple (Inv P kp Γ I) (assignTo H ⟨x, []⟩ v)
      (fun _ ρ => Inv P kp Γ (I.set x true) ρ) X := by
  intro ρ tr hinv
  rcases hinv.typed x T hΓ with ⟨old, hold, holdT⟩ | ⟨_, hm⟩
  · simp only [assignTo, bind_apply, get_apply, hold, Val.read]
    exact good_lift_bind (hH.drop old T tr holdT) fun _ _ _ => by
      simp only [Val.write, bind_apply, get_apply, put_apply]
      exact Good.ok (hinv.setLive hΓ hv)
  · simp only [assignTo, bind_apply, get_apply, hm, put_apply]
    exact Good.ok (hinv.setLive hΓ hv)

theorem assignPath_safe (hH : HSafe P H) (hΓ : Γ x = some R) (hp : PathTy P R ps T)
    (hI : I x = true) (hv : ValTy P v T) :
    Triple (Inv P kp Γ I) (assignTo H ⟨x, ps⟩ v) (fun _ ρ => Inv P kp Γ I ρ) X := by
  intro ρ tr hinv
  obtain ⟨old, hold, holdT⟩ := hinv.live hΓ hI
  obtain ⟨w, hw, hwT⟩ := read_typed hp holdT
  obtain ⟨new, hnew, hnewT⟩ := write_typed hp hv holdT
  simp only [assignTo, bind_apply, get_apply, hold, hw]
  exact good_lift_bind (hH.drop w T tr hwT) fun _ _ _ => by
    simp only [hnew, bind_apply, get_apply, put_apply]
    exact Good.ok (hinv.setLive' hΓ hnewT)

theorem checked_safe :
    Triple pre (checked t i : M σ Val) (fun r s => ValTy P r (.int t) ∧ pre s) X := by
  intro s tr hs
  unfold checked
  split
  · exact Good.ok ⟨.int, hs⟩
  · trivial

theorem evalInt_safe (hb : BinTy op (.int t) R) :
    Triple pre (evalInt op t a b : M σ Val) (fun r s => ValTy P r R ∧ pre s) X := by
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
    Triple pre (evalBin op v w : M σ Val) (fun r s => ValTy P r R ∧ pre s) X := by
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
    Triple pre (evalUn .neg v : M σ Val) (fun r s => ValTy P r (.int t) ∧ pre s) X := by
  obtain ⟨i, rfl⟩ := hv.int_inv
  simp only [evalUn, hs, ite_true]
  exact checked_safe

theorem evalUn_not_safe (hv : ValTy P v .bool) :
    Triple pre (evalUn .not v : M σ Val) (fun r s => ValTy P r .bool ∧ pre s) X := by
  obtain ⟨b, rfl⟩ := hv.bool_inv
  exact Triple.pure fun s hs => ⟨.bool, hs⟩

theorem printVal_safe (hT : T = .bool ∨ ∃ t, T = .int t) (hv : ValTy P v T) :
    Triple pre (printVal v : M σ Unit) (fun _ s => pre s) X := by
  rcases hT with rfl | ⟨t, rfl⟩
  · obtain ⟨b, rfl⟩ := hv.bool_inv
    exact fun s tr hs => Good.ok hs
  · obtain ⟨i, rfl⟩ := hv.int_inv
    exact fun s tr hs => Good.ok hs

theorem unbox_safe (hv : ValTy P v (.box T)) :
    Triple pre (unbox v : M σ Val) (fun w s => ValTy P w T ∧ pre s) X := by
  cases hv with
  | box hv => exact Triple.pure fun _ hs => ⟨hv, hs⟩

theorem expectUnit_safe (hv : ValTy P v .unit) :
    Triple pre (expectUnit v : M σ Unit) (fun _ s => pre s) X := by
  cases hv; exact Triple.pure fun _ hs => hs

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
      (fun v s => ValTy P v (.struct sid) ∧ pre s) X := by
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


/-! ## `match`

An arm's pattern declares its variables in order (`bindFields`) and the end of the arm
removes them, the last one first (`closeArm`). In between, the context is `Γ.bind Fs bs`.
Both are proved by induction on the list of bound fields, one variable at a time:
`Γ.bind Fs ((i, x) :: bs)` is `(Γ.set x F).bind Fs bs`. -/

/-- The variables of a pattern hold a value, and so does everything that held one. -/
def _root_.RustSpec.Core.Inits.addVars (J : Inits) (bs : Binds) : Inits := fun y => bs.any (·.2 == y) || J y

theorem Ctx.bind_nil (Γ : Ctx) (Fs : List Ty) : Γ.bind Fs [] = Γ := rfl

theorem Ctx.bind_cons {Γ : Ctx} (hF : Fs[i]? = some F) (hx : x ∉ bs.map (·.2)) :
    (Γ.set x F).bind Fs bs = Γ.bind Fs ((i, x) :: bs) := by
  funext y
  by_cases hy : y = x
  · subst hy
    have : bs.find? (·.2 == y) = none := by
      rw [List.find?_eq_none]
      intro b hb hby
      exact hx (List.mem_map.2 ⟨b, hb, by simpa using hby⟩)
    simp [Ctx.bind, Ctx.set, this, hF]
  · have hxy : (x == y) = false := by simpa using Ne.symm hy
    simp [Ctx.bind, Ctx.set, hxy, hy]

theorem Inits.addVars_nil (J : Inits) : J.addVars [] = J := by
  funext y; simp [Inits.addVars]

theorem Inits.addVars_cons (J : Inits) : (J.set x true).addVars bs = J.addVars ((i, x) :: bs) := by
  funext y
  by_cases hy : y = x
  · subst hy; simp [Inits.addVars, Inits.set]
  · have hxy : (x == y) = false := by simpa using Ne.symm hy
    simp [Inits.addVars, Inits.set, hy, hxy]

theorem Inits.leave_nil (J : Inits) : J.leave [] = J := by
  funext y; simp [Inits.leave]

theorem Inits.leave_cons (J : Inits) : (J.leave bs).set x false = J.leave ((i, x) :: bs) := by
  funext y
  by_cases hy : y = x
  · subst hy; simp [Inits.leave, Inits.set]
  · have hxy : (x == y) = false := by simpa using Ne.symm hy
    simp [Inits.leave, Inits.set, hy, hxy]

/-- Leaving variables that `Γ` does not know changes nothing that `Γ` sees. -/
theorem Inv.leave (h : Inv P kp Γ (J.leave bs) ρ) (hfr : ∀ b ∈ bs, Γ b.2 = none) :
    Inv P kp Γ J ρ :=
  h.weaken fun y hy hJ => by
    simp only [Inits.leave, hJ, Bool.true_and, Bool.not_eq_true', List.any_eq_false,
      beq_iff_eq]
    intro b hb e
    exact hy (e ▸ hfr b hb)

theorem bindFields_safe (hfs : ValTys P fs Fs) :
    ∀ (bs : Binds) {Γ₀ : Ctx} {J : Inits}, (∀ b ∈ bs, b.1 < Fs.length) →
    (moves = false → ∀ b ∈ bs, ∀ F, Fs[b.1]? = some F → F.isCopy = true) →
    (∀ b ∈ bs, Γ₀ b.2 = none) → (bs.map (·.2)).Nodup →
    Triple (Inv P kp Γ₀ J) (bindFields declare moves fs bs)
      (fun _ ρ => Inv P kp (Γ₀.bind Fs bs) (J.addVars bs) ρ) X
  | [], Γ₀, J, _, _, _, _ => Triple.pure fun ρ h => by
      rw [Ctx.bind_nil, Inits.addVars_nil]; exact h
  | (i, x) :: bs, Γ₀, J, hlt, hcp, hfr, hnd => by
      have hi : i < Fs.length := hlt (i, x) (by simp)
      have hF : Fs[i]? = some Fs[i] := List.getElem?_eq_getElem hi
      have hi' : i < fs.length := by rw [hfs.1]; exact hi
      have hv : fs[i]? = some fs[i] := List.getElem?_eq_getElem hi'
      have hvF : ValTy P fs[i] Fs[i] := hfs.2 i _ _ hv hF
      have hmc : (moves || fs[i].isCopy) = true := by
        cases moves
        · simp only [Bool.false_or]; exact hvF.isCopy (hcp rfl (i, x) (by simp) _ hF)
        · rfl
      simp only [bindFields, hv, hmc, ite_true]
      rw [List.map_cons, List.nodup_cons] at hnd
      refine Triple.bind (declare_safe (hfr (i, x) (by simp)) hvF) fun _ => ?_
      have ih := bindFields_safe (kp := kp) (X := X) hfs bs (Γ₀ := Γ₀.set x Fs[i]) (J := J.set x true)
        (fun b hb => hlt b (by simp [hb])) (fun hm b hb => hcp hm b (by simp [hb]))
        (fun b hb => by
          have hne : b.2 ≠ x := fun e => hnd.1 (List.mem_map.2 ⟨b, hb, e⟩)
          simp only [Ctx.set, hne, ite_false]
          exact hfr b (by simp [hb])) hnd.2
      rw [Ctx.bind_cons hF hnd.1, Inits.addVars_cons] at ih
      exact ih

theorem closeArm_safe (hH : HSafe P H) :
    ∀ (bs : Binds) {Γ₀ : Ctx} {J : Inits}, (∀ b ∈ bs, b.1 < Fs.length) →
    (∀ b ∈ bs, Γ₀ b.2 = none) → (bs.map (·.2)).Nodup → (kp → ∀ b ∈ bs, b.2 ≠ 0) →
    Triple (Inv P kp (Γ₀.bind Fs bs) J) (closeArm (endScope H) bs)
      (fun _ ρ => Inv P kp Γ₀ (J.leave bs) ρ) X
  | [], Γ₀, J, _, _, _, _ => Triple.pure fun ρ h => by
      rw [Ctx.bind_nil, Inits.leave_nil] at *; exact h
  | (i, x) :: bs, Γ₀, J, hlt, hfr, hnd, h0 => by
      have hi : i < Fs.length := hlt (i, x) (by simp)
      have hF : Fs[i]? = some Fs[i] := List.getElem?_eq_getElem hi
      rw [List.map_cons, List.nodup_cons] at hnd
      rw [← Ctx.bind_cons hF hnd.1, ← Inits.leave_cons]
      simp only [closeArm]
      refine Triple.bind (closeArm_safe (X := X) hH bs (Γ₀ := Γ₀.set x Fs[i])
        (fun b hb => hlt b (by simp [hb]))
        (fun b hb => by
          have hne : b.2 ≠ x := fun e => hnd.1 (List.mem_map.2 ⟨b, hb, e⟩)
          simp only [Ctx.set, hne, ite_false]
          exact hfr b (by simp [hb])) hnd.2 (fun k b hb => h0 k b (by simp [hb]))) fun _ => ?_
      exact endScope_safe hH (hfr (i, x) (by simp)) fun k => h0 k (i, x) (by simp)

/-- An arm that moves binds every field that needs dropping. -/
theorem takesAll_ok (hfs : ValTys P fs Fs)
    (htk : ∀ (i : Nat) (F : Ty), Fs[i]? = some F → F.isCopy = false → i ∈ bs.map (·.1)) :
    takesAll fs bs = true := by
  unfold takesAll
  rw [List.all_eq_true]
  intro i hi
  rw [List.mem_range] at hi
  obtain ⟨F, hF, hvF⟩ := hfs.get (List.getElem?_eq_getElem hi)
  cases hc : F.isCopy
  · obtain ⟨b, hb, hbi⟩ := List.mem_map.1 (htk i F hF hc)
    simp only [Bool.or_eq_true, List.any_eq_true, beq_iff_eq]
    exact Or.inl ⟨b, hb, hbi⟩
  · simp [List.getElem?_eq_getElem hi, hvF.needsDrop hc]

theorem openArm_safe (hArm : ArmOk Γ p Fs moves bs) (hfs : ValTys P fs Fs)
    (hΓ : Γ p.slot = some R) (hI : I p.slot = true) (h0 : kp → moves = true → p.slot ≠ 0) :
    Triple (Inv P kp Γ I) (openArm declare p fs moves bs)
      (fun _ ρ => Inv P kp (Γ.bind Fs bs) (I.enter p.slot moves bs) ρ) X := by
  unfold openArm
  cases moves with
  | false =>
    simp only [Bool.false_eq_true, ↓reduceIte]
    refine (bindFields_safe hfs bs hArm.fields hArm.copies hArm.fresh hArm.distinct).post ?_
    intro _ ρ h
    refine h.weaken fun y _ hy => ?_
    simpa [Inits.enter, Inits.addVars] using hy
  | true =>
    obtain ⟨hpath, hnd1, htk⟩ := hArm.takes rfl
    have hc : (p.path.isEmpty && takesAll fs bs && decide (bs.map (·.1)).Nodup) = true := by
      simp [hpath, takesAll_ok hfs htk, hnd1]
    simp only [↓reduceIte, hc]
    refine Triple.bind (takeSlot_safe hΓ hI fun k => h0 k rfl) fun _ => ?_
    refine (bindFields_safe hfs bs hArm.fields hArm.copies hArm.fresh hArm.distinct).weaken
      (fun _ h => h.2) ?_ (fun _ _ h => h)
    intro _ ρ h
    refine h.weaken fun y _ hy => ?_
    simp only [Inits.enter, Bool.true_and, Bool.or_eq_true, Bool.and_eq_true,
      Bool.not_eq_true', beq_eq_false_iff_ne] at hy
    simp only [Inits.addVars, Inits.set, Bool.or_eq_true]
    rcases hy with hy | ⟨hy, hne⟩
    · exact Or.inl hy
    · exact Or.inr (by rw [ite_eq_right hne]; exact hy)

theorem variantAt_safe (hΓ : Γ p.slot = some R) (hI : I p.slot = true)
    (hp : PathTy P R p.path (.enum eid)) (he : P.enums[eid]? = some vs) :
    Triple (Inv P kp Γ I) (variantAt p)
      (fun kfs ρ => (∃ Fs, vs[kfs.1]? = some Fs ∧ ValTys P kfs.2 Fs) ∧ Inv P kp Γ I ρ) X := by
  intro ρ tr hinv
  obtain ⟨v, hv, hvT⟩ := hinv.live hΓ hI
  obtain ⟨w, hw, hwT⟩ := read_typed hp hvT
  cases hwT with
  | enum he' hk hlen hfs =>
    rw [he] at he'; cases he'
    simp only [variantAt, bind_apply, get_apply, hv, hw]
    exact Good.ok ⟨⟨_, hk, hlen, hfs⟩, hinv⟩

/-- The arms cover every variant, so one of them fits variant `k`. -/
theorem covers_mem {arms : Arms} (h : arms.covers n = true) (hk : k < n) :
    arms.hasWild = true ∨ k ∈ arms.variants := by
  unfold Arms.covers at h
  simp only [Bool.or_eq_true, Bool.and_eq_true, List.all_eq_true, List.mem_range,
    List.contains_iff_mem] at h
  rcases h with h | ⟨_, h⟩
  · exact Or.inl h
  · exact Or.inr (h k hk)

/-! ## Evaluation keeps the invariant and never gets stuck -/

theorem kp_and {a b : Bool} (h : kp → (a && b) = true) : (kp → a = true) ∧ (kp → b = true) :=
  ⟨fun k => by have := h k; simp only [Bool.and_eq_true] at this; exact this.1,
   fun k => by have := h k; simp only [Bool.and_eq_true] at this; exact this.2⟩

mutual
theorem eval_safe (hH : HSafe P H) {kp : Prop} :
    ∀ (e : Expr) {K : Ctl} {Γ : Ctx} {I : Inits} {T : Ty} {I' : Inits},
    HasTy P K Γ I e T I' → (kp → keepsSelf e = true) →
    Triple (Inv P kp Γ I) (eval H e) (fun v ρ => ValTy P v T ∧ Inv P kp Γ I' ρ)
      (ExitOk P kp K Γ)
  | .int _ _, _, _, _, _, _, h, _ => by
    cases h; exact Triple.pure fun _ hρ => ⟨.int, hρ⟩
  | .bool _, _, _, _, _, _, h, _ => by
    cases h; exact Triple.pure fun _ hρ => ⟨.bool, hρ⟩
  | .unit, _, _, _, _, _, h, _ => by
    cases h; exact Triple.pure fun _ hρ => ⟨.unit, hρ⟩
  | .copy _, _, _, _, _, _, h, _ => by
    cases h with
    | copy hΓ hI hp hc => exact readCopy_safe hΓ hI hp hc
  | .move _, _, _, _, _, _, h, hk => by
    simp only [keepsSelf, bne_iff_ne, ne_eq] at hk
    cases h with
    | move hΓ hI _ => exact takeSlot_safe hΓ hI hk
  | .un _ e, _, _, _, _, _, h, hk => by
    cases h with
    | neg he hs =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hk) fun _ => Triple.intro fun hv => evalUn_neg_safe hv hs
    | not he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hk) fun _ => Triple.intro fun hv => evalUn_not_safe hv
  | .bin _ a b, _, _, _, _, _, h, hk => by
    obtain ⟨hka, hkb⟩ := kp_and hk
    cases h with
    | bin ha hb hop =>
      simp only [eval]
      exact Triple.bind (Triple.noExit (eval_safe hH a ha hka) fun _ _ h => ExitOk.noExit h)
        fun _ => Triple.bind (Triple.noExit (eval_safe hH b hb hkb)
          fun _ _ h => ExitOk.noExit h).frame fun _ =>
        Triple.intro fun hv => Triple.intro fun hw => evalBin_safe hop hv hw
  | .mkStruct _ _ args, _, _, _, _, _, h, hk => by
    cases h with
    | mkStruct hd hnd hlen hmap hargs =>
      simp only [eval]
      exact Triple.bind (evalArgs_safe hH args hargs hk) fun _ =>
        Triple.intro fun hvs => buildStruct_safe hd hnd hlen hmap hvs
  | .mkEnum _ _ args, _, _, _, _, _, h, hk => by
    cases h with
    | mkEnum he hk' hargs =>
      simp only [eval]
      exact Triple.bind (evalArgs_safe hH args hargs hk) fun _ =>
        Triple.intro fun hvs => Triple.pure fun _ hρ => ⟨ValTy.enum' he hk' hvs, hρ⟩
  | .boxNew e, _, _, _, _, _, h, hk => by
    cases h with
    | boxNew he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hk) fun _ =>
        Triple.intro fun hv => Triple.pure fun _ hρ => ⟨.box hv, hρ⟩
  | .unbox e, _, _, _, _, _, h, hk => by
    cases h with
    | unbox he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hk) fun _ => Triple.intro fun hv => unbox_safe hv
  | .call f args, _, _, _, _, _, h, hk => by
    cases h with
    | call hf hargs =>
      simp only [eval]
      exact Triple.bind (evalArgs_safe hH args hargs hk) fun vs =>
        Triple.intro fun hvs => Triple.lift fun tr => hH.call f _ vs tr hf hvs
  | .ite c t e, _, _, _, _, _, h, hk => by
    obtain ⟨hkct, hke⟩ := kp_and hk
    obtain ⟨hkc, hkt⟩ := kp_and hkct
    cases h with
    | ite hc ht he =>
      simp only [eval]
      refine Triple.bind (eval_safe hH c hc hkc) fun v => Triple.intro fun hv => ?_
      obtain ⟨b, rfl⟩ := hv.bool_inv
      cases b
      · exact (eval_safe hH e he hke).post fun _ _ h => ⟨h.1, h.2.both_right⟩
      · exact (eval_safe hH t ht hkt).post fun _ _ h => ⟨h.1, h.2.both_left⟩
  | .letE x _ init body, _, _, _, _, _, h, hk => by
    obtain ⟨hki, hkb⟩ := kp_and hk
    cases h with
    | letE hΓ hinit hbody =>
      simp only [eval]
      refine Triple.bind (eval_safe hH init hinit hki) fun v => Triple.intro fun hv => ?_
      refine Triple.fact (fun ρ hρ hkp => hρ.ne_zero hΓ hkp) fun hx0 => ?_
      refine Triple.bind (declare_safe hΓ hv) fun _ => ?_
      exact Triple.ensure (eval_safe hH body hbody hkb)
        (fun _ => Triple.intro fun hr => (endScope_safe hH hΓ hx0).post fun _ _ h => ⟨hr, h⟩)
        (fun _ => ExitOk.scope fun J => endScope_keep hH hΓ hx0 J)
  | .seq a b, _, _, _, _, _, h, hk => by
    obtain ⟨hka, hkb⟩ := kp_and hk
    cases h with
    | seq ha hb =>
      simp only [eval]
      exact Triple.bind (eval_safe hH a ha hka) fun _ => Triple.intro fun hv =>
        Triple.bind (drop_safe hH hv) fun _ => eval_safe hH b hb hkb
  | .assign _ e, _, _, _, _, _, h, hk => by
    have hke := (kp_and hk).2
    cases h with
    | assignVar hΓ he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hke) fun _ => Triple.intro fun hv =>
        Triple.bind (assignVar_safe hH hΓ hv) fun _ => Triple.pure fun _ hρ => ⟨.unit, hρ⟩
    | assignPath hΓ _ hp he hI =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hke) fun _ => Triple.intro fun hv =>
        Triple.bind (assignPath_safe hH hΓ hp hI hv) fun _ => Triple.pure fun _ hρ => ⟨.unit, hρ⟩
  | .print e, _, _, _, _, _, h, hk => by
    cases h with
    | print he hT =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hk) fun _ => Triple.intro fun hv =>
        Triple.bind (printVal_safe hT hv) fun _ => Triple.pure fun _ hρ => ⟨.unit, hρ⟩
  | .matchE p arms, _, _, _, _, _, h, hk => by
    cases h with
    | matchE hΓ hI hp he hcov harms =>
      simp only [eval]
      refine Triple.bind (variantAt_safe hΓ hI hp he) fun kfs => ?_
      obtain ⟨k, fs⟩ := kfs
      refine Triple.intro fun ⟨Fs, hFs, hfs⟩ => ?_
      exact evalArms_safe hH arms harms hk hFs hfs
        (covers_mem hcov (List.getElem?_eq_some_iff.1 hFs).1) hΓ hI
  | .loop _ body, _, _, _, _, _, h, hk => by
    cases h with
    | loop hLI hbody hLI' =>
      simp only [eval]
      exact Triple.bind
        ((Triple.loop (Triple.bind (eval_safe hH body hbody hk) fun _ => Triple.intro fun hv =>
          (expectUnit_safe hv).post fun _ _ h => h.within hLI') _).weaken
            (fun _ h => h.within hLI) (fun _ _ h => h) (fun _ _ h => h))
        fun _ => Triple.pure fun _ hρ => ⟨.unit, hρ⟩
    | forever hLI hbody hLI' =>
      simp only [eval]
      exact Triple.bind
        ((Triple.forever (Triple.bind (eval_safe hH body hbody hk) fun _ => Triple.intro fun hv =>
          (expectUnit_safe hv).post fun _ _ h => h.within hLI') _).weaken
            (fun _ h => h.within hLI) (fun _ _ h => h) (fun _ _ h => h))
        fun _ => Triple.absurd fun _ h => h
  | .brk, _, _, _, _, _, h, _ => by
    cases h with
    | brk hB hBI => exact Triple.exit fun _ hρ => ⟨_, hB, hρ.within hBI⟩
  | .cont, _, _, _, _, _, h, _ => by
    cases h with
    | cont hL hLI => exact Triple.exit fun _ hρ => ⟨_, hL, hρ.within hLI⟩
  | .ret e, _, _, _, _, _, h, hk => by
    cases h with
    | ret hR he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hk) fun _ => Triple.intro fun hv =>
        Triple.exit fun _ hρ => ⟨_, ⟨_, hR, hv⟩, hρ.forget⟩
  | .coerce _ e, _, _, _, _, _, h, hk => by
    cases h with
    | coerce he =>
      simp only [eval]
      exact Triple.bind (eval_safe hH e he hk) fun _ => Triple.absurd fun _ h => ValTy.not_never h.1
theorem evalArgs_safe (hH : HSafe P H) {kp : Prop} :
    ∀ (as : Args) {Γ : Ctx} {I : Inits} {Ts : List Ty} {I' : Inits} {X : Exit → Env → Prop},
    HasTys P Γ I as Ts I' → (kp → keepsSelfs as = true) →
    Triple (Inv P kp Γ I) (evalArgs H as) (fun vs ρ => ValTys P vs Ts ∧ Inv P kp Γ I' ρ) X
  | .nil, _, _, _, _, _, h, _ => by
    cases h; exact Triple.pure fun _ hρ => ⟨ValTys.nil, hρ⟩
  | .cons e rest, _, _, _, _, _, h, hk => by
    obtain ⟨hke, hkr⟩ := kp_and hk
    cases h with
    | cons he hrest =>
      simp only [evalArgs]
      exact Triple.bind (Triple.noExit (eval_safe hH e he hke) fun _ _ h => ExitOk.noExit h)
        fun _ => Triple.bind (evalArgs_safe hH rest hrest hkr).frame fun _ =>
          Triple.intro fun hv => Triple.intro fun hvs =>
            Triple.pure fun _ hρ => ⟨ValTys.cons hv hvs, hρ⟩
/-- The arms of a `match` on place `p`, which holds variant `k` with the fields `fs`. -/
theorem evalArms_safe (hH : HSafe P H) {kp : Prop} :
    ∀ (arms : Arms) {K : Ctl} {Γ : Ctx} {I : Inits} {p : Place} {vs : List (List Ty)} {T : Ty}
      {I' : Inits} {k : Nat} {fs : List Val} {Fs : List Ty} {R : Ty},
    HasArms P K Γ I p vs arms T I' → (kp → keepsSelfArms p.slot arms = true) →
    vs[k]? = some Fs → ValTys P fs Fs → (arms.hasWild = true ∨ k ∈ arms.variants) →
    Γ p.slot = some R → I p.slot = true →
    Triple (Inv P kp Γ I) (evalArms H p k fs arms) (fun v ρ => ValTy P v T ∧ Inv P kp Γ I' ρ)
      (ExitOk P kp K Γ)
  | .nil, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, hcov, _, _ => by
    simp [Arms.hasWild, Arms.variants] at hcov
  | .wild body, _, _, _, _, _, _, _, _, _, _, _, h, hk, _, _, _, _, _ => by
    cases h with
    | wild hb =>
      simp only [evalArms]
      exact eval_safe hH body hb hk
  | .cons k' moves bs body rest, _, Γ, _, p, _, _, _, k, fs, Fs, _,
      h, hk, hFs, hfs, hcov, hΓ, hI => by
    obtain ⟨hk1, hkr⟩ := kp_and hk
    obtain ⟨hmv, hkb⟩ := kp_and hk1
    cases h with
    | cons hFs' hArm hbody hrest =>
      simp only [evalArms]
      split
      · rename_i e
        subst e
        rw [hFs] at hFs'; cases hFs'
        have h0 : kp → moves = true → p.slot ≠ 0 := fun hk hm e => by
          have := hmv hk; rw [hm, e] at this; simp at this
        refine Triple.fact (c := kp → ∀ b ∈ bs, b.2 ≠ 0)
          (fun ρ hρ hkp b hb => hρ.ne_zero (hArm.fresh b hb) hkp) fun hbs0 => ?_
        refine Triple.bind (openArm_safe hArm hfs hΓ hI h0) fun _ => ?_
        exact Triple.ensure (eval_safe hH body hbody hkb)
          (fun _ => Triple.intro fun hv =>
            (closeArm_safe hH bs hArm.fields hArm.fresh hArm.distinct hbs0).post
              fun _ _ h => ⟨hv, h.both_left⟩)
          (fun _ => ExitOk.scope fun J =>
            (closeArm_safe hH bs hArm.fields hArm.fresh hArm.distinct hbs0).post
              fun _ _ h => h.leave hArm.fresh)
      · rename_i hne
        refine (evalArms_safe hH rest hrest hkr hFs hfs ?_ hΓ hI).post
          fun _ _ h => ⟨h.1, h.2.both_right⟩
        rcases hcov with hw | hm
        · exact Or.inl hw
        · simp only [Arms.variants, List.mem_cons] at hm
          rcases hm with hm | hm
          · exact absurd hm.symm hne
          · exact Or.inr hm
end

/-! ## Functions and `Drop` impls -/

theorem inv_ofParams (hvs : ValTys P vs Ts) (hk : kp → vs ≠ []) :
    Inv P kp (Ctx.ofParams Ts) (Inits.ofParams Ts) (Env.ofArgs vs) := by
  refine ⟨fun x hx => ?_, fun x T hx => ?_, fun k => ?_⟩
  · simp only [Ctx.ofParams] at hx
    have : vs[x]? = none := List.getElem?_eq_none (by
      rw [hvs.1]; exact (List.getElem?_eq_none_iff.1 hx))
    simp only [Env.ofArgs, this]
  · simp only [Ctx.ofParams] at hx
    have hl : x < vs.length := by rw [hvs.1]; exact (List.getElem?_eq_some_iff.1 hx).1
    refine Or.inl ⟨vs[x], by simp only [Env.ofArgs, List.getElem?_eq_getElem hl], ?_⟩
    exact hvs.2 x _ T (List.getElem?_eq_getElem hl) hx
  · cases vs with
    | nil => exact absurd rfl (hk k)
    | cons v _ => exact ⟨v, rfl⟩

/-- What `endParams` needs: every slot below `k` holds a typed value or nothing. -/
def EndOk (P : Program) (k : Nat) (ρ : Env) : Prop :=
  ∀ x, x < k → ρ x = .moved ∨ ∃ v T, ρ x = .live v ∧ ValTy P v T

theorem EndOk.of_inv (h : Inv P kp (Ctx.ofParams Ts) J ρ) : EndOk P Ts.length ρ := by
  intro x hx
  have hΓ : Ctx.ofParams Ts x = some Ts[x] := by
    simp only [Ctx.ofParams, List.getElem?_eq_getElem hx]
  rcases h.typed x _ hΓ with ⟨v, hv, hvT⟩ | ⟨_, hm⟩
  · exact Or.inr ⟨v, _, hv, hvT⟩
  · exact Or.inl hm

theorem endParams_safe (hH : HSafe P H) :
    ∀ k, Triple (EndOk P k) (endParams H k) (fun _ _ => True) X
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

/-- No exit is left over when a frame is forgotten. -/
theorem good_runIn {m : M σ α} (h : Good (fun a _ => Q a) (fun _ _ => False) (m s tr)) :
    GoodV Q (M.runIn m s tr) := by
  rw [runIn_apply]
  revert h
  cases m s tr with
  | ok _ _ => exact id
  | exit _ _ _ => exact id
  | panic _ => intro; trivial
  | timeout _ => intro; trivial
  | stuck => exact id

/-- A body that may `return`, with the `return` caught. Nothing else can leave it. -/
theorem body_safe (hH : HSafe P H) (hbody : HasTy P { ret := some R } Γ I body R I')
    (hk : kp → keepsSelf body = true) :
    Triple (Inv P kp Γ I) (M.catchReturn (eval H body))
      (fun v ρ => ValTy P v R ∧ ∃ J, Inv P kp Γ J ρ) (fun _ _ => False) :=
  Triple.catchReturn ((eval_safe hH body hbody hk).post fun _ _ h => ⟨h.1, _, h.2⟩)
    (fun _ _ ⟨J, ⟨_, hR, hv⟩, h⟩ => by cases hR; exact ⟨hv, J, h⟩)
    (fun _ ⟨J, hA, _⟩ => by cases (show (none : Option Inits) = some J from hA))
    (fun _ ⟨J, hA, _⟩ => by cases (show (none : Option Inits) = some J from hA))

theorem runFn_safe (hH : HSafe P H) (hwt : WTFn P d) (hvs : ValTys P vs d.params) :
    GoodV (fun v => ValTy P v d.ret) (runFn H d vs tr) := by
  obtain ⟨I', hbody⟩ := hwt.typed
  unfold runFn
  rw [ite_eq_left hvs.1]
  apply good_runIn
  exact (Triple.ensure (body_safe (kp := False) hH hbody fun h => h.elim)
    (fun _ => Triple.intro fun hv => (endParams_safe hH _).weaken
      (fun _ ⟨_, h⟩ => EndOk.of_inv h) (fun _ _ _ => hv) (fun _ _ h => h))
    (fun _ => Triple.absurd fun _ h => h)) _ tr (inv_ofParams hvs fun h => h.elim)

/-- At the end of a `Drop` impl, `self` still holds a value, and it has its type. -/
theorem takeSelf_safe :
    Triple (fun ρ => ∃ J, Inv P True (Ctx.ofParams [.struct sid]) J ρ) (takeSlot 0)
      (fun v _ => ValTy P v (.struct sid)) X := by
  intro ρ tr ⟨J, hinv⟩
  obtain ⟨v, hv⟩ := hinv.keep trivial
  rcases hinv.typed 0 (.struct sid) (by simp [Ctx.ofParams]) with ⟨w, hw, hwT⟩ | ⟨_, hm⟩
  · simp only [takeSlot, bind_apply, get_apply, hw, put_apply, pure_apply]
    exact Good.ok hwT
  · rw [hm] at hv; cases hv

theorem runDropImpl_safe (hH : HSafe P H) (hwt : WTDropImpl P sid body)
    (hself : ValTy P self (.struct sid)) :
    GoodV (fun v => ValTy P v (.struct sid)) (runDropImpl H body self tr) := by
  obtain ⟨I', hbody⟩ := hwt.typed
  unfold runDropImpl
  apply good_runIn
  exact (Triple.bind (body_safe (kp := True) hH hbody fun _ => hwt.keeps) fun _ =>
    Triple.intro fun hr => Triple.bind (drop_safe hH hr) fun _ => takeSelf_safe) _ tr
    (inv_ofParams (ValTys.cons hself ValTys.nil) fun _ => List.cons_ne_nil _ _)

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
      | stuck => exact id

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
      | enum _ _ hlen hfs => exact dropAll_safe ih tr ⟨hlen, hfs⟩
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
          | stuck => exact id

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
