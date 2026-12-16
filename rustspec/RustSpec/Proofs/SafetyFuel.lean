import RustSpec.Spec.Typing
import RustSpec.Spec.Statements
/-!
# More fuel does not change a finished Core run

Results are ordered with `timeout` below everything: `RLe r r'` says that `r`
ran out of fuel, or `r = r'`. The Core evaluator is monotone in its handlers,
and `handlers P n` is below `handlers P (n + 1)`.
-/
namespace RustSpec.SafetyProof
open RustSpec RustSpec.Core

/-! ## The monad, applied to a state and a trace -/

theorem bind_apply (m : M σ α) (f : α → M σ β) (s : σ) (tr : Trace) :
    (m >>= f) s tr = match m s tr with
      | .ok (a, s') tr' => f a s' tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem pure_apply (a : α) (s : σ) (tr : Trace) : (pure a : M σ α) s tr = .ok (a, s) tr := rfl
theorem get_apply (s : σ) (tr : Trace) : (M.get : M σ σ) s tr = .ok (s, s) tr := rfl
theorem put_apply (s' s : σ) (tr : Trace) : (M.put s' : M σ Unit) s tr = .ok ((), s') tr := rfl
theorem stuck_apply (s : σ) (tr : Trace) : (M.stuck : M σ α) s tr = .stuck := rfl
theorem panic_apply (s : σ) (tr : Trace) : (M.panic : M σ α) s tr = .panic tr := rfl
theorem emit_apply (e : Event) (s : σ) (tr : Trace) :
    (M.emit e : M σ Unit) s tr = .ok ((), s) (e :: tr) := rfl
theorem lift_apply (f : Trace → Res α) (s : σ) (tr : Trace) :
    (M.lift f : M σ α) s tr = match f tr with
      | .ok a tr' => .ok (a, s) tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl
theorem runIn_apply (m : M σ α) (s : σ) (tr : Trace) :
    M.runIn m s tr = match m s tr with
      | .ok (a, _) tr' => .ok a tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

/-! ## The order on results -/

/-- `r` ran out of fuel, or it is `r'`. -/
def RLe (r r' : Res α) : Prop := (∃ t, r = .timeout t) ∨ r = r'

def MLe (m m' : M σ α) : Prop := ∀ s tr, RLe (m s tr) (m' s tr)

theorem RLe.refl (r : Res α) : RLe r r := Or.inr rfl

theorem MLe.refl (m : M σ α) : MLe m m := fun _ _ => Or.inr rfl

theorem MLe.bind {m m' : M σ α} {f f' : α → M σ β} (hm : MLe m m')
    (hf : ∀ a, MLe (f a) (f' a)) : MLe (m >>= f) (m' >>= f') := by
  intro s tr
  rw [bind_apply, bind_apply]
  rcases hm s tr with ⟨t, h⟩ | h
  · rw [h]; exact Or.inl ⟨t, rfl⟩
  · rw [← h]
    match m s tr with
    | .ok (a, s') tr' => exact hf a s' tr'
    | .panic _ => exact RLe.refl _
    | .timeout _ => exact RLe.refl _
    | .stuck => exact RLe.refl _

theorem MLe.lift {f f' : Trace → Res α} (h : ∀ tr, RLe (f tr) (f' tr)) :
    MLe (M.lift f : M σ α) (M.lift f') := by
  intro s tr
  rw [lift_apply, lift_apply]
  rcases h tr with ⟨t, h⟩ | h
  · rw [h]; exact Or.inl ⟨t, rfl⟩
  · rw [h]; exact RLe.refl _

theorem RLe.runIn {m m' : M σ α} (h : MLe m m') (s : σ) (tr : Trace) :
    RLe (M.runIn m s tr) (M.runIn m' s tr) := by
  rw [runIn_apply, runIn_apply]
  rcases h s tr with ⟨t, h⟩ | h
  · rw [h]; exact Or.inl ⟨t, rfl⟩
  · rw [h]; exact RLe.refl _

/-- Handlers ordered pointwise. -/
structure HLe (H H' : Handlers) : Prop where
  call : ∀ f vs tr, RLe (H.call f vs tr) (H'.call f vs tr)
  drop : ∀ v tr, RLe (H.drop v tr) (H'.drop v tr)

/-! ## The evaluator is monotone in its handlers -/

theorem endScope_mono (h : HLe H H') (x : Nat) : MLe (endScope H x) (endScope H' x) := by
  unfold endScope
  refine MLe.bind (MLe.refl _) fun ρ => ?_
  match ρ x with
  | .live v => exact MLe.bind (MLe.refl _) fun _ => MLe.lift (h.drop v)
  | .moved => exact MLe.refl _
  | .absent => exact MLe.refl _

theorem assignTo_mono (h : HLe H H') (p : Place) (v : Val) :
    MLe (assignTo H p v) (assignTo H' p v) := by
  unfold assignTo
  refine MLe.bind (MLe.refl _) fun ρ => ?_
  rcases p with ⟨x, path⟩
  dsimp only
  cases ρ x with
  | absent => exact MLe.refl _
  | moved => cases path <;> exact MLe.refl _
  | live old =>
    dsimp only
    cases old.read path with
    | none => exact MLe.refl _
    | some w =>
      dsimp only
      refine MLe.bind (MLe.lift (h.drop w)) fun _ => ?_
      cases old.write path v with
      | some _ => exact MLe.refl _
      | none => exact MLe.refl _

mutual
theorem eval_mono (h : HLe H H') : ∀ e : Expr, MLe (eval H e) (eval H' e)
  | .int _ _ => MLe.refl _
  | .bool _ => MLe.refl _
  | .unit => MLe.refl _
  | .copy _ => MLe.refl _
  | .move _ => MLe.refl _
  | .un _ e => by
    simp only [eval]; exact MLe.bind (eval_mono h e) fun _ => MLe.refl _
  | .bin _ a b => by
    simp only [eval]
    exact MLe.bind (eval_mono h a) fun _ => MLe.bind (eval_mono h b) fun _ => MLe.refl _
  | .mkStruct _ _ args => by
    simp only [eval]; exact MLe.bind (evalArgs_mono h args) fun _ => MLe.refl _
  | .boxNew e => by
    simp only [eval]; exact MLe.bind (eval_mono h e) fun _ => MLe.refl _
  | .call f args => by
    simp only [eval]
    exact MLe.bind (evalArgs_mono h args) fun vs => MLe.lift (h.call f vs)
  | .ite c t e => by
    simp only [eval]
    refine MLe.bind (eval_mono h c) fun v => ?_
    match v with
    | .bool true => exact eval_mono h t
    | .bool false => exact eval_mono h e
    | .int _ _ => exact MLe.refl _
    | .unit => exact MLe.refl _
    | .struct _ _ => exact MLe.refl _
    | .box _ => exact MLe.refl _
    | .hole => exact MLe.refl _
  | .letE x _ init body => by
    simp only [eval]
    exact MLe.bind (eval_mono h init) fun _ => MLe.bind (MLe.refl _) fun _ =>
      MLe.bind (eval_mono h body) fun _ => MLe.bind (endScope_mono h x) fun _ => MLe.refl _
  | .seq a b => by
    simp only [eval]
    exact MLe.bind (eval_mono h a) fun v => MLe.bind (MLe.lift (h.drop v)) fun _ =>
      eval_mono h b
  | .assign p e => by
    simp only [eval]
    exact MLe.bind (eval_mono h e) fun v => MLe.bind (assignTo_mono h p v) fun _ => MLe.refl _
  | .print e => by
    simp only [eval]
    exact MLe.bind (eval_mono h e) fun _ => MLe.bind (MLe.refl _) fun _ => MLe.refl _
theorem evalArgs_mono (h : HLe H H') : ∀ as : Args, MLe (evalArgs H as) (evalArgs H' as)
  | .nil => MLe.refl _
  | .cons e rest => by
    simp only [evalArgs]
    exact MLe.bind (eval_mono h e) fun _ => MLe.bind (evalArgs_mono h rest) fun _ => MLe.refl _
end

theorem endParams_mono (h : HLe H H') : ∀ n, MLe (endParams H n) (endParams H' n)
  | 0 => MLe.refl _
  | n + 1 => by
    simp only [endParams]
    exact MLe.bind (endScope_mono h n) fun _ => endParams_mono h n

theorem runFn_mono (h : HLe H H') (d : FnDef) (vs : List Val) (tr : Trace) :
    RLe (runFn H d vs tr) (runFn H' d vs tr) := by
  unfold runFn
  split
  · exact RLe.runIn (MLe.bind (eval_mono h d.body) fun _ =>
      MLe.bind (endParams_mono h _) fun _ => MLe.refl _) _ tr
  · exact RLe.refl _

theorem runDropImpl_mono (h : HLe H H') (body : Expr) (self : Val) (tr : Trace) :
    RLe (runDropImpl H body self tr) (runDropImpl H' body self tr) := by
  unfold runDropImpl
  exact RLe.runIn (MLe.bind (eval_mono h body) fun r =>
    MLe.bind (MLe.lift (h.drop r)) fun _ => MLe.refl _) _ tr

theorem dropAll_mono (h : HLe H H') : ∀ (vs : List Val) (tr : Trace),
    RLe (dropAll H vs tr) (dropAll H' vs tr)
  | [], _ => RLe.refl _
  | v :: vs, tr => by
    simp only [dropAll]
    rcases h.drop v tr with ⟨t, e⟩ | e
    · rw [e]; exact Or.inl ⟨t, rfl⟩
    · rw [← e]
      match H.drop v tr with
      | .ok _ tr' => exact dropAll_mono h vs tr'
      | .panic _ => exact RLe.refl _
      | .timeout _ => exact RLe.refl _
      | .stuck => exact RLe.refl _

theorem dropGlue_mono (h : HLe H H') {impl impl' : Nat → Option (Val → Trace → Res Val)}
    (hi : ∀ sid, (impl sid = none ∧ impl' sid = none) ∨
      ∃ run run', impl sid = some run ∧ impl' sid = some run' ∧
        ∀ v tr, RLe (run v tr) (run' v tr)) :
    ∀ v tr, RLe (dropGlue H impl v tr) (dropGlue H' impl' v tr)
  | .int _ _, _ => RLe.refl _
  | .bool _, _ => RLe.refl _
  | .unit, _ => RLe.refl _
  | .hole, _ => RLe.refl _
  | .box v, tr => h.drop v tr
  | .struct sid fs, tr => by
    simp only [dropGlue]
    rcases hi sid with ⟨e, e'⟩ | ⟨run, run', e, e', hr⟩
    · rw [e, e']; exact dropAll_mono h fs tr
    · rw [e, e']
      simp only
      rcases hr (.struct sid fs) tr with ⟨t, e⟩ | e
      · rw [e]; exact Or.inl ⟨t, rfl⟩
      · rw [← e]
        match run (.struct sid fs) tr with
        | .ok (.struct _ fs') tr' => exact dropAll_mono h fs' tr'
        | .ok (.int _ _) _ => exact RLe.refl _
        | .ok (.bool _) _ => exact RLe.refl _
        | .ok .unit _ => exact RLe.refl _
        | .ok (.box _) _ => exact RLe.refl _
        | .ok .hole _ => exact RLe.refl _
        | .panic _ => exact RLe.refl _
        | .timeout _ => exact RLe.refl _
        | .stuck => exact RLe.refl _

theorem handlers_mono (P : Program) : ∀ n, HLe (handlers P n) (handlers P (n + 1))
  | 0 => by
    constructor
    · intro f vs tr; exact Or.inl ⟨tr, rfl⟩
    · intro v tr
      match v with
      | .int _ _ => exact RLe.refl _
      | .bool _ => exact RLe.refl _
      | .unit => exact RLe.refl _
      | .hole => exact RLe.refl _
      | .struct _ _ => exact Or.inl ⟨tr, rfl⟩
      | .box _ => exact Or.inl ⟨tr, rfl⟩
  | n + 1 => by
    have h := handlers_mono P n
    constructor
    · intro f vs tr
      show RLe ((match P.fns[f]? with
          | some d => runFn (handlers P n) d vs
          | none => fun _ => .stuck) tr)
        ((match P.fns[f]? with
          | some d => runFn (handlers P (n + 1)) d vs
          | none => fun _ => .stuck) tr)
      match P.fns[f]? with
      | some d => exact runFn_mono h d vs tr
      | none => exact RLe.refl _
    · intro v tr
      refine dropGlue_mono h ?_ v tr
      intro sid
      match P.structs[sid]?.bind (·.dropImpl) with
      | none => exact Or.inl ⟨rfl, rfl⟩
      | some body => exact Or.inr ⟨_, _, rfl, rfl, runDropImpl_mono h body⟩

end RustSpec.SafetyProof

namespace RustSpec.Theorems
open RustSpec RustSpec.SafetyProof

theorem fuelMono : Statements.FuelMono := by
  intro P n hto _
  unfold Core.run
  rcases (handlers_mono P n).call P.main [] [] with ⟨t, e⟩ | e
  · exact absurd (by unfold Core.run; rw [e]; rfl) (hto t)
  · rw [e]

end RustSpec.Theorems
