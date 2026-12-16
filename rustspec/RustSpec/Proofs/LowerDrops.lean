import RustSpec.Impl.LowerDrops
import RustSpec.Spec.Statements
/-!
# `lowerDrops` keeps the behaviour

The proof is a simulation. A Drops frame matches a Core environment when it has
the same environment, and the flag of every declared variable says whether the
variable holds a value (`FR`). Handlers match when the Drops handler gives the
Core handler's result whenever that result is not `stuck` (`HR`). Evaluation
keeps the match (`eval_sim`), and so do the handlers built with the same fuel
(`handlers_sim`).
-/
namespace RustSpec.LowerDropsProof
open RustSpec LowerDrops

/-! ## The monad, applied to a state and a trace -/

/-- What `bind` does with the result of its first computation. -/
private def _root_.RustSpec.Res.andThen (r : Res (α × σ)) (f : α → σ → Trace → Res (β × τ)) : Res (β × τ) :=
  match r with
  | .ok (a, s) tr => f a s tr
  | .panic tr => .panic tr
  | .timeout tr => .timeout tr
  | .stuck => .stuck

/-- Change the state of a result. -/
private def _root_.RustSpec.Res.mapS (g : σ → τ) : Res (α × σ) → Res (α × τ)
  | .ok (a, s) tr => .ok (a, g s) tr
  | .panic tr => .panic tr
  | .timeout tr => .timeout tr
  | .stuck => .stuck

/-- The continuation is written as a function of the result, the state and the
trace, so that `simp` can match it against these lemmas. -/
theorem bind_app (m : M σ α) (f : α → M σ β) (s : σ) (tr : Trace) :
    (m >>= f) s tr = (m s tr).andThen (fun a s tr => f a s tr) := by
  show M.bind m f s tr = _
  unfold M.bind Res.andThen
  cases m s tr <;> rfl

@[simp] theorem andThen_ok (f : α → σ → Trace → Res (β × τ)) :
    (Res.ok (a, s) tr).andThen f = f a s tr := rfl
@[simp] theorem andThen_panic (f : α → σ → Trace → Res (β × τ)) :
    (Res.panic tr : Res (α × σ)).andThen f = .panic tr := rfl
@[simp] theorem andThen_timeout (f : α → σ → Trace → Res (β × τ)) :
    (Res.timeout tr : Res (α × σ)).andThen f = .timeout tr := rfl
@[simp] theorem andThen_stuck (f : α → σ → Trace → Res (β × τ)) :
    (Res.stuck : Res (α × σ)).andThen f = .stuck := rfl

theorem andThen_assoc (r : Res (α × σ)) (f : α → σ → Trace → Res (β × τ))
    (g : β → τ → Trace → Res (γ × υ)) :
    (r.andThen f).andThen g = r.andThen fun a s tr => (f a s tr).andThen g := by
  cases r with
  | ok p tr => obtain ⟨a, s⟩ := p; rfl
  | panic tr => rfl
  | timeout tr => rfl
  | stuck => rfl

@[simp] theorem mapS_ok (g : σ → τ) : (Res.ok (a, s) tr).mapS g = .ok (a, g s) tr := rfl
@[simp] theorem mapS_panic (g : σ → τ) : (Res.panic tr : Res (α × σ)).mapS g = .panic tr := rfl
@[simp] theorem mapS_timeout (g : σ → τ) : (Res.timeout tr : Res (α × σ)).mapS g = .timeout tr := rfl
@[simp] theorem mapS_stuck (g : σ → τ) : (Res.stuck : Res (α × σ)).mapS g = .stuck := rfl

theorem mapS_andThen (r : Res (α × σ)) (f : α → σ → Trace → Res (β × τ)) (g : τ → υ) :
    (r.andThen f).mapS g = r.andThen fun a s tr => (f a s tr).mapS g := by
  cases r with
  | ok p tr => obtain ⟨a, s⟩ := p; rfl
  | panic tr => rfl
  | timeout tr => rfl
  | stuck => rfl

theorem lift_app (f : Trace → Res α) (s : σ) (tr : Trace) :
    (M.lift f : M σ α) s tr = match f tr with
      | .ok a tr' => .ok (a, s) tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem mapS_lift (f : Trace → Res α) (g : σ → τ) (s : σ) (tr : Trace) :
    ((M.lift f : M σ α) s tr).mapS g = (M.lift f : M τ α) (g s) tr := by
  rw [lift_app, lift_app]
  cases f tr <;> rfl

theorem onEnv_app (m : M Env α) (fr : Drops.Frame) (tr : Trace) :
    Drops.onEnv m fr tr = (m fr.env tr).mapS fun ρ => { fr with env := ρ } := by
  unfold Drops.onEnv
  cases m fr.env tr with
  | ok p tr => obtain ⟨a, s⟩ := p; rfl
  | panic tr => rfl
  | timeout tr => rfl
  | stuck => rfl

theorem setFlag_app (x : Nat) (b : Bool) (fr : Drops.Frame) (tr : Trace) :
    Drops.setFlag x b fr tr =
      .ok ((), { fr with flags := fun y => if y = x then b else fr.flags y }) tr := rfl

