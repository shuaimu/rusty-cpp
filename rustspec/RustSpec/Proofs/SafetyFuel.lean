import RustSpec.Spec.Typing
import RustSpec.Spec.Statements
/-!
# More fuel does not change a finished Core run

Results are ordered with `timeout` below everything: `OLe r r'` (for the results `Out` of
code in a frame) and `RLe r r'` (for the results `Res` of calls and drops) say that `r` ran
out of fuel, or `r = r'`.

The Core evaluator is monotone in its handlers (`eval_mono`): if every call and drop of `H`
is below the one of `H'`, and `H` allows at most as many rounds of a loop as `H'`, then
`eval H e` is below `eval H' e`. The combinators of the monad all keep the order, because
none of them catches a timeout: `bind`, `ensure`, `catchReturn`, `noExit` and `runIn` pass
it on. For loops, `M.rounds body n` is below `M.rounds body' n'` when `n ≤ n'`: with fewer
rounds, a run either stops at the same point or runs out of rounds, which is a timeout.

`handlers P n` is below `handlers P (n + 1)` by induction on `n`, and `run n P` is a call of
`main` with `handlers P n`.
-/
namespace RustSpec.SafetyProof
open RustSpec RustSpec.Core

/-! ## The monad, applied to a state and a trace -/

theorem bind_apply (m : M σ α) (f : α → M σ β) (s : σ) (tr : Trace) :
    (m >>= f) s tr = match m s tr with
      | .ok (a, s') tr' => f a s' tr'
      | .exit x s' tr' => .exit x s' tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem bind_apply' (m : M σ α) (f : α → M σ β) (s : σ) (tr : Trace) :
    M.bind m f s tr = match m s tr with
      | .ok (a, s') tr' => f a s' tr'
      | .exit x s' tr' => .exit x s' tr'
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl

theorem pure_apply (a : α) (s : σ) (tr : Trace) : (pure a : M σ α) s tr = .ok (a, s) tr := rfl
theorem pure_apply' (a : α) (s : σ) (tr : Trace) : (M.pure a : M σ α) s tr = .ok (a, s) tr := rfl
theorem get_apply (s : σ) (tr : Trace) : (M.get : M σ σ) s tr = .ok (s, s) tr := rfl
theorem put_apply (s' s : σ) (tr : Trace) : (M.put s' : M σ Unit) s tr = .ok ((), s') tr := rfl
theorem stuck_apply (s : σ) (tr : Trace) : (M.stuck : M σ α) s tr = .stuck := rfl
theorem panic_apply (s : σ) (tr : Trace) : (M.panic : M σ α) s tr = .panic tr := rfl
theorem timeout_apply (s : σ) (tr : Trace) : (M.timeout : M σ α) s tr = .timeout tr := rfl
theorem exit_apply (x : Exit) (s : σ) (tr : Trace) : (M.exit x : M σ α) s tr = .exit x s tr := rfl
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
      | .exit _ _ _ => .stuck
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck := rfl
theorem ensure_apply (m : M σ α) (c : M σ Unit) (s : σ) (tr : Trace) :
    M.ensure m c s tr = match m s tr with
      | .ok (a, s') tr' => (M.bind c fun _ => M.pure a) s' tr'
      | .exit x s' tr' => (M.bind c fun _ => M.exit x) s' tr'
      | r => r := rfl
theorem catchReturn_apply (m : M σ Val) (s : σ) (tr : Trace) :
    M.catchReturn m s tr = match m s tr with
      | .exit (.ret v) s' tr' => .ok (v, s') tr'
      | r => r := rfl
theorem noExit_apply (m : M σ α) (s : σ) (tr : Trace) :
    M.noExit m s tr = match m s tr with
      | .exit _ _ _ => .stuck
      | r => r := rfl
theorem rounds_zero (body : M σ Unit) (s : σ) (tr : Trace) :
    M.rounds body 0 s tr = .timeout tr := rfl
theorem rounds_succ (body : M σ Unit) (n : Nat) (s : σ) (tr : Trace) :
    M.rounds body (n + 1) s tr = match body s tr with
      | .ok (_, s') tr' | .exit .cont s' tr' => M.rounds body n s' tr'
      | .exit .brk s' tr' => .ok ((), s') tr'
      | r => r := rfl

/-! ## The order on results -/

/-- `r` ran out of fuel, or it is `r'`. -/
def OLe (r r' : Out σ α) : Prop := (∃ t, r = .timeout t) ∨ r = r'

/-- The same for the results of calls and drops. -/
def RLe (r r' : Res α) : Prop := (∃ t, r = .timeout t) ∨ r = r'

def MLe (m m' : M σ α) : Prop := ∀ s tr, OLe (m s tr) (m' s tr)

theorem OLe.refl (r : Out σ α) : OLe r r := Or.inr rfl
theorem RLe.refl (r : Res α) : RLe r r := Or.inr rfl
theorem MLe.refl (m : M σ α) : MLe m m := fun _ _ => Or.inr rfl

theorem MLe.bind {m m' : M σ α} {f f' : α → M σ β} (hm : MLe m m')
    (hf : ∀ a, MLe (f a) (f' a)) : MLe (M.bind m f) (M.bind m' f') := by
  intro s tr
  rw [bind_apply', bind_apply']
  rcases hm s tr with ⟨t, e⟩ | e
  · rw [e]; exact Or.inl ⟨t, rfl⟩
  rw [← e]
  match m s tr with
  | .ok (a, s') tr' => exact hf a s' tr'
  | .exit _ _ _ => exact OLe.refl _
  | .panic _ => exact OLe.refl _
  | .timeout _ => exact OLe.refl _
  | .stuck => exact OLe.refl _

theorem MLe.lift {f f' : Trace → Res α} (h : ∀ tr, RLe (f tr) (f' tr)) :
    MLe (M.lift f : M σ α) (M.lift f') := by
  intro s tr
  rw [lift_apply, lift_apply]
  rcases h tr with ⟨t, h⟩ | h
  · rw [h]; exact Or.inl ⟨t, rfl⟩
  · rw [h]; exact OLe.refl _

theorem MLe.ensure {m m' : M σ α} {c c' : M σ Unit} (hm : MLe m m') (hc : MLe c c') :
    MLe (M.ensure m c) (M.ensure m' c') := by
  intro s tr
  rw [ensure_apply, ensure_apply]
  rcases hm s tr with ⟨t, e⟩ | e
  · rw [e]; exact Or.inl ⟨t, rfl⟩
  rw [← e]
  match m s tr with
  | .ok (a, s') tr' => exact MLe.bind hc (fun _ => MLe.refl _) s' tr'
  | .exit x s' tr' => exact MLe.bind hc (fun _ => MLe.refl _) s' tr'
  | .panic _ => exact OLe.refl _
  | .timeout _ => exact OLe.refl _
  | .stuck => exact OLe.refl _

theorem MLe.catchReturn {m m' : M σ Val} (hm : MLe m m') :
    MLe (M.catchReturn m) (M.catchReturn m') := by
  intro s tr
  rw [catchReturn_apply, catchReturn_apply]
  rcases hm s tr with ⟨t, e⟩ | e
  · rw [e]; exact Or.inl ⟨t, rfl⟩
  · rw [e]; exact OLe.refl _

theorem MLe.noExit {m m' : M σ α} (hm : MLe m m') : MLe (M.noExit m) (M.noExit m') := by
  intro s tr
  rw [noExit_apply, noExit_apply]
  rcases hm s tr with ⟨t, e⟩ | e
  · rw [e]; exact Or.inl ⟨t, rfl⟩
  · rw [e]; exact OLe.refl _

/-- More rounds, and a body that is defined more often, give a loop that is defined
more often. -/
theorem MLe.rounds {b b' : M σ Unit} (hb : MLe b b') :
    ∀ {n n' : Nat}, n ≤ n' → MLe (M.rounds b n) (M.rounds b' n')
  | 0, _, _ => fun _ tr => Or.inl ⟨tr, rounds_zero _ _ _⟩
  | _ + 1, 0, h => absurd h (Nat.not_succ_le_zero _)
  | n + 1, n' + 1, h => by
    intro s tr
    rw [rounds_succ, rounds_succ]
    have hn : n ≤ n' := Nat.le_of_succ_le_succ h
    rcases hb s tr with ⟨t, e⟩ | e
    · rw [e]; exact Or.inl ⟨t, rfl⟩
    rw [← e]
    match b s tr with
    | .ok (_, s') tr' => exact MLe.rounds hb hn s' tr'
    | .exit .cont s' tr' => exact MLe.rounds hb hn s' tr'
    | .exit .brk _ _ => exact OLe.refl _
    | .exit (.ret _) _ _ => exact OLe.refl _
    | .panic _ => exact OLe.refl _
    | .timeout _ => exact OLe.refl _
    | .stuck => exact OLe.refl _

theorem RLe.runIn {m m' : M σ α} (h : MLe m m') (s : σ) (tr : Trace) :
    RLe (M.runIn m s tr) (M.runIn m' s tr) := by
  rw [runIn_apply, runIn_apply]
  rcases h s tr with ⟨t, h⟩ | h
  · rw [h]; exact Or.inl ⟨t, rfl⟩
  · rw [h]; exact RLe.refl _

/-- Handlers ordered pointwise, and by the number of rounds they allow. -/
structure HLe (H H' : Handlers) : Prop where
  call : ∀ f vs tr, RLe (H.call f vs tr) (H'.call f vs tr)
  drop : ∀ v tr, RLe (H.drop v tr) (H'.drop v tr)
  rounds : H.rounds ≤ H'.rounds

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

theorem closeArm_mono (h : HLe H H') :
    ∀ bs : Binds, MLe (closeArm (endScope H) bs) (closeArm (endScope H') bs)
  | [] => MLe.refl _
  | (_, x) :: bs => by
    simp only [closeArm]
    exact MLe.bind (closeArm_mono h bs) fun _ => endScope_mono h x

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
    exact MLe.bind (MLe.noExit (eval_mono h a)) fun _ =>
      MLe.bind (MLe.noExit (eval_mono h b)) fun _ => MLe.refl _
  | .mkStruct _ _ args => by
    simp only [eval]; exact MLe.bind (evalArgs_mono h args) fun _ => MLe.refl _
  | .mkEnum _ _ args => by
    simp only [eval]; exact MLe.bind (evalArgs_mono h args) fun _ => MLe.refl _
  | .boxNew e => by
    simp only [eval]; exact MLe.bind (eval_mono h e) fun _ => MLe.refl _
  | .unbox e => by
    simp only [eval]; exact MLe.bind (eval_mono h e) fun _ => MLe.refl _
  | .call f args => by
    simp only [eval]
    exact MLe.bind (evalArgs_mono h args) fun vs => MLe.lift (h.call f vs)
  | .ite c t e => by
    simp only [eval]
    refine MLe.bind (eval_mono h c) fun v => ?_
    cases v with
    | bool b => cases b
                · exact eval_mono h e
                · exact eval_mono h t
    | _ => exact MLe.refl _
  | .letE x _ init body => by
    simp only [eval]
    exact MLe.bind (eval_mono h init) fun _ => MLe.bind (MLe.refl _) fun _ =>
      MLe.ensure (eval_mono h body) (endScope_mono h x)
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
  | .matchE p arms => by
    simp only [eval]
    exact MLe.bind (MLe.refl _) fun kfs => evalArms_mono h p kfs.1 kfs.2 arms
  | .loop _ body => by
    simp only [eval]
    exact MLe.bind (MLe.rounds (MLe.bind (eval_mono h body) fun _ => MLe.refl _) h.rounds)
      fun _ => MLe.refl _
  | .brk => MLe.refl _
  | .cont => MLe.refl _
  | .ret e => by
    simp only [eval]; exact MLe.bind (eval_mono h e) fun _ => MLe.refl _
  | .coerce _ e => by
    simp only [eval]; exact MLe.bind (eval_mono h e) fun _ => MLe.refl _
theorem evalArgs_mono (h : HLe H H') : ∀ as : Args, MLe (evalArgs H as) (evalArgs H' as)
  | .nil => MLe.refl _
  | .cons e rest => by
    simp only [evalArgs]
    exact MLe.bind (MLe.noExit (eval_mono h e)) fun _ =>
      MLe.bind (evalArgs_mono h rest) fun _ => MLe.refl _
theorem evalArms_mono (h : HLe H H') (p : Place) (k : Nat) (fs : List Val) :
    ∀ arms : Arms, MLe (evalArms H p k fs arms) (evalArms H' p k fs arms)
  | .nil => MLe.refl _
  | .wild body => by
    simp only [evalArms]; exact eval_mono h body
  | .cons k' _ bs body rest => by
    simp only [evalArms]
    split
    · exact MLe.bind (MLe.refl _) fun _ =>
        MLe.ensure (eval_mono h body) (closeArm_mono h bs)
    · exact evalArms_mono h p k fs rest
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
  · exact RLe.runIn (MLe.ensure (MLe.catchReturn (eval_mono h d.body))
      (endParams_mono h _)) _ tr
  · exact RLe.refl _

theorem runDropImpl_mono (h : HLe H H') (body : Expr) (self : Val) (tr : Trace) :
    RLe (runDropImpl H body self tr) (runDropImpl H' body self tr) := by
  unfold runDropImpl
  exact RLe.runIn (MLe.bind (MLe.catchReturn (eval_mono h body)) fun r =>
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
  | .enum _ _ fs, tr => dropAll_mono h fs tr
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
        | .ok (.enum _ _ _) _ => exact RLe.refl _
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
      | .enum _ _ _ => exact Or.inl ⟨tr, rfl⟩
      | .box _ => exact Or.inl ⟨tr, rfl⟩
    · exact Nat.zero_le _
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
    · show n + 1 ≤ n + 1 + 1
      exact Nat.le_succ _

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
