import RustSpec.Impl.Check
/-!
Groundwork for the phase B proofs of the checker (`checkSound`, `checkComplete`), kept here
so that the gate keeps checking it. Not imported by anything.

1. The algebra of summaries that the proof sketch at the top of `RustSpec/Impl/Check.lean`
   rests on: `get` of `seq`, `meet`, `weaken`, `enter`; `app` of `seq`, `meet`; both
   directions of `pull`.
2. Inversion of three cases of `Check.expr` in the style of milestone 1
   (`simp only [expr] at h; split at h`), to show that the definition unfolds well.

Run: `lake build RustSpec.Impl.Check && lake env lean tests/CheckAlgebra.lean`.
-/
namespace RustSpec.Check
open Core

theorem look_map (v : Nat) (h : Nat → Eff → Eff) : ∀ l : List (Nat × Eff),
    look v (l.map fun x => (x.1, h x.1 x.2)) = (look v l).map (h v)
  | [] => rfl
  | (w, e) :: r => by
    by_cases hw : w = v
    · subst hw; simp [look]
    · simp [look, hw, look_map v h r]

theorem look_append (v : Nat) : ∀ l₁ l₂ : List (Nat × Eff),
    look v (l₁ ++ l₂) = (look v l₁).or (look v l₂)
  | [], _ => by simp [look]
  | (w, e) :: r, l₂ => by
    by_cases hw : w = v <;> simp [look, hw, look_append v r l₂]

theorem look_filter_none (v : Nat) (g : List (Nat × Eff)) (hv : look v g = none) :
    ∀ l : List (Nat × Eff), look v (l.filter fun x => (look x.1 g).isNone) = look v l
  | [] => rfl
  | (w, e) :: r => by
    by_cases hw : w = v
    · subst hw; simp [look, List.filter, hv]
    · simp only [List.filter]
      split <;> simp [look, hw, look_filter_none v g hv r]

theorem get_seq (f g : Tf) (v : Nat) : (f.seq g).get v = (f.get v).andThen (g.get v) := by
  show (look v (Tf.seq f g).ex).getD (Tf.seq f g).dflt = _
  simp only [Tf.seq, look_append]
  rw [look_map v (fun v e => (f.get v).andThen e)]
  cases hg : look v g.ex with
  | some e => simp [Tf.get, hg]
  | none =>
    simp only [Option.map_none, Option.none_or]
    split
    · next hk =>
      rw [look_filter_none v g.ex hg]
      cases hf : look v f.ex <;> simp [Tf.get, hf, hk, hg, Eff.andThen]
    · next hk =>
      cases hd : g.dflt <;> simp_all [Tf.get, Eff.andThen, look]

theorem get_meet (f g : Tf) (v : Nat) : (f.meet g).get v = (f.get v).meet (g.get v) := by
  show (look v (Tf.meet f g).ex).getD (Tf.meet f g).dflt = _
  simp only [Tf.meet, look_append]
  rw [look_map v (fun v e => e.meet (g.get v))]
  cases hf : look v f.ex with
  | some e => simp [Tf.get, hf]
  | none =>
    simp only [Option.map_none, Option.none_or]
    rw [look_map v (fun _ e => f.dflt.meet e), look_filter_none v f.ex hf]
    cases hg : look v g.ex <;> simp [Tf.get, hg, hf]

theorem Eff.app_andThen (e g : Eff) (b : Bool) : (e.andThen g).app b = g.app (e.app b) := by
  cases g <;> rfl
theorem Eff.app_meet (e g : Eff) (b : Bool) : (e.meet g).app b = (e.app b && g.app b) := by
  cases e <;> cases g <;> cases b <;> rfl

theorem app_seq (f g : Tf) (I : Inits) : (f.seq g).app I = g.app (f.app I) := by
  funext v; simp [Tf.app, get_seq, Eff.app_andThen]
theorem app_meet (f g : Tf) (I : Inits) : (f.meet g).app I = (f.app I).both (g.app I) := by
  funext v; simp [Tf.app, get_meet, Eff.app_meet, Inits.both]

def Need (N : List Nat) (I : Inits) : Prop := ∀ v ∈ N, I v = true

theorem need_ins {x : Nat} {M : List Nat} {I : Inits} : Need (ins x M) I ↔ I x = true ∧ Need M I := by
  unfold Need ins; split <;> simp_all