@[simp] theorem pure_app (a : α) (s : σ) (tr : Trace) : (pure a : M σ α) s tr = .ok (a, s) tr := rfl
@[simp] theorem get_app (s : σ) (tr : Trace) : (M.get : M σ σ) s tr = .ok (s, s) tr := rfl
@[simp] theorem put_app (s s' : σ) (tr : Trace) : (M.put s' : M σ Unit) s tr = .ok ((), s') tr := rfl
@[simp] theorem stuck_app (s : σ) (tr : Trace) : (M.stuck : M σ α) s tr = .stuck := rfl
@[simp] theorem panic_app (s : σ) (tr : Trace) : (M.panic : M σ α) s tr = .panic tr := rfl
@[simp] theorem emit_app (e : Event) (s : σ) (tr : Trace) :
    (M.emit e : M σ Unit) s tr = .ok ((), s) (e :: tr) := rfl

theorem runIn_app (m : M σ α) (s : σ) (tr : Trace) :
    M.runIn m s tr = match m s tr with
      | .ok (a, _) tr' => .ok a tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem Env.set_app (ρ : Env) (x : Nat) (s : Slot) (y : Nat) :
    ρ.set x s y = if y = x then s else ρ y := rfl

theorem Env.set_set (ρ : Env) (x : Nat) (s s' : Slot) : (ρ.set x s).set x s' = ρ.set x s' := by
  funext y; simp only [Env.set_app]; split <;> rfl

/-! ## Related results -/

/-- Two results match: if the first is not `stuck`, the second is the same,
with related states and values. -/
def RelRes (R : σ → τ → Prop) (V : α → β → Prop) : Res (α × σ) → Res (β × τ) → Prop
  | .ok (a, s) tr, r => ∃ b t, r = .ok (b, t) tr ∧ V a b ∧ R s t
  | .panic tr, r => r = .panic tr
  | .timeout tr, r => r = .timeout tr
  | .stuck, _ => True

theorem RelRes.andThen {r : Res (α × σ)} {r' : Res (β × τ)}
    {f : α → σ → Trace → Res (γ × σ')} {f' : β → τ → Trace → Res (δ × τ')}
    {R1 : σ → τ → Prop} {R2 : σ' → τ' → Prop} {V : α → β → Prop} {W : γ → δ → Prop}
    (h : RelRes R1 V r r')
    (hf : ∀ a b s t tr, V a b → R1 s t → RelRes R2 W (f a s tr) (f' b t tr)) :
    RelRes R2 W (r.andThen f) (r'.andThen f') := by
  cases r with
  | ok p tr =>
    obtain ⟨a, s⟩ := p
    obtain ⟨b, t, h1, hv, hr⟩ := h
    rw [h1]
    exact hf a b s t tr hv hr
  | panic tr => rw [show r' = _ from h]; rfl
  | timeout tr => rw [show r' = _ from h]; rfl
  | stuck => trivial

theorem RelRes.ok {R : σ → τ → Prop} {V : α → β → Prop} (hv : V a b) (hr : R s t) :
    RelRes R V (.ok (a, s) tr) (.ok (b, t) tr) := ⟨b, t, rfl, hv, hr⟩

theorem RelRes.pure {R : σ → τ → Prop} {V : α → β → Prop} (hv : V a b) (hr : R s t) :
    RelRes R V ((pure a : M σ α) s tr) ((pure b : M τ β) t tr) := RelRes.ok hv hr

/-- A computation that does not use the state gives the same result whatever the
state is. -/
def Uniform (m : (σ : Type) → M σ α) : Prop :=
  ∃ f : Trace → Res α, ∀ (σ : Type) (s : σ) tr, m σ s tr = M.lift f s tr

theorem RelRes.uniform {m : (σ : Type) → M σ α} (hm : Uniform m) {R : σ → τ → Prop}
    (hr : R s t) : RelRes R Eq (m σ s tr) (m τ t tr) := by
  obtain ⟨f, hf⟩ := hm
  rw [hf, hf, lift_app, lift_app]
  cases f tr with
  | ok a tr' => exact RelRes.ok rfl hr
  | panic tr' => rfl
  | timeout tr' => rfl
  | stuck => trivial

theorem RelRes.lift {R : σ → τ → Prop} {f g : Trace → Res α}
    (h : f tr ≠ .stuck → g tr = f tr) (hr : R s t) :
    RelRes R Eq ((M.lift f : M σ α) s tr) ((M.lift g : M τ α) t tr) := by
  rw [lift_app, lift_app]
  cases hf : f tr with
  | ok a tr' => rw [h (by simp [hf]), hf]; exact RelRes.ok rfl hr
  | panic tr' => rw [h (by simp [hf]), hf]; rfl
  | timeout tr' => rw [h (by simp [hf]), hf]; rfl
  | stuck => trivial

/-! ## Computations that do not use the state -/

theorem uniform_pure (a : α) : Uniform (fun σ => (pure a : M σ α)) :=
  ⟨fun tr => .ok a tr, fun _ _ _ => rfl⟩

theorem uniform_stuck : Uniform (fun σ => (M.stuck : M σ α)) :=
  ⟨fun _ => .stuck, fun _ _ _ => rfl⟩

theorem uniform_panic : Uniform (fun σ => (M.panic : M σ α)) :=
  ⟨fun tr => .panic tr, fun _ _ _ => rfl⟩

theorem uniform_emit (e : Event) : Uniform (fun σ => (M.emit e : M σ Unit)) :=
  ⟨fun tr => .ok () (e :: tr), fun _ _ _ => rfl⟩

theorem uniform_ite (c : Prop) [Decidable c] {m₁ m₂ : (σ : Type) → M σ α}
    (h₁ : Uniform m₁) (h₂ : Uniform m₂) : Uniform (fun σ => if c then m₁ σ else m₂ σ) := by
  by_cases hc : c
  · simpa [hc] using h₁
  · simpa [hc] using h₂

theorem uniform_checked (t : IntTy) (i : Int) : Uniform (fun σ => (checked t i : M σ Val)) := by
  unfold checked
  exact uniform_ite _ (uniform_pure _) uniform_panic

theorem uniform_evalInt (op : BinOp) (t : IntTy) (a b : Int) :
    Uniform (fun σ => (evalInt op t a b : M σ Val)) := by
  cases op <;> unfold evalInt <;>
    first
    | exact uniform_checked _ _
    | exact uniform_pure _
    | exact uniform_ite _ uniform_panic (uniform_checked _ _)
    | exact uniform_ite _ uniform_panic (uniform_ite _ (uniform_checked _ _) uniform_panic)

theorem uniform_evalBin (op : BinOp) (v w : Val) : Uniform (fun σ => (evalBin op v w : M σ Val)) := by
  unfold evalBin
  split
  · exact uniform_ite _ (uniform_evalInt _ _ _ _) uniform_stuck
  · exact uniform_pure _
  · exact uniform_pure _
  · exact uniform_stuck

theorem uniform_evalUn (op : UnOp) (v : Val) : Uniform (fun σ => (evalUn op v : M σ Val)) := by
  unfold evalUn
  split
  · exact uniform_ite _ (uniform_checked _ _) uniform_stuck
  · exact uniform_pure _
  · exact uniform_stuck

theorem uniform_printVal (v : Val) : Uniform (fun σ => (printVal v : M σ Unit)) := by
  unfold printVal
  split
  · exact uniform_emit _
  · exact uniform_emit _
  · exact uniform_stuck

theorem uniform_buildStruct (sid : Nat) (order : List Nat) (vs : List Val) :
    Uniform (fun σ => (buildStruct sid order vs : M σ Val)) := by
  unfold buildStruct
  refine uniform_ite _ ?_ uniform_stuck
  split
  · exact uniform_pure _
  · exact uniform_stuck

theorem uniform_expectUnit (v : Val) : Uniform (fun σ => (Drops.expectUnit v : M σ Unit)) := by
  unfold Drops.expectUnit
  split
  · exact uniform_pure _
  · exact uniform_stuck

/-! ## Paths into values -/

theorem Val.write_of_read : ∀ (ps : List Proj) (v w u : Val),
    v.read ps = some w → ∃ v', v.write ps u = some v'
  | [], v, w, u, _ => ⟨u, rfl⟩
  | .field i :: ps, .struct s fs, w, u, h => by
      simp only [Val.read] at h
      simp only [Val.write]
      split at h
      · rename_i x hx
        obtain ⟨x', hx'⟩ := Val.write_of_read ps x w u h
        simp [hx']
      · cases h
  | .deref :: ps, .box x, w, u, h => by
      simp only [Val.read] at h
      obtain ⟨x', hx'⟩ := Val.write_of_read ps x w u h
      simp [Val.write, hx']
  | .field _ :: _, .int _ _, _, _, h | .field _ :: _, .bool _, _, _, h
  | .field _ :: _, .unit, _, _, h | .field _ :: _, .box _, _, _, h
  | .field _ :: _, .hole, _, _, h | .deref :: _, .int _ _, _, _, h
  | .deref :: _, .bool _, _, _, h | .deref :: _, .unit, _, _, h
  | .deref :: _, .struct _ _, _, _, h | .deref :: _, .hole, _, _, h => by
      simp [Val.read] at h

theorem Val.read_of_write : ∀ (ps : List Proj) (v u v' : Val),
    v.write ps u = some v' → v'.read ps = some u
  | [], v, u, v', h => by simp only [Val.write, Option.some.injEq] at h; subst h; rfl
  | .field i :: ps, .struct s fs, u, v', h => by
      simp only [Val.write] at h
      split at h
      · rename_i x hx
        cases hw : x.write ps u with
        | none => simp [hw] at h
        | some x' =>
          simp only [hw, Option.map_some, Option.some.injEq] at h
          subst h
          have hi : i < fs.length := by
            rcases List.getElem?_eq_some_iff.mp hx with ⟨hi, _⟩; exact hi
          simp [Val.read, List.getElem?_set_self hi, Val.read_of_write ps x u x' hw]
      · cases h
  | .deref :: ps, .box x, u, v', h => by
      simp only [Val.write] at h
      cases hw : x.write ps u with
      | none => simp [hw] at h
      | some x' =>
        simp only [hw, Option.map_some, Option.some.injEq] at h
        subst h
        simp [Val.read, Val.read_of_write ps x u x' hw]
  | .field _ :: _, .int _ _, _, _, h | .field _ :: _, .bool _, _, _, h
  | .field _ :: _, .unit, _, _, h | .field _ :: _, .box _, _, _, h
  | .field _ :: _, .hole, _, _, h | .deref :: _, .int _ _, _, _, h
  | .deref :: _, .bool _, _, _, h | .deref :: _, .unit, _, _, h
  | .deref :: _, .struct _ _, _, _, h | .deref :: _, .hole, _, _, h => by
      simp [Val.write] at h

theorem Val.write_write : ∀ (ps : List Proj) (v u v' u' : Val),
    v.write ps u = some v' → v'.write ps u' = v.write ps u'
  | [], v, u, v', u', _ => rfl
  | .field i :: ps, .struct s fs, u, v', u', h => by
      simp only [Val.write] at h
      split at h
      · rename_i x hx
        cases hw : x.write ps u with
        | none => simp [hw] at h
        | some x' =>
          simp only [hw, Option.map_some, Option.some.injEq] at h
          subst h
          have hi : i < fs.length := by
            rcases List.getElem?_eq_some_iff.mp hx with ⟨hi, _⟩; exact hi
          simp [Val.write, List.getElem?_set_self hi, hx, Val.write_write ps x u x' u' hw,
            List.set_set]
      · cases h
  | .deref :: ps, .box x, u, v', u', h => by
      simp only [Val.write] at h
      cases hw : x.write ps u with
      | none => simp [hw] at h
      | some x' =>
        simp only [hw, Option.map_some, Option.some.injEq] at h
        subst h
        simp [Val.write, Val.write_write ps x u x' u' hw]
  | .field _ :: _, .int _ _, _, _, _, h | .field _ :: _, .bool _, _, _, _, h
  | .field _ :: _, .unit, _, _, _, h | .field _ :: _, .box _, _, _, _, h
  | .field _ :: _, .hole, _, _, _, h | .deref :: _, .int _ _, _, _, _, h
  | .deref :: _, .bool _, _, _, _, h | .deref :: _, .unit, _, _, _, h
  | .deref :: _, .struct _ _, _, _, _, h | .deref :: _, .hole, _, _, _, h => by
      simp [Val.write] at h

/-! ## Matching frames and handlers -/

/-- A Drops frame matches a Core environment: same environment, and the flag of
every declared variable says whether it holds a value. -/
structure FR (ρ : Env) (fr : Drops.Frame) : Prop where
  env : fr.env = ρ
  live : ∀ x v, ρ x = .live v → fr.flags x = true
  moved : ∀ x, ρ x = .moved → fr.flags x = false

theorem FR.withEnv (h : FR ρ fr) : FR ρ { fr with env := ρ } := ⟨rfl, h.live, h.moved⟩

theorem FR.setSlot (h : FR ρ fr) (x : Nat) (s : Slot) (b : Bool)
    (hl : ∀ v, s = .live v → b = true) (hm : s = .moved → b = false) :
    FR (ρ.set x s) { env := ρ.set x s, flags := fun y => if y = x then b else fr.flags y } := by
  refine ⟨rfl, fun y v hy => ?_, fun y hy => ?_⟩
  · simp only [Env.set_app] at hy ⊢
    split
    · subst y; simp at hy; exact hl v hy
    · simp_all; exact h.live y v hy
  · simp only [Env.set_app] at hy ⊢
    split
    · subst y; simp at hy; exact hm hy
    · simp_all; exact h.moved y hy

theorem FR.setLive (h : FR ρ fr) (hx : ρ x = .live old) (new : Val) :
    FR (ρ.set x (.live new)) { env := ρ.set x (.live new), flags := fr.flags } := by
  refine ⟨rfl, fun y v hy => ?_, fun y hy => ?_⟩
  · simp only [Env.set_app] at hy
    split at hy
    · subst y; exact h.live x old hx
    · exact h.live y v hy
  · simp only [Env.set_app] at hy
    split at hy
    · cases hy
    · exact h.moved y hy

theorem FR.setAbsent (h : FR ρ fr) (x : Nat) :
    FR (ρ.set x .absent) { env := ρ.set x .absent, flags := fr.flags } := by
  refine ⟨rfl, fun y v hy => ?_, fun y hy => ?_⟩
  · simp only [Env.set_app] at hy
    split at hy
    · cases hy
    · exact h.live y v hy
  · simp only [Env.set_app] at hy
    split at hy
    · cases hy
    · exact h.moved y hy

/-- The Drops handlers do what the Core handlers do, whenever those are not
stuck. -/
structure HR (HC HD : Handlers) : Prop where
  call : ∀ f vs tr, HC.call f vs tr ≠ .stuck → HD.call f vs tr = HC.call f vs tr
  drop : ∀ v tr, HC.drop v tr ≠ .stuck → HD.drop v tr = HC.drop v tr

/-! ## Evaluation -/

/-- Unfold both evaluators, and compute everything that uses no handler and
needs no case split. `step [h, ..]` also uses the given facts. -/
local syntax "step" : tactic
local syntax "step" "[" Lean.Parser.Tactic.simpLemma,* "]" : tactic
local macro_rules
  | `(tactic| step) => `(tactic| step [])
  | `(tactic| step [$xs,*]) => `(tactic| simp (config := { failIfUnchanged := false }) only [
      bind_app, onEnv_app, setFlag_app, pure_app, get_app, put_app, stuck_app, panic_app,
      emit_app, andThen_ok, andThen_panic, andThen_timeout, andThen_stuck, andThen_assoc,
      mapS_ok, mapS_panic, mapS_timeout, mapS_stuck, mapS_andThen, mapS_lift, Core.eval,
      Drops.eval, Core.evalArgs, Drops.evalArgs, lowerE, lowerArgs, dropIfLive, Core.readCopy,
      Core.takeSlot, Core.declare, Core.endScope, Core.assignTo, Drops.endClean, Drops.storeAt,
      Drops.dropAt, Drops.expectUnit, Env.set_app, ite_true, ite_false, eq_self_iff_true,
      Bool.false_eq_true,
      $xs,*])

/-- A handler call with the states before it held fixed. -/
theorem RelRes.lift_at {f g : Trace → Res α} (h : f tr ≠ .stuck → g tr = f tr) (s : σ) (t : τ) :
    RelRes (fun s' t' => s' = s ∧ t' = t) Eq ((M.lift f : M σ α) s tr) ((M.lift g : M τ α) t tr) :=
  RelRes.lift h ⟨rfl, rfl⟩

variable {HC HD : Handlers}

mutual
theorem eval_sim (hH : HR HC HD) : ∀ (e : Core.Expr) (ρ : Env) (fr : Drops.Frame) (tr : Trace),
    FR ρ fr → RelRes FR Eq (Core.eval HC e ρ tr) (Drops.eval HD (lowerE e) fr tr)
  | .int t i, ρ, fr, tr, h => by step; exact RelRes.ok rfl h
  | .bool b, ρ, fr, tr, h => by step; exact RelRes.ok rfl h
  | .unit, ρ, fr, tr, h => by step; exact RelRes.ok rfl h
  | .copy p, ρ, fr, tr, h => by
      obtain ⟨rfl, hl, hm⟩ := h
      step
      cases hx : fr.env p.slot with
      | live v =>
        cases hr : v.read p.path with
        | some w =>
          by_cases hc : w.isCopy = true
          · step [hx, hr, hc]; exact RelRes.ok rfl ⟨rfl, hl, hm⟩
          · step [hx, hr, hc]; trivial
        | none => step [hx, hr]; trivial
      | moved => step [hx]; trivial
      | absent => step [hx]; trivial
  | .move x, ρ, fr, tr, h => by
      obtain ⟨rfl, hl, hm⟩ := h
      step
      cases hx : fr.env x with
      | live v =>
        step [hx]
        exact RelRes.ok rfl (FR.setSlot ⟨rfl, hl, hm⟩ x .moved false (by simp) (fun _ => rfl))
      | moved => step [hx]; trivial
      | absent => step [hx]; trivial
  | .un op e, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH e ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      exact RelRes.uniform (uniform_evalUn op v) h1
  | .bin op a b, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH a ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine RelRes.andThen (eval_sim hH b ρ1 fr1 tr1 h1) ?_
      rintro w _ ρ2 fr2 tr2 rfl h2
      exact RelRes.uniform (uniform_evalBin op v w) h2
  | .mkStruct sid order args, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (evalArgs_sim hH args ρ fr tr h) ?_
      rintro vs _ ρ1 fr1 tr1 rfl h1
      exact RelRes.uniform (uniform_buildStruct sid order vs) h1
  | .boxNew e, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH e ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      exact RelRes.ok rfl h1
  | .call f args, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (evalArgs_sim hH args ρ fr tr h) ?_
      rintro vs _ ρ1 fr1 tr1 rfl h1
      exact RelRes.lift (hH.call f vs tr1) h1
  | .ite c t e, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH c ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      cases v with
      | bool b =>
        cases b
        · exact eval_sim hH e ρ1 fr1 tr1 h1
        · exact eval_sim hH t ρ1 fr1 tr1 h1
      | _ => trivial
  | .letE x ty init body, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH init ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl ⟨rfl, hl, hm⟩
      cases hx : fr1.env x with
      | live _ => step [hx]; trivial
      | moved => step [hx]; trivial
      | absent =>
        step [hx]
        have h2 := FR.setSlot ⟨rfl, hl, hm⟩ x (.live v) true (fun _ _ => rfl) (by simp)
        refine RelRes.andThen (eval_sim hH body _ _ tr1 h2) ?_
        rintro r _ ρ3 fr3 tr3 rfl ⟨rfl, hl3, hm3⟩
        cases hx3 : fr3.env x with
        | live w =>
          step [hx3, hl3 x w hx3]
          refine RelRes.andThen (RelRes.lift_at (hH.drop w tr3) _ _) ?_
          rintro _ _ s t tr4 _ ⟨rfl, rfl⟩
          step
          rw [Env.set_set]
          exact RelRes.ok rfl (FR.setAbsent ⟨rfl, hl3, hm3⟩ x)
        | moved =>
          step [hx3, hm3 x hx3]
          exact RelRes.ok rfl (FR.setAbsent ⟨rfl, hl3, hm3⟩ x)
        | absent => step [hx3]; trivial
  | .seq a b, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH a ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine RelRes.andThen (RelRes.lift (hH.drop v tr1) h1) ?_
      rintro _ _ ρ2 fr2 tr2 _ h2
      exact eval_sim hH b ρ2 fr2 tr2 h2
  | .assign ⟨x, []⟩ e, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH e ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl ⟨rfl, hl, hm⟩
      cases hx : fr1.env x with
      | live old =>
        step [hx, hl x old hx, Val.read, Val.write]
        refine RelRes.andThen (RelRes.lift_at (hH.drop old tr1) _ _) ?_
        rintro _ _ s t tr2 _ ⟨rfl, rfl⟩
        step [Val.write]
        rw [Env.set_set]
        exact RelRes.ok rfl (FR.setSlot ⟨rfl, hl, hm⟩ x (.live v) true (fun _ _ => rfl) (by simp))
      | moved =>
        step [hx, hm x hx]
        exact RelRes.ok rfl (FR.setSlot ⟨rfl, hl, hm⟩ x (.live v) true (fun _ _ => rfl) (by simp))
      | absent => step [hx]; trivial
  | .assign ⟨x, pr :: ps⟩ e, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH e ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl ⟨rfl, hl, hm⟩
      cases hx : fr1.env x with
      | live old =>
        cases hr : old.read (pr :: ps) with
        | none => step [hx, hr]; trivial
        | some w =>
          obtain ⟨n1, hn1⟩ := Val.write_of_read _ old w .hole hr
          obtain ⟨n2, hn2⟩ := Val.write_of_read _ old w v hr
          step [hx, hr, hn1]
          refine RelRes.andThen (RelRes.lift_at (hH.drop w tr1) _ _) ?_
          rintro _ _ s t tr2 _ ⟨rfl, rfl⟩
          step [hn2, Val.read_of_write _ _ _ _ hn1, Val.write_write _ _ _ _ v hn1, Val.needsDrop]
          rw [Env.set_set]
          exact RelRes.ok rfl (FR.setLive ⟨rfl, hl, hm⟩ hx n2)
      | moved => step [hx]; trivial
      | absent => step [hx]; trivial
  | .print e, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH e ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine RelRes.andThen (RelRes.uniform (uniform_printVal v) h1) ?_
      rintro _ _ ρ2 fr2 tr2 _ h2
      exact RelRes.ok rfl h2

theorem evalArgs_sim (hH : HR HC HD) : ∀ (as : Core.Args) (ρ : Env) (fr : Drops.Frame) (tr : Trace),
    FR ρ fr → RelRes FR Eq (Core.evalArgs HC as ρ tr) (Drops.evalArgs HD (lowerArgs as) fr tr)
  | .nil, ρ, fr, tr, h => by step; exact RelRes.ok rfl h
  | .cons e rest, ρ, fr, tr, h => by
      step
      refine RelRes.andThen (eval_sim hH e ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine RelRes.andThen (evalArgs_sim hH rest ρ1 fr1 tr1 h1) ?_
      rintro vs _ ρ2 fr2 tr2 rfl h2
      exact RelRes.ok rfl h2
end

/-! ## Functions -/

theorem RelRes.mono {R R' : σ → τ → Prop} {V V' : α → β → Prop} {r : Res (α × σ)}
    {r' : Res (β × τ)} (h : RelRes R V r r') (hR : ∀ s t, R s t → R' s t)
    (hV : ∀ a b, V a b → V' a b) : RelRes R' V' r r' := by
  cases r with
  | ok p tr =>
    obtain ⟨a, s⟩ := p
    obtain ⟨b, t, h1, hv, hr⟩ := h
    exact ⟨b, t, h1, hV a b hv, hR s t hr⟩
  | panic tr => exact h
  | timeout tr => exact h
  | stuck => trivial

/-- Forgetting the final frames keeps the result. -/
theorem runIn_of_rel {m : M σ α} {m' : M τ α} {R : σ → τ → Prop}
    (h : RelRes R Eq (m s tr) (m' t tr)) (hc : M.runIn m s tr ≠ .stuck) :
    M.runIn m' t tr = M.runIn m s tr := by
  rw [runIn_app, runIn_app]
  rw [runIn_app] at hc
  cases hm : m s tr with
  | ok p tr' =>
    obtain ⟨a, s'⟩ := p
    rw [hm] at h
    obtain ⟨b, t', h1, rfl, _⟩ := h
    rw [h1]
  | panic tr' => rw [hm] at h; rw [h]
  | timeout tr' => rw [hm] at h; rw [h]
  | stuck => rw [hm] at hc; exact absurd rfl hc

theorem eval_setParamFlags (H : Handlers) : ∀ (k : Nat) (e : Drops.Expr) (fr : Drops.Frame)
    (tr : Trace), Drops.eval H (setParamFlags k e) fr tr =
      Drops.eval H e { env := fr.env, flags := fun y => if y < k then true else fr.flags y } tr
  | 0, e, fr, tr => by simp [setParamFlags]
  | k + 1, e, fr, tr => by
      simp only [setParamFlags]
      step
      rw [eval_setParamFlags H k e]
      congr
      funext y
      by_cases h1 : y < k
      · simp [h1, Nat.lt_succ_of_lt h1]
      · by_cases h2 : y = k
        · simp [h2]
        · have : ¬ y < k + 1 := by omega
          simp [h1, h2, this]

theorem FR.ofArgs (vs : List Val) (fl : Nat → Bool) (hfl : ∀ y, y < vs.length → fl y = true) :
    FR (Env.ofArgs vs) ⟨Env.ofArgs vs, fl⟩ := by
  refine ⟨rfl, fun y v hy => ?_, fun y hy => ?_⟩
  · simp only [Env.ofArgs] at hy
    split at hy
    · rename_i w hw
      exact hfl y (List.getElem?_eq_some_iff.mp hw).1
    · cases hy
  · simp only [Env.ofArgs] at hy
    split at hy <;> cases hy

/-- Dropping the parameters at the end of a call. Core sets each one absent as it
goes; Drops leaves them moved, and the frame's end checks them afterwards. -/
theorem dropParams_sim (hH : HR HC HD) : ∀ (k : Nat) (ρ : Env) (fr : Drops.Frame) (tr : Trace),
    (∀ x, x < k → fr.env x = ρ x) →
    (∀ x v, x < k → ρ x = .live v → fr.flags x = true) →
    (∀ x, x < k → ρ x = .moved → fr.flags x = false) →
    RelRes (fun _ fr' => (∀ x, x < k → fr'.env x = .moved) ∧ ∀ x, k ≤ x → fr'.env x = fr.env x)
      (fun _ u => u = .unit) (Core.endParams HC k ρ tr) (Drops.eval HD (dropParams k) fr tr)
  | 0, ρ, fr, tr, _, _, _ => by
      simp only [Core.endParams, dropParams]
      step
      exact RelRes.ok rfl ⟨fun x hx => absurd hx (Nat.not_lt_zero x), fun _ _ => rfl⟩
  | k + 1, ρ, fr, tr, he, hl, hm => by
      simp only [Core.endParams, dropParams]
      step
      have hek : fr.env k = ρ k := he k (Nat.lt_succ_self k)
      have he' : ∀ x, x < k → fr.env x = (ρ.set k .absent) x := fun x hx => by
        rw [Env.set_app, ite_eq_right (Nat.ne_of_lt hx)]; exact he x (Nat.lt_succ_of_lt hx)
      have hl' : ∀ x v, x < k → (ρ.set k .absent) x = .live v → fr.flags x = true := fun x v hx => by
        rw [Env.set_app, ite_eq_right (Nat.ne_of_lt hx)]; exact hl x v (Nat.lt_succ_of_lt hx)
      have hm' : ∀ x, x < k → (ρ.set k .absent) x = .moved → fr.flags x = false := fun x hx => by
        rw [Env.set_app, ite_eq_right (Nat.ne_of_lt hx)]; exact hm x (Nat.lt_succ_of_lt hx)
      cases hx : ρ k with
      | absent => step [hx]; trivial
      | moved =>
        step [hx, hm k (Nat.lt_succ_self k) hx]
        refine (dropParams_sim hH k _ fr tr he' hl' hm').mono ?_ (fun _ _ h => h)
        rintro _ fr' ⟨h1, h2⟩
        refine ⟨fun x hx' => ?_, fun x hx' => h2 x (by omega)⟩
        by_cases hxk : x < k
        · exact h1 x hxk
        · have : x = k := by omega
          subst this; rw [h2 x (Nat.le_refl _), hek, hx]
      | live v =>
        step [hx, hl k v (Nat.lt_succ_self k) hx, hek]
        refine RelRes.andThen (RelRes.lift_at (hH.drop v tr) _ _) ?_
        rintro _ _ s t tr2 _ ⟨rfl, rfl⟩
        step
        have he'' : ∀ x, x < k → (fr.env.set k .moved) x = (ρ.set k .absent) x := fun x hx' => by
          rw [Env.set_app, ite_eq_right (Nat.ne_of_lt hx')]; exact he' x hx'
        refine (dropParams_sim hH k _ { env := fr.env.set k .moved, flags := fr.flags } tr2
          he'' hl' hm').mono ?_ (fun _ _ h => h)
        rintro _ fr' ⟨h1, h2⟩
        refine ⟨fun x hx' => ?_, fun x hx' => ?_⟩
        · by_cases hxk : x < k
          · exact h1 x hxk
          · have : x = k := by omega
            subst this; rw [h2 x (Nat.le_refl _)]; simp [Env.set_app]
        · rw [h2 x (by omega)]
          simp only [Env.set_app]
          rw [ite_eq_right (by omega)]

theorem endParams_moved : ∀ (k : Nat) (ρ : Env) (tr : Trace), (∀ x, x < k → ρ x = .moved) →
    ∃ ρ', Drops.endParams k ρ tr = .ok ((), ρ') tr
  | 0, ρ, tr, _ => ⟨ρ, rfl⟩
  | k + 1, ρ, tr, h => by
      simp only [Drops.endParams]
      step [h k (Nat.lt_succ_self k)]
      exact endParams_moved k _ tr fun x hx => by
        rw [Env.set_app, ite_eq_right (Nat.ne_of_lt hx)]; exact h x (Nat.lt_succ_of_lt hx)

theorem runFn_sim (hH : HR HC HD) (d : Core.FnDef) (vs : List Val) (tr : Trace)
    (hc : Core.runFn HC d vs tr ≠ .stuck) :
    Drops.runFn HD (lowerFn d) vs tr = Core.runFn HC d vs tr := by
  unfold Core.runFn at hc ⊢
  unfold Drops.runFn
  by_cases hlen : vs.length = d.params.length
  · rw [ite_eq_left hlen] at hc
    rw [ite_eq_left (show vs.length = (lowerFn d).nparams from hlen), ite_eq_left hlen]
    simp only [lowerFn]
    refine runIn_of_rel (R := fun _ _ => True) ?_ hc
    step
    rw [eval_setParamFlags]
    step
    have h0 := FR.ofArgs vs (fun y => if y < d.params.length then true else false)
      (fun y hy => by simp [← hlen, hy])
    refine RelRes.andThen (eval_sim hH d.body _ _ tr h0) ?_
    rintro r _ ρ2 fr2 tr2 rfl ⟨rfl, hl, hm⟩
    refine RelRes.andThen (dropParams_sim hH d.params.length fr2.env fr2 tr2
      (fun _ _ => rfl) (fun x v _ => hl x v) (fun x _ => hm x)) ?_
    rintro _ u s t tr3 rfl ⟨hmv, _⟩
    obtain ⟨ρ', hρ'⟩ := endParams_moved _ t.env tr3 hmv
    step [hρ']
    exact RelRes.ok rfl trivial
  · rw [ite_eq_right hlen] at hc
    exact absurd rfl hc

theorem runDropImpl_sim (hH : HR HC HD) (body : Core.Expr) (self : Val) (tr : Trace)
    (hc : Core.runDropImpl HC body self tr ≠ .stuck) :
    Drops.runFn HD (lowerDropImpl body) [self] tr = Core.runDropImpl HC body self tr := by
  unfold Core.runDropImpl at hc ⊢
  unfold Drops.runFn
  simp only [lowerDropImpl, List.length_singleton]
  refine runIn_of_rel (R := fun _ _ => True) ?_ hc
  step
  have h0 := FR.ofArgs [self] (fun y => if y = 0 then true else false)
    (fun y hy => by simp at hy; simp [hy])
  refine RelRes.andThen (eval_sim hH body _ _ tr h0) ?_
  rintro r _ ρ2 fr2 tr2 rfl h2
  refine RelRes.andThen (RelRes.lift (hH.drop r tr2) h2) ?_
  rintro _ _ s t tr3 _ ⟨rfl, hl, hm⟩
  cases hx : t.env 0 with
  | live v =>
    step [hx, Drops.endParams]
    exact RelRes.ok rfl trivial
  | moved => step [hx]; trivial
  | absent => step [hx]; trivial

/-! ## Drop glue and handlers -/

theorem dropAll_sim (hH : HR HC HD) : ∀ (vs : List Val) (tr : Trace),
    dropAll HC vs tr ≠ .stuck → dropAll HD vs tr = dropAll HC vs tr
  | [], _, _ => rfl
  | v :: vs, tr, hc => by
      simp only [dropAll] at hc ⊢
      cases hv : HC.drop v tr with
      | stuck => rw [hv] at hc; exact absurd rfl hc
      | ok u tr' =>
        rw [hH.drop v tr (by simp [hv]), hv]
        rw [hv] at hc
        exact dropAll_sim hH vs tr' hc
      | panic tr' => rw [hH.drop v tr (by simp [hv]), hv]
      | timeout tr' => rw [hH.drop v tr (by simp [hv]), hv]

/-- `Drop` impls that match: both absent, or both present and the Drops one does
what the Core one does when that is not stuck. -/
def ImplRel : Option (Val → Trace → Res Val) → Option (Val → Trace → Res Val) → Prop
  | none, none => True
  | some f, some g => ∀ v tr, f v tr ≠ .stuck → g v tr = f v tr
  | _, _ => False

theorem dropGlue_sim (hH : HR HC HD) {iC iD : Nat → Option (Val → Trace → Res Val)}
    (hi : ∀ sid, ImplRel (iC sid) (iD sid)) (v : Val) (tr : Trace)
    (hc : dropGlue HC iC v tr ≠ .stuck) : dropGlue HD iD v tr = dropGlue HC iC v tr := by
  cases v with
  | int t i => rfl
  | bool b => rfl
  | unit => rfl
  | box v => exact hH.drop v tr hc
  | hole => exact absurd rfl hc
  | struct sid fs =>
    simp only [dropGlue] at hc ⊢
    have h := hi sid
    revert hc h
    cases iC sid with
    | none =>
      cases iD sid with
      | none => intro hc _; exact dropAll_sim hH fs tr hc
      | some g => intro _ h; exact h.elim
    | some f =>
      cases iD sid with
      | none => intro _ h; exact h.elim
      | some g =>
        intro hc h
        simp only at hc ⊢
        cases hf : f (.struct sid fs) tr with
        | stuck => rw [hf] at hc; exact absurd rfl hc
        | ok w tr' =>
          rw [h _ tr (by simp [hf]), hf]
          rw [hf] at hc
          cases w with
          | struct _ fs' => exact dropAll_sim hH fs' tr' hc
          | _ => rfl
        | panic tr' => rw [h _ tr (by simp [hf]), hf]
        | timeout tr' => rw [h _ tr (by simp [hf]), hf]

theorem handlers_sim (P : Core.Program) :
    ∀ n, HR (Core.handlers P n) (Drops.handlers (lowerDrops P) n)
  | 0 => ⟨fun _ _ _ _ => rfl, fun _ _ _ => rfl⟩
  | n + 1 => by
    have hH := handlers_sim P n
    refine ⟨fun f vs tr hc => ?_, fun v tr hc => ?_⟩
    · simp only [Core.handlers] at hc ⊢
      simp only [Drops.handlers, lowerDrops, List.getElem?_map]
      revert hc
      cases P.fns[f]? with
      | none => intro hc; exact absurd rfl hc
      | some d => intro hc; exact runFn_sim hH d vs tr hc
    · simp only [Core.handlers] at hc ⊢
      simp only [Drops.handlers, lowerDrops]
      refine dropGlue_sim hH (fun sid => ?_) v tr hc
      simp only [List.getElem?_map]
      cases P.structs[sid]? with
      | none => trivial
      | some d =>
        simp only [Option.bind_some, Option.map_some, Option.join]
        cases d.dropImpl with
        | none => trivial
        | some b => exact fun self tr hc => runDropImpl_sim hH b self tr hc

end RustSpec.LowerDropsProof

namespace RustSpec.Theorems
open RustSpec LowerDropsProof

theorem dropsCorrect : Statements.DropsCorrect lowerDrops := by
  intro P n hc
  unfold Core.run at hc ⊢
  unfold Drops.run
  have hc' : (Core.handlers P n).call P.main [] [] ≠ .stuck := by
    intro h; apply hc; rw [h]; rfl
  rw [show (lowerDrops P).main = P.main from rfl, (handlers_sim P n).call _ _ _ hc']

end RustSpec.Theorems
