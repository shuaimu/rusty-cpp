import RustSpec.Impl.Check
import RustSpec.Spec.Statements
/-!
# The checker decides `WTProgram`

`Check.expr` returns a summary of an expression, independent of the state before it (see
the top of `RustSpec/Impl/Check.lean`). It is proved to follow `HasTy` in both directions,
by mutual structural recursion on the expression (with `exprs` and `arms`):

* `expr_sound`: if it returns `(T, F)`, then from every state `I` that has the variables
  `F.need`, under every `K` that fits (`Fits`: its `break` and `continue` states are
  within those of `F`), `HasTy P K Γ I e T (F.out.app I)`. For a loop, the rule's
  invariant is the largest one, `L := ((F.out.meet F.cont).weaken).app I`, and its `break`
  state is `F.brk.app L` (`loop_inv`).
* `expr_complete`: if `HasTy P K Γ I e T I'`, then it returns some `(T, F)` with `F.need`
  in `I`, `I'` within `F.out.app I`, and the `break` and `continue` states of `K` within
  those of `F` (`Covers`). The rules are syntax directed, so the derivation is inverted
  one step at a time. For a loop, the induction hypothesis at the rule's invariant `L`
  shows that the body and every `continue` keep all of `L`, so `L` is within the largest
  invariant (`loop_max`), and the rest is monotonicity (`app_mono`).

The state after an expression is not unique (a loop may take any `break` state that its
`break`s allow), so completeness gives "within" rather than equality.
-/
namespace RustSpec.Check
open RustSpec Core

/-! ## States -/

theorem within_refl (I : Inits) : I.within I := fun _ h => h

theorem within_trans {I J K : Inits} (h₁ : I.within J) (h₂ : J.within K) : I.within K :=
  fun x h => h₂ x (h₁ x h)

theorem within_all (I : Inits) : I.within Inits.all := fun _ _ => rfl

theorem within_both {B I J : Inits} : B.within (I.both J) ↔ B.within I ∧ B.within J := by
  constructor
  · intro h
    exact ⟨fun x hx => by have := h x hx; simp [Inits.both] at this; exact this.1,
           fun x hx => by have := h x hx; simp [Inits.both] at this; exact this.2⟩
  · rintro ⟨h₁, h₂⟩ x hx
    simp [Inits.both, h₁ x hx, h₂ x hx]

theorem both_mono {I J I' J' : Inits} (h₁ : I.within I') (h₂ : J.within J') :
    (I.both J).within (I'.both J') := by
  intro x hx
  simp only [Inits.both, Bool.and_eq_true] at hx ⊢
  exact ⟨h₁ x hx.1, h₂ x hx.2⟩

theorem set_mono {I J : Inits} (x : Nat) (b : Bool) (h : I.within J) :
    (I.set x b).within (J.set x b) := by
  intro y hy
  simp only [Inits.set] at hy ⊢
  by_cases hx : y = x
  · simp only [hx, ite_true] at hy ⊢; exact hy
  · simp only [hx, ite_false] at hy ⊢; exact h y hy

/-! ## Effects and transfer functions -/

theorem Eff.app_andThen (e g : Eff) (b : Bool) : (e.andThen g).app b = g.app (e.app b) := by
  cases g <;> rfl

theorem Eff.app_meet (e g : Eff) (b : Bool) : (e.meet g).app b = (e.app b && g.app b) := by
  cases e <;> cases g <;> cases b <;> rfl

/-- What survives the largest loop invariant survives the body and every `continue`. -/
theorem Eff.loop_inv (a b : Eff) (x : Bool) :
    ((a.meet b).weaken).app x = true → x = true ∧ a.app true = true ∧ b.app true = true := by
  cases a <;> cases b <;> cases x <;> decide

theorem Eff.loop_max (a b : Eff) : a.app true = true → b.app true = true →
    ((a.meet b).weaken).app true = true := by
  cases a <;> cases b <;> decide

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

