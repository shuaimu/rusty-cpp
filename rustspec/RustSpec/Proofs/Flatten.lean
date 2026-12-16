import RustSpec.Impl.Flatten
import RustSpec.Spec.Statements
/-!
# Flattening keeps the behaviour

The proof is a simulation. While a function body runs, the Flat frame equals the
Drops frame on every slot below the first temporary, and on the flags. A
temporary that is not yet used is `absent`; a used one holds the value of its
subexpression until an operator moves it out, and afterwards it is `moved` or
holds a value that needs no dropping.

The first layer shows this for `eval` and `exec`, by structural recursion on the
expression, for any handlers that agree whenever the Drops side is not stuck.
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
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

@[simp] theorem pure_apply (a : α) (s : σ) (tr : Trace) : (pure a : M σ α) s tr = .ok (a, s) tr := rfl
@[simp] theorem get_apply (s : σ) (tr : Trace) : (M.get : M σ σ) s tr = .ok (s, s) tr := rfl
@[simp] theorem put_apply (s s' : σ) (tr : Trace) : (M.put s' : M σ Unit) s tr = .ok ((), s') tr := rfl
@[simp] theorem stuck_apply (s : σ) (tr : Trace) : (M.stuck : M σ α) s tr = .stuck := rfl
@[simp] theorem panic_apply (s : σ) (tr : Trace) : (M.panic : M σ α) s tr = .panic tr := rfl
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
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem bind_ok {m : M σ α} {f : α → M σ β} (h : m s tr = .ok (a, s') tr') :
    (m >>= f) s tr = f a s' tr' := by rw [bind_apply, h]
theorem bind_panic {m : M σ α} {f : α → M σ β} (h : m s tr = .panic tr') :
    (m >>= f) s tr = .panic tr' := by rw [bind_apply, h]
theorem bind_timeout {m : M σ α} {f : α → M σ β} (h : m s tr = .timeout tr') :
    (m >>= f) s tr = .timeout tr' := by rw [bind_apply, h]
theorem bind_stuck {m : M σ α} {f : α → M σ β} (h : m s tr = .stuck) :
    (m >>= f) s tr = .stuck := by rw [bind_apply, h]

theorem bind_ns {m : M σ α} {f : α → M σ β} (h : (m >>= f) s tr ≠ .stuck) : m s tr ≠ .stuck :=
  fun h' => h (bind_stuck h')

theorem bind_ns' {m : M σ α} {f : α → M σ β} (h : (m >>= f) s tr ≠ .stuck)
    (hm : m s tr = .ok (a, s') tr') : f a s' tr' ≠ .stuck := by rwa [bind_ok hm] at h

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

theorem buildStruct_cases (sid : Nat) (order : List Nat) (vs : List Val) :
    (∃ w, ∀ (σ : Type) (s : σ) tr, buildStruct sid order vs s tr = .ok (w, s) tr) ∨
    (∀ (σ : Type) (s : σ) tr, buildStruct sid order vs s tr = .stuck) := by
  unfold buildStruct
  by_cases hc : order.length = vs.length
  · simp only [hc, ↓reduceIte]
    rcases List.mapM (fun i => (List.idxOf? i order).bind fun x => vs[x]?) (List.range vs.length)
      with _ | fs
    · exact .inr fun _ _ _ => rfl
    · exact .inl ⟨_, fun _ _ _ => rfl⟩
  · simp only [hc, ↓reduceIte]
    exact .inr fun _ _ _ => rfl

theorem printVal_cases (v : Val) :
    (∃ e, ∀ (σ : Type) (s : σ) tr, printVal v s tr = .ok ((), s) (e :: tr)) ∨
    (∀ (σ : Type) (s : σ) tr, printVal v s tr = .stuck) := by
  cases v <;> simp only [printVal] <;>
    first
    | exact .inl ⟨_, fun _ _ _ => rfl⟩
    | exact .inr fun _ _ _ => rfl

theorem expectUnit_cases (v : Val) :
    (v = .unit ∧ ∀ (σ : Type) (s : σ) tr, Drops.expectUnit v s tr = .ok ((), s) tr) ∨
    (∀ (σ : Type) (s : σ) tr, Drops.expectUnit v s tr = .stuck) := by
  cases v <;>
    first
    | exact .inl ⟨rfl, fun _ _ _ => rfl⟩
    | exact .inr fun _ _ _ => rfl

/-! ## Relating a Drops result to a Flat result -/

/-- Both sides finish the same way with the same trace, and on success the
values and frames are related by `Q`. A stuck Drops side relates to nothing. -/
def Rel (Q : α → β → Frame → Frame → Prop) : Res (α × Frame) → Res (β × Frame) → Prop
  | .ok (a, f) tr, .ok (b, g) tr' => tr = tr' ∧ Q a b f g
  | .panic tr, .panic tr' => tr = tr'
  | .timeout tr, .timeout tr' => tr = tr'
  | _, _ => False

theorem rel_bind {m : M Frame α} {m' : M Frame β} {f : α → M Frame γ} {f' : β → M Frame δ}
    {Q : α → β → Frame → Frame → Prop} {R : γ → δ → Frame → Frame → Prop}
    (h : (m >>= f) fd tr ≠ .stuck)
    (h1 : m fd tr ≠ .stuck → Rel Q (m fd tr) (m' ff tr))
    (h2 : ∀ a b fd1 ff1 tr1, Q a b fd1 ff1 → f a fd1 tr1 ≠ .stuck →
      Rel R (f a fd1 tr1) (f' b ff1 tr1)) :
    Rel R ((m >>= f) fd tr) ((m' >>= f') ff tr) := by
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
  | panic t =>
    rw [hm] at h1
    cases hm' : m' ff tr <;> rw [hm'] at h1 <;> first | exact h1.elim | exact h1
  | timeout t =>
    rw [hm] at h1
    cases hm' : m' ff tr <;> rw [hm'] at h1 <;> first | exact h1.elim | exact h1
  | stuck => rw [hm] at h1; exact h1.elim

theorem rel_mono {Q Q' : α → β → Frame → Frame → Prop} {r : Res (α × Frame)} {r' : Res (β × Frame)}
    (h : Rel Q r r') (hq : ∀ a b f g, Q a b f g → Q' a b f g) : Rel Q' r r' := by
  cases r with
  | ok p t => obtain ⟨a, f⟩ := p; cases r' with
    | ok q t' => obtain ⟨b, g⟩ := q; exact ⟨h.1, hq _ _ _ _ h.2⟩
    | _ => exact h.elim
  | panic t => cases r' <;> first | exact h.elim | exact h
  | timeout t => cases r' <;> first | exact h.elim | exact h
  | stuck => exact h.elim

theorem bind_unit_apply (m : M σ Unit) (s : σ) (tr : Trace) :
    (m >>= fun _ => (pure () : M σ Unit)) s tr = m s tr := by
  rw [bind_apply]; cases m s tr <;> rfl

/-- A handler result, run without access to either frame. -/
theorem rel_lift {g g' : Trace → Res α} (hg : g tr ≠ .stuck → g' tr = g tr)
    (hns : (M.lift g : M Frame α) fd tr ≠ .stuck) :
    Rel (fun a b fd' ff' => a = b ∧ fd' = fd ∧ ff' = ff) ((M.lift g : M Frame α) fd tr)
      ((M.lift g' : M Frame α) ff tr) := by
  have hg' : g tr ≠ .stuck := by intro h; apply hns; rw [lift_apply, h]
  rw [lift_apply, lift_apply, hg hg']
  cases h : g tr with
  | ok a t => exact ⟨rfl, rfl, rfl, rfl⟩
  | panic t => rfl
  | timeout t => rfl
  | stuck => exact absurd h hg'

/-! ## The simulation relation -/

@[simp] theorem Env.set_apply (ρ : Env) (x : Nat) (s : Slot) (y : Nat) :
    ρ.set x s y = if y = x then s else ρ y := rfl

variable (N : Nat)

/-- Below the first temporary `N`, and on the flags, the frames are equal. -/
def Agree (fd ff : Frame) : Prop := ff.flags = fd.flags ∧ ∀ y, y < N → ff.env y = fd.env y

/-- Forgetting this slot leaks nothing. -/
def Clean (s : Slot) : Prop := ∀ v, s = .live v → v.needsDrop = false

/-- After `expr e dst k`, starting from `fd0` and `ff0`. -/
structure PostE (fd0 ff0 : Frame) (dst k k' : Nat) (v : Val) (fd ff : Frame) : Prop where
  agree : Agree N fd ff
  absent : ∀ y, fd0.env y = .absent → fd.env y = .absent
  hdst : ff.env dst = .live v
  clean : ∀ y, k ≤ y → y < k' → Clean (ff.env y)
  fresh : ∀ y, k' ≤ y → ff.env y = .absent
  frame : ∀ y, N ≤ y → y < k → y ≠ dst → ff.env y = ff0.env y

/-- After `args as k`, starting from `fd0` and `ff0`. The values are still in
their temporaries; `ops` says that reading them with `argOps as k` gives them
back and leaves only clean temporaries behind. -/
structure PostA (as : Drops.Args) (fd0 ff0 : Frame) (k : Nat) (vs : List Val) (fd ff : Frame) :
    Prop where
  agree : Agree N fd ff
  absent : ∀ y, fd0.env y = .absent → fd.env y = .absent
  fresh : ∀ y, k + sizeArgs as ≤ y → ff.env y = .absent
  frame : ∀ y, N ≤ y → y < k → ff.env y = ff0.env y
  ops : ∀ (ρ : Env) tr, (∀ y, k ≤ y → ρ y = ff.env y) → ∃ ρ',
    Flat.operands (argOps as k) ρ tr = .ok (vs, ρ') tr ∧ (∀ y, y < k → ρ' y = ρ y) ∧
    (∀ y, k + sizeArgs as ≤ y → ρ' y = ρ y) ∧ ∀ y, k ≤ y → y < k + sizeArgs as → Clean (ρ' y)

/-- The handlers agree wherever the Drops side is not stuck. -/
def HAgree (HD HF : Handlers) : Prop :=
  (∀ f vs tr, HD.call f vs tr ≠ .stuck → HF.call f vs tr = HD.call f vs tr) ∧
  (∀ v tr, HD.drop v tr ≠ .stuck → HF.drop v tr = HD.drop v tr)

def SimE (HD HF : Handlers) (e : Drops.Expr) : Prop :=
  ∀ dst k fd ff tr, slotBound e ≤ N → N ≤ dst → dst < k → Agree N fd ff →
    ff.env dst = .absent → (∀ y, k ≤ y → ff.env y = .absent) →
    Drops.eval HD e fd tr ≠ .stuck →
    Rel (fun v (_ : Unit) fd' ff' => PostE N fd ff dst k (k + size e) v fd' ff')
      (Drops.eval HD e fd tr) (Flat.exec HF (expr e dst k) ff tr)

def SimA (HD HF : Handlers) (as : Drops.Args) : Prop :=
  ∀ k fd ff tr, slotBoundArgs as ≤ N → N ≤ k → Agree N fd ff →
    (∀ y, k ≤ y → ff.env y = .absent) →
    Drops.evalArgs HD as fd tr ≠ .stuck →
    Rel (fun vs (_ : Unit) fd' ff' => PostA N as fd ff k vs fd' ff')
      (Drops.evalArgs HD as fd tr) (Flat.exec HF (args as k) ff tr)

/-! ## Small steps -/

theorem agree_setF {fd ff : Frame} (h : Agree N fd ff) (hx : N ≤ x) :
    Agree N fd { ff with env := ff.env.set x s } :=
  ⟨h.1, fun y hy => by simp only [Env.set_apply]; split
                       · omega
                       · exact h.2 y hy⟩

theorem agree_set {fd ff : Frame} (h : Agree N fd ff) :
    Agree N { fd with env := fd.env.set x s } { ff with env := ff.env.set x s } :=
  ⟨h.1, fun y hy => by simp only [Env.set_apply]; split
                       · rfl
                       · exact h.2 y hy⟩

/-- `letS dst r`, once `r` is evaluated. -/
theorem exec_letS {H : Handlers} {ff : Frame} {r : Flat.Rvalue} :
    Flat.exec H (.letS dst r) ff tr = (match Flat.rvalue r ff.env tr with
      | .ok (w, ρ) tr' => match ρ dst with
        | .absent => .ok ((), { ff with env := ρ.set dst (.live w) }) tr'
        | _ => .stuck
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck) := by
  simp only [Flat.exec, onEnv_apply, bind_apply]
  cases Flat.rvalue r ff.env tr with
  | ok p t =>
    obtain ⟨w, ρ⟩ := p
    simp only [Core.declare, bind_apply, get_apply]
    cases ρ dst <;> rfl
  | _ => rfl

theorem set_ne {ρ : Env} (h : y ≠ x) : ρ.set x s y = ρ y := by simp [h]
theorem set_eq {ρ : Env} : ρ.set x s x = s := by simp

/-- The slot an operand reads is below `N`. -/
def OpBelow : Flat.Operand → Prop
  | .copy p => p.slot < N
  | .move x => x < N
  | _ => True

theorem operand_agree (o : Flat.Operand) (ho : OpBelow N o) {ρd ρf : Env}
    (hag : ∀ y, y < N → ρf y = ρd y) (hns : Flat.operand o ρd tr ≠ .stuck) :
    ∃ v ρd' ρf', Flat.operand o ρd tr = .ok (v, ρd') tr ∧ Flat.operand o ρf tr = .ok (v, ρf') tr ∧
      (∀ y, y < N → ρf' y = ρd' y) ∧ (∀ y, N ≤ y → ρf' y = ρf y) ∧
      (∀ y, ρd y = .absent → ρd' y = .absent) := by
  cases o with
  | int t i => exact ⟨_, _, _, rfl, rfl, hag, fun _ _ => rfl, fun _ h => h⟩
  | bool b => exact ⟨_, _, _, rfl, rfl, hag, fun _ _ => rfl, fun _ h => h⟩
  | unit => exact ⟨_, _, _, rfl, rfl, hag, fun _ _ => rfl, fun _ h => h⟩
  | copy p =>
    have hx := hag p.slot ho
    simp only [Flat.operand, Core.readCopy, bind_apply, get_apply] at hns ⊢
    rw [hx]
    cases hs : ρd p.slot with
    | live v =>
      rw [hs] at hns
      simp only at hns ⊢
      cases hr : v.read p.path with
      | some w =>
        rw [hr] at hns
        simp only at hns ⊢
        split
        · exact ⟨_, _, _, rfl, rfl, hag, fun _ _ => rfl, fun _ h => h⟩
        · rename_i hc; simp [hc] at hns
      | none => rw [hr] at hns; exact absurd rfl hns
    | _ => rw [hs] at hns; exact absurd rfl hns
  | move x =>
    have ho : x < N := ho
    have hx := hag x ho
    simp only [Flat.operand, Core.takeSlot, bind_apply, get_apply] at hns ⊢
    rw [hx]
    cases hs : ρd x with
    | live v =>
      refine ⟨_, _, _, rfl, rfl, ?_, ?_, ?_⟩
      · intro y hy; simp only [Env.set_apply]; split
        · rfl
        · exact hag y hy
      · intro y hy; exact set_ne (by omega)
      · intro y hy; simp only [Env.set_apply]; split
        · subst_vars; rw [hs] at hy; cases hy
        · exact hy
    | _ => rw [hs] at hns; exact absurd rfl hns

theorem onEnv_ns {m : M Env α} {fr : Frame} (h : onEnv m fr tr ≠ .stuck) : m fr.env tr ≠ .stuck := by
  intro h'; apply h; rw [onEnv_apply, h']

theorem takeSlot_live {ρ : Env} (h : ρ k = .live v) :
    Core.takeSlot k ρ tr = .ok (v, ρ.set k .moved) tr := by
  simp only [Core.takeSlot, bind_apply, get_apply, h]; rfl

theorem clean_moved : Clean .moved := fun _ h => by cases h
theorem clean_absent : Clean .absent := fun _ h => by cases h

/-- The usual end of a case: `dst` is set in an environment `ρ` that is clean
where it has to be. -/
theorem post_final {fd0 ff0 fd1 ff1 : Frame} {ρ : Env}
    (hag : Agree N fd1 ff1) (habs : ∀ y, fd0.env y = .absent → fd1.env y = .absent)
    (hlo : ∀ y, y < N → ρ y = ff1.env y) (hclean : ∀ y, k ≤ y → y < k' → Clean (ρ y))
    (hfresh : ∀ y, k' ≤ y → ρ y = .absent)
    (hframe : ∀ y, N ≤ y → y < k → y ≠ dst → ρ y = ff0.env y) (hN : N ≤ dst) (hk : dst < k)
    (hkk : k ≤ k') :
    PostE N fd0 ff0 dst k k' w fd1 { ff1 with env := ρ.set dst (.live w) } where
  agree := ⟨hag.1, fun y hy => by
    dsimp only; rw [set_ne (by omega), hlo y hy]; exact hag.2 y hy⟩
  absent := habs
  hdst := set_eq
  clean y h1 h2 := by dsimp only; rw [set_ne (by omega)]; exact hclean y h1 h2
  fresh y h := by
    dsimp only; rw [set_ne (by omega)]; exact hfresh y (by omega)
  frame y h1 h2 h3 := by dsimp only; rw [set_ne h3]; exact hframe y h1 h2 h3

/-! ## Operations on one variable below `N`

Each depends only on what that variable holds, and changes only that variable,
so it does the same on both sides. -/

theorem declare_agree {ρd ρf : Env} (hx : ρf x = ρd x) (hns : Core.declare x v ρd tr ≠ .stuck) :
    ρd x = .absent ∧ Core.declare x v ρd tr = .ok ((), ρd.set x (.live v)) tr ∧
      Core.declare x v ρf tr = .ok ((), ρf.set x (.live v)) tr := by
  simp only [Core.declare, bind_apply, get_apply] at hns ⊢
  rw [hx]
  cases h : ρd x with
  | absent => exact ⟨rfl, rfl, rfl⟩
  | _ => rw [h] at hns; exact absurd rfl hns

theorem endClean_agree {ρd ρf : Env} (hx : ρf x = ρd x) (hns : Drops.endClean x ρd tr ≠ .stuck) :
    Drops.endClean x ρd tr = .ok ((), ρd.set x .absent) tr ∧
      Drops.endClean x ρf tr = .ok ((), ρf.set x .absent) tr := by
  simp only [Drops.endClean, bind_apply, get_apply] at hns ⊢
  rw [hx]
  cases h : ρd x with
  | live w =>
    rw [h] at hns
    cases hw : w.needsDrop with
    | true => simp [hw] at hns
    | false => simp only [hw]; exact ⟨rfl, rfl⟩
  | moved => exact ⟨rfl, rfl⟩
  | absent => rw [h] at hns; exact absurd rfl hns

theorem storeAt_agree {ρd ρf : Env} (hx : ρf p.slot = ρd p.slot)
    (hns : Drops.storeAt p v ρd tr ≠ .stuck) : ∃ s', ρd p.slot ≠ .absent ∧
      Drops.storeAt p v ρd tr = .ok ((), ρd.set p.slot s') tr ∧
      Drops.storeAt p v ρf tr = .ok ((), ρf.set p.slot s') tr := by
  simp only [Drops.storeAt, bind_apply, get_apply] at hns ⊢
  rw [hx]
  cases h : ρd p.slot with
  | moved =>
    rw [h] at hns
    cases hp : p.path with
    | nil => exact ⟨_, nofun, rfl, rfl⟩
    | cons _ _ => rw [hp] at hns; exact absurd rfl hns
  | live old =>
    rw [h] at hns
    simp only at hns ⊢
    cases hr : old.read p.path with
    | none => rw [hr] at hns; exact absurd rfl hns
    | some w =>
      cases hw : old.write p.path v with
      | none => rw [hr, hw] at hns; exact absurd rfl hns
      | some new =>
        rw [hr, hw] at hns
        simp only at hns ⊢
        cases hd : w.needsDrop with
        | true => simp [hd] at hns
        | false => exact ⟨_, nofun, rfl, rfl⟩
  | absent => rw [h] at hns; exact absurd rfl hns

theorem dropAt_agree {ρd ρf : Env} {H H' : Handlers} (hx : ρf p.slot = ρd p.slot)
    (hns : Drops.dropAt H p ρd tr ≠ .stuck) : ∃ s' w, ρd p.slot ≠ .absent ∧
      Drops.dropAt H p ρd tr = (M.lift (H.drop w) : M Env Unit) (ρd.set p.slot s') tr ∧
      Drops.dropAt H' p ρf tr = (M.lift (H'.drop w) : M Env Unit) (ρf.set p.slot s') tr := by
  simp only [Drops.dropAt, bind_apply, get_apply] at hns ⊢
  rw [hx]
  cases h : ρd p.slot with
  | live old =>
    rw [h] at hns
    cases hp : p.path with
    | nil => exact ⟨_, _, nofun, rfl, rfl⟩
    | cons q qs =>
      rw [hp] at hns
      simp only at hns ⊢
      cases hr : old.read (q :: qs) with
      | none => rw [hr] at hns; exact absurd rfl hns
      | some w =>
        cases hw : old.write (q :: qs) .hole with
        | none => rw [hr, hw] at hns; exact absurd rfl hns
        | some new => exact ⟨_, _, nofun, rfl, rfl⟩
  | _ => rw [h] at hns; exact absurd rfl hns

theorem exec_unitTo {H : Handlers} {ff : Frame} (h : ff.env dst = .absent) :
    Flat.exec H (unitTo dst) ff tr = .ok ((), { ff with env := ff.env.set dst (.live .unit) }) tr := by
  rw [unitTo, exec_letS]; simp only [Flat.rvalue, Flat.operand, pure_apply, h]

theorem exec_unitTo' {H : Handlers} {ρ : Env} {fl : Nat → Bool} (h : ρ dst = .absent) :
    Flat.exec H (unitTo dst) ⟨ρ, fl⟩ tr = .ok ((), ⟨ρ.set dst (.live .unit), fl⟩) tr :=
  exec_unitTo (ff := ⟨ρ, fl⟩) h

theorem clean_unit : Clean (.live .unit) := fun _ h => by cases h; rfl

theorem get_bind_apply (f : σ → M σ β) (s : σ) (tr : Trace) :
    (M.get >>= f) s tr = f s s tr := rfl

/-- After the condition of an `if` (in `k`, moved out) and one branch. -/
theorem post_branch {fd0 ff0 fd1 ff1 fd2 ff2 : Frame}
    (hpc : PostE N fd0 ff0 k (k + 1) k1 cv fd1 ff1)
    (hb : PostE N fd1 { ff1 with env := ff1.env.set k .moved } dst j j' r fd2 ff2)
    (hN : N ≤ dst) (hk : dst < k) (h1 : k + 1 ≤ k1) (hj : k1 ≤ j) (hK : j' ≤ K) :
    PostE N fd0 ff0 dst k K r fd2 ff2 where
  agree := hb.agree
  absent y h := hb.absent y (hpc.absent y h)
  hdst := hb.hdst
  clean y h1' h2' := by
    by_cases hy : y < j
    · rw [hb.frame y (by omega) hy (by omega)]; dsimp only
      by_cases hyk : y = k
      · subst hyk; rw [set_eq]; exact clean_moved
      · rw [set_ne hyk]
        by_cases hy1 : y < k1
        · exact hpc.clean y (by omega) hy1
        · rw [hpc.fresh y (by omega)]; exact clean_absent
    · by_cases hy' : y < j'
      · exact hb.clean y (by omega) hy'
      · rw [hb.fresh y (by omega)]; exact clean_absent
  fresh y h := hb.fresh y (by omega)
  frame y h1' h2' h3' := by
    rw [hb.frame y h1' (by omega) h3']; dsimp only
    rw [set_ne (by omega)]; exact hpc.frame y h1' (by omega) (by omega)

/-! ## The cases of the simulation -/

section cases
variable {N} {HD HF : Handlers}

theorem simE_leaf {e : Drops.Expr} (o : Flat.Operand)
    (he : ∀ fd tr, Drops.eval HD e fd tr = onEnv (Flat.operand o) fd tr)
    (hexpr : ∀ dst k, expr e dst k = .letS dst (.use o)) (hsize : size e = 0)
    (hbelow : slotBound e ≤ N → OpBelow N o) : SimE N HD HF e := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [he] at hns ⊢
  rw [hexpr, exec_letS, hsize]
  obtain ⟨v, ρd', ρf', h1, h2, h3, h4, h5⟩ :=
    operand_agree N o (hbelow hs) hag.2 (onEnv_ns hns)
  simp only [Flat.rvalue]
  rw [onEnv_apply, h1, h2]
  dsimp only
  rw [h4 dst hN, hdst]
  refine ⟨rfl, ⟨⟨hag.1, fun y hy => ?_⟩, h5, set_eq, fun y _ _ => by omega, fun y hy => ?_,
    fun y hy _ hne => ?_⟩⟩
  · dsimp only; rw [set_ne (by omega)]; exact h3 y hy
  · dsimp only; rw [set_ne (by omega), h4 y (by omega)]; exact hfresh y (by omega)
  · dsimp only; rw [set_ne hne]; exact h4 y hy

theorem simE_un (op : UnOp) (e : Drops.Expr) (ih : SimE N HD HF e) :
    SimE N HD HF (.un op e) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.un op e) = size e + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ih k (k + 1) fd ff tr hs (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hp hns1
  have hv : ff1.env k = .live v := hp.hdst
  have hd : (ff1.env.set k .moved) dst = .absent := by
    rw [set_ne (by omega), hp.frame dst hN (by omega) (by omega)]; exact hdst
  rcases evalUn_cases op v with ⟨w, hw⟩ | hw | hw <;> dsimp only at hw
  · rw [hw _] at hns1 ⊢
    rw [exec_letS]
    simp only [Flat.rvalue, Flat.operand, bind_apply, takeSlot_live hv, hw, hd]
    refine ⟨rfl, post_final N hp.agree hp.absent (fun y hy => set_ne (by omega))
      (fun y h1 h2 => ?_) (fun y h => ?_) (fun y h1 h2 h3 => ?_) hN hk (by omega)⟩
    · by_cases hy : y = k
      · subst hy; rw [set_eq]; exact clean_moved
      · rw [set_ne hy]; exact hp.clean y (by omega) (by omega)
    · rw [set_ne (by omega)]; exact hp.fresh y (by omega)
    · rw [set_ne (by omega)]; exact hp.frame y h1 (by omega) (by omega)
  · rw [hw _]
    rw [exec_letS]
    simp only [Flat.rvalue, Flat.operand, bind_apply, takeSlot_live hv, hw]
    exact rfl
  · exact absurd (hw _ _ _) hns1

theorem simE_boxNew (e : Drops.Expr) (ih : SimE N HD HF e) : SimE N HD HF (.boxNew e) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.boxNew e) = size e + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ih k (k + 1) fd ff tr hs (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hp _
  have hv : ff1.env k = .live v := hp.hdst
  have hd : (ff1.env.set k .moved) dst = .absent := by
    rw [set_ne (by omega), hp.frame dst hN (by omega) (by omega)]; exact hdst
  rw [exec_letS]
  simp only [Flat.rvalue, Flat.operand, bind_apply, takeSlot_live hv, pure_apply, hd]
  refine ⟨rfl, post_final N hp.agree hp.absent (fun y hy => set_ne (by omega))
    (fun y h1 h2 => ?_) (fun y h => ?_) (fun y h1 h2 h3 => ?_) hN hk (by omega)⟩
  · by_cases hy : y = k
    · subst hy; rw [set_eq]; exact clean_moved
    · rw [set_ne hy]; exact hp.clean y (by omega) (by omega)
  · rw [set_ne (by omega)]; exact hp.fresh y (by omega)
  · rw [set_ne (by omega)]; exact hp.frame y h1 (by omega) (by omega)

theorem simE_bin (op : BinOp) (a b : Drops.Expr) (iha : SimE N HD HF a) (ihb : SimE N HD HF b) :
    SimE N HD HF (.bin op a b) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  have hsa : slotBound a ≤ N := Nat.le_trans (Nat.le_max_left _ _) hs
  have hsb : slotBound b ≤ N := Nat.le_trans (Nat.le_max_right _ _) hs
  rw [show size (.bin op a b) = size a + size b + 2 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (iha k (k + 1) fd ff tr hsa (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hpa hns1
  rw [Flat.exec]
  refine rel_bind hns1 (ihb (k + 1 + size a) (k + 2 + size a) fd1 ff1 tr1 hsb (by omega) (by omega)
    hpa.agree (hpa.fresh _ (by omega)) (fun y hy => hpa.fresh y (by omega))) ?_
  intro w _ fd2 ff2 tr2 hpb hns2
  have hv : ff2.env k = .live v := by
    rw [hpb.frame k (by omega) (by omega) (by omega)]; exact hpa.hdst
  have hw : (ff2.env.set k .moved) (k + 1 + size a) = .live w := by
    rw [set_ne (by omega)]; exact hpb.hdst
  have hd : ((ff2.env.set k .moved).set (k + 1 + size a) .moved) dst = .absent := by
    rw [set_ne (by omega), set_ne (by omega), hpb.frame dst hN (by omega) (by omega),
      hpa.frame dst hN (by omega) (by omega)]; exact hdst
  have hfr : ∀ y, N ≤ y → y < k + 1 + size a → y ≠ k →
      ((ff2.env.set k .moved).set (k + 1 + size a) .moved) y = ff1.env y := fun y h1 h2 h3 => by
    rw [set_ne (by omega), set_ne h3, hpb.frame y h1 (by omega) (by omega)]
  have hpost := fun (u : Val) => post_final (w := u) N hpb.agree
    (fun y h => hpb.absent y (hpa.absent y h)) (ρ := (ff2.env.set k .moved).set (k + 1 + size a) .moved)
    (k' := k + (size a + size b + 2)) (k := k) (fd0 := fd) (ff0 := ff)
    (fun y hy => by rw [set_ne (by omega), set_ne (by omega)])
    (fun y h1 h2 => by
      by_cases hy : y = k + 1 + size a
      · subst hy; rw [set_eq]; exact clean_moved
      · by_cases hy' : y = k
        · subst hy'; rw [set_ne hy, set_eq]; exact clean_moved
        · by_cases hlt : y < k + 1 + size a
          · rw [hfr y (by omega) hlt hy']; exact hpa.clean y (by omega) hlt
          · rw [set_ne hy, set_ne hy']; exact hpb.clean y (by omega) (by omega))
    (fun y h => by rw [set_ne (by omega), set_ne (by omega)]; exact hpb.fresh y (by omega))
    (fun y h1 h2 h3 => by rw [hfr y h1 (by omega) (by omega)]; exact hpa.frame y h1 (by omega) (by omega))
    hN hk (by omega)
  rcases evalBin_cases op v w with ⟨u, hu⟩ | hu | hu <;> dsimp only at hu
  · rw [hu _] at hns2 ⊢
    rw [exec_letS]
    simp only [Flat.rvalue, Flat.operand, bind_apply, takeSlot_live hv, takeSlot_live hw, hu, hd]
    exact ⟨rfl, hpost u⟩
  · rw [hu _, exec_letS]
    simp only [Flat.rvalue, Flat.operand, bind_apply, takeSlot_live hv, takeSlot_live hw, hu]
    exact rfl
  · exact absurd (hu _ _ _) hns2

theorem simE_seq (a b : Drops.Expr) (iha : SimE N HD HF a) (ihb : SimE N HD HF b) :
    SimE N HD HF (.seq a b) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  have hsa : slotBound a ≤ N := Nat.le_trans (Nat.le_max_left _ _) hs
  have hsb : slotBound b ≤ N := Nat.le_trans (Nat.le_max_right _ _) hs
  rw [show size (.seq a b) = size a + size b + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (iha k (k + 1) fd ff tr hsa (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hpa hns1
  rcases expectUnit_cases v with ⟨rfl, hu⟩ | hu
  · rw [bind_ok (hu _ _ _)] at hns1 ⊢
    refine rel_mono (ihb dst (k + 1 + size a) fd1 ff1 tr1 hsb hN (by omega) hpa.agree
      (by rw [hpa.frame dst hN (by omega) (by omega)]; exact hdst) (fun y hy => hpa.fresh y (by omega)) hns1) ?_
    intro r _ fd2 ff2 hpb
    exact ⟨hpb.agree, fun y h => hpb.absent y (hpa.absent y h), hpb.hdst,
      fun y h1 h2 => by
        by_cases hlt : y < k + 1 + size a
        · rw [hpb.frame y (by omega) hlt (by omega)]
          by_cases hy : y = k
          · subst hy; rw [hpa.hdst]; exact clean_unit
          · exact hpa.clean y (by omega) hlt
        · exact hpb.clean y (by omega) (by omega),
      fun y h => hpb.fresh y (by omega),
      fun y h1 h2 h3 => by
        rw [hpb.frame y h1 (by omega) h3]; exact hpa.frame y h1 (by omega) (by omega)⟩
  · exact absurd (bind_stuck (hu _ _ _)) hns1

theorem simE_after (e c : Drops.Expr) (ihe : SimE N HD HF e) (ihc : SimE N HD HF c) :
    SimE N HD HF (.after e c) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  have hse : slotBound e ≤ N := Nat.le_trans (Nat.le_max_left _ _) hs
  have hsc : slotBound c ≤ N := Nat.le_trans (Nat.le_max_right _ _) hs
  rw [show size (.after e c) = size e + size c + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ihe dst k fd ff tr hse hN hk hag hdst hfresh) ?_
  intro v _ fd1 ff1 tr1 hpe hns1
  rw [← bind_unit_apply (Flat.exec HF _)]
  refine rel_bind hns1 (ihc (k + size e) (k + size e + 1) fd1 ff1 tr1 hsc (by omega) (by omega)
    hpe.agree (hpe.fresh _ (by omega)) (fun y hy => hpe.fresh y (by omega))) ?_
  intro u _ fd2 ff2 tr2 hpc hns2
  rcases expectUnit_cases u with ⟨rfl, hu⟩ | hu
  · rw [bind_ok (hu _ _ _)]
    refine ⟨rfl, hpc.agree, fun y h => hpc.absent y (hpe.absent y h), ?_, fun y h1 h2 => ?_,
      fun y h => hpc.fresh y (by omega), fun y h1 h2 h3 => ?_⟩
    · rw [hpc.frame dst hN (by omega) (by omega)]; exact hpe.hdst
    · by_cases hlt : y < k + size e
      · rw [hpc.frame y (by omega) (by omega) (by omega)]; exact hpe.clean y h1 hlt
      · by_cases hy : y = k + size e
        · subst hy; rw [hpc.hdst]; exact clean_unit
        · exact hpc.clean y (by omega) (by omega)
    · rw [hpc.frame y h1 (by omega) (by omega)]; exact hpe.frame y h1 h2 h3
  · exact absurd (bind_stuck (hu _ _ _)) hns2

theorem simA_nil : SimA N HD HF .nil := by
  intro k fd ff tr _ _ hag hfresh _
  refine ⟨rfl, hag, fun _ h => h, fun y h => hfresh y (by simpa [sizeArgs] using h),
    fun _ _ _ => rfl, fun ρ tr' _ => ⟨ρ, rfl, fun _ _ => rfl, fun _ _ => rfl, ?_⟩⟩
  intro y h1 h2; simp only [sizeArgs] at h2; omega

theorem simA_cons (e : Drops.Expr) (rest : Drops.Args) (ihe : SimE N HD HF e)
    (ihr : SimA N HD HF rest) : SimA N HD HF (.cons e rest) := by
  intro k fd ff tr hs hN hag hfresh hns
  have hse : slotBound e ≤ N := Nat.le_trans (Nat.le_max_left _ _) hs
  have hsr : slotBoundArgs rest ≤ N := Nat.le_trans (Nat.le_max_right _ _) hs
  have hsz : sizeArgs (.cons e rest) = size e + 1 + sizeArgs rest := rfl
  rw [Drops.evalArgs] at hns ⊢
  rw [args, Flat.exec]
  refine rel_bind hns (ihe k (k + 1) fd ff tr hse hN (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hpe hns1
  rw [← bind_unit_apply (Flat.exec HF (args rest _))]
  refine rel_bind hns1 (ihr (k + 1 + size e) fd1 ff1 tr1 hsr (by omega) hpe.agree
    (fun y hy => hpe.fresh y (by omega))) ?_
  intro vs _ fd2 ff2 tr2 hpr _
  refine ⟨rfl, hpr.agree, fun y h => hpr.absent y (hpe.absent y h),
    fun y h => hpr.fresh y (by omega), fun y h1 h2 => ?_, fun ρ tr' hρ => ?_⟩
  · rw [hpr.frame y h1 (by omega)]; exact hpe.frame y h1 (by omega) (by omega)
  · have hk : ρ k = .live v := by
      rw [hρ k (Nat.le_refl _), hpr.frame k hN (by omega)]; exact hpe.hdst
    obtain ⟨ρ', h1, h2, h3, h4⟩ := hpr.ops (ρ.set k .moved) tr'
      (fun y hy => by rw [set_ne (by omega)]; exact hρ y (by omega))
    refine ⟨ρ', ?_, fun y hy => ?_, fun y hy => ?_, fun y hy1 hy2 => ?_⟩
    · simp only [argOps, Flat.operands, Flat.operand, bind_apply, takeSlot_live hk, h1, pure_apply]
    · rw [h2 y (by omega), set_ne (by omega)]
    · rw [h3 y (by omega), set_ne (by omega)]
    · by_cases hlt : y < k + 1 + size e
      · rw [h2 y hlt]
        by_cases hy : y = k
        · subst hy; rw [set_eq]; exact clean_moved
        · rw [set_ne hy, hρ y hy1, hpr.frame y (by omega) hlt]
          exact hpe.clean y (by omega) hlt
      · exact h4 y (by omega) (by omega)

theorem simE_mkStruct (sid : Nat) (order : List Nat) (as : Drops.Args) (ih : SimA N HD HF as) :
    SimE N HD HF (.mkStruct sid order as) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.mkStruct sid order as) = sizeArgs as from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ih k fd ff tr hs (by omega) hag hfresh) ?_
  intro vs _ fd1 ff1 tr1 hp hns1
  obtain ⟨ρ, h1, h2, h3, h4⟩ := hp.ops ff1.env tr1 (fun _ _ => rfl)
  have hd : ρ dst = .absent := by
    rw [h2 dst hk, hp.frame dst hN hk]; exact hdst
  rcases buildStruct_cases sid order vs with ⟨w, hw⟩ | hw
  · rw [hw _] at hns1 ⊢
    rw [exec_letS]
    simp only [Flat.rvalue, bind_apply, h1, hw, hd]
    refine ⟨rfl, post_final N hp.agree hp.absent (fun y hy => h2 y (by omega)) h4
      (fun y h => by rw [h3 y h]; exact hp.fresh y h) (fun y h1 h2' h3' => ?_) hN hk (by omega)⟩
    rw [h2 y h2']; exact hp.frame y h1 h2'
  · exact absurd (hw _ _ _) hns1

theorem simE_call (f : Nat) (as : Drops.Args) (hH : HAgree HD HF) (ih : SimA N HD HF as) :
    SimE N HD HF (.call f as) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.call f as) = sizeArgs as from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ih k fd ff tr hs (by omega) hag hfresh) ?_
  intro vs _ fd1 ff1 tr1 hp hns1
  obtain ⟨ρ, h1, h2, h3, h4⟩ := hp.ops ff1.env tr1 (fun _ _ => rfl)
  have hd : ρ dst = .absent := by
    rw [h2 dst hk, hp.frame dst hN hk]; exact hdst
  have hc : HD.call f vs tr1 ≠ .stuck := by intro h; apply hns1; rw [lift_apply, h]
  rw [Flat.exec]
  simp only [bind_apply, onEnv_apply, h1, lift_apply, hH.1 f vs tr1 hc]
  rw [lift_apply] at hns1
  cases hr : HD.call f vs tr1 with
  | ok u tr2 =>
    simp only [Core.declare, bind_apply, get_apply, hd, put_apply]
    refine ⟨rfl, post_final N hp.agree hp.absent (fun y hy => h2 y (by omega)) h4
      (fun y h => by rw [h3 y h]; exact hp.fresh y h) (fun y h1 h2' h3' => ?_) hN hk (by omega)⟩
    rw [h2 y h2']; exact hp.frame y h1 h2'
  | panic tr2 => rfl
  | timeout tr2 => rfl
  | stuck => exact absurd hr hc

theorem simE_ite (c t e : Drops.Expr) (ihc : SimE N HD HF c) (iht : SimE N HD HF t)
    (ihe : SimE N HD HF e) : SimE N HD HF (.ite c t e) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  have hsc : slotBound c ≤ N := Nat.le_trans (Nat.le_max_left _ _) hs
  have hst : slotBound t ≤ N :=
    Nat.le_trans (Nat.le_trans (Nat.le_max_left _ _) (Nat.le_max_right _ _)) hs
  have hse : slotBound e ≤ N :=
    Nat.le_trans (Nat.le_trans (Nat.le_max_right _ _) (Nat.le_max_right _ _)) hs
  rw [show size (.ite c t e) = size c + size t + size e + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ihc k (k + 1) fd ff tr hsc (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro cv _ fd1 ff1 tr1 hpc hns1
  have hv : ff1.env k = .live cv := hpc.hdst
  rw [Flat.exec]
  simp only [bind_apply, onEnv_apply, Flat.operand, takeSlot_live hv]
  have hag' : Agree N fd1 { ff1 with env := ff1.env.set k .moved } := agree_setF N hpc.agree (by omega)
  have hd' : (ff1.env.set k .moved) dst = .absent := by
    rw [set_ne (by omega), hpc.frame dst hN (by omega) (by omega)]; exact hdst
  have hf' : ∀ y, k + 1 + size c ≤ y → (ff1.env.set k .moved) y = .absent := fun y hy => by
    rw [set_ne (by omega)]; exact hpc.fresh y hy
  cases cv with
  | bool b =>
    cases b with
    | true =>
      exact rel_mono (iht dst (k + 1 + size c) fd1 _ tr1 hst hN (by omega) hag' hd' hf' hns1)
        fun _ _ _ _ hb => post_branch N hpc hb hN hk (by omega) (Nat.le_refl _) (by omega)
    | false =>
      exact rel_mono (ihe dst (k + 1 + size c + size t) fd1 _ tr1 hse hN (by omega) hag' hd'
        (fun y hy => hf' y (by omega)) hns1)
        fun _ _ _ _ hb => post_branch N hpc hb hN hk (by omega) (by omega) (by omega)
  | _ => exact absurd rfl hns1

theorem simE_letE (x : Nat) (i b : Drops.Expr) (ihi : SimE N HD HF i) (ihb : SimE N HD HF b) :
    SimE N HD HF (.letE x i b) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  have hx : x < N := Nat.lt_of_succ_le (Nat.le_trans (Nat.le_max_left _ _) hs)
  have hsi : slotBound i ≤ N :=
    Nat.le_trans (Nat.le_trans (Nat.le_max_left _ _) (Nat.le_max_right _ _)) hs
  have hsb : slotBound b ≤ N :=
    Nat.le_trans (Nat.le_trans (Nat.le_max_right _ _) (Nat.le_max_right _ _)) hs
  rw [show size (.letE x i b) = size i + size b + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ihi k (k + 1) fd ff tr hsi (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hpi hns1
  have hv : ff1.env k = .live v := hpi.hdst
  -- `let x = init`: declare `x` on both sides
  have hxk : (ff1.env.set k .moved) x = fd1.env x := by
    rw [set_ne (by omega)]; exact hpi.agree.2 x hx
  obtain ⟨hxa, hD, hF⟩ := declare_agree hxk (onEnv_ns (bind_ns hns1))
  have hD' : onEnv (Core.declare x v) fd1 tr1 =
      .ok ((), { fd1 with env := fd1.env.set x (.live v) }) tr1 := by rw [onEnv_apply, hD]
  rw [bind_ok hD'] at hns1 ⊢
  rw [Flat.exec]
  have hF' : Flat.exec HF (.letS x (.use (.move k))) ff1 tr1 =
      .ok ((), { ff1 with env := (ff1.env.set k .moved).set x (.live v) }) tr1 := by
    rw [exec_letS]; simp only [Flat.rvalue, Flat.operand, takeSlot_live hv]
    rw [hxk, hxa]
  rw [bind_ok hF', Flat.exec]
  -- the body
  have hag2 : Agree N { fd1 with env := fd1.env.set x (.live v) }
      { ff1 with env := (ff1.env.set k .moved).set x (.live v) } :=
    ⟨hpi.agree.1, fun y hy => by
      dsimp only
      by_cases hyx : y = x
      · subst hyx; rw [set_eq, set_eq]
      · rw [set_ne hyx, set_ne hyx, set_ne (by omega)]; exact hpi.agree.2 y hy⟩
  have hd2 : ((ff1.env.set k .moved).set x (.live v)) dst = .absent := by
    rw [set_ne (by omega), set_ne (by omega), hpi.frame dst hN (by omega) (by omega)]; exact hdst
  refine rel_bind hns1 (ihb dst (k + 1 + size i) _ _ tr1 hsb hN (by omega) hag2 hd2
    (fun y hy => by dsimp only; rw [set_ne (by omega), set_ne (by omega)]; exact hpi.fresh y hy)) ?_
  intro r _ fd3 ff3 tr3 hpb hns3
  -- the end of the scope of `x`
  obtain ⟨hD3, hF3⟩ := endClean_agree (hpb.agree.2 x hx) (onEnv_ns (bind_ns hns3))
  have hD3' : onEnv (Drops.endClean x) fd3 tr3 =
      .ok ((), { fd3 with env := fd3.env.set x .absent }) tr3 := by rw [onEnv_apply, hD3]
  rw [bind_ok hD3', Flat.exec, onEnv_apply, hF3]
  refine ⟨rfl, agree_set N hpb.agree, fun y h => ?_, ?_, fun y h1 h2 => ?_,
    fun y h => ?_, fun y h1 h2 h3 => ?_⟩
  · dsimp only
    by_cases hyx : y = x
    · subst hyx; exact set_eq
    · rw [set_ne hyx]; apply hpb.absent; dsimp only; rw [set_ne hyx]; exact hpi.absent y h
  · dsimp only; rw [set_ne (by omega)]; exact hpb.hdst
  · dsimp only; rw [set_ne (by omega)]
    by_cases hy : y < k + 1 + size i
    · rw [hpb.frame y (by omega) hy (by omega)]; dsimp only
      rw [set_ne (by omega)]
      by_cases hyk : y = k
      · subst hyk; rw [set_eq]; exact clean_moved
      · rw [set_ne hyk]; exact hpi.clean y (by omega) hy
    · exact hpb.clean y (by omega) (by omega)
  · dsimp only; rw [set_ne (by omega)]; exact hpb.fresh y (by omega)
  · dsimp only
    rw [set_ne (by omega), hpb.frame y h1 (by omega) h3]; dsimp only
    rw [set_ne (by omega), set_ne (by omega)]; exact hpi.frame y h1 (by omega) (by omega)

theorem simE_store (p : Place) (e : Drops.Expr) (ih : SimE N HD HF e) :
    SimE N HD HF (.store p e) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  have hx : p.slot < N := Nat.lt_of_succ_le (Nat.le_trans (Nat.le_max_left _ _) hs)
  have hse : slotBound e ≤ N := Nat.le_trans (Nat.le_max_right _ _) hs
  rw [show size (.store p e) = size e + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ih k (k + 1) fd ff tr hse (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hp hns1
  have hv : ff1.env k = .live v := hp.hdst
  have hxk : (ff1.env.set k .moved) p.slot = fd1.env p.slot := by
    rw [set_ne (by omega)]; exact hp.agree.2 _ hx
  obtain ⟨s', hne, hD, hF⟩ := storeAt_agree hxk (onEnv_ns (bind_ns hns1))
  have hD' : onEnv (Drops.storeAt p v) fd1 tr1 =
      .ok ((), { fd1 with env := fd1.env.set p.slot s' }) tr1 := by rw [onEnv_apply, hD]
  rw [bind_ok hD', Flat.exec]
  have hF' : Flat.exec HF (.store p (.move k)) ff1 tr1 =
      .ok ((), { ff1 with env := (ff1.env.set k .moved).set p.slot s' }) tr1 := by
    rw [Flat.exec]; simp only [onEnv_apply, bind_apply, Flat.operand, takeSlot_live hv, hF]
  have hd : ((ff1.env.set k .moved).set p.slot s') dst = .absent := by
    rw [set_ne (by omega), set_ne (by omega), hp.frame dst hN (by omega) (by omega)]; exact hdst
  rw [bind_ok hF', exec_unitTo hd]
  refine ⟨rfl, post_final N (ρ := (ff1.env.set k .moved).set p.slot s') ?_ (fun y h => ?_)
    (fun _ _ => rfl) (fun y h1 h2 => ?_) (fun y h => ?_) (fun y h1 h2 h3 => ?_) hN hk (by omega)⟩
  · exact ⟨hp.agree.1, fun y hy => by
      dsimp only
      by_cases hyx : y = p.slot
      · subst hyx; rw [set_eq, set_eq]
      · rw [set_ne hyx, set_ne hyx, set_ne (by omega)]; exact hp.agree.2 y hy⟩
  · dsimp only
    by_cases hyx : y = p.slot
    · subst hyx; exact absurd (hp.absent _ h) hne
    · rw [set_ne hyx]; exact hp.absent y h
  · rw [set_ne (by omega)]
    by_cases hyk : y = k
    · subst hyk; rw [set_eq]; exact clean_moved
    · rw [set_ne hyk]; exact hp.clean y (by omega) (by omega)
  · rw [set_ne (by omega), set_ne (by omega)]; exact hp.fresh y (by omega)
  · rw [set_ne (by omega), set_ne (by omega)]; exact hp.frame y h1 (by omega) (by omega)

theorem simE_drop (p : Place) (hH : HAgree HD HF) : SimE N HD HF (.drop p) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  have hx : p.slot < N := Nat.lt_of_succ_le hs
  rw [show size (.drop p) = 0 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec, Flat.exec]
  obtain ⟨s', w, hne, hD, hF⟩ :=
    dropAt_agree (H' := HF) (hag.2 _ hx) (onEnv_ns (bind_ns hns))
  have hw : HD.drop w tr ≠ .stuck := by
    intro h; apply hns; rw [bind_apply, onEnv_apply, hD, lift_apply, h]
  rw [bind_apply, bind_apply, onEnv_apply, onEnv_apply, hD, hF, lift_apply, lift_apply,
    hH.2 w tr hw]
  cases hr : HD.drop w tr with
  | ok u tr' =>
    have hd : (ff.env.set p.slot s') dst = .absent := by rw [set_ne (by omega)]; exact hdst
    dsimp only
    rw [exec_unitTo hd]
    refine ⟨rfl, post_final N (ρ := ff.env.set p.slot s') ?_ (fun y h => ?_)
      (fun _ _ => rfl) (fun y h1 h2 => by omega) (fun y h => ?_) (fun y h1 h2 h3 => ?_) hN hk
      (by omega)⟩
    · exact agree_set N hag
    · dsimp only
      by_cases hyx : y = p.slot
      · subst hyx; exact absurd h hne
      · rw [set_ne hyx]; exact h
    · rw [set_ne (by omega)]; exact hfresh y (by omega)
    · rw [set_ne (by omega)]
  | panic tr' => rfl
  | timeout tr' => rfl
  | stuck => exact absurd hr hw

theorem simE_discard (e : Drops.Expr) (hH : HAgree HD HF) (ih : SimE N HD HF e) :
    SimE N HD HF (.discard e) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.discard e) = size e + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ih k (k + 1) fd ff tr hs (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hp hns1
  have hv : ff1.env k = .live v := hp.hdst
  have hw : HD.drop v tr1 ≠ .stuck := by
    intro h; apply hns1; rw [bind_apply, lift_apply, h]
  rw [Flat.exec, Flat.exec, bind_apply, bind_apply, lift_apply, onEnv_apply]
  simp only [Drops.dropAt, bind_apply, get_apply, hv, put_apply, lift_apply, hH.2 v tr1 hw]
  cases hr : HD.drop v tr1 with
  | ok u tr' =>
    have hd : (ff1.env.set k .moved) dst = .absent := by
      rw [set_ne (by omega), hp.frame dst hN (by omega) (by omega)]; exact hdst
    dsimp only
    rw [exec_unitTo hd]
    refine ⟨rfl, post_final N (ρ := ff1.env.set k .moved) (agree_setF N hp.agree (by omega))
      hp.absent (fun _ _ => rfl) (fun y h1 h2 => ?_) (fun y h => ?_) (fun y h1 h2 h3 => ?_)
      hN hk (by omega)⟩
    · by_cases hyk : y = k
      · subst hyk; rw [set_eq]; exact clean_moved
      · rw [set_ne hyk]; exact hp.clean y (by omega) (by omega)
    · rw [set_ne (by omega)]; exact hp.fresh y (by omega)
    · rw [set_ne (by omega)]; exact hp.frame y h1 (by omega) (by omega)
  | panic tr' => rfl
  | timeout tr' => rfl
  | stuck => exact absurd hr hw

theorem simE_setFlag (x : Nat) (b : Bool) : SimE N HD HF (.setFlag x b) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.setFlag x b) = 0 from rfl]
  rw [Drops.eval]
  rw [expr, Flat.exec, Flat.exec]
  simp only [Drops.setFlag, bind_apply, get_apply, put_apply, pure_apply]
  rw [exec_unitTo' hdst]
  refine ⟨rfl, ⟨⟨?_, fun y hy => ?_⟩, fun _ h => h, set_eq, fun y h1 h2 => by omega,
    fun y h => ?_, fun y h1 h2 h3 => ?_⟩⟩
  · dsimp only; rw [hag.1]
  · dsimp only; rw [set_ne (by omega)]; exact hag.2 y hy
  · dsimp only; rw [set_ne (by omega)]; exact hfresh y (by omega)
  · dsimp only; rw [set_ne h3]

theorem simE_ifFlag (x : Nat) (e : Drops.Expr) (ih : SimE N HD HF e) :
    SimE N HD HF (.ifFlag x e) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.ifFlag x e) = size e + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [get_bind_apply] at hns ⊢
  rw [expr, Flat.exec]
  have hfl : ff.flags x = fd.flags x := by rw [hag.1]
  cases hf : fd.flags x with
  | true =>
    have hF : Flat.exec HF (.ifFlag x (expr e k (k + 1))) ff tr = Flat.exec HF (expr e k (k + 1)) ff tr := by
      rw [Flat.exec, get_bind_apply, hfl, hf]; rfl
    rw [hf] at hns
    rw [ite_eq_left rfl] at hns ⊢
    rw [bind_apply (Flat.exec HF _), hF, ← bind_apply]
    refine rel_bind hns (ih k (k + 1) fd ff tr hs (by omega) (by omega) hag
      (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
    intro v _ fd1 ff1 tr1 hp hns1
    rcases expectUnit_cases v with ⟨rfl, hu⟩ | hu
    · rw [bind_ok (hu _ _ _)]
      have hd : ff1.env dst = .absent := by
        rw [hp.frame dst hN (by omega) (by omega)]; exact hdst
      rw [exec_unitTo hd]
      refine ⟨rfl, post_final N (ρ := ff1.env) hp.agree hp.absent (fun _ _ => rfl)
        (fun y h1 h2 => ?_) (fun y h => hp.fresh y (by omega))
        (fun y h1 h2 h3 => hp.frame y h1 (by omega) (by omega)) hN hk (by omega)⟩
      by_cases hyk : y = k
      · subst hyk; rw [hp.hdst]; exact clean_unit
      · exact hp.clean y (by omega) (by omega)
    · exact absurd (bind_stuck (hu _ _ _)) hns1
  | false =>
    have hF : Flat.exec HF (.ifFlag x (expr e k (k + 1))) ff tr = .ok ((), ff) tr := by
      rw [Flat.exec, get_bind_apply, hfl, hf]; rfl
    rw [ite_eq_right Bool.false_ne_true, bind_ok hF, exec_unitTo hdst]
    refine ⟨rfl, post_final N (ρ := ff.env) hag (fun _ h => h) (fun _ _ => rfl)
      (fun y h1 h2 => by rw [hfresh y h1]; exact clean_absent) (fun y h => hfresh y (by omega))
      (fun _ _ _ _ => rfl) hN hk (by omega)⟩

theorem simE_print (e : Drops.Expr) (ih : SimE N HD HF e) : SimE N HD HF (.print e) := by
  intro dst k fd ff tr hs hN hk hag hdst hfresh hns
  rw [show size (.print e) = size e + 1 from rfl]
  rw [Drops.eval] at hns ⊢
  rw [expr, Flat.exec]
  refine rel_bind hns (ih k (k + 1) fd ff tr hs (by omega) (by omega) hag
    (hfresh k (Nat.le_refl _)) (fun y hy => hfresh y (by omega))) ?_
  intro v _ fd1 ff1 tr1 hp hns1
  have hv : ff1.env k = .live v := hp.hdst
  rcases printVal_cases v with ⟨ev, hpv⟩ | hpv
  · rw [bind_ok (hpv _ _ _), Flat.exec, Flat.exec]
    rw [bind_apply, bind_apply, onEnv_apply]
    simp only [Flat.operand, takeSlot_live hv, hpv]
    have hd : (ff1.env.set k .moved) dst = .absent := by
      rw [set_ne (by omega), hp.frame dst hN (by omega) (by omega)]; exact hdst
    rw [exec_unitTo hd]
    refine ⟨rfl, post_final N (ρ := ff1.env.set k .moved) (agree_setF N hp.agree (by omega))
      hp.absent (fun _ _ => rfl) (fun y h1 h2 => ?_) (fun y h => ?_) (fun y h1 h2 h3 => ?_)
      hN hk (by omega)⟩
    · by_cases hyk : y = k
      · subst hyk; rw [set_eq]; exact clean_moved
      · rw [set_ne hyk]; exact hp.clean y (by omega) (by omega)
    · rw [set_ne (by omega)]; exact hp.fresh y (by omega)
    · rw [set_ne (by omega)]; exact hp.frame y h1 (by omega) (by omega)
  · exact absurd (bind_stuck (hpv _ _ _)) hns1

end cases

/-! ## The whole simulation, by recursion on the expression -/

theorem sim_expr {HD HF : Handlers} (hH : HAgree HD HF) (e : Drops.Expr) : SimE N HD HF e :=
  Drops.Expr.rec (motive_1 := SimE N HD HF) (motive_2 := SimA N HD HF)
    (fun t i => simE_leaf (.int t i) (fun _ _ => rfl) (fun _ _ => rfl) rfl (fun _ => trivial))
    (fun b => simE_leaf (.bool b) (fun _ _ => rfl) (fun _ _ => rfl) rfl (fun _ => trivial))
    (simE_leaf .unit (fun _ _ => rfl) (fun _ _ => rfl) rfl (fun _ => trivial))
    (fun p => simE_leaf (.copy p) (fun _ _ => rfl) (fun _ _ => rfl) rfl (fun h => h))
    (fun x => simE_leaf (.move x) (fun _ _ => rfl) (fun _ _ => rfl) rfl (fun h => h))
    simE_un simE_bin simE_mkStruct simE_boxNew (fun f as ih => simE_call f as hH ih)
    simE_ite simE_letE simE_seq simE_after simE_store (fun p => simE_drop p hH)
    (fun e ih => simE_discard e hH ih) simE_setFlag simE_ifFlag simE_print
    simA_nil simA_cons e

/-! ## Functions -/

theorem endParams_ok : ∀ (n : Nat) (ρ : Env) (tr : Trace), Drops.endParams n ρ tr ≠ .stuck →
    (∃ ρ', Drops.endParams n ρ tr = .ok ((), ρ') tr) ∧ ∀ y, y < n → Clean (ρ y)
  | 0, ρ, tr, _ => ⟨⟨ρ, rfl⟩, fun _ h => absurd h (Nat.not_lt_zero _)⟩
  | n + 1, ρ, tr, hns => by
    rw [Drops.endParams] at hns ⊢
    have hc : Drops.endClean n ρ tr ≠ .stuck := bind_ns hns
    obtain ⟨hD, _⟩ := endClean_agree (ρf := ρ) rfl hc
    rw [bind_ok hD] at hns ⊢
    obtain ⟨h1, h2⟩ := endParams_ok n _ tr hns
    refine ⟨h1, fun y hy => ?_⟩
    by_cases hyn : y = n
    · subst hyn
      simp only [Drops.endClean, bind_apply, get_apply] at hc
      intro v hv
      rw [hv] at hc
      cases hd : v.needsDrop with
      | true => simp [hd] at hc
      | false => rfl
    · have := h2 y (by omega); rwa [set_ne hyn] at this

theorem allClean_ok : ∀ (n : Nat) (ρ : Env) (tr : Trace), (∀ y, y < n → Clean (ρ y)) →
    Flat.allClean n ρ tr = .ok ((), ρ) tr
  | 0, ρ, tr, _ => rfl
  | n + 1, ρ, tr, h => by
    rw [Flat.allClean, get_bind_apply]
    have ih := allClean_ok n ρ tr (fun y hy => h y (by omega))
    cases hn : ρ n with
    | live v =>
      have := h n (by omega) v hn
      simp only [this]
      exact ih
    | moved => exact ih
    | absent => exact ih

theorem ofArgs_absent (h : vs.length ≤ y) : Env.ofArgs vs y = .absent := by
  simp only [Env.ofArgs, List.getElem?_eq_none h]

/-- One function body: the first layer applied to a fresh frame. -/
theorem runFn_sim {HD HF : Handlers} (hH : HAgree HD HF) (d : Drops.FnDef) (vs : List Val)
    (tr : Trace) (hns : Drops.runFn HD d vs tr ≠ .stuck) :
    Flat.runFn HF (fn d) vs tr = Drops.runFn HD d vs tr := by
  unfold Drops.runFn at hns ⊢
  unfold Flat.runFn
  by_cases hlen : vs.length = d.nparams
  · rw [ite_eq_left hlen] at hns ⊢
    rw [ite_eq_left (show vs.length = (fn d).nparams from hlen)]
    simp only [fn]
    have hN : d.nparams ≤ base d := Nat.le_max_left _ _
    have hsb : slotBound d.body ≤ base d := Nat.le_max_right _ _
    have hsim := sim_expr (base d) hH d.body (base d) (base d + 1) ⟨Env.ofArgs vs, fun _ => false⟩
      ⟨Env.ofArgs vs, fun _ => false⟩ tr hsb (Nat.le_refl _) (Nat.lt_succ_self _)
      ⟨rfl, fun _ _ => rfl⟩ (ofArgs_absent (by omega)) (fun y hy => ofArgs_absent (by omega))
    simp only [M.runIn] at hns ⊢
    rw [bind_apply] at hns
    rw [bind_apply, bind_apply]
    have hb : Drops.eval HD d.body ⟨Env.ofArgs vs, fun _ => false⟩ tr ≠ .stuck := by
      intro h; rw [h] at hns; exact hns rfl
    have hsim := hsim hb
    revert hns hsim
    cases Drops.eval HD d.body ⟨Env.ofArgs vs, fun _ => false⟩ tr with
    | ok p tr1 =>
      obtain ⟨r, fd1⟩ := p
      cases Flat.exec HF (expr d.body (base d) (base d + 1)) ⟨Env.ofArgs vs, fun _ => false⟩ tr with
      | ok q tr1' =>
        obtain ⟨_, ff1⟩ := q
        intro hns hsim
        obtain ⟨rfl, hp⟩ := hsim
        dsimp only at hns ⊢
        rw [bind_apply, onEnv_apply] at hns ⊢
        have hep : Drops.endParams d.nparams fd1.env tr1 ≠ .stuck := by
          intro h; rw [h] at hns; exact hns rfl
        obtain ⟨⟨ρ', hρ'⟩, hcl⟩ := endParams_ok _ _ _ hep
        -- Every slot is clean, so the leak check passes whatever its bound.
        have hclean : ∀ y, Clean ((ff1.env.set (base d) .moved) y) := by
          intro y
          by_cases hyb : y = base d
          · subst hyb; rw [set_eq]; exact clean_moved
          · rw [set_ne hyb]
            by_cases hlt : y < base d
            · rw [hp.agree.2 y hlt]
              by_cases hyp : y < d.nparams
              · exact hcl y hyp
              · rw [hp.absent y (ofArgs_absent (by omega))]; exact clean_absent
            · by_cases hhi : y < base d + 1 + size d.body
              · exact hp.clean y (by omega) hhi
              · rw [hp.fresh y (by omega)]; exact clean_absent
        have hac : ∀ n, Flat.allClean n (ff1.env.set (base d) .moved) tr1 =
            .ok ((), ff1.env.set (base d) .moved) tr1 := fun n =>
          allClean_ok n _ tr1 (fun y _ => hclean y)
        simp only [bind_apply, onEnv_apply, hρ', Flat.operand, takeSlot_live hp.hdst, pure_apply,
          hac]
      | _ => intro _ hsim; exact hsim.elim
    | panic t =>
      cases Flat.exec HF (expr d.body (base d) (base d + 1)) ⟨Env.ofArgs vs, fun _ => false⟩ tr <;>
        intro _ hsim <;> first | exact hsim.elim | (subst hsim; rfl)
    | timeout t =>
      cases Flat.exec HF (expr d.body (base d) (base d + 1)) ⟨Env.ofArgs vs, fun _ => false⟩ tr <;>
        intro _ hsim <;> first | exact hsim.elim | (subst hsim; rfl)
    | stuck => intro hns; exact absurd rfl hns
  · rw [ite_eq_right hlen] at hns; exact absurd rfl hns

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
  | 0 => ⟨fun _ _ _ _ => rfl, fun _ _ _ => rfl⟩
  | n + 1 => by
    have ih := handlers_agree D n
    refine ⟨fun f vs tr hns => ?_, fun v tr hns => ?_⟩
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
      | box w => exact ih.2 w tr hns
      | struct sid fs =>
        simp only [dropGlue] at hns ⊢
        cases hd : (D.dropImpls[sid]?).join with
        | none =>
          rw [hd] at hns
          exact dropAll_agree ih.2 fs tr hns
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
            | struct _ fs' => exact dropAll_agree ih.2 fs' tr' hns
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
