import RustSpec.Impl.Flatten
import RustSpec.Spec.Statements
/-!
# Flattening keeps the behaviour

The proof is a simulation, with the invariant described in `Impl/Flatten.lean`.
`N` is the first temporary of the function.

* A slot below `N` (a variable of the function) holds the same in both
  languages, or it is `absent` in `Drops` and clean in `Flat`: an exit skipped
  its `.dead`, while `Drops` ended its scope (`SlotOk`).
* The temporaries from `k` on are clean, and those in `[N, k)` hold what a
  reference environment says (`Temps`). For `expr e dst k`, that reference is
  the environment before, with the value of `e` in `dst` on a normal result.
* A slot that is `absent` in `Drops` stays so: at the end of a function, every
  variable that it declared is out of scope again.

The first layer shows this for `eval` and `exec`, by structural recursion on the
expression, for any handlers that agree whenever the `Drops` side is not stuck.
The second layer is an induction on fuel.
-/
namespace RustSpec
namespace FlattenProof
open Drops (Frame onEnv)
open Flatten

/-! ## The monad, applied to a state and a trace -/

theorem bind_apply (m : M σ α) (f : α → M σ β) (s : σ) (tr : Trace) :
    (m >>= f) s tr = match m s tr with
      | .ok (a, s') tr' => f a s' tr'
      | .exit x s' tr' => .exit x s' tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

@[simp] theorem pure_apply (a : α) (s : σ) (tr : Trace) :
    (pure a : M σ α) s tr = .ok (a, s) tr := rfl
@[simp] theorem get_apply (s : σ) (tr : Trace) : (M.get : M σ σ) s tr = .ok (s, s) tr := rfl
@[simp] theorem put_apply (s s' : σ) (tr : Trace) :
    (M.put s' : M σ Unit) s tr = .ok ((), s') tr := rfl
@[simp] theorem stuck_apply (s : σ) (tr : Trace) : (M.stuck : M σ α) s tr = .stuck := rfl
@[simp] theorem panic_apply (s : σ) (tr : Trace) : (M.panic : M σ α) s tr = .panic tr := rfl
@[simp] theorem timeout_apply (s : σ) (tr : Trace) :
    (M.timeout : M σ α) s tr = .timeout tr := rfl
@[simp] theorem exit_apply (x : Exit) (s : σ) (tr : Trace) :
    (M.exit x : M σ α) s tr = .exit x s tr := rfl
@[simp] theorem emit_apply (e : Event) (s : σ) (tr : Trace) :
    (M.emit e : M σ Unit) s tr = .ok ((), s) (e :: tr) := rfl

theorem lift_apply (f : Trace → Res α) (s : σ) (tr : Trace) :
    (M.lift f : M σ α) s tr = match f tr with
      | .ok a tr' => .ok (a, s) tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem onEnv_apply (m : M Env α) (fr : Frame) (tr : Trace) :
    onEnv m fr tr = match m fr.env tr with
      | .ok (a, ρ) tr' => .ok (a, { fr with env := ρ }) tr'
      | .exit x ρ tr' => .exit x { fr with env := ρ } tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem onEnv_ok {m : M Env α} {fr : Frame} (h : m fr.env tr = .ok (a, ρ) tr') :
    onEnv m fr tr = .ok (a, { fr with env := ρ }) tr' := by rw [onEnv_apply, h]

theorem onEnv_ns {m : M Env α} {fr : Frame} (h : onEnv m fr tr ≠ .stuck) : m fr.env tr ≠ .stuck := by
  intro h'; apply h; rw [onEnv_apply, h']