theorem look_binds (y : Nat) (bs : Binds) (e : Eff) :
    look y (bs.map fun b => (b.2, e)) = if bs.any (·.2 == y) then some e else none := by
  induction bs with
  | nil => rfl
  | cons b r ih =>
    simp only [List.map_cons, look, List.any_cons]
    by_cases hb : b.2 = y
    · simp [hb]
    · have hb' : (b.2 == y) = false := by simp [hb]
      simp only [hb, hb', Bool.false_or, ite_false]
      exact ih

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

theorem get_weaken (t : Tf) (v : Nat) : t.weaken.get v = (t.get v).weaken := by
  show (look v t.weaken.ex).getD t.weaken.dflt = _
  simp only [Tf.weaken]
  rw [look_map v (fun _ e => e.weaken)]
  cases h : look v t.ex <;> simp [Tf.get, h]

theorem app_seq (f g : Tf) (I : Inits) : (f.seq g).app I = g.app (f.app I) := by
  funext v; simp [Tf.app, get_seq, Eff.app_andThen]

theorem app_meet (f g : Tf) (I : Inits) : (f.meet g).app I = (f.app I).both (g.app I) := by
  funext v; simp [Tf.app, get_meet, Eff.app_meet, Inits.both]

theorem app_one (x : Nat) (b : Bool) (I : Inits) :
    (Tf.one x (if b then .gen else .kill)).app I = I.set x b := by
  funext v
  by_cases hv : x = v
  · subst hv; cases b <;> simp [Tf.app, Tf.get, Tf.one, look, Inits.set, Eff.app]
  · simp [Tf.app, Tf.get, Tf.one, look, Inits.set, Eff.app, hv, Ne.symm hv]

theorem app_kill (x : Nat) (I : Inits) : (Tf.one x .kill).app I = I.set x false :=
  app_one x false I

theorem app_gen (x : Nat) (I : Inits) : (Tf.one x .gen).app I = I.set x true :=
  app_one x true I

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

theorem app_leave (bs : Binds) (I : Inits) : (Tf.leave bs).app I = I.leave bs := by
  funext y
  simp only [Tf.app, Tf.get, Tf.leave, Inits.leave, look_binds]
  by_cases ha : bs.any (·.2 == y) = true <;> simp [ha, Eff.app]

theorem app_mono (t : Tf) {I J : Inits} (h : I.within J) : (t.app I).within (t.app J) := by
  intro v hv
  simp only [Tf.app] at hv ⊢
  cases hg : t.get v <;> simp only [hg, Eff.app, Bool.false_eq_true] at hv ⊢
  exact h v hv

/-- The largest loop invariant, `Lt.app I`: it is within `I`, and from it, every variable
of it still holds a value after the body and at every `continue`. -/
theorem loop_inv (f c : Tf) (I : Inits) :
    let L := ((f.meet c).weaken).app I
    L.within I ∧ L.within (f.app L) ∧ L.within (c.app L) := by
  intro L
  have h : ∀ v, L v = true → I v = true ∧ (f.get v).app true = true ∧ (c.get v).app true = true :=
    fun v hv => Eff.loop_inv _ _ _ (by simpa [L, Tf.app, get_weaken, get_meet] using hv)
  refine ⟨fun v hv => (h v hv).1, fun v hv => ?_, fun v hv => ?_⟩
  · simp only [Tf.app, hv]; exact (h v hv).2.1
  · simp only [Tf.app, hv]; exact (h v hv).2.2

/-- Every loop invariant the rules allow is within the largest one. -/
theorem loop_max (f c : Tf) {I L : Inits} (hI : L.within I) (hf : L.within (f.app L))
    (hc : L.within (c.app L)) : L.within (((f.meet c).weaken).app I) := by
  intro v hv
  have h₁ := hf v hv
  have h₂ := hc v hv
  simp only [Tf.app, hv] at h₁ h₂
  simp only [Tf.app, get_weaken, get_meet, hI v hv]
  exact Eff.loop_max _ _ h₁ h₂

/-! ## Requirements -/

/-- Every variable of `N` holds a value in `I`. -/
def Need (N : List Nat) (I : Inits) : Prop := ∀ v ∈ N, I v = true

theorem need_nil (I : Inits) : Need [] I := fun _ h => nomatch h

theorem need_mono {N : List Nat} {I J : Inits} (h : I.within J) (hN : Need N I) : Need N J :=
  fun v hv => h v (hN v hv)

theorem need_ins {x : Nat} {M : List Nat} {I : Inits} :
    Need (ins x M) I ↔ I x = true ∧ Need M I := by
  unfold Need ins; split <;> simp_all

theorem need_union {N M : List Nat} {I : Inits} :
    Need (union N M) I ↔ Need N I ∧ Need M I := by
  induction N with
  | nil => simp [union, Need]
  | cons v N ih =>
    simp only [union, List.foldr_cons] at ih ⊢
    rw [need_ins, ih]
    simp [Need, and_assoc]

theorem pull_sound (f : Tf) : ∀ (N M : List Nat) (I : Inits), pull f N = some M → Need M I →
    Need N (f.app I)
  | [], _, _, _, _ => need_nil _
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
  | [], _, _ => ⟨[], rfl, need_nil _⟩
  | v :: N, I, h => by
    obtain ⟨M, hM, hMI⟩ := pull_complete f N I (fun w hw => h w (List.mem_cons_of_mem _ hw))
    have hv := h v (List.mem_cons_self ..)
    simp only [Tf.app] at hv
    cases hg : f.get v <;> rw [hg] at hv
    · simp [Eff.app] at hv
    · exact ⟨ins v M, by simp [pull, hM, hg], need_ins.2 ⟨hv, hMI⟩⟩
    · exact ⟨M, by simp [pull, hM, hg], hMI⟩

/-! ## Summaries -/

/-- `K` allows what the flags `k` allow, and its `break` and `continue` states are within
`b` and `c`. -/
structure Fits (k : Can) (K : Ctl) (b c : Inits) : Prop where
  ret : K.ret = k.ret
  brk : k.brk = true → ∃ B, K.brk = some B ∧ B.within b
  cont : k.cont = true → ∃ L, K.cont = some L ∧ L.within c

theorem Fits.mono {k : Can} {K : Ctl} {b c b' c' : Inits} (h : Fits k K b c)
    (hb : b.within b') (hc : c.within c') : Fits k K b' c' where
  ret := h.ret
  brk hk := let ⟨B, h₁, h₂⟩ := h.brk hk; ⟨B, h₁, within_trans h₂ hb⟩
  cont hk := let ⟨L, h₁, h₂⟩ := h.cont hk; ⟨L, h₁, within_trans h₂ hc⟩

theorem Fits.left {k : Can} {K : Ctl} {b c b' c' : Inits} (h : Fits k K (b.both b') (c.both c')) :
    Fits k K b c :=
  h.mono (fun x hx => by simp [Inits.both] at hx; exact hx.1)
    (fun x hx => by simp [Inits.both] at hx; exact hx.1)

theorem Fits.right {k : Can} {K : Ctl} {b c b' c' : Inits} (h : Fits k K (b.both b') (c.both c')) :
    Fits k K b' c' :=
  h.mono (fun x hx => by simp [Inits.both] at hx; exact hx.2)
    (fun x hx => by simp [Inits.both] at hx; exact hx.2)

theorem Fits.none (K : Ctl) (hK : K.ret = none) (b c : Inits) : Fits .none K b c where
  ret := hK
  brk h := nomatch h
  cont h := nomatch h

theorem after_eq {f : Tf} {b F : Flow} (h : Flow.after f b = some F) :
    ∃ N, pull f b.need = some N ∧ F = ⟨f.seq b.out, N, f.seq b.brk, f.seq b.cont⟩ := by
  simp only [Flow.after, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
  obtain ⟨N, hN, h⟩ := h
  exact ⟨N, hN, (Option.some.inj h).symm⟩

theorem andThen_eq {a b F : Flow} (h : a.andThen b = some F) :
    ∃ N, pull a.out b.need = some N ∧
      F = ⟨a.out.seq b.out, union a.need N, a.brk.meet (a.out.seq b.brk),
        a.cont.meet (a.out.seq b.cont)⟩ := by
  simp only [Flow.andThen, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
  obtain ⟨b', hb', h⟩ := h
  obtain ⟨N, hN, rfl⟩ := after_eq hb'
  exact ⟨N, hN, (Option.some.inj h).symm⟩

/-- The summary of `f` and then `b`, read from state `I`. -/
theorem after_sound {k : Can} {K : Ctl} {f : Tf} {b F : Flow} {I : Inits}
    (h : Flow.after f b = some F) (hN : Need F.need I) (hK : Fits k K (F.brk.app I) (F.cont.app I)) :
    Need b.need (f.app I) ∧ Fits k K (b.brk.app (f.app I)) (b.cont.app (f.app I)) ∧
      F.out.app I = b.out.app (f.app I) := by
  obtain ⟨N, hp, rfl⟩ := after_eq h
  simp only [app_seq] at hK ⊢
  exact ⟨pull_sound f _ _ _ hp hN, hK, trivial⟩

/-- The summary of `a` and then `b`, read from state `I`. -/
theorem andThen_sound {k : Can} {K : Ctl} {a b F : Flow} {I : Inits}
    (h : a.andThen b = some F) (hN : Need F.need I) (hK : Fits k K (F.brk.app I) (F.cont.app I)) :
    Need a.need I ∧ Fits k K (a.brk.app I) (a.cont.app I) ∧
      Need b.need (a.out.app I) ∧ Fits k K (b.brk.app (a.out.app I)) (b.cont.app (a.out.app I)) ∧
      F.out.app I = b.out.app (a.out.app I) := by
  obtain ⟨N, hp, rfl⟩ := andThen_eq h
  simp only [app_seq, app_meet] at hK ⊢
  obtain ⟨h₁, h₂⟩ := need_union.1 hN
  exact ⟨h₁, hK.left, pull_sound _ _ _ _ hp h₂, hK.right, trivial⟩

theorem both_sound {k : Can} {K : Ctl} {a b : Flow} {I : Inits}
    (hN : Need (a.both b).need I) (hK : Fits k K ((a.both b).brk.app I) ((a.both b).cont.app I)) :
    Need a.need I ∧ Need b.need I ∧ Fits k K (a.brk.app I) (a.cont.app I) ∧
      Fits k K (b.brk.app I) (b.cont.app I) := by
  simp only [Flow.both, app_meet] at hN hK
  obtain ⟨h₁, h₂⟩ := need_union.1 hN
  exact ⟨h₁, h₂, hK.left, hK.right⟩

/-- What completeness promises about a summary `F` of code that the rules take from `I` to
`I'` under `K`. -/
structure Covers (K : Ctl) (I I' : Inits) (F : Flow) : Prop where
  need : Need F.need I
  out : I'.within (F.out.app I)
  brk : ∀ B, K.brk = some B → B.within (F.brk.app I)
  cont : ∀ L, K.cont = some L → L.within (F.cont.app I)

theorem after_complete {f : Tf} {b : Flow} {I J : Inits} (hJ : J.within (f.app I))
    (hb : Need b.need J) :
    ∃ F, Flow.after f b = some F ∧ Need F.need I ∧ F.out = f.seq b.out ∧
      F.brk = f.seq b.brk ∧ F.cont = f.seq b.cont := by
  obtain ⟨N, hp, hN⟩ := pull_complete f b.need I (need_mono hJ hb)
  exact ⟨⟨f.seq b.out, N, f.seq b.brk, f.seq b.cont⟩, by simp [Flow.after, hp], hN, rfl, rfl, rfl⟩

theorem andThen_complete {a b : Flow} {I J : Inits} (ha : Need a.need I)
    (hJ : J.within (a.out.app I)) (hb : Need b.need J) :
    ∃ F, a.andThen b = some F ∧ Need F.need I ∧ F.out = a.out.seq b.out ∧
      F.brk = a.brk.meet (a.out.seq b.brk) ∧ F.cont = a.cont.meet (a.out.seq b.cont) := by
  obtain ⟨N, hp, hN⟩ := pull_complete a.out b.need I (need_mono hJ hb)
  exact ⟨⟨a.out.seq b.out, union a.need N, a.brk.meet (a.out.seq b.brk),
    a.cont.meet (a.out.seq b.cont)⟩, by simp [Flow.andThen, Flow.after, hp],
    need_union.2 ⟨ha, hN⟩, rfl, rfl, rfl⟩

/-- `a` from `I` to `J`, then `b` from `J` to `J'`. -/
theorem Covers.andThen {K : Ctl} {I J J' J₂ : Inits} {a b : Flow} (ha : Covers K I J a)
    (hb : Covers K J₂ J' b) (hJ : J₂.within J) :
    ∃ F, a.andThen b = some F ∧ Covers K I J' F := by
  obtain ⟨F, h, hN, ho, hbk, hc⟩ := andThen_complete ha.need (within_trans hJ ha.out) hb.need
  refine ⟨F, h, hN, ?_, ?_, ?_⟩
  · rw [ho, app_seq]; exact within_trans hb.out (app_mono _ (within_trans hJ ha.out))
  · intro B hB
    rw [hbk, app_meet, app_seq]
    exact within_both.2 ⟨ha.brk B hB,
      within_trans (hb.brk B hB) (app_mono _ (within_trans hJ ha.out))⟩
  · intro L hL
    rw [hc, app_meet, app_seq]
    exact within_both.2 ⟨ha.cont L hL,
      within_trans (hb.cont L hL) (app_mono _ (within_trans hJ ha.out))⟩

theorem Covers.both {K : Ctl} {I I₁ I₂ : Inits} {a b : Flow} (ha : Covers K I I₁ a)
    (hb : Covers K I I₂ b) : Covers K I (I₁.both I₂) (a.both b) where
  need := need_union.2 ⟨ha.need, hb.need⟩
  out := by simp only [Flow.both, app_meet]; exact both_mono ha.out hb.out
  brk B hB := by simp only [Flow.both, app_meet]; exact within_both.2 ⟨ha.brk B hB, hb.brk B hB⟩
  cont L hL := by simp only [Flow.both, app_meet]; exact within_both.2 ⟨ha.cont L hL, hb.cont L hL⟩

/-- The summary of code without early exits. -/
theorem Covers.plain {K : Ctl} {I I' : Inits} {f : Tf} {N : List Nat} (hN : Need N I)
    (ho : I'.within (f.app I)) : Covers K I I' (.plain f N) where
  need := hN
  out := ho
  brk _ _ := within_all _
  cont _ _ := within_all _

/-! ## Paths, operators, patterns -/

theorem pathTy_iff {P : Program} : ∀ (ps : List Proj) (R T : Ty),
    pathTy P R ps = some T ↔ PathTy P R ps T
  | [], R, T => by
    constructor
    · intro h; cases h; exact .nil
    · intro h; cases h; rfl
  | .field i :: ps, .struct sid, T => by
    constructor
    · intro h
      simp only [pathTy] at h
      split at h
      · next d hd =>
        split at h
        · next F hF => exact .field hd hF ((pathTy_iff ps F T).1 h)
        · cases h
      · cases h
    · intro h
      cases h with
      | field hd hF hp => simp [pathTy, hd, hF, (pathTy_iff ps _ T).2 hp]
  | .deref :: ps, .box B, T => by
    simp only [pathTy]
    constructor
    · intro h; exact .deref ((pathTy_iff ps B T).1 h)
    · intro h; cases h with | deref hp => exact (pathTy_iff ps B T).2 hp
  | .field _ :: _, .int _, _ | .field _ :: _, .bool, _ | .field _ :: _, .unit, _
  | .field _ :: _, .box _, _ | .field _ :: _, .enum _, _ | .field _ :: _, .never, _
  | .deref :: _, .int _, _ | .deref :: _, .bool, _ | .deref :: _, .unit, _
  | .deref :: _, .struct _, _ | .deref :: _, .enum _, _ | .deref :: _, .never, _ => by
    simp only [pathTy]
    constructor
    · intro h; cases h
    · intro h; cases h

theorem binTy_iff (op : BinOp) (A R : Ty) : binTy op A = some R ↔ BinTy op A R := by
  constructor
  · intro h
    cases A with
    | int t =>
      cases ha : op.isArith <;> simp [binTy, ha] at h <;> subst h
      · exact .cmpInt ha
      · exact .arith ha
    | bool =>
      cases op <;> simp only [binTy, Option.some.injEq, reduceCtorEq] at h <;> subst h
      · exact .eqBool
      · exact .neBool
    | unit | struct _ | enum _ | box _ | never => simp [binTy] at h
  · intro h
    cases h with
    | arith ha => simp [binTy, ha]
    | cmpInt ha => simp [binTy, ha]
    | eqBool => rfl
    | neBool => rfl

theorem printable_iff (T : Ty) : printable T = true ↔ T = .bool ∨ ∃ t, T = .int t := by
  cases T <;> simp [printable]

theorem armOk_iff {Γ : Ctx} {p : Place} {Fs : List Ty} {moves : Bool} {bs : Binds} :
    armOk Γ p Fs moves bs = true ↔ ArmOk Γ p Fs moves bs := by
  simp only [armOk, Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq, Bool.or_eq_true,
    Option.isNone_iff_eq_none, Bool.not_eq_true', List.isEmpty_iff, List.mem_range]
  constructor
  · rintro ⟨⟨⟨hf, hd⟩, hc⟩, ht⟩
    refine ⟨fun b hb => (hf b hb).1, fun b hb => (hf b hb).2, hd, ?_, ?_⟩
    · intro hm b hb F hF
      rcases hc with hc | hc
      · simp [hm] at hc
      · have := hc b hb; rw [hF] at this; simpa using this
    · intro hm
      rcases ht with ht | ⟨⟨hp, hn⟩, ha⟩
      · simp [hm] at ht
      · refine ⟨hp, hn, fun i F hF hF' => ?_⟩
        have hi : i < Fs.length := (List.getElem?_eq_some_iff.1 hF).1
        have := ha i hi
        rw [hF] at this
        simpa [hF'] using this
  · intro h
    refine ⟨⟨⟨fun b hb => ⟨h.fields b hb, h.fresh b hb⟩, h.distinct⟩, ?_⟩, ?_⟩
    · cases hm : moves
      · right; intro b hb
        cases hF : Fs[b.1]? with
        | none => rfl
        | some F => simpa using h.copies hm b hb F hF
      · left; rfl
    · cases hm : moves
      · left; rfl
      · right
        obtain ⟨hp, hn, ha⟩ := h.takes hm
        refine ⟨⟨hp, hn⟩, fun i _ => ?_⟩
        cases hF : Fs[i]? with
        | none => rfl
        | some F =>
          cases hc : F.isCopy
          · simpa [hc] using ha i F hF hc
          · simp [hc]


theorem need_one {x : Nat} {I : Inits} : Need [x] I ↔ I x = true := by simp [Need]

theorem map_pair {o : Option Flow} {T' T : Ty} {F : Flow} (h : o.map (T', ·) = some (T, F)) :
    o = some F ∧ T' = T := by
  cases o with
  | none => cases h
  | some G => simp only [Option.map_some, Option.some.injEq, Prod.mk.injEq] at h; exact ⟨by rw [h.2], h.1⟩

/-- `f`, then `b`, then `g` at the end of `b`, read from state `I`. -/
theorem after_then_sound {k : Can} {K : Ctl} {f g : Tf} {b F : Flow} {I : Inits}
    (h : Flow.after f (b.thenOut g) = some F) (hN : Need F.need I)
    (hK : Fits k K (F.brk.app I) (F.cont.app I)) :
    Need b.need (f.app I) ∧ Fits k K (b.brk.app (f.app I)) (b.cont.app (f.app I)) ∧
      F.out.app I = g.app (b.out.app (f.app I)) := by
  obtain ⟨h₁, h₂, h₃⟩ := after_sound h hN hK
  exact ⟨h₁, h₂, by rw [h₃]; exact app_seq _ _ _⟩

theorem Fits.empty (b c : Inits) : Fits .none {} b c := Fits.none _ rfl b c

/-! ## Soundness -/

mutual
theorem expr_sound {P : Program} (e : Expr) : ∀ {k : Can} {Γ : Ctx} {T : Ty} {F : Flow}
    {K : Ctl} {I : Inits}, expr P k Γ e = some (T, F) → Need F.need I →
    Fits k K (F.brk.app I) (F.cont.app I) → HasTy P K Γ I e T (F.out.app I) := by
  match e with
  | .int t i =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next hi => cases h; exact .int hi
    · cases h
  | .bool b => intro k Γ T F K I h hN hK; simp only [expr] at h; cases h; exact .bool
  | .unit => intro k Γ T F K I h hN hK; simp only [expr] at h; cases h; exact .unit
  | .copy p =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next R hR =>
      split at h
      · next U hU =>
        split at h
        · next hc => cases h; exact .copy hR (need_one.1 hN) ((pathTy_iff _ _ _).1 hU) hc
        · cases h
      · cases h
    · cases h
  | .move x =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next U hU =>
      split at h
      · cases h
      · next hc =>
        cases h
        show HasTy P K Γ I _ _ ((Tf.one x .kill).app I)
        rw [app_kill]
        exact .move hU (need_one.1 hN) (by simpa using hc)
    · cases h
  | .un .neg e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next t F' he =>
      split at h
      · next hs => cases h; exact .neg (expr_sound e he hN hK) hs
      · cases h
    · cases h
  | .un .not e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next F' he => cases h; exact .not (expr_sound e he hN hK)
    · cases h
  | .bin op a b =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next A Fa B Fb ha hb =>
      split at h
      · next hAB =>
        subst hAB
        split at h
        · next R F' hR hF =>
          cases h
          obtain ⟨hN₁, -, hN₂, -, hout⟩ := andThen_sound hF hN (Fits.empty _ _)
          show HasTy P K Γ I _ _ (F'.out.app I)
          rw [hout]
          exact .bin (expr_sound a ha hN₁ (Fits.empty _ _)) (expr_sound b hb hN₂ (Fits.empty _ _))
            ((binTy_iff _ _ _).1 hR)
        · cases h
      · cases h
    · cases h
  | .mkStruct sid order args =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next d hd =>
      split at h
      · next hc =>
        split at h
        · next Ts Us F' hTs hargs =>
          split at h
          · next hU => subst hU; cases h; exact .mkStruct hd hc.1 hc.2 hTs (exprs_sound args hargs hN)
          · cases h
        · cases h
      · cases h
    · cases h
  | .mkEnum eid j args =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next vs hvs =>
      split at h
      · next Ts Us F' hTs hargs =>
        split at h
        · next hU => subst hU; cases h; exact .mkEnum hvs hTs (exprs_sound args hargs hN)
        · cases h
      · cases h
    · cases h
  | .boxNew e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next U F' he => cases h; exact .boxNew (expr_sound e he hN hK)
    · cases h
  | .unbox e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next U F' he => cases h; exact .unbox (expr_sound e he hN hK)
    · cases h
  | .call f args =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next d Us F' hd hargs =>
      split at h
      · next hU => subst hU; cases h; exact .call hd (exprs_sound args hargs hN)
      · cases h
    · cases h
  | .ite c t e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next C Fc T₁ Ft T₂ Fe hc ht he =>
      split at h
      · next hCT =>
        obtain ⟨rfl, rfl⟩ := hCT
        obtain ⟨hF, rfl⟩ := map_pair h
        obtain ⟨hN₁, hK₁, hN₂, hK₂, hout⟩ := andThen_sound hF hN hK
        obtain ⟨hNt, hNe, hKt, hKe⟩ := both_sound hN₂ hK₂
        rw [hout]
        simp only [Flow.both, app_meet]
        exact .ite (expr_sound c hc hN₁ hK₁) (expr_sound t ht hNt hKt) (expr_sound e he hNe hKe)
      · cases h
    · cases h
  | .letE x U init body =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next hx =>
      split at h
      · next U' Fi R Fb hi hb =>
        split at h
        · next hU =>
          subst hU
          split at h
          · next F' hF' =>
            obtain ⟨hF, rfl⟩ := map_pair h
            obtain ⟨hN₁, hK₁, hN₂, hK₂, hout⟩ := andThen_sound hF hN hK
            obtain ⟨hNb, hKb, hout'⟩ := after_then_sound hF' hN₂ hK₂
            have hb' := expr_sound body hb hNb hKb
            rw [app_gen] at hb'
            rw [hout, hout', app_gen, app_kill]
            exact .letE hx (expr_sound init hi hN₁ hK₁) hb'
          · cases h
        · cases h
      · cases h
    · cases h
  | .seq a b =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next A Fa B Fb ha hb =>
      obtain ⟨hF, rfl⟩ := map_pair h
      obtain ⟨hN₁, hK₁, hN₂, hK₂, hout⟩ := andThen_sound hF hN hK
      rw [hout]
      exact .seq (expr_sound a ha hN₁ hK₁) (expr_sound b hb hN₂ hK₂)
    · cases h
  | .assign ⟨x, []⟩ e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next T₀ U F' hT he =>
      split at h
      · next hU =>
        subst hU; cases h
        show HasTy P K Γ I _ _ ((F'.out.seq (Tf.one x .gen)).app I)
        rw [app_seq, app_gen]
        exact .assignVar hT (expr_sound e he hN hK)
      · cases h
    · cases h
  | .assign ⟨x, q :: qs⟩ e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next R hR =>
      split at h
      · next T₀ U F' hp he =>
        split at h
        · next hU =>
          subst hU
          split at h
          · next N hpN =>
            cases h
            obtain ⟨h₁, h₂⟩ := need_union.1 hN
            exact .assignPath hR (List.cons_ne_nil _ _) ((pathTy_iff _ _ _).1 hp)
              (expr_sound (F := F') e he h₁ hK) (need_one.1 (pull_sound _ _ _ _ hpN h₂))
          · cases h
        · cases h
      · cases h
    · cases h
  | .print e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next U F' he =>
      split at h
      · next hp => cases h; exact .print (expr_sound e he hN hK) ((printable_iff _).1 hp)
      · cases h
    · cases h
  | .matchE p as =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next R hR =>
      split at h
      · next eid hp =>
        split at h
        · next vs hvs =>
          split at h
          · next hcov =>
            split at h
            · next T' F' ha =>
              cases h
              obtain ⟨hI, hN'⟩ := need_ins.1 hN
              exact .matchE hR hI ((pathTy_iff _ _ _).1 hp) hvs hcov
                (arms_sound (F := F') as ha (fun _ hU => (Option.some.inj hU).symm) hN' hK)
            · cases h
          · cases h
        · cases h
      · cases h
    · cases h
  | .loop true body =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next Fb hb =>
      split at h
      · next N hp =>
        cases h
        obtain ⟨h₁, h₂, h₃⟩ := loop_inv Fb.out Fb.cont I
        show HasTy P K Γ I _ _ ((((Fb.out.meet Fb.cont).weaken).seq Fb.brk).app I)
        rw [app_seq]
        exact .loop h₁ (expr_sound body hb (pull_sound _ _ _ _ hp hN)
          ⟨hK.ret, fun _ => ⟨_, rfl, within_refl _⟩, fun _ => ⟨_, rfl, h₃⟩⟩) h₂
      · cases h
    · cases h
  | .loop false body =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next Fb hb =>
      split at h
      · next N hp =>
        cases h
        obtain ⟨h₁, h₂, h₃⟩ := loop_inv Fb.out Fb.cont I
        exact .forever h₁ (expr_sound body hb (pull_sound _ _ _ _ hp hN)
          ⟨hK.ret, (fun h => nomatch h), fun _ => ⟨_, rfl, h₃⟩⟩) h₂
      · cases h
    · cases h
  | .brk =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next hb => cases h; obtain ⟨B, hB, hBI⟩ := hK.brk hb; exact .brk hB hBI
    · cases h
  | .cont =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next hc => cases h; obtain ⟨L, hL, hLI⟩ := hK.cont hc; exact .cont hL hLI
    · cases h
  | .ret e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next R U F' hR he =>
      split at h
      · next hU => subst hU; cases h; exact .ret (hK.ret.trans hR) (expr_sound e he hN hK)
      · cases h
    · cases h
  | .coerce U e =>
    intro k Γ T F K I h hN hK
    simp only [expr] at h
    split at h
    · next F' he => cases h; exact .coerce (expr_sound e he hN hK)
    · cases h

theorem exprs_sound {P : Program} (as : Args) : ∀ {Γ : Ctx} {Ts : List Ty} {F : Flow} {I : Inits},
    exprs P Γ as = some (Ts, F) → Need F.need I → HasTys P Γ I as Ts (F.out.app I) := by
  match as with
  | .nil => intro Γ Ts F I h hN; simp only [exprs] at h; cases h; exact .nil
  | .cons e rest =>
    intro Γ Ts F I h hN
    simp only [exprs] at h
    split at h
    · next T Fe Us Fr he hr =>
      split at h
      · next F' hF =>
        cases h
        obtain ⟨hN₁, -, hN₂, -, hout⟩ := andThen_sound hF hN (Fits.empty _ _)
        show HasTys P Γ I _ _ (F'.out.app I)
        rw [hout]
        exact .cons (expr_sound e he hN₁ (Fits.empty _ _)) (exprs_sound rest hr hN₂)
      · cases h
    · cases h

theorem arms_sound {P : Program} (as : Arms) : ∀ {k : Can} {Γ : Ctx} {p : Place}
    {vs : List (List Ty)} {oT : Option Ty} {F : Flow} {K : Ctl} {I : Inits} {T : Ty},
    arms P k Γ p vs as = some (oT, F) → (∀ U, oT = some U → U = T) → Need F.need I →
    Fits k K (F.brk.app I) (F.cont.app I) → HasArms P K Γ I p vs as T (F.out.app I) := by
  match as with
  | .nil => intro k Γ p vs oT F K I T h hT hN hK; simp only [arms] at h; cases h; exact .nil
  | .wild body =>
    intro k Γ p vs oT F K I T h hT hN hK
    simp only [arms] at h
    split at h
    · next U F' hb =>
      cases h
      obtain rfl := hT _ rfl
      exact .wild (expr_sound body hb hN hK)
    · cases h
  | .cons j moves bs body rest =>
    intro k Γ p vs oT F K I T h hT hN hK
    simp only [arms] at h
    split at h
    · next Fs hFs =>
      split at h
      · next hok =>
        split at h
        · next U Fb T' Fr hb hr =>
          split at h
          · next hall =>
            split at h
            · next F' hF' =>
              cases h
              obtain rfl := hT _ rfl
              obtain ⟨hN₁, hN₂, hK₁, hK₂⟩ := both_sound hN hK
              obtain ⟨hNb, hKb, hout⟩ := after_then_sound hF' hN₁ hK₁
              have hb' := expr_sound body hb hNb hKb
              rw [app_enter] at hb'
              show HasArms P K Γ I p vs _ U ((F'.out.meet Fr.out).app I)
              rw [app_meet, hout, app_enter, app_leave]
              refine .cons hFs (armOk_iff.1 hok) hb' (arms_sound rest hr ?_ hN₂ hK₂)
              intro V hV
              subst hV
              simpa using hall
            · cases h
          · cases h
        · cases h
      · cases h
    · cases h
end

/-! ## Completeness -/

theorem Can.of_empty : Can.of {} = Can.none := rfl
theorem Can.of_ret (K : Ctl) : (Can.of K).ret = K.ret := rfl
theorem Can.of_brk (K : Ctl) : (Can.of K).brk = K.brk.isSome := rfl
theorem Can.of_cont (K : Ctl) : (Can.of K).cont = K.cont.isSome := rfl

/-- `f`, then `b` from a state within `f`'s result, then `g`. -/
theorem Covers.after {K : Ctl} {I J J' : Inits} {f g : Tf} {b : Flow} (hb : Covers K J J' b)
    (hJ : J.within (f.app I)) :
    ∃ F, Flow.after f (b.thenOut g) = some F ∧ Covers K I (g.app J') F := by
  obtain ⟨F, h, hN, ho, hbk, hc⟩ := after_complete (b := b.thenOut g) hJ hb.need
  refine ⟨F, h, hN, ?_, ?_, ?_⟩
  · rw [ho, app_seq]
    show (g.app J').within ((b.out.seq g).app (f.app I))
    rw [app_seq]
    exact app_mono g (within_trans hb.out (app_mono b.out hJ))
  · intro B hB
    rw [hbk, app_seq]
    exact within_trans (hb.brk B hB) (app_mono _ hJ)
  · intro L hL
    rw [hc, app_seq]
    exact within_trans (hb.cont L hL) (app_mono _ hJ)

theorem need_ofParams {N : List Nat} {Ts : List Ty} :
    Need N (Inits.ofParams Ts) ↔ N.all (· < Ts.length) = true := by
  simp [Need, Inits.ofParams]

/-- The type `arms` reports for arms of type `T`: none if there are no arms. -/
def armsTy (as : Arms) (T : Ty) : Option Ty := match as with
  | .nil => none
  | _ => some T

theorem armsTy_cons {j : Nat} {moves : Bool} {bs : Binds} {b : Expr} {rest : Arms} {T : Ty} :
    armsTy (.cons j moves bs b rest) T = some T := rfl

theorem armsTy_all (as : Arms) (T : Ty) : (armsTy as T).all (· = T) = true := by
  cases as <;> simp [armsTy]

mutual
theorem expr_complete {P : Program} (e : Expr) : ∀ {K : Ctl} {Γ : Ctx} {I : Inits} {T : Ty}
    {I' : Inits}, HasTy P K Γ I e T I' →
    ∃ F, expr P (Can.of K) Γ e = some (T, F) ∧ Covers K I I' F := by
  match e with
  | .int t i =>
    intro K Γ I T I' h
    cases h with
    | int hi => exact ⟨.plain .id [], by simp [expr, hi], Covers.plain (need_nil _) (within_refl _)⟩
  | .bool b =>
    intro K Γ I T I' h
    cases h with
    | bool => exact ⟨.plain .id [], by simp [expr], Covers.plain (need_nil _) (within_refl _)⟩
  | .unit =>
    intro K Γ I T I' h
    cases h with
    | unit => exact ⟨.plain .id [], by simp [expr], Covers.plain (need_nil _) (within_refl _)⟩
  | .copy p =>
    intro K Γ I T I' h
    cases h with
    | copy hR hI hp hc =>
      exact ⟨.plain .id [p.slot], by simp [expr, hR, (pathTy_iff _ _ _).2 hp, hc],
        Covers.plain (need_one.2 hI) (within_refl _)⟩
  | .move x =>
    intro K Γ I T I' h
    cases h with
    | move hT hI hc =>
      exact ⟨.plain (.one x .kill) [x], by simp [expr, hT, hc],
        Covers.plain (need_one.2 hI) (by rw [app_kill]; exact within_refl _)⟩
  | .un .neg e =>
    intro K Γ I T I' h
    cases h with
    | neg he hs =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      exact ⟨F, by simp [expr, h1, hs], c⟩
  | .un .not e =>
    intro K Γ I T I' h
    cases h with
    | not he =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      exact ⟨F, by simp [expr, h1], c⟩
  | .bin op a b =>
    intro K Γ I T I' h
    cases h with
    | bin ha hb hop =>
      obtain ⟨Fa, h1, c1⟩ := expr_complete a ha
      obtain ⟨Fb, h2, c2⟩ := expr_complete b hb
      obtain ⟨F, hF, c⟩ := c1.andThen c2 (within_refl _)
      rw [Can.of_empty] at h1 h2
      exact ⟨.plain F.out F.need, by simp [expr, h1, h2, (binTy_iff _ _ _).2 hop, hF],
        Covers.plain c.need c.out⟩
  | .mkStruct sid order args =>
    intro K Γ I T I' h
    cases h with
    | mkStruct hd hn hl hTs hargs =>
      obtain ⟨F, h1, c⟩ := exprs_complete args hargs
      exact ⟨F, by simp [expr, hd, hn, hl, hTs, h1], c K⟩
  | .mkEnum eid j args =>
    intro K Γ I T I' h
    cases h with
    | mkEnum hvs hTs hargs =>
      obtain ⟨F, h1, c⟩ := exprs_complete args hargs
      exact ⟨F, by simp [expr, hvs, hTs, h1], c K⟩
  | .boxNew e =>
    intro K Γ I T I' h
    cases h with
    | boxNew he =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      exact ⟨F, by simp [expr, h1], c⟩
  | .unbox e =>
    intro K Γ I T I' h
    cases h with
    | unbox he =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      exact ⟨F, by simp [expr, h1], c⟩
  | .call f args =>
    intro K Γ I T I' h
    cases h with
    | call hd hargs =>
      obtain ⟨F, h1, c⟩ := exprs_complete args hargs
      exact ⟨F, by simp [expr, hd, h1], c K⟩
  | .ite c t e =>
    intro K Γ I T I' h
    cases h with
    | ite hc ht he =>
      obtain ⟨Fc, h1, c1⟩ := expr_complete c hc
      obtain ⟨Ft, h2, c2⟩ := expr_complete t ht
      obtain ⟨Fe, h3, c3⟩ := expr_complete e he
      obtain ⟨F, hF, c⟩ := c1.andThen (c2.both c3) (within_refl _)
      exact ⟨F, by simp [expr, h1, h2, h3, hF], c⟩
  | .letE x U init body =>
    intro K Γ I T I' h
    cases h with
    | letE hx hi hb =>
      obtain ⟨Fi, h1, c1⟩ := expr_complete init hi
      obtain ⟨Fb, h2, c2⟩ := expr_complete body hb
      obtain ⟨F', hF', c'⟩ := c2.after (f := .one x .gen) (g := .one x .kill)
        (by rw [app_gen]; exact within_refl _)
      rw [app_kill] at c'
      obtain ⟨F, hF, c⟩ := c1.andThen c' (within_refl _)
      exact ⟨F, by simp [expr, hx, h1, h2, hF', hF], c⟩
  | .seq a b =>
    intro K Γ I T I' h
    cases h with
    | seq ha hb =>
      obtain ⟨Fa, h1, c1⟩ := expr_complete a ha
      obtain ⟨Fb, h2, c2⟩ := expr_complete b hb
      obtain ⟨F, hF, c⟩ := c1.andThen c2 (within_refl _)
      exact ⟨F, by simp [expr, h1, h2, hF], c⟩
  | .assign ⟨x, []⟩ e =>
    intro K Γ I T I' h
    cases h with
    | assignVar hT he =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      refine ⟨F.thenOut (.one x .gen), by simp [expr, hT, h1], c.need, ?_, c.brk, c.cont⟩
      show Inits.within _ ((F.out.seq (.one x .gen)).app I)
      rw [app_seq, app_gen]
      exact set_mono x true c.out
    | assignPath hR hne => exact absurd rfl hne
  | .assign ⟨x, q :: qs⟩ e =>
    intro K Γ I T I' h
    cases h with
    | assignPath hR hne hp he hI =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      obtain ⟨N, hpN, hN⟩ := pull_complete F.out [x] I (need_one.2 (c.out x hI))
      exact ⟨{ F with need := union F.need N },
        by simp [expr, hR, (pathTy_iff _ _ _).2 hp, h1, hpN],
        need_union.2 ⟨c.need, hN⟩, c.out, c.brk, c.cont⟩
  | .print e =>
    intro K Γ I T I' h
    cases h with
    | print he hT =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      refine ⟨F, ?_, c⟩
      rcases hT with rfl | ⟨t, rfl⟩ <;> simp [expr, h1, printable]
  | .matchE p as =>
    intro K Γ I T I' h
    cases h with
    | matchE hR hI hp hvs hcov harms =>
      obtain ⟨F, h1, c⟩ := arms_complete as harms
      have hne : armsTy as T = some T := by
        cases as with
        | nil => simp [Arms.covers, Arms.hasWild, Arms.variants] at hcov
        | _ => rfl
      rw [hne] at h1
      exact ⟨{ F with need := ins p.slot F.need },
        by simp [expr, hR, (pathTy_iff _ _ _).2 hp, hvs, hcov, h1],
        need_ins.2 ⟨hI, c.need⟩, c.out, c.brk, c.cont⟩
  | .loop true body =>
    intro K Γ I T I' h
    cases h with
    | loop hL hb hL' =>
      obtain ⟨F, h1, c⟩ := expr_complete body hb
      have h1' : expr P ⟨K.ret, true, true⟩ Γ body = some (.unit, F) := h1
      have hmax := loop_max F.out F.cont hL (within_trans hL' c.out) (c.cont _ rfl)
      obtain ⟨N, hp, hN⟩ := pull_complete _ F.need I (need_mono hmax c.need)
      refine ⟨.plain (((F.out.meet F.cont).weaken).seq F.brk) N, ?_, Covers.plain hN ?_⟩
      · simp [expr, Can.of_ret, h1', hp]
      · rw [app_seq]; exact within_trans (c.brk _ rfl) (app_mono _ hmax)
  | .loop false body =>
    intro K Γ I T I' h
    cases h with
    | forever hL hb hL' =>
      obtain ⟨F, h1, c⟩ := expr_complete body hb
      have h1' : expr P ⟨K.ret, false, true⟩ Γ body = some (.unit, F) := h1
      have hmax := loop_max F.out F.cont hL (within_trans hL' c.out) (c.cont _ rfl)
      obtain ⟨N, hp, hN⟩ := pull_complete _ F.need I (need_mono hmax c.need)
      exact ⟨.plain .top N, by simp [expr, Can.of_ret, h1', hp], Covers.plain hN (fun _ _ => rfl)⟩
  | .brk =>
    intro K Γ I T I' h
    cases h with
    | brk hB hBI =>
      refine ⟨⟨.top, [], .id, .top⟩, by simp [expr, Can.of_brk, hB], need_nil _, fun _ _ => rfl,
        ?_, fun _ _ => within_all _⟩
      intro B' hB'
      rw [hB] at hB'
      cases hB'
      exact hBI
  | .cont =>
    intro K Γ I T I' h
    cases h with
    | cont hL hLI =>
      refine ⟨⟨.top, [], .top, .id⟩, by simp [expr, Can.of_cont, hL], need_nil _, fun _ _ => rfl,
        fun _ _ => within_all _, ?_⟩
      intro L' hL'
      rw [hL] at hL'
      cases hL'
      exact hLI
  | .ret e =>
    intro K Γ I T I' h
    cases h with
    | ret hR he =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      exact ⟨{ F with out := .top }, by simp [expr, Can.of_ret, hR, h1], c.need, fun _ _ => rfl,
        c.brk, c.cont⟩
  | .coerce U e =>
    intro K Γ I T I' h
    cases h with
    | coerce he =>
      obtain ⟨F, h1, c⟩ := expr_complete e he
      exact ⟨F, by simp [expr, h1], c⟩

theorem exprs_complete {P : Program} (as : Args) : ∀ {Γ : Ctx} {I : Inits} {Ts : List Ty}
    {I' : Inits}, HasTys P Γ I as Ts I' →
    ∃ F, exprs P Γ as = some (Ts, F) ∧ ∀ K, Covers K I I' F := by
  match as with
  | .nil =>
    intro Γ I Ts I' h
    cases h with
    | nil => exact ⟨.plain .id [], rfl, fun _ => Covers.plain (need_nil _) (within_refl _)⟩
  | .cons e rest =>
    intro Γ I Ts I' h
    cases h with
    | cons he hr =>
      obtain ⟨Fe, h1, c1⟩ := expr_complete e he
      obtain ⟨Fr, h2, c2⟩ := exprs_complete rest hr
      obtain ⟨F, hF, c⟩ := c1.andThen (c2 {}) (within_refl _)
      rw [Can.of_empty] at h1
      exact ⟨.plain F.out F.need, by simp [exprs, h1, h2, hF],
        fun _ => Covers.plain c.need c.out⟩

theorem arms_complete {P : Program} (as : Arms) : ∀ {K : Ctl} {Γ : Ctx} {I : Inits} {p : Place}
    {vs : List (List Ty)} {T : Ty} {I' : Inits}, HasArms P K Γ I p vs as T I' →
    ∃ F, arms P (Can.of K) Γ p vs as = some (armsTy as T, F) ∧ Covers K I I' F := by
  match as with
  | .nil =>
    intro K Γ I p vs T I' h
    cases h with
    | nil => exact ⟨.plain .top [], rfl, Covers.plain (need_nil _) (fun _ _ => rfl)⟩
  | .wild body =>
    intro K Γ I p vs T I' h
    cases h with
    | wild hb =>
      obtain ⟨F, h1, c⟩ := expr_complete body hb
      exact ⟨F, by simp [arms, armsTy, h1], c⟩
  | .cons j moves bs body rest =>
    intro K Γ I p vs T I' h
    cases h with
    | cons hFs hok hb hr =>
      obtain ⟨Fb, h1, c1⟩ := expr_complete body hb
      obtain ⟨Fr, h2, c2⟩ := arms_complete rest hr
      obtain ⟨F', hF', c'⟩ := c1.after (f := .enter p.slot moves bs) (g := .leave bs)
        (by rw [app_enter]; exact within_refl _)
      rw [app_leave] at c'
      exact ⟨F'.both Fr, by simp [arms, armsTy_cons, hFs, armOk_iff.2 hok, h1, h2, armsTy_all, hF'],
        c'.both c2⟩
end

/-! ## Whole programs -/

theorem body_iff {P : Program} {Ts : List Ty} {b : Expr} {ret : Ty} :
    body P Ts b ret = true ↔
      ∃ I, HasTy P { ret := some ret } (.ofParams Ts) (.ofParams Ts) b ret I := by
  constructor
  · intro h
    simp only [body] at h
    split at h
    · next T F hb =>
      simp only [Bool.and_eq_true, decide_eq_true_eq] at h
      obtain ⟨rfl, hN⟩ := h
      exact ⟨_, expr_sound b hb (need_ofParams.2 hN)
        ⟨rfl, (fun h => nomatch h), (fun h => nomatch h)⟩⟩
    · cases h
  · rintro ⟨I, hI⟩
    obtain ⟨F, h1, c⟩ := expr_complete b hI
    have h1' : expr P ⟨some ret, false, false⟩ (.ofParams Ts) b = some (ret, F) := h1
    simp only [body, h1', decide_true, Bool.true_and]
    exact need_ofParams.1 c.need

theorem checkProgram_iff (P : Program) : checkProgram P = true ↔ WTProgram P := by
  simp only [checkProgram, Bool.and_eq_true, List.all_eq_true]
  constructor
  · rintro ⟨⟨hfns, hdrops⟩, hmain⟩
    refine ⟨fun d hd => ⟨body_iff.1 (hfns d hd)⟩, fun sid d b hd hb => ?_, ?_⟩
    · have hlt : sid < P.structs.length := (List.getElem?_eq_some_iff.1 hd).1
      have h := hdrops sid (List.mem_range.2 hlt)
      simp only [dropOf, hd, hb, Bool.and_eq_true] at h
      exact ⟨body_iff.1 h.2, h.1⟩
    · simp only [main] at hmain
      split at hmain
      · next d hd => exact ⟨d, hd, by simpa using hmain⟩
      · cases hmain
  · rintro ⟨hfns, hdrops, ⟨d, hd, hp, hr⟩⟩
    refine ⟨⟨fun d hd => body_iff.2 (hfns d hd).typed, fun sid _ => ?_⟩, ?_⟩
    · simp only [dropOf]
      split
      · next d hd =>
        split
        · next b hb =>
          have hw := hdrops sid d b hd hb
          simp [hw.keeps, body_iff.2 hw.typed]
        · rfl
      · rfl
    · simp [main, hd, hp, hr]

end RustSpec.Check

namespace RustSpec.Theorems

theorem checkSound : Statements.CheckSound checkProgram :=
  fun P h => (Check.checkProgram_iff P).1 h

theorem checkComplete : Statements.CheckComplete checkProgram :=
  fun P h => (Check.checkProgram_iff P).2 h

end RustSpec.Theorems