theorem pull_sound (f : Tf) : ∀ (N M : List Nat) (I : Inits), pull f N = some M → Need M I →
    Need N (f.app I)
  | [], _, _, _, _ => by simp [Need]
  | v :: N, M, I, h, hM => by
    simp only [pull, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
    obtain ⟨M', hN, h⟩ := h
    intro w hw
    have hrest : Need M' I := by
      cases hv : f.get v <;> rw [hv] at h <;> simp at h <;> subst h
      · exact (need_ins.1 hM).2
      · exact hM
    rcases List.mem_cons.1 hw with rfl | hw
    · cases hv : f.get w <;> rw [hv] at h <;> simp at h <;> subst h
      · simp [Tf.app, hv, Eff.app, (need_ins.1 hM).1]
      · simp [Tf.app, hv, Eff.app]
    · exact pull_sound f N M' I hN hrest w hw

theorem pull_complete (f : Tf) : ∀ (N : List Nat) (I : Inits), Need N (f.app I) →
    ∃ M, pull f N = some M ∧ Need M I
  | [], _, _ => ⟨[], rfl, by simp [Need]⟩
  | v :: N, I, h => by
    obtain ⟨M, hM, hMI⟩ := pull_complete f N I (fun w hw => h w (List.mem_cons_of_mem _ hw))
    have hv := h v (List.mem_cons_self ..)
    simp only [Tf.app] at hv
    cases hg : f.get v <;> rw [hg] at hv
    · simp [Eff.app] at hv
    · exact ⟨ins v M, by simp [pull, hM, hg], need_ins.2 ⟨hv, hMI⟩⟩
    · exact ⟨M, by simp [pull, hM, hg], hMI⟩

theorem get_weaken (t : Tf) (v : Nat) : t.weaken.get v = (t.get v).weaken := by
  show (look v t.weaken.ex).getD t.weaken.dflt = _
  simp only [Tf.weaken]
  rw [look_map v (fun _ e => e.weaken)]
  cases h : look v t.ex <;> simp [Tf.get, h]

theorem look_binds (y : Nat) (bs : Binds) (e : Eff) :
    look y (bs.map fun b => (b.2, e)) = if bs.any (·.2 == y) then some e else none := by
  induction bs with
  | nil => rfl
  | cons b r ih =>
    simp only [List.map_cons, look, List.any_cons]
    by_cases hb : b.2 = y
    · simp [hb]
    · have hb' : (b.2 == y) = false := by simp [hb]
      simp only [if_neg hb, hb', Bool.false_or]
      exact ih

theorem app_enter (x : Nat) (moves : Bool) (bs : Binds) (I : Inits) :
    (Tf.enter x moves bs).app I = I.enter x moves bs := by
  funext y
  simp only [Tf.app, Tf.get, Tf.enter, Inits.enter, look_append, look_binds]
  by_cases ha : bs.any (·.2 == y) = true
  · simp [ha, Eff.app]
  · simp only [Bool.not_eq_true] at ha
    simp only [ha, Bool.false_eq_true, ite_false, Option.none_or, Bool.false_or]
    cases moves
    · simp [look, Eff.app]
    · by_cases hy : x = y
      · subst hy; simp [look, Eff.app]
      · simp [look, hy, Eff.app, Ne.symm hy]

/-! ## Unfolding `expr` -/

-- inversion of the `.loop true` case, as the soundness proof will need it
example {P : Program} {k : Can} {Γ : Ctx} {body : Expr} {T : Ty} {F : Flow}
    (h : expr P k Γ (.loop true body) = some (T, F)) :
    ∃ Fb N, expr P ⟨k.ret, true, true⟩ Γ body = some (.unit, Fb) ∧
      pull (Fb.out.meet Fb.cont).weaken Fb.need = some N ∧ T = .unit ∧
      F = .plain ((Fb.out.meet Fb.cont).weaken.seq Fb.brk) N := by
  simp only [expr] at h
  split at h
  · next Fb hb =>
    split at h
    · next N hN => cases h; exact ⟨Fb, N, hb, hN, rfl, rfl⟩
    · cases h
  · cases h

-- inversion of the `.matchE` case
example {P : Program} {k : Can} {Γ : Ctx} {p : Place} {as : Arms} {T : Ty} {F : Flow}
    (h : expr P k Γ (.matchE p as) = some (T, F)) :
    ∃ R eid vs Fa, Γ p.slot = some R ∧ pathTy P R p.path = some (.enum eid) ∧
      P.enums[eid]? = some vs ∧ as.covers vs.length = true ∧
      arms P k Γ p vs as = some (some T, Fa) ∧ F = { Fa with need := ins p.slot Fa.need } := by
  simp only [expr] at h
  split at h
  · next R hR =>
    split at h
    · next eid he =>
      split at h
      · next vs hvs =>
        split at h
        · next hc =>
          split at h
          · next T' Fa ha => cases h; exact ⟨R, eid, vs, Fa, hR, he, hvs, hc, ha, rfl⟩
          · cases h
        · cases h
      · cases h
    · cases h
  · cases h

-- the `.assign` with a path, and `.ite` (a match on three results at once)
example {P : Program} {k : Can} {Γ : Ctx} {c t e : Expr} {T : Ty} {F : Flow}
    (h : expr P k Γ (.ite c t e) = some (T, F)) :
    ∃ Fc Ft Fe, expr P k Γ c = some (.bool, Fc) ∧ expr P k Γ t = some (T, Ft) ∧
      expr P k Γ e = some (T, Fe) ∧ Fc.andThen (Ft.both Fe) = some F := by
  simp only [expr] at h
  split at h
  · next C Fc T₁ Ft T₂ Fe hc ht he =>
    split at h
    · next hCT =>
      obtain ⟨rfl, rfl⟩ := hCT
      cases hF : Fc.andThen (Ft.both Fe) with
      | none => simp [hF] at h
      | some F' => simp [hF] at h; obtain ⟨rfl, rfl⟩ := h; exact ⟨Fc, Ft, Fe, hc, ht, he, hF⟩
    · cases h
  · cases h
end RustSpec.Check
#print axioms RustSpec.Check.app_enter
#print axioms RustSpec.Check.pull_complete