theorem bind_ok {m : M σ α} {f : α → M σ β} (h : m s tr = .ok (a, s') tr') :
    (m >>= f) s tr = f a s' tr' := by rw [bind_apply, h]
theorem bind_exit {m : M σ α} {f : α → M σ β} (h : m s tr = .exit x s' tr') :
    (m >>= f) s tr = .exit x s' tr' := by rw [bind_apply, h]
theorem bind_panic {m : M σ α} {f : α → M σ β} (h : m s tr = .panic tr') :
    (m >>= f) s tr = .panic tr' := by rw [bind_apply, h]
theorem bind_timeout {m : M σ α} {f : α → M σ β} (h : m s tr = .timeout tr') :
    (m >>= f) s tr = .timeout tr' := by rw [bind_apply, h]
theorem bind_stuck {m : M σ α} {f : α → M σ β} (h : m s tr = .stuck) :
    (m >>= f) s tr = .stuck := by rw [bind_apply, h]

theorem bind_ns {m : M σ α} {f : α → M σ β} (h : (m >>= f) s tr ≠ .stuck) : m s tr ≠ .stuck :=
  fun h' => h (bind_stuck h')

theorem bind_pure_apply (m : M σ α) (s : σ) (tr : Trace) :
    (m >>= fun a => pure a) s tr = m s tr := by
  rw [bind_apply]; cases m s tr <;> rfl

theorem noExit_eq {m : M σ α} (h : M.noExit m s tr ≠ .stuck) :
    M.noExit m s tr = m s tr ∧ ∀ x s' tr', m s tr ≠ .exit x s' tr' := by
  unfold M.noExit at h ⊢
  revert h; cases m s tr <;> simp

theorem ensure_ok {m : M σ α} {c : M σ Unit} (h : m s tr = .ok (a, s') tr') :
    M.ensure m c s tr = (c >>= fun _ => pure a) s' tr' := by
  unfold M.ensure; rw [h]; rfl
theorem ensure_exit {m : M σ α} {c : M σ Unit} (h : m s tr = .exit x s' tr') :
    M.ensure m c s tr = (c >>= fun _ => M.exit x) s' tr' := by
  unfold M.ensure; rw [h]; rfl

/-! ## Operations that do not look at the state -/

/-- What a computation that ignores the state can do: give a value without
touching the trace, panic, or get stuck; and it does the same for every state. -/
def PureCases (m : (σ : Type) → M σ α) : Prop :=
  (∃ w, ∀ (σ : Type) (s : σ) tr, m σ s tr = .ok (w, s) tr) ∨
  (∀ (σ : Type) (s : σ) tr, m σ s tr = .panic tr) ∨
  (∀ (σ : Type) (s : σ) tr, m σ s tr = .stuck)

theorem pure_ok (w : α) : PureCases (fun σ => (pure w : M σ α)) := .inl ⟨w, fun _ _ _ => rfl⟩
theorem pure_panic : PureCases (fun σ => (M.panic : M σ α)) := .inr (.inl fun _ _ _ => rfl)
theorem pure_stuck : PureCases (fun σ => (M.stuck : M σ α)) := .inr (.inr fun _ _ _ => rfl)

theorem pure_ite {c : Prop} [Decidable c] {m₁ m₂ : (σ : Type) → M σ α}
    (h₁ : c → PureCases m₁) (h₂ : ¬c → PureCases m₂) :
    PureCases (fun σ => if c then m₁ σ else m₂ σ) := by
  by_cases hc : c
  · simp only [hc, ↓reduceIte]; exact h₁ hc
  · simp only [hc, ↓reduceIte]; exact h₂ hc

theorem checked_cases (t : IntTy) (i : Int) : PureCases (fun σ => checked (σ := σ) t i) :=
  pure_ite (fun _ => pure_ok _) (fun _ => pure_panic)

theorem evalUn_cases (op : UnOp) (v : Val) : PureCases (fun σ => evalUn (σ := σ) op v) := by
  cases op <;> cases v <;> simp only [evalUn] <;>
    first
    | exact pure_stuck
    | exact pure_ok _
    | exact pure_ite (fun _ => checked_cases _ _) (fun _ => pure_stuck)

theorem evalInt_cases (op : BinOp) (t : IntTy) (a b : Int) :
    PureCases (fun σ => evalInt (σ := σ) op t a b) := by
  cases op <;> simp only [evalInt] <;>
    first
    | exact pure_ok _
    | exact checked_cases _ _
    | exact pure_ite (fun _ => pure_panic) (fun _ => checked_cases _ _)
    | exact pure_ite (fun _ => pure_panic)
        (fun _ => pure_ite (fun _ => checked_cases _ _) (fun _ => pure_panic))

theorem evalBin_cases (op : BinOp) (v w : Val) : PureCases (fun σ => evalBin (σ := σ) op v w) := by
  unfold evalBin
  split
  · exact pure_ite (fun _ => evalInt_cases _ _ _ _) (fun _ => pure_stuck)
  · exact pure_ok _
  · exact pure_ok _
  · exact pure_stuck

theorem unbox_cases (v : Val) : PureCases (fun σ => unbox (σ := σ) v) := by
  cases v <;> simp only [unbox] <;> first | exact pure_ok _ | exact pure_stuck

theorem buildStruct_cases (sid : Nat) (order : List Nat) (vs : List Val) :
    PureCases (fun σ => buildStruct (σ := σ) sid order vs) := by
  unfold buildStruct
  by_cases hc : order.length = vs.length
  · simp only [hc, ↓reduceIte]
    rcases List.mapM (fun i => (List.idxOf? i order).bind fun x => vs[x]?) (List.range vs.length)
      with _ | fs
    · exact pure_stuck
    · exact pure_ok _
  · simp only [hc, ↓reduceIte]
    exact pure_stuck

theorem printVal_cases (v : Val) :
    (∃ e, ∀ (σ : Type) (s : σ) tr, printVal v s tr = .ok ((), s) (e :: tr)) ∨
    (∀ (σ : Type) (s : σ) tr, printVal v s tr = .stuck) := by
  cases v <;> simp only [printVal] <;>
    first
    | exact .inl ⟨_, fun _ _ _ => rfl⟩
    | exact .inr fun _ _ _ => rfl

theorem expectUnit_cases (v : Val) :
    (v = .unit ∧ ∀ (σ : Type) (s : σ) tr, expectUnit v s tr = .ok ((), s) tr) ∨
    (∀ (σ : Type) (s : σ) tr, expectUnit v s tr = .stuck) := by
  cases v <;>
    first
    | exact .inl ⟨rfl, fun _ _ _ => rfl⟩
    | exact .inr fun _ _ _ => rfl

/-! ## Relating a Drops result to a Flat result -/

/-- Both sides end the same way with the same trace: on a normal result the values
and frames are related by `Q`, on an exit the frames by `X`. A stuck Drops side
relates to nothing. -/
def Rel (Q : α → β → Frame → Frame → Prop) (X : Frame → Frame → Prop) :
    Out Frame α → Out Frame β → Prop
  | .ok (a, f) tr, .ok (b, g) tr' => tr = tr' ∧ Q a b f g
  | .exit x f tr, .exit x' g tr' => tr = tr' ∧ x = x' ∧ X f g
  | .panic tr, .panic tr' => tr = tr'
  | .timeout tr, .timeout tr' => tr = tr'
  | _, _ => False

theorem rel_bind {m : M Frame α} {m' : M Frame β} {f : α → M Frame γ} {f' : β → M Frame δ}
    {Q : α → β → Frame → Frame → Prop} {R : γ → δ → Frame → Frame → Prop}
    {X Y : Frame → Frame → Prop}
    (h : (m >>= f) fd tr ≠ .stuck)
    (h1 : m fd tr ≠ .stuck → Rel Q X (m fd tr) (m' ff tr))
    (h2 : ∀ a b fd1 ff1 tr1, Q a b fd1 ff1 → f a fd1 tr1 ≠ .stuck →
      Rel R Y (f a fd1 tr1) (f' b ff1 tr1))
    (hx : ∀ fd1 ff1, X fd1 ff1 → Y fd1 ff1) :
    Rel R Y ((m >>= f) fd tr) ((m' >>= f') ff tr) := by
  have h1 := h1 (bind_ns h)
  rw [bind_apply] at h
  rw [bind_apply, bind_apply]
  cases hm : m fd tr with
  | ok p t =>
    obtain ⟨a, fd1⟩ := p
    rw [hm] at h1 h
    cases hm' : m' ff tr with
    | ok q t' =>
      obtain ⟨b, ff1⟩ := q
      rw [hm'] at h1
      obtain ⟨rfl, hq⟩ := h1
      exact h2 a b fd1 ff1 t hq h
    | _ => rw [hm'] at h1; exact h1.elim
  | exit x fd1 t =>
    rw [hm] at h1
    cases hm' : m' ff tr with
    | exit x' ff1 t' =>
      rw [hm'] at h1
      obtain ⟨rfl, rfl, hX⟩ := h1
      exact ⟨rfl, rfl, hx _ _ hX⟩
    | _ => rw [hm'] at h1; exact h1.elim
  | panic t =>
    rw [hm] at h1
    cases hm' : m' ff tr <;> rw [hm'] at h1 <;> first | exact h1.elim | exact h1
  | timeout t =>
    rw [hm] at h1
    cases hm' : m' ff tr <;> rw [hm'] at h1 <;> first | exact h1.elim | exact h1
  | stuck => rw [hm] at h1; exact h1.elim

theorem rel_mono {Q Q' : α → β → Frame → Frame → Prop} {X X' : Frame → Frame → Prop}
    {r : Out Frame α} {r' : Out Frame β}
    (h : Rel Q X r r') (hq : ∀ a b f g, Q a b f g → Q' a b f g) (hx : ∀ f g, X f g → X' f g) :
    Rel Q' X' r r' := by
  cases r with
  | ok p t => obtain ⟨a, f⟩ := p; cases r' with
    | ok q t' => obtain ⟨b, g⟩ := q; exact ⟨h.1, hq _ _ _ _ h.2⟩
    | _ => exact h.elim
  | exit x f t => cases r' with
    | exit x' g t' => exact ⟨h.1, h.2.1, hx _ _ h.2.2⟩
    | _ => exact h.elim
  | panic t => cases r' <;> first | exact h.elim | exact h
  | timeout t => cases r' <;> first | exact h.elim | exact h
  | stuck => exact h.elim

/-- `Drops` runs `m` where it may not exit; `Flat` runs it plainly. -/
theorem rel_bind_noExit {m : M Frame α} {m' : M Frame β} {f : α → M Frame γ}
    {f' : β → M Frame δ} {Q : α → β → Frame → Frame → Prop} {R : γ → δ → Frame → Frame → Prop}
    {X Y : Frame → Frame → Prop}
    (h : (M.noExit m >>= f) fd tr ≠ .stuck)
    (h1 : m fd tr ≠ .stuck → Rel Q X (m fd tr) (m' ff tr))
    (h2 : ∀ a b fd1 ff1 tr1, Q a b fd1 ff1 → f a fd1 tr1 ≠ .stuck →
      Rel R Y (f a fd1 tr1) (f' b ff1 tr1)) :
    Rel R Y ((M.noExit m >>= f) fd tr) ((m' >>= f') ff tr) := by
  obtain ⟨heq, hnx⟩ := noExit_eq (bind_ns h)
  have hm : m fd tr ≠ .stuck := by rw [← heq]; exact bind_ns h
  have hb : (M.noExit m >>= f) fd tr = (m >>= f) fd tr := by rw [bind_apply, heq]; rfl
  rw [hb] at h ⊢
  refine rel_bind (X := fun _ _ => False) h (fun _ => ?_) h2 (fun _ _ h => h.elim)
  have := h1 hm
  cases hr : m fd tr with
  | exit x f t => exact absurd hr (hnx x f t)
  | _ => rw [hr] at this; cases hr' : m' ff tr <;> rw [hr'] at this <;> exact this

/-- A loop, going around at most `n` times, keeps an invariant that each round keeps. -/
theorem rel_rounds {bD bF : M Frame Unit} {I : Frame → Frame → Prop}
    (hstep : ∀ fd ff tr, I fd ff → bD fd tr ≠ .stuck →
      Rel (fun _ _ fd' ff' => I fd' ff') I (bD fd tr) (bF ff tr)) :
    ∀ n fd ff tr, I fd ff → M.rounds bD n fd tr ≠ .stuck →
      Rel (fun _ _ fd' ff' => I fd' ff') I (M.rounds bD n fd tr) (M.rounds bF n ff tr)
  | 0, _, _, _, _, _ => rfl
  | n + 1, fd, ff, tr, hI, hns => by
    simp only [M.rounds] at hns ⊢
    have hb : bD fd tr ≠ .stuck := by intro h; rw [h] at hns; exact hns rfl
    have h1 := hstep fd ff tr hI hb
    cases hd : bD fd tr with
    | ok p t =>
      obtain ⟨_, fd1⟩ := p
      rw [hd] at h1 hns
      cases hf : bF ff tr with
      | ok q t' =>
        obtain ⟨_, ff1⟩ := q
        rw [hf] at h1
        obtain ⟨rfl, hI1⟩ := h1
        exact rel_rounds hstep n fd1 ff1 t hI1 hns
      | _ => rw [hf] at h1; exact h1.elim
    | exit x fd1 t =>
      rw [hd] at h1 hns
      cases hf : bF ff tr with
      | exit x' ff1 t' =>
        rw [hf] at h1
        obtain ⟨rfl, rfl, hI1⟩ := h1
        cases x with
        | brk => exact ⟨rfl, hI1⟩
        | cont => exact rel_rounds hstep n fd1 ff1 t hI1 hns
        | ret v => exact ⟨rfl, rfl, hI1⟩
      | _ => rw [hf] at h1; exact h1.elim
    | panic t =>
      rw [hd] at h1
      cases hf : bF ff tr <;> rw [hf] at h1 <;> first | exact h1.elim | exact h1
    | timeout t =>
      rw [hd] at h1
      cases hf : bF ff tr <;> rw [hf] at h1 <;> first | exact h1.elim | exact h1
    | stuck => exact absurd hd hb

/-! ## Slots -/

@[simp] theorem Env.set_apply (ρ : Env) (x : Nat) (s : Slot) (y : Nat) :
    ρ.set x s y = if y = x then s else ρ y := rfl

theorem set_ne {ρ : Env} (h : y ≠ x) : ρ.set x s y = ρ y := by simp [h]
theorem set_eq {ρ : Env} : ρ.set x s x = s := by simp

/-- Forgetting this slot leaks nothing. -/
def Clean (s : Slot) : Prop := ∀ v, s = .live v → v.needsDrop = false

theorem clean_moved : Clean .moved := fun _ h => by cases h
theorem clean_absent : Clean .absent := fun _ h => by cases h
theorem clean_unit : Clean (.live .unit) := fun _ h => by cases h; rfl

/-- A variable of the function: the same on both sides, or out of scope in `Drops`
and clean in `Flat`. -/
def SlotOk (sd sf : Slot) : Prop := sf = sd ∨ (sd = .absent ∧ Clean sf)

theorem SlotOk.eq (h : SlotOk sd sf) (hne : sd ≠ .absent) : sf = sd :=
  h.elim id fun h' => absurd h'.1 hne

theorem SlotOk.clean (h : SlotOk sd sf) (hc : Clean sd) : Clean sf :=
  h.elim (fun h' => h' ▸ hc) (·.2)

variable (N : Nat)

/-- The variables of the function, below `N`. -/
def AgreeE (ρd ρf : Env) : Prop := ∀ y, y < N → SlotOk (ρd y) (ρf y)

def Agree (fd ff : Frame) : Prop := ff.flags = fd.flags ∧ AgreeE N fd.env ff.env

variable {N}

theorem AgreeE.set (h : AgreeE N ρd ρf) : AgreeE N (ρd.set x s) (ρf.set x s) := fun y hy => by
  simp only [Env.set_apply]; split
  · exact .inl rfl
  · exact h y hy

/-- `Flat` changed only temporaries. -/
theorem AgreeE.congr (h : AgreeE N ρd ρf) (h' : ∀ y, y < N → ρf' y = ρf y) : AgreeE N ρd ρf' :=
  fun y hy => by rw [h' y hy]; exact h y hy

theorem AgreeE.setF (h : AgreeE N ρd ρf) (hx : N ≤ x) : AgreeE N ρd (ρf.set x s) :=
  h.congr fun _ _ => set_ne (by omega)

/-- `Drops` ended the scope of `x`, `Flat` did not. -/
theorem AgreeE.endL (h : AgreeE N ρd ρf) (hne : ρd x ≠ .absent) (hc : Clean (ρd x)) :
    AgreeE N (ρd.set x .absent) ρf := fun y hy => by
  by_cases hyx : y = x
  · subst hyx; rw [set_eq]; exact .inr ⟨rfl, (h y hy).clean hc⟩
  · rw [set_ne hyx]; exact h y hy

theorem AgreeE.eq (h : AgreeE N ρd ρf) (hx : x < N) (hne : ρd x ≠ .absent) : ρf x = ρd x :=
  (h x hx).eq hne

variable (N)

/-- The temporaries: clean from `k` on, and as in `ρ0` in `[N, k)`. -/
structure Temps (ρ0 : Env) (k : Nat) (ρ : Env) : Prop where
  clean : ∀ y, k ≤ y → Clean (ρ y)
  frame : ∀ y, N ≤ y → y < k → ρ y = ρ0 y

/-- After running code from `fd0`: the frames agree, `Drops` kept every `absent`
slot `absent`, and the temporaries are as `Temps N ρ0 k` says. -/
structure Tidy (fd0 : Frame) (ρ0 : Env) (k : Nat) (fd ff : Frame) : Prop where
  agree : Agree N fd ff
  absent : ∀ y, fd0.env y = .absent → fd.env y = .absent
  temps : Temps N ρ0 k ff.env

variable {N}

theorem Temps.refl (h : ∀ y, k ≤ y → Clean (ρ y)) : Temps N ρ k ρ := ⟨h, fun _ _ _ => rfl⟩

theorem Temps.comp (h2 : Temps N ρ1 j ρ2) (h1 : Temps N ρ0 k ρ1) (hkj : k ≤ j) (hN : N ≤ k) :
    Temps N ρ0 k ρ2 where
  clean y hy := if hj : j ≤ y then h2.clean y hj else by
    rw [h2.frame y (by omega) (by omega)]; exact h1.clean y hy
  frame y h1' h2' := by rw [h2.frame y h1' (by omega)]; exact h1.frame y h1' h2'

/-- Moving the value out of `k`. -/
theorem Temps.take (h : Temps N (ρ0.set k s) (k + 1) ρ) : Temps N ρ0 k (ρ.set k .moved) where
  clean y hy := by
    by_cases hyk : y = k
    · subst hyk; rw [set_eq]; exact clean_moved
    · rw [set_ne hyk]; exact h.clean y (by omega)
  frame y h1 h2 := by rw [set_ne (by omega), h.frame y h1 (by omega), set_ne (by omega)]

/-- `k` holds something clean that is no longer needed. -/
theorem Temps.release (h : Temps N (ρ0.set k s) (k + 1) ρ) (hs : Clean s) (hN : N ≤ k) :
    Temps N ρ0 k ρ where
  clean y hy := by
    by_cases hyk : y = k
    · subst hyk; rw [h.frame y hN (by omega), set_eq]; exact hs
    · exact h.clean y (by omega)
  frame y h1 h2 := by rw [h.frame y h1 (by omega), set_ne (by omega)]

/-- Declaring `x`, below `k`. -/
theorem Temps.decl (h : Temps N ρ0 k ρ) (hk : x < k) : Temps N (ρ0.set x s) k (ρ.set x s) where
  clean y hy := by rw [set_ne (by omega)]; exact h.clean y hy
  frame y h1 h2 := by
    by_cases hyx : y = x
    · subst hyx; rw [set_eq, set_eq]
    · rw [set_ne hyx, set_ne hyx]; exact h.frame y h1 h2

/-- Only the slots from `N` on matter. -/
theorem Temps.congr (h : Temps N ρ0 k ρ) (h0 : ∀ y, N ≤ y → ρ0' y = ρ0 y)
    (h1 : ∀ y, N ≤ y → ρ' y = ρ y) (hN : N ≤ k) : Temps N ρ0' k ρ' where
  clean y hy := by rw [h1 y (by omega)]; exact h.clean y hy
  frame y h1' h2' := by rw [h1 y h1', h0 y h1']; exact h.frame y h1' h2'

theorem Temps.low (h : Temps N ρ0 k ρ) (hx : x < N) (hN : N ≤ k) : Temps N ρ0 k (ρ.set x s) :=
  h.congr (fun _ _ => rfl) (fun _ _ => set_ne (by omega)) hN

/-- A first subexpression, run in `k`, left early. -/
theorem Tidy.up {fd ff fd1 ff1 : Frame} (h : Tidy N fd ff.env (k + 1) fd1 ff1) (hc : ∀ y, k ≤ y → Clean (ff.env y))
    (hN : N ≤ k) : Tidy N fd ff.env k fd1 ff1 :=
  ⟨h.agree, h.absent, h.temps.comp (Temps.refl hc) (by omega) hN⟩

/-! ## Operations on the variables of the function

Each depends only on what one slot holds, and changes only that slot. If `Drops`
is not stuck, the slot is not `absent`, so it is the same on both sides. -/

theorem takeSlot_live {ρ : Env} (h : ρ x = .live v) :
    Core.takeSlot x ρ tr = .ok (v, ρ.set x .moved) tr := by
  simp only [Core.takeSlot, bind_apply, get_apply, h]; rfl

theorem takeSlot_ns {ρ : Env} (h : Core.takeSlot x ρ tr ≠ .stuck) : ∃ v, ρ x = .live v := by
  simp only [Core.takeSlot, bind_apply, get_apply] at h
  cases hx : ρ x with
  | live v => exact ⟨v, rfl⟩
  | _ => rw [hx] at h; exact absurd rfl h

theorem readCopy_ns {ρ : Env} (h : Core.readCopy p ρ tr ≠ .stuck) : ∃ w, ρ p.slot ≠ .absent ∧
    ∀ ρ' : Env, ρ' p.slot = ρ p.slot → Core.readCopy p ρ' tr = .ok (w, ρ') tr := by
  simp only [Core.readCopy, bind_apply, get_apply] at h ⊢
  cases hx : ρ p.slot with
  | live v =>
    rw [hx] at h
    simp only at h
    cases hr : v.read p.path with
    | none => rw [hr] at h; exact absurd rfl h
    | some w =>
      rw [hr] at h
      simp only at h
      by_cases hc : w.isCopy
      · refine ⟨w, nofun, fun ρ' h' => ?_⟩
        rw [h']; simp only [hr, hc, ↓reduceIte, pure_apply]
      · simp [hc] at h
  | _ => rw [hx] at h; exact absurd rfl h

theorem variantAt_ns {ρ : Env} (h : Core.variantAt p ρ tr ≠ .stuck) : ∃ r, ρ p.slot ≠ .absent ∧
    ∀ ρ' : Env, ρ' p.slot = ρ p.slot → Core.variantAt p ρ' tr = .ok (r, ρ') tr := by
  simp only [Core.variantAt, bind_apply, get_apply] at h ⊢
  cases hx : ρ p.slot with
  | live v =>
    rw [hx] at h
    simp only at h
    cases hr : v.read p.path with
    | some w =>
      rw [hr] at h
      cases w with
      | enum _ k fs => exact ⟨(k, fs), nofun, fun ρ' h' => by rw [h']; simp only [hr]; rfl⟩
      | _ => exact absurd rfl h
    | none => rw [hr] at h; exact absurd rfl h
  | _ => rw [hx] at h; exact absurd rfl h

/-- `Flat.declare` on a clean slot. -/
theorem declF {ρ : Env} (h : Clean (ρ x)) :
    Flat.declare x v ρ tr = .ok ((), ρ.set x (.live v)) tr := by
  simp only [Flat.declare, bind_apply, get_apply]
  cases hx : ρ x with
  | live w => simp only [h w hx, Bool.false_eq_true, ↓reduceIte, put_apply]
  | _ => rfl

theorem declD_ns {ρ : Env} (h : Core.declare x v ρ tr ≠ .stuck) :
    ρ x = .absent ∧ Core.declare x v ρ tr = .ok ((), ρ.set x (.live v)) tr := by
  simp only [Core.declare, bind_apply, get_apply] at h ⊢
  cases hx : ρ x with
  | absent => exact ⟨rfl, rfl⟩
  | _ => rw [hx] at h; exact absurd rfl h

/-- `Core.declare` in `Drops`, `Flat.declare` in `Flat`. -/
theorem decl_sim {ρd ρf : Env} (hok : SlotOk (ρd x) (ρf x))
    (h : Core.declare x v ρd tr ≠ .stuck) :
    Core.declare x v ρd tr = .ok ((), ρd.set x (.live v)) tr ∧
      Flat.declare x v ρf tr = .ok ((), ρf.set x (.live v)) tr := by
  obtain ⟨ha, hD⟩ := declD_ns h
  refine ⟨hD, declF ?_⟩
  rcases hok with h' | h'
  · rw [h', ha]; exact clean_absent
  · exact h'.2

theorem endClean_ns {ρ : Env} (h : Drops.endClean x ρ tr ≠ .stuck) :
    ρ x ≠ .absent ∧ Clean (ρ x) ∧
      ∀ ρ' : Env, ρ' x = ρ x → Drops.endClean x ρ' tr = .ok ((), ρ'.set x .absent) tr := by
  simp only [Drops.endClean, bind_apply, get_apply] at h ⊢
  cases hx : ρ x with
  | live w =>
    rw [hx] at h
    cases hw : w.needsDrop with
    | true => simp [hw] at h
    | false =>
      refine ⟨nofun, fun _ h' => by cases h'; exact hw, fun ρ' h' => ?_⟩
      rw [h']; simp only [hw, Bool.false_eq_true, ↓reduceIte, put_apply]
  | moved => exact ⟨nofun, clean_moved, fun ρ' h' => by rw [h']; rfl⟩
  | absent => rw [hx] at h; exact absurd rfl h

theorem storeAt_ns {ρ : Env} (h : Drops.storeAt p v ρ tr ≠ .stuck) : ∃ s', ρ p.slot ≠ .absent ∧
    ∀ ρ' : Env, ρ' p.slot = ρ p.slot →
      Drops.storeAt p v ρ' tr = .ok ((), ρ'.set p.slot s') tr := by
  simp only [Drops.storeAt, bind_apply, get_apply] at h ⊢
  cases hx : ρ p.slot with
  | moved =>
    rw [hx] at h
    cases hp : p.path with
    | nil => exact ⟨_, nofun, fun ρ' h' => by rw [h']; rfl⟩
    | cons _ _ => rw [hp] at h; exact absurd rfl h
  | live old =>
    rw [hx] at h
    simp only at h
    cases hr : old.read p.path with
    | none => rw [hr] at h; exact absurd rfl h
    | some w =>
      cases hw : old.write p.path v with
      | none => rw [hr, hw] at h; exact absurd rfl h
      | some new =>
        rw [hr, hw] at h
        simp only at h
        cases hd : w.needsDrop with
        | true => simp [hd] at h
        | false =>
          refine ⟨.live new, nofun, fun ρ' h' => ?_⟩
          rw [h']; simp only [hr, hw, hd, Bool.false_eq_true, ↓reduceIte, put_apply]
  | absent => rw [hx] at h; exact absurd rfl h

theorem dropAt_ns {ρ : Env} {H : Handlers} (h : Drops.dropAt H p ρ tr ≠ .stuck) :
    ∃ s' w, ρ p.slot ≠ .absent ∧ ∀ (H' : Handlers) (ρ' : Env), ρ' p.slot = ρ p.slot →
      Drops.dropAt H' p ρ' tr = (M.lift (H'.drop w) : M Env Unit) (ρ'.set p.slot s') tr := by
  simp only [Drops.dropAt, bind_apply, get_apply] at h ⊢
  cases hx : ρ p.slot with
  | live old =>
    rw [hx] at h
    cases hp : p.path with
    | nil => exact ⟨_, _, nofun, fun H' ρ' h' => by rw [h']; rfl⟩
    | cons q qs =>
      rw [hp] at h
      simp only at h
      cases hr : old.read (q :: qs) with
      | none => rw [hr] at h; exact absurd rfl h
      | some w =>
        cases hw : old.write (q :: qs) .hole with
        | none => rw [hr, hw] at h; exact absurd rfl h
        | some new => exact ⟨_, _, nofun, fun H' ρ' h' => by rw [h']; simp only [hr, hw]; rfl⟩
  | _ => rw [hx] at h; exact absurd rfl h

/-! ## Ends of scopes -/

/-- `Core.closeArm Drops.endClean bs`: every variable of the pattern must be clean,
and becomes `absent`. -/
theorem closeArm_sim (bs : Core.Binds) {ρd ρf : Env} (hag : AgreeE N ρd ρf)
    (hb : bindsBound bs ≤ N) (h : Core.closeArm Drops.endClean bs ρd tr ≠ .stuck) :
    ∃ ρd', Core.closeArm Drops.endClean bs ρd tr = .ok ((), ρd') tr ∧ AgreeE N ρd' ρf ∧
      (∀ y, ρd' y = .absent ∨ (y ∉ bs.map Prod.snd ∧ ρd' y = ρd y)) ∧
      ∃ ρf', Core.closeArm Drops.endClean bs ρf tr = .ok ((), ρf') tr ∧ AgreeE N ρd' ρf' ∧
        ∀ y, N ≤ y → ρf' y = ρf y := by
  induction bs with
  | nil => exact ⟨ρd, rfl, hag, fun y => .inr ⟨nofun, rfl⟩, ρf, rfl, hag, fun _ _ => rfl⟩
  | cons b bs ih =>
    obtain ⟨i, x⟩ := b
    have hx : x < N := by simp only [bindsBound, List.foldr] at hb; omega
    have hb' : bindsBound bs ≤ N := by simp only [bindsBound, List.foldr] at hb ⊢; omega
    simp only [Core.closeArm] at h ⊢
    obtain ⟨ρd1, h1, hag1, habs1, ρf1, hf1, hagf1, hhi1⟩ := ih hb' (bind_ns h)
    rw [bind_ok h1] at h ⊢
    obtain ⟨hne, hc, hE⟩ := endClean_ns h
    refine ⟨_, hE ρd1 rfl, hag1.endL hne hc, fun y => ?_, ρf1.set x .absent, ?_, hagf1.set,
      fun y hy => by rw [set_ne (by omega)]; exact hhi1 y hy⟩
    · by_cases hyx : y = x
      · subst hyx; exact .inl set_eq
      · rw [set_ne hyx]
        rcases habs1 y with h' | ⟨h', h''⟩
        · exact .inl h'
        · exact .inr ⟨by simp only [List.map, List.mem_cons, not_or]; exact ⟨hyx, h'⟩, h''⟩
    · rw [bind_ok hf1]; exact hE ρf1 (hagf1.eq hx hne)

theorem closeArm_one (x : Nat) :
    Core.closeArm Drops.endClean [(0, x)] = Drops.endClean x := by
  funext ρ tr; rfl

theorem exec_deads (H : Handlers) :
    ∀ bs, Flat.exec H (deads bs) = onEnv (Core.closeArm Drops.endClean bs)
  | [] => by funext fr tr; rfl
  | (_, x) :: bs => by
    funext fr tr
    simp only [deads, Flat.exec, Core.closeArm, exec_deads H bs, bind_apply, onEnv_apply]
    cases Core.closeArm Drops.endClean bs fr.env tr <;> rfl

/-- Patterns: `Core.declare` in `Drops`, `Flat.declare` in `Flat`. -/
theorem bindFields_sim (moves : Bool) (fs : List Val) : ∀ (bs : Core.Binds) {ρd ρf : Env},
    AgreeE N ρd ρf → bindsBound bs ≤ N →
    Core.bindFields Core.declare moves fs bs ρd tr ≠ .stuck →
    ∃ ρd' ρf', Core.bindFields Core.declare moves fs bs ρd tr = .ok ((), ρd') tr ∧
      Core.bindFields Flat.declare moves fs bs ρf tr = .ok ((), ρf') tr ∧ AgreeE N ρd' ρf' ∧
      (∀ y, N ≤ y → ρf' y = ρf y) ∧ (∀ y, y ∉ bs.map Prod.snd → ρd' y = ρd y)
  | [], ρd, ρf, hag, _, _ => ⟨ρd, ρf, rfl, rfl, hag, fun _ _ => rfl, fun _ _ => rfl⟩
  | (i, x) :: bs, ρd, ρf, hag, hb, h => by
    have hx : x < N := by simp only [bindsBound, List.foldr] at hb; omega
    have hb' : bindsBound bs ≤ N := by simp only [bindsBound, List.foldr] at hb ⊢; omega
    simp only [Core.bindFields] at h ⊢
    cases hi : fs[i]? with
    | none => rw [hi] at h; exact absurd rfl h
    | some v =>
      rw [hi] at h
      simp only at h ⊢
      by_cases hc : (moves || v.isCopy) = true
      · simp only [hc, ↓reduceIte] at h ⊢
        obtain ⟨hD, hF⟩ := decl_sim (hag x hx) (bind_ns h)
        rw [bind_ok hD] at h ⊢
        rw [bind_ok hF]
        obtain ⟨ρd', ρf', h1, h2, h3, h4, h5⟩ := bindFields_sim moves fs bs hag.set hb' h
        refine ⟨ρd', ρf', h1, h2, h3, fun y hy => by rw [h4 y hy, set_ne (by omega)],
          fun y hy => ?_⟩
        simp only [List.map, List.mem_cons, not_or] at hy
        rw [h5 y hy.2, set_ne hy.1]
      · simp only [hc] at h; exact absurd rfl h

theorem openArm_sim {ρd ρf : Env} (hag : AgreeE N ρd ρf) (hp : p.slot < N)
    (hb : bindsBound bs ≤ N) (h : Core.openArm Core.declare p fs moves bs ρd tr ≠ .stuck) :
    ∃ ρd' ρf', Core.openArm Core.declare p fs moves bs ρd tr = .ok ((), ρd') tr ∧
      Core.openArm Flat.declare p fs moves bs ρf tr = .ok ((), ρf') tr ∧ AgreeE N ρd' ρf' ∧
      (∀ y, N ≤ y → ρf' y = ρf y) ∧
      (∀ y, ρd y = .absent → y ∉ bs.map Prod.snd → ρd' y = .absent) := by
  unfold Core.openArm at h ⊢
  cases moves with
  | false =>
    obtain ⟨ρd', ρf', h1, h2, h3, h4, h5⟩ := bindFields_sim false fs bs hag hb h
    exact ⟨ρd', ρf', h1, h2, h3, h4, fun y hy hy' => by rw [h5 y hy']; exact hy⟩
  | true =>
    simp only [↓reduceIte] at h ⊢
    split at h
    · rename_i hc
      simp only [hc, ↓reduceIte]
      obtain ⟨v, hv⟩ := takeSlot_ns (bind_ns h)
      have hvf : ρf p.slot = .live v := by rw [hag.eq hp (by rw [hv]; nofun), hv]
      rw [bind_ok (takeSlot_live hv)] at h ⊢
      rw [bind_ok (takeSlot_live hvf)]
      obtain ⟨ρd', ρf', h1, h2, h3, h4, h5⟩ := bindFields_sim true fs bs hag.set hb h
      refine ⟨ρd', ρf', h1, h2, h3, fun y hy => by rw [h4 y hy, set_ne (by omega)],
        fun y hy hy' => ?_⟩
      rw [h5 y hy', set_ne (by intro h'; subst h'; rw [hv] at hy; cases hy)]; exact hy
    · exact absurd rfl h

/-! ## The simulation relation -/

variable (N)

/-- After `args as k`: the values wait in their temporaries. Reading them with
`argOps as k` gives them back and leaves every temporary from `k` on clean. -/
structure PostA (as : Drops.Args) (fd0 : Frame) (ρ0 : Env) (k : Nat) (vs : List Val)
    (fd ff : Frame) : Prop where
  agree : Agree N fd ff
  absent : ∀ y, fd0.env y = .absent → fd.env y = .absent
  frame : ∀ y, N ≤ y → y < k → ff.env y = ρ0 y
  ops : ∀ (ρ : Env) tr, (∀ y, k ≤ y → ρ y = ff.env y) → ∃ ρ',
    Flat.operands (argOps as k) ρ tr = .ok (vs, ρ') tr ∧ (∀ y, y < k → ρ' y = ρ y) ∧
    ∀ y, k ≤ y → Clean (ρ' y)

/-- The handlers agree wherever the Drops side is not stuck, and loops may go around
equally often. -/
def HAgree (HD HF : Handlers) : Prop :=
  (∀ f vs tr, HD.call f vs tr ≠ .stuck → HF.call f vs tr = HD.call f vs tr) ∧
  (∀ v tr, HD.drop v tr ≠ .stuck → HF.drop v tr = HD.drop v tr) ∧ HF.rounds = HD.rounds

/-- `expr e dst k` does what `e` does. Before, `dst` and the temporaries from `k` on are
clean. -/
def SimE (HD HF : Handlers) (e : Drops.Expr) : Prop :=
  ∀ dst k fd ff tr, slotBound e ≤ N → N ≤ dst → dst < k → Agree N fd ff →
    Clean (ff.env dst) → (∀ y, k ≤ y → Clean (ff.env y)) →
    Drops.eval HD e fd tr ≠ .stuck →
    Rel (fun v (_ : Unit) => Tidy N fd (ff.env.set dst (.live v)) k) (Tidy N fd ff.env k)
      (Drops.eval HD e fd tr) (Flat.exec HF (expr e dst k) ff tr)

def SimA (HD HF : Handlers) (as : Drops.Args) : Prop :=
  ∀ k fd ff tr, slotBoundArgs as ≤ N → N ≤ k → Agree N fd ff →
    (∀ y, k ≤ y → Clean (ff.env y)) →
    Drops.evalArgs HD as fd tr ≠ .stuck →
    Rel (fun vs (_ : Unit) => PostA N as fd ff.env k vs) (fun _ _ => False)
      (Drops.evalArgs HD as fd tr) (Flat.exec HF (args as k) ff tr)

def SimArms (HD HF : Handlers) (as : Drops.Arms) : Prop :=
  ∀ p kv fs dst k fd ff tr, slotBoundArms as ≤ N → p.slot < N → N ≤ dst → dst < k →
    Agree N fd ff → Clean (ff.env dst) → (∀ y, k ≤ y → Clean (ff.env y)) →
    Drops.evalArms HD p kv fs as fd tr ≠ .stuck →
    Rel (fun v (_ : Unit) => Tidy N fd (ff.env.set dst (.live v)) k) (Tidy N fd ff.env k)
      (Drops.evalArms HD p kv fs as fd tr) (Flat.execArms HF p kv fs (arms as dst k) ff tr)

variable {N}

/-! ## Small steps in `Flat` -/

theorem exec_letS {H : Handlers} {ff : Frame} (hr : Flat.rvalue r ff.env tr = .ok (w, ρ) tr')
    (hc : Clean (ρ x)) :
    Flat.exec H (.letS x r) ff tr = .ok ((), { ff with env := ρ.set x (.live w) }) tr' := by
  simp only [Flat.exec, onEnv_apply, bind_apply, hr, declF hc]

theorem exec_letS_panic {H : Handlers} {ff : Frame} (hr : Flat.rvalue r ff.env tr = .panic tr') :
    Flat.exec H (.letS x r) ff tr = .panic tr' := by
  simp only [Flat.exec, onEnv_apply, bind_apply, hr]

theorem exec_unitTo {H : Handlers} {ff : Frame} (h : Clean (ff.env dst)) :
    Flat.exec H (unitTo dst) ff tr = .ok ((), { ff with env := ff.env.set dst (.live .unit) }) tr :=
  exec_letS rfl h

/-- The usual end of a case: `dst` is declared in `Flat`. -/
theorem tidy_fin {fd fd1 ff ff1 : Frame} {ρ : Env} (hfl : ff1.flags = fd1.flags)
    (hag : AgreeE N fd1.env ρ) (habs : ∀ y, fd.env y = .absent → fd1.env y = .absent)
    (hT : Temps N ff.env k ρ) (hN : N ≤ dst) (hk : dst < k) :
    Tidy N fd (ff.env.set dst (.live w)) k fd1 { ff1 with env := ρ.set dst (.live w) } :=
  ⟨⟨hfl, hag.setF hN⟩, habs, hT.decl hk⟩

/-! ## The cases of the simulation -/

section cases
variable {HD HF : Handlers}

theorem simE_leaf {e : Drops.Expr} (o : Flat.Operand) : SimE N HD HF e := sorry
theorem simE_un (op : UnOp) (e : Drops.Expr) (ih : SimE N HD HF e) :
    SimE N HD HF (.un op e) := sorry
theorem simE_bin (op : BinOp) (a b : Drops.Expr) (iha : SimE N HD HF a) (ihb : SimE N HD HF b) :
    SimE N HD HF (.bin op a b) := sorry
theorem simE_mkStruct (sid : Nat) (order : List Nat) (as : Drops.Args) (ih : SimA N HD HF as) :
    SimE N HD HF (.mkStruct sid order as) := sorry
theorem simE_mkEnum (eid v : Nat) (as : Drops.Args) (ih : SimA N HD HF as) :
    SimE N HD HF (.mkEnum eid v as) := sorry
theorem simE_boxNew (e : Drops.Expr) (ih : SimE N HD HF e) : SimE N HD HF (.boxNew e) := sorry
theorem simE_unbox (e : Drops.Expr) (ih : SimE N HD HF e) : SimE N HD HF (.unbox e) := sorry
theorem simE_call (hH : HAgree HD HF) (f : Nat) (as : Drops.Args) (ih : SimA N HD HF as) :
    SimE N HD HF (.call f as) := sorry
theorem simE_ite (c t e : Drops.Expr) (ihc : SimE N HD HF c) (iht : SimE N HD HF t)
    (ihe : SimE N HD HF e) : SimE N HD HF (.ite c t e) := sorry
theorem simE_letE (x : Nat) (i b : Drops.Expr) (ihi : SimE N HD HF i) (ihb : SimE N HD HF b) :
    SimE N HD HF (.letE x i b) := sorry
theorem simE_seq (a b : Drops.Expr) (iha : SimE N HD HF a) (ihb : SimE N HD HF b) :
    SimE N HD HF (.seq a b) := sorry
theorem simE_after (e c : Drops.Expr) (ihe : SimE N HD HF e) (ihc : SimE N HD HF c) :
    SimE N HD HF (.after e c) := sorry
theorem simE_store (p : Place) (e : Drops.Expr) (ih : SimE N HD HF e) :
    SimE N HD HF (.store p e) := sorry
theorem simE_drop (hH : HAgree HD HF) (p : Place) : SimE N HD HF (.drop p) := sorry
theorem simE_discard (hH : HAgree HD HF) (e : Drops.Expr) (ih : SimE N HD HF e) :
    SimE N HD HF (.discard e) := sorry
theorem simE_setFlag (x : Nat) (b : Bool) : SimE N HD HF (.setFlag x b) := sorry
theorem simE_ifFlag (x : Nat) (e : Drops.Expr) (ih : SimE N HD HF e) :
    SimE N HD HF (.ifFlag x e) := sorry
theorem simE_print (e : Drops.Expr) (ih : SimE N HD HF e) : SimE N HD HF (.print e) := sorry
theorem simE_matchE (p : Place) (as : Drops.Arms) (ih : SimArms N HD HF as) :
    SimE N HD HF (.matchE p as) := sorry
theorem simE_loop (hH : HAgree HD HF) (body : Drops.Expr) (ih : SimE N HD HF body) :
    SimE N HD HF (.loop body) := sorry
theorem simE_brk : SimE N HD HF .brk := sorry
theorem simE_cont : SimE N HD HF .cont := sorry
theorem simE_ret (e : Drops.Expr) (ih : SimE N HD HF e) : SimE N HD HF (.ret e) := sorry
theorem simA_nil : SimA N HD HF .nil := sorry
theorem simA_cons (e : Drops.Expr) (rest : Drops.Args) (ihe : SimE N HD HF e)
    (ihr : SimA N HD HF rest) : SimA N HD HF (.cons e rest) := sorry
theorem simArms_nil : SimArms N HD HF .nil := sorry
theorem simArms_wild (body : Drops.Expr) (ih : SimE N HD HF body) :
    SimArms N HD HF (.wild body) := sorry
theorem simArms_cons (v : Nat) (moves : Bool) (bs : Core.Binds) (body : Drops.Expr)
    (rest : Drops.Arms) (ihb : SimE N HD HF body) (ihr : SimArms N HD HF rest) :
    SimArms N HD HF (.cons v moves bs body rest) := sorry

end cases

/-! ## The whole simulation, by recursion on the expression -/

theorem sim_expr {HD HF : Handlers} (hH : HAgree HD HF) (e : Drops.Expr) : SimE N HD HF e :=
  Drops.Expr.rec (motive_1 := SimE N HD HF) (motive_2 := SimA N HD HF)
    (motive_3 := SimArms N HD HF)
    (fun t i => simE_leaf (.int t i)) (fun b => simE_leaf (.bool b)) (simE_leaf .unit)
    (fun p => simE_leaf (.copy p)) (fun x => simE_leaf (.move x))
    simE_un simE_bin simE_mkStruct simE_mkEnum simE_boxNew simE_unbox (simE_call hH)
    simE_ite simE_letE simE_seq simE_after simE_store (simE_drop hH) (simE_discard hH)
    simE_setFlag simE_ifFlag simE_print simE_matchE (simE_loop hH) simE_brk simE_cont simE_ret
    simA_nil simA_cons simArms_nil simArms_wild simArms_cons e

/-! ## Functions -/

theorem endParams_ok : ∀ n (ρ : Env) tr, Drops.endParams n ρ tr ≠ .stuck →
    (∀ y, y < n → Clean (ρ y)) ∧ ∃ ρ', Drops.endParams n ρ tr = .ok ((), ρ') tr
  | 0, ρ, _, _ => ⟨fun _ h => absurd h (Nat.not_lt_zero _), ρ, rfl⟩
  | n + 1, ρ, tr, hns => by
    simp only [Drops.endParams] at hns ⊢
    obtain ⟨_, hc, hE⟩ := endClean_ns (bind_ns hns)
    rw [bind_ok (hE ρ rfl)] at hns ⊢
    obtain ⟨hc', ρ', h'⟩ := endParams_ok n _ tr hns
    refine ⟨fun y hy => ?_, ρ', h'⟩
    by_cases hyn : y = n
    · subst hyn; exact hc
    · have := hc' y (by omega); rwa [set_ne hyn] at this

theorem allClean_ok {ρ : Env} (h : ∀ y, Clean (ρ y)) :
    ∀ n, Flat.allClean n ρ tr = .ok ((), ρ) tr
  | 0 => rfl
  | n + 1 => by
    simp only [Flat.allClean, bind_apply, get_apply]
    cases hρ : ρ n with
    | live v => simp only [h n v hρ, Bool.false_eq_true, ↓reduceIte]; exact allClean_ok h n
    | _ => exact allClean_ok h n

theorem runIn_ensure_ok {m : M σ α} {c : M σ Unit} (hm : m s tr = .ok (a, s1) tr1)
    (hc : c s1 tr1 = .ok ((), s2) tr1) : M.runIn (M.ensure m c) s tr = .ok a tr1 := by
  simp only [M.runIn, ensure_ok hm, bind_ok hc, pure_apply]

theorem runIn_ensure_ns {m : M σ α} {c : M σ Unit} (hm : m s tr = .ok (a, s1) tr1)
    (h : M.runIn (M.ensure m c) s tr ≠ .stuck) : c s1 tr1 ≠ .stuck := by
  intro h'; apply h; simp only [M.runIn, ensure_ok hm, bind_stuck h']

theorem catchReturn_ok {m : M σ Val} (hm : m s tr = .ok (a, s1) tr1) :
    M.catchReturn m s tr = .ok (a, s1) tr1 := by unfold M.catchReturn; rw [hm]
theorem catchReturn_ret {m : M σ Val} (hm : m s tr = .exit (.ret v) s1 tr1) :
    M.catchReturn m s tr = .ok (v, s1) tr1 := by unfold M.catchReturn; rw [hm]

theorem runIn_exit {m : M σ α} {c : M σ Unit} (hm : m s tr = .exit x s1 tr1)
    (hc : c s1 tr1 = .ok ((), s2) tr2) : M.runIn (M.ensure m c) s tr = .stuck := by
  unfold M.runIn; rw [ensure_exit hm, bind_ok hc]; rfl

theorem runIn_exit_ns {m : M σ α} {c : M σ Unit} (hm : m s tr = .exit x s1 tr1)
    (h : M.runIn (M.ensure m c) s tr ≠ .stuck) : c s1 tr1 ≠ .stuck := by
  intro h'; apply h; unfold M.runIn; rw [ensure_exit hm, bind_stuck h']

theorem runIn_panic {m : M σ Val} {c : M σ Unit} (hm : m s tr = .panic t) :
    M.runIn (M.ensure (M.catchReturn m) c) s tr = .panic t := by
  simp only [M.runIn, M.ensure, M.catchReturn, hm]

theorem runIn_timeout {m : M σ Val} {c : M σ Unit} (hm : m s tr = .timeout t) :
    M.runIn (M.ensure (M.catchReturn m) c) s tr = .timeout t := by
  simp only [M.runIn, M.ensure, M.catchReturn, hm]

theorem ofArgs_absent {vs : List Val} (h : vs.length ≤ y) : Env.ofArgs vs y = .absent := by
  simp [Env.ofArgs, List.getElem?_eq_none h]

theorem runFn_sim {HD HF : Handlers} (hH : HAgree HD HF) (d : Drops.FnDef) (vs : List Val)
    (tr : Trace) (hns : Drops.runFn HD d vs tr ≠ .stuck) :
    Flat.runFn HF (fn d) vs tr = Drops.runFn HD d vs tr := by
  unfold Drops.runFn at hns ⊢
  unfold Flat.runFn
  simp only [fn]
  by_cases hlen : vs.length = d.nparams
  · simp only [hlen, ↓reduceIte] at hns ⊢
    have hsb : slotBound d.body ≤ base d := Nat.le_max_right _ _
    have hfresh : ∀ y, d.nparams ≤ y → Env.ofArgs vs y = .absent := fun y hy =>
      ofArgs_absent (by omega)
    have hpar : d.nparams ≤ base d := Nat.le_max_left _ _
    have hsim := sim_expr hH d.body (base d) (base d + 1) ⟨Env.ofArgs vs, fun _ => false⟩
      ⟨Env.ofArgs vs, fun _ => false⟩ tr hsb (Nat.le_refl _) (Nat.lt_succ_self _)
      ⟨rfl, fun _ _ => .inl rfl⟩ (by dsimp only; rw [hfresh _ hpar]; exact clean_absent)
      (fun y hy => by dsimp only; rw [hfresh y (by omega)]; exact clean_absent)
      (fun h => hns (by simp only [M.runIn, M.ensure, M.catchReturn, h]))
    -- At the end, every slot is clean in `Flat`: below `base d` because the Drops slots
    -- are, wherever `endParams` succeeds.
    have hend : ∀ (fd1 ff1 : Frame) tr1, Agree (base d) fd1 ff1 →
        (∀ y, Env.ofArgs vs y = .absent → fd1.env y = .absent) →
        Drops.endParams d.nparams fd1.env tr1 ≠ .stuck → ∀ y, y < base d → Clean (ff1.env y) := by
      intro fd1 ff1 tr1 hag habs hep y hy
      refine (hag.2 y hy).clean ?_
      by_cases hy' : y < d.nparams
      · exact (endParams_ok _ _ _ hep).1 y hy'
      · rw [habs y (hfresh y (by omega))]; exact clean_absent
    cases hD : Drops.eval HD d.body ⟨Env.ofArgs vs, fun _ => false⟩ tr with
    | ok p t =>
      obtain ⟨v, fd1⟩ := p
      rw [hD] at hsim
      cases hF : Flat.exec HF (expr d.body (base d) (base d + 1))
        ⟨Env.ofArgs vs, fun _ => false⟩ tr with
      | ok q t' =>
        obtain ⟨_, ff1⟩ := q
        rw [hF] at hsim
        obtain ⟨rfl, hT⟩ := hsim
        have hcD := catchReturn_ok (m := Drops.eval HD d.body) hD
        have hep := onEnv_ns (runIn_ensure_ns hcD hns)
        obtain ⟨-, ρ', hρ'⟩ := endParams_ok _ _ _ hep
        have hv : ff1.env (base d) = .live v := by
          rw [hT.temps.frame _ (Nat.le_refl _) (Nat.lt_succ_self _), set_eq]
        have hcF : M.catchReturn (Flat.exec HF (expr d.body (base d) (base d + 1)) >>=
            fun _ => onEnv (Flat.operand (.move (base d)))) ⟨Env.ofArgs vs, fun _ => false⟩ tr =
            .ok (v, { ff1 with env := ff1.env.set (base d) .moved }) t :=
          catchReturn_ok (by rw [bind_ok hF]; exact onEnv_ok (takeSlot_live hv))
        rw [runIn_ensure_ok hcD (onEnv_ok hρ'), runIn_ensure_ok hcF (onEnv_ok (allClean_ok ?_ _))]
        intro y; dsimp only
        by_cases hy : y < base d
        · rw [set_ne (by omega)]; exact hend fd1 ff1 t hT.agree hT.absent hep y hy
        · by_cases hyb : y = base d
          · subst hyb; rw [set_eq]; exact clean_moved
          · rw [set_ne hyb]; exact hT.temps.clean y (by omega)
      | _ => rw [hF] at hsim; exact hsim.elim
    | exit x fd1 t =>
      rw [hD] at hsim
      cases hF : Flat.exec HF (expr d.body (base d) (base d + 1))
        ⟨Env.ofArgs vs, fun _ => false⟩ tr with
      | exit x' ff1 t' =>
        rw [hF] at hsim
        obtain ⟨rfl, rfl, hT⟩ := hsim
        cases x with
        | ret v =>
          have hcD := catchReturn_ret (m := Drops.eval HD d.body) hD
          have hep := onEnv_ns (runIn_ensure_ns hcD hns)
          obtain ⟨-, ρ', hρ'⟩ := endParams_ok _ _ _ hep
          have hcF : M.catchReturn (Flat.exec HF (expr d.body (base d) (base d + 1)) >>=
              fun _ => onEnv (Flat.operand (.move (base d)))) ⟨Env.ofArgs vs, fun _ => false⟩ tr =
              .ok (v, ff1) t :=
            catchReturn_ret (by rw [bind_exit hF])
          rw [runIn_ensure_ok hcD (onEnv_ok hρ'), runIn_ensure_ok hcF (onEnv_ok (allClean_ok ?_ _))]
          intro y
          by_cases hy : y < base d
          · exact hend fd1 ff1 t hT.agree hT.absent hep y hy
          · by_cases hyb : y = base d
            · subst hyb
              rw [hT.temps.frame _ (Nat.le_refl _) (Nat.lt_succ_self _)]
              dsimp only; rw [hfresh _ hpar]
              exact clean_absent
            · exact hT.temps.clean y (by omega)
        | brk =>
          have hm : M.catchReturn (Drops.eval HD d.body) ⟨Env.ofArgs vs, fun _ => false⟩ tr =
              .exit .brk fd1 t := by unfold M.catchReturn; rw [hD]
          obtain ⟨-, ρ', hρ'⟩ := endParams_ok _ _ _ (onEnv_ns (runIn_exit_ns hm hns))
          exact absurd (runIn_exit hm (onEnv_ok hρ')) hns
        | cont =>
          have hm : M.catchReturn (Drops.eval HD d.body) ⟨Env.ofArgs vs, fun _ => false⟩ tr =
              .exit .cont fd1 t := by unfold M.catchReturn; rw [hD]
          obtain ⟨-, ρ', hρ'⟩ := endParams_ok _ _ _ (onEnv_ns (runIn_exit_ns hm hns))
          exact absurd (runIn_exit hm (onEnv_ok hρ')) hns
      | _ => rw [hF] at hsim; exact hsim.elim
    | panic t =>
      rw [hD] at hsim
      cases hF : Flat.exec HF (expr d.body (base d) (base d + 1))
        ⟨Env.ofArgs vs, fun _ => false⟩ tr <;> rw [hF] at hsim <;> try exact hsim.elim
      subst hsim
      rw [runIn_panic hD, runIn_panic (bind_panic hF)]
    | timeout t =>
      rw [hD] at hsim
      cases hF : Flat.exec HF (expr d.body (base d) (base d + 1))
        ⟨Env.ofArgs vs, fun _ => false⟩ tr <;> rw [hF] at hsim <;> try exact hsim.elim
      subst hsim
      rw [runIn_timeout hD, runIn_timeout (bind_timeout hF)]
    | stuck => exact absurd hD (by intro h; rw [h] at hsim; exact hsim)
  · simp only [hlen, ↓reduceIte]

/-! ## Handlers, by induction on fuel -/

theorem dropAll_agree {HD HF : Handlers}
    (h : ∀ v tr, HD.drop v tr ≠ .stuck → HF.drop v tr = HD.drop v tr) :
    ∀ (vs : List Val) tr, dropAll HD vs tr ≠ .stuck → dropAll HF vs tr = dropAll HD vs tr
  | [], _, _ => rfl
  | v :: vs, tr, hns => by
    simp only [dropAll] at hns ⊢
    have hv : HD.drop v tr ≠ .stuck := by intro h'; rw [h'] at hns; exact hns rfl
    rw [h v tr hv]
    cases hr : HD.drop v tr with
    | ok _ tr' => rw [hr] at hns; exact dropAll_agree h vs tr' hns
    | _ => rfl

theorem join_map_map (o : Option (Option α)) (f : α → β) :
    (o.map (Option.map f)).join = o.join.map f := by
  cases o with
  | none => rfl
  | some o' => cases o' <;> rfl

theorem handlers_agree (D : Drops.Program) :
    ∀ n, HAgree (Drops.handlers D n) (Flat.handlers (flatten D) n)
  | 0 => ⟨fun _ _ _ _ => rfl, fun _ _ _ => rfl, rfl⟩
  | n + 1 => by
    have ih := handlers_agree D n
    refine ⟨fun f vs tr hns => ?_, fun v tr hns => ?_, rfl⟩
    · simp only [Drops.handlers, Flat.handlers] at hns ⊢
      rw [show (flatten D).fns = D.fns.map fn from rfl, List.getElem?_map]
      cases hf : D.fns[f]? with
      | none => rw [hf] at hns; exact absurd rfl hns
      | some d =>
        rw [hf] at hns
        exact runFn_sim ih d vs tr hns
    · simp only [Drops.handlers, Flat.handlers] at hns ⊢
      rw [show (flatten D).dropImpls = D.dropImpls.map (Option.map fn) from rfl]
      simp only [List.getElem?_map, join_map_map]
      cases v with
      | box w => exact ih.2.1 w tr hns
      | enum _ _ fs => exact dropAll_agree ih.2.1 fs tr hns
      | struct sid fs =>
        simp only [dropGlue] at hns ⊢
        cases hd : (D.dropImpls[sid]?).join with
        | none =>
          rw [hd] at hns
          exact dropAll_agree ih.2.1 fs tr hns
        | some d =>
          rw [hd] at hns
          simp only [Option.map] at hns ⊢
          have hr : Drops.runFn (Drops.handlers D n) d [.struct sid fs] tr ≠ .stuck := by
            intro h; rw [h] at hns; exact hns rfl
          rw [runFn_sim ih d _ tr hr]
          cases hrun : Drops.runFn (Drops.handlers D n) d [.struct sid fs] tr with
          | ok w tr' =>
            rw [hrun] at hns
            cases w with
            | struct _ fs' => exact dropAll_agree ih.2.1 fs' tr' hns
            | _ => rfl
          | _ => rfl
      | _ => rfl

end FlattenProof

namespace Theorems

theorem flatCorrect : Statements.FlatCorrect flatten := by
  intro D n hns
  unfold Drops.run at hns ⊢
  unfold Flat.run
  have hc : (Drops.handlers D n).call D.main [] [] ≠ .stuck := by
    intro h; rw [h] at hns; exact hns rfl
  rw [show (flatten D).main = D.main from rfl, (FlattenProof.handlers_agree D n).1 D.main [] [] hc]

end Theorems
end RustSpec
