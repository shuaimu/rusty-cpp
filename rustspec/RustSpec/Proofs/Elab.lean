import RustSpec.Impl.Elab
import RustSpec.Spec.Statements
/-!
# The elaborator follows the rules

`Theorems.elabCorrect`: `elaborate s = some P` exactly when `ElabProg s P`.

For every judgement there are two lemmas:
* `…_sound`: what the function returns satisfies the judgement;
* `…_complete`: whatever the judgement allows, the function returns.

Completeness also shows that the rules are deterministic: the function returns
one result, so the judgement allows at most one.

Two rules need facts from outside their own premises:
* `ElabStruct.drop` finds the `Drop` impl by membership in the item list; `globals`
  guarantees the impl names are distinct (`globals_dropNodup`).
* `matchUnbox` applies only if `matchPlace` does not, which the elaborator tries first.
  Its arms must contain one that moves, while under `matchPlace` (a place with a path is
  not `movable`) no arm may move; whether a pattern moves depends neither on the variables
  in scope nor on the kind of `match` (`elabPat_moving`, `arms_cross`).

The four `match` rules are proved outside the mutual induction (`elabMatch_sound`,
`elabMatch_complete`), from what the induction gives for the scrutinee and the arms.
-/
namespace RustSpec
open Surface Elab

namespace ElabProof

@[simp] theorem guard_some {p : Prop} [Decidable p] {u : Unit} :
    (guard p : Option Unit) = some u ↔ p := by
  unfold guard; split <;> simp_all [failure]

/-! ## Field lookup and places -/

theorem fieldOf_sound {G : Globals} {f : String} :
    ∀ {S : Ty} {ps : List Proj} {T : Ty}, fieldOf G f S = some (ps, T) → FieldOf G f S ps T
  | .struct sid, ps, T, h => by
    simp only [fieldOf] at h
    split at h <;> try contradiction
    next d hd =>
    split at h <;> try contradiction
    next i hi =>
    split at h <;> try contradiction
    next g T' hT =>
    cases h
    exact .here hd hi hT
  | .box B, ps, T, h => by
    simp only [fieldOf] at h
    split at h <;> try contradiction
    next ps' T' h' =>
    cases h
    exact .deref (fieldOf_sound h')
  | .int _, _, _, h | .bool, _, _, h | .unit, _, _, h | .enum _, _, _, h | .never, _, _, h => by
    simp [fieldOf] at h

theorem fieldOf_complete {G : Globals} {f : String} {S : Ty} {ps : List Proj} {T : Ty}
    (h : FieldOf G f S ps T) : fieldOf G f S = some (ps, T) := by
  induction h with
  | here hd hi hT => simp [fieldOf, hd, hi, hT]
  | deref _ ih => simp [fieldOf, ih]

theorem elabP_sound {G : Globals} {Δ : Locals} :
    ∀ {sp : SPlace} {v : Local} {p : Place} {T : Ty},
      elabP G Δ sp = some (v, p, T) → ElabP G Δ sp v p T
  | .var x, v, p, T, h => by
    simp only [elabP] at h
    split at h <;> try contradiction
    next v' hv =>
    cases h
    exact .var hv
  | .field sp f, v, p, T, h => by
    simp only [elabP] at h
    split at h <;> try contradiction
    next v' p' S hp =>
    split at h <;> try contradiction
    next ps T' hf =>
    cases h
    exact .field (elabP_sound hp) (fieldOf_sound hf)
  | .deref sp, v, p, T, h => by
    simp only [elabP] at h
    split at h <;> try contradiction
    next v' p' T' hp =>
    cases h
    exact .deref (elabP_sound hp)

theorem elabP_complete {G : Globals} {Δ : Locals} {sp : SPlace} {v : Local} {p : Place} {T : Ty}
    (h : ElabP G Δ sp v p T) : elabP G Δ sp = some (v, p, T) := by
  induction h with
  | var hv => simp [elabP, hv]
  | field _ hf ih => simp [elabP, ih, fieldOf_complete hf]
  | deref _ ih => simp [elabP, ih]


/-- A place read as an expression. -/
theorem elabPlace_sound {G : Globals} {K : Ctl} {Δ : Locals} {exp : Option Ty} {sp : SPlace}
    {c : Core.Expr} {T : Ty} (h : elabPlace G Δ sp = some (c, T)) : ElabE G K Δ exp (.place sp) c T := by
  unfold elabPlace at h
  split at h <;> try contradiction
  next v p T' hp =>
  split at h
  next hc =>
    cases h
    exact .copy (elabP_sound hp) hc
  next hc =>
    split at h <;> try contradiction
    next hn =>
    obtain ⟨x, ps⟩ := p
    split at h
    next hps =>
      simp only at hps
      subst hps
      cases h
      exact .move (elabP_sound hp) (by simpa using hc) hn
    next hps =>
      split at h <;> try contradiction
      next hall =>
      cases h
      exact .unbox (elabP_sound hp) (by simpa using hc) hn hps hall

theorem elabPlace_complete {G : Globals} {K : Ctl} {Δ : Locals} {exp : Option Ty} {sp : SPlace}
    {c : Core.Expr} {T : Ty} (h : ElabE G K Δ exp (.place sp) c T) : elabPlace G Δ sp = some (c, T) := by
  cases h with
  | copy hp hc => simp [elabPlace, elabP_complete hp, hc]
  | move hp hc hn => simp [elabPlace, elabP_complete hp, hc, hn]
  | unbox hp hc hn hps hall => simp [elabPlace, elabP_complete hp, hc, hn, hps]; exact hall

/-- The local variable and place under an expression that reads a place. -/
theorem elabPlace_elabP {G : Globals} {K : Ctl} {Δ : Locals} {exp : Option Ty} {sp : SPlace}
    {c : Core.Expr} {T : Ty} (h : ElabE G K Δ exp (.place sp) c T) :
    ∃ v p, elabP G Δ sp = some (v, p, T) := by
  cases h with
  | copy hp => exact ⟨_, _, elabP_complete hp⟩
  | move hp => exact ⟨_, _, elabP_complete hp⟩
  | unbox hp => exact ⟨_, _, elabP_complete hp⟩

/-! ## Small helpers -/

theorem bindOk_iff {x : SBind} : bindOk x = true ↔ ∀ y, x.name = some y → y ∉ notVariables := by
  obtain ⟨m, nm⟩ := x
  cases nm <;> simp [bindOk]

theorem anyMoving_iff {cs : List CArm} :
    anyMoving cs = true ↔ ∃ a ∈ cs, ∃ k bs, a.pat = .variant k true bs := by
  simp only [anyMoving, List.any_eq_true]
  constructor
  · rintro ⟨a, ha, hm⟩
    refine ⟨a, ha, ?_⟩
    revert hm
    cases a.pat with
    | variant k m bs => intro hm; simp only [patMoving] at hm; subst hm; exact ⟨k, bs, rfl⟩
    | wild => simp [patMoving]
    | int i => simp [patMoving]
  · rintro ⟨a, ha, k, bs, he⟩
    exact ⟨a, ha, by simp [he, patMoving]⟩

theorem placeOf_some {s : SExpr} {sp : SPlace} (h : placeOf s = some sp) : s = .place sp := by
  cases s <;> simp_all [placeOf]

theorem placeOf_none {s : SExpr} (h : s.isPlace = false) : placeOf s = none := by
  cases s <;> simp_all [placeOf, SExpr.isPlace]

theorem isPlace_of_placeOf_none {s : SExpr} (h : placeOf s = none) : s.isPlace = false := by
  cases s <;> simp_all [placeOf, SExpr.isPlace]

/-! ## Finishing a `match` -/

theorem finishPlace_some {G : Globals} {eid : Nat} {p : Place} {cs : List CArm} {c : Core.Expr}
    {T : Ty} (h : finishPlace G eid p cs = some (c, T)) :
    covers G (.enum eid false false) cs = true ∧
      ∃ ca, enumArms (joinArms cs) cs = some ca ∧ c = .matchE p ca ∧ T = joinArms cs := by
  unfold finishPlace at h
  split at h <;> try contradiction
  next hc =>
  split at h <;> try contradiction
  next ca hca =>
  cases h
  exact ⟨hc, ca, hca, rfl, rfl⟩

theorem finishOwned_some {G : Globals} {Δ : Locals} {eid : Nat} {c₀ : Core.Expr} {cs : List CArm}
    {c : Core.Expr} {T : Ty} (h : finishOwned G Δ eid c₀ cs = some (c, T)) :
    covers G (.enum eid true true) cs = true ∧
      ∃ ca, enumArms (joinArms cs) cs = some ca ∧
        c = .letE Δ.length (.enum eid) c₀ (.matchE ⟨Δ.length, []⟩ ca) ∧ T = joinArms cs := by
  unfold finishOwned at h
  split at h <;> try contradiction
  next hc =>
  split at h <;> try contradiction
  next ca hca =>
  cases h
  exact ⟨hc, ca, hca, rfl, rfl⟩

theorem finishInt_some {G : Globals} {Δ : Locals} {t : IntTy} {c₀ : Core.Expr} {cs : List CArm}
    {c : Core.Expr} {T : Ty} (h : finishInt G Δ t c₀ cs = some (c, T)) :
    covers G (.int t) cs = true ∧
      ∃ ca, intArms Δ.length t (joinArms cs) cs = some ca ∧
        c = .letE Δ.length (.int t) c₀ ca ∧ T = joinArms cs := by
  unfold finishInt at h
  split at h <;> try contradiction
  next hc =>
  split at h <;> try contradiction
  next ca hca =>
  cases h
  exact ⟨hc, ca, hca, rfl, rfl⟩

/-! ## Whether an arm moves -/

theorem bindFields_fst {Ts : List Ty} :
    ∀ {bs : List SBind} {i : Nat} {Δ₁ Δ₂ : Locals} {r₁ r₂ : Core.Binds} {Δ₁' Δ₂' : Locals},
      Surface.bindFields Δ₁ i bs Ts = some (r₁, Δ₁') → Surface.bindFields Δ₂ i bs Ts = some (r₂, Δ₂') →
      r₁.map (·.1) = r₂.map (·.1) := by
  induction Ts with
  | nil =>
    intro bs i Δ₁ Δ₂ r₁ r₂ Δ₁' Δ₂' h₁ h₂
    cases bs with
    | nil => simp [Surface.bindFields] at h₁ h₂; obtain ⟨rfl, -⟩ := h₁; obtain ⟨rfl, -⟩ := h₂; rfl
    | cons b bs => cases b with | mk m nm => cases nm <;> simp [Surface.bindFields] at h₁
  | cons T Ts ih =>
    intro bs i Δ₁ Δ₂ r₁ r₂ Δ₁' Δ₂' h₁ h₂
    cases bs with
    | nil => simp [Surface.bindFields] at h₁
    | cons b bs =>
      cases b with
      | mk m nm =>
        cases nm with
        | none =>
          simp only [Surface.bindFields] at h₁ h₂
          exact ih h₁ h₂
        | some x =>
          simp only [Surface.bindFields] at h₁ h₂
          split at h₁ <;> try contradiction
          split at h₂ <;> try contradiction
          simp only [Option.map_eq_some_iff] at h₁ h₂
          obtain ⟨⟨r₁', Δa⟩, h₁', he₁⟩ := h₁
          obtain ⟨⟨r₂', Δb⟩, h₂', he₂⟩ := h₂
          simp only [Prod.mk.injEq] at he₁ he₂
          obtain ⟨rfl, rfl⟩ := he₁
          obtain ⟨rfl, rfl⟩ := he₂
          simp [ih h₁' h₂']

theorem moves_eq_of_fst {Ts : List Ty} :
    ∀ {r₁ r₂ : Core.Binds}, r₁.map (·.1) = r₂.map (·.1) → Surface.moves Ts r₁ = Surface.moves Ts r₂
  | [], [], _ => rfl
  | (i, x) :: r₁, (j, y) :: r₂, h => by
    simp only [List.map_cons, List.cons.injEq] at h
    obtain ⟨rfl, h⟩ := h
    have := moves_eq_of_fst (Ts := Ts) h
    simp only [Surface.moves, List.any_cons] at this ⊢
    rw [this]
  | [], _ :: _, h => by simp at h
  | _ :: _, [], h => by simp at h

theorem elabPat_variant {G : Globals} {Δ : Locals} {eid : Nat} {o m : Bool} {seen : List CPat}
    {e v : String} {bs : List SBind} {cp : CPat} {Δ' : Locals}
    (h : elabPat G Δ (.enum eid o m) seen (.variant e v bs) = some (cp, Δ')) :
    ∃ d k w Ts cbs, G.enums[eid]? = some d ∧ d.variants.findIdx? (·.1 = v) = some k ∧
      d.variants[k]? = some (w, Ts) ∧ Surface.bindFields Δ 0 bs Ts = some (cbs, Δ') ∧
      cp = .variant k (Surface.moves Ts cbs) cbs ∧
      (Surface.moves Ts cbs = true → m = true) := by
  simp only [elabPat, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.pure_def, guard_some,
    exists_const, Option.some.injEq, Prod.mk.injEq] at h
  obtain ⟨-, -, d, hd, k, hk, ⟨w, Ts⟩, hT, -, ⟨cbs, Δ''⟩, hb, hm, -, rfl, rfl⟩ := h
  exact ⟨d, k, w, Ts, cbs, hd, hk, hT, hb, rfl, fun h => (hm h).1⟩

/-- What decides whether a pattern moves does not depend on the variables in scope or on
the kind of `match`. -/
theorem elabPat_moving {G : Globals} {Δ₁ Δ₂ : Locals} {eid : Nat} {o₁ m₁ o₂ : Bool}
    {seen₁ seen₂ : List CPat} {p : SPat} {cp₁ cp₂ : CPat} {Δ₁' Δ₂' : Locals}
    (h₁ : elabPat G Δ₁ (.enum eid o₁ m₁) seen₁ p = some (cp₁, Δ₁'))
    (h₂ : elabPat G Δ₂ (.enum eid o₂ false) seen₂ p = some (cp₂, Δ₂')) : patMoving cp₁ = false := by
  cases p with
  | variant e v bs =>
    obtain ⟨d, k, w, Ts, cbs, hd, hk, hT, hb, rfl, -⟩ := elabPat_variant h₁
    obtain ⟨d', k', w', Ts', cbs', hd', hk', hT', hb', rfl, hm⟩ := elabPat_variant h₂
    rw [hd] at hd'; cases hd'
    rw [hk] at hk'; cases hk'
    rw [hT] at hT'; cases hT'
    simp only [patMoving]
    rw [moves_eq_of_fst (bindFields_fst hb hb')]
    cases hmv : Surface.moves Ts cbs'
    · rfl
    · exact absurd (hm hmv) (by simp)
  | wild =>
    simp only [elabPat, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.pure_def, guard_some,
      exists_const, Option.some.injEq, Prod.mk.injEq] at h₁
    obtain ⟨-, -, -, -, rfl, -⟩ := h₁
    rfl
  | int neg n => simp [elabPat] at h₁

theorem arms_cross {G : Globals} {eid : Nat} {o₁ m₁ o₂ : Bool} :
    ∀ (arms : SArms) {K₁ K₂ : Ctl} {Δ₁ Δ₂ : Locals} {e₁ e₂ : Option Ty} {seen₁ seen₂ : List CPat}
      {cs₁ cs₂ : List CArm},
      ElabArms G K₁ Δ₁ e₁ (.enum eid o₁ m₁) seen₁ arms cs₁ →
      ElabArms G K₂ Δ₂ e₂ (.enum eid o₂ false) seen₂ arms cs₂ → anyMoving cs₁ = false
  | .nil, _, _, _, _, _, _, _, _, _, _, h₁, _ => by cases h₁; rfl
  | .cons p s rest, _, _, _, _, _, _, _, _, _, _, h₁, h₂ => by
    cases h₁ with
    | cons hp₁ _ hr₁ =>
    cases h₂ with
    | cons hp₂ _ hr₂ =>
    simp only [anyMoving, List.any_cons, Bool.or_eq_false_iff]
    exact ⟨elabPat_moving hp₁ hp₂, arms_cross rest hr₁ hr₂⟩

/-! ## The four `match` rules -/

theorem elabMatch_sound {G : Globals} {K : Ctl} {Δ : Locals} {exp : Option Ty} {s : SExpr}
    {sarms : SArms} {sc : Option (Core.Expr × Ty)} {arms : Locals → Scrut → Option (List CArm)}
    {c : Core.Expr} {T : Ty}
    (hs : ∀ c T, sc = some (c, T) → ElabE G K Δ none s c T)
    (ha : ∀ Δ' scr cs, arms Δ' scr = some cs → ElabArms G K Δ' exp scr [] sarms cs)
    (h : elabMatch G Δ s sc arms = some (c, T)) : ElabE G K Δ exp (.matchE s sarms) c T := by
  unfold elabMatch at h
  split at h
  next sp hsp =>
    have hs_eq := placeOf_some hsp
    subst hs_eq
    split at h
    next v p eid hp =>
      split at h
      next r hr =>
        cases h
        split at hr <;> try contradiction
        next cs hcs =>
        obtain ⟨hcov, ca, hca, rfl, rfl⟩ := finishPlace_some hr
        exact .matchPlace (elabP_sound hp) (ha _ _ _ hcs) hcov hca
      next =>
        split at h <;> try contradiction
        next hpath =>
        split at h <;> try contradiction
        next c' T' =>
        split at h <;> try contradiction
        next hT' =>
        subst hT'
        split at h <;> try contradiction
        next cs hcs =>
        split at h <;> try contradiction
        next hmov =>
        obtain ⟨hcov, ca, hca, rfl, rfl⟩ := finishOwned_some h
        exact .matchUnbox (elabP_sound hp) hpath (hs _ _ rfl) (ha _ _ _ hcs)
          (anyMoving_iff.mp hmov) hcov hca
    next =>
      split at h <;> try contradiction
      next c' t =>
      split at h <;> try contradiction
      next cs hcs =>
      obtain ⟨hcov, ca, hca, rfl, rfl⟩ := finishInt_some h
      exact .matchInt (hs _ _ rfl) (ha _ _ _ hcs) hcov hca
  next hsp =>
    split at h <;> try contradiction
    next c' eid =>
      split at h <;> try contradiction
      next cs hcs =>
      obtain ⟨hcov, ca, hca, rfl, rfl⟩ := finishOwned_some h
      exact .matchValue (isPlace_of_placeOf_none hsp) (hs _ _ rfl) (ha _ _ _ hcs) hcov hca
    next c' t =>
      split at h <;> try contradiction
      next cs hcs =>
      obtain ⟨hcov, ca, hca, rfl, rfl⟩ := finishInt_some h
      exact .matchInt (hs _ _ rfl) (ha _ _ _ hcs) hcov hca

/-! ## Expressions, fields, arguments, arms, blocks -/

mutual
theorem elabE_sound {G : Globals} :
    ∀ (s : SExpr) {K : Ctl} {Δ : Locals} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      elabE G K Δ exp s = some (c, T) → ElabE G K Δ exp s c T
  | .int neg n suf, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next hl =>
    cases h
    exact .int rfl hl
  | .bool b, K, Δ, exp, c, T, h => by
    simp only [elabE, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    exact .bool
  | .unit, K, Δ, exp, c, T, h => by
    simp only [elabE, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    exact .unit
  | .place sp, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    exact elabPlace_sound h
  | .un .neg s, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' t hs =>
    split at h <;> try contradiction
    next ht =>
    cases h
    exact .neg (elabE_sound s hs) ht
  | .un .not s, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' hs =>
    cases h
    exact .not (elabE_sound s hs)
  | .bin (.op op) a b, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h
    next hop =>
      split at h <;> try contradiction
      next ca t ha =>
      split at h <;> try contradiction
      next cb B hb =>
      split at h <;> try contradiction
      next hB =>
      subst hB
      cases h
      exact .arith hop (elabE_sound a ha) (elabE_sound b hb)
    next hop =>
      split at h <;> try contradiction
      next ca t ha =>
        split at h <;> try contradiction
        next cb B hb =>
        split at h <;> try contradiction
        next hB =>
        subst hB
        cases h
        exact .cmpInt (by simpa using hop) (elabE_sound a ha) (elabE_sound b hb)
      next ca ha =>
        split at h <;> try contradiction
        next hop' =>
        split at h <;> try contradiction
        next cb B hb =>
        split at h <;> try contradiction
        next hB =>
        subst hB
        cases h
        exact .cmpBool hop' (elabE_sound a ha) (elabE_sound b hb)
  | .bin .and a b, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next ca ha =>
    split at h <;> try contradiction
    next cb hb =>
    cases h
    exact .and (elabE_sound a ha) (elabE_sound b hb)
  | .bin .or a b, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next ca ha =>
    split at h <;> try contradiction
    next cb hb =>
    cases h
    exact .or (elabE_sound a ha) (elabE_sound b hb)
  | .structLit s fields, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next sid hs =>
    split at h <;> try contradiction
    next d hd =>
    split at h <;> try contradiction
    next order args hf =>
    split at h <;> try contradiction
    next ho =>
    cases h
    exact .structLit hs hd (elabFs_sound fields hf) ho.1 ho.2
  | .variant e v args, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next eid hn =>
    split at h <;> try contradiction
    next d hd =>
    split at h <;> try contradiction
    next k hk =>
    split at h <;> try contradiction
    next w Ts hT =>
    split at h <;> try contradiction
    next cargs ha =>
    cases h
    exact .variant hn hd hk hT (elabAs_sound args ha)
  | .boxNew s, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' T' hs =>
    split at h <;> try contradiction
    next hT =>
    cases h
    exact .boxNew (elabE_sound s hs) hT
  | .call f args, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next hf =>
    split at h <;> try contradiction
    next i hi =>
    split at h <;> try contradiction
    next d hd =>
    split at h <;> try contradiction
    next cargs ha =>
    cases h
    exact .call hf hi hd (elabAs_sound args ha)
  | .ite c t e, K, Δ, exp, ce, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next cc hc =>
    split at h <;> try contradiction
    next ct T₁ ht =>
    split at h <;> try contradiction
    next cE T₂ he =>
    split at h <;> try contradiction
    next ct' cE' hf₁ hf₂ =>
    cases h
    exact .ite (elabE_sound c hc) (elabB_sound t ht) (elabB_sound e he) hf₁ hf₂
  | .ifOnly c t, K, Δ, exp, ce, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next cc hc =>
    split at h <;> try contradiction
    next ct T' ht =>
    split at h <;> try contradiction
    next ct' hf =>
    cases h
    exact .ifOnly (elabE_sound c hc) (elabB_sound t ht) hf
  | .block b, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    exact .block (elabB_sound b h)
  | .assign sp s, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next v p T' hp =>
    split at h <;> try contradiction
    next hm =>
    split at h <;> try contradiction
    next c' T'' hs =>
    split at h <;> try contradiction
    next c'' hf =>
    cases h
    exact .assign (elabP_sound hp) hm.1 hm.2 (elabE_sound s hs) hf
  | .opAssign op sp s, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next v p t hp =>
    split at h <;> try contradiction
    next hm =>
    split at h <;> try contradiction
    next c' T' hs =>
    split at h <;> try contradiction
    next hT =>
    subst hT
    cases h
    exact .opAssign (elabP_sound hp) hm.1 hm.2 (elabE_sound s hs)
  | .print s, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' hs =>
      cases h
      exact .print (elabE_sound s hs) (.inl rfl)
    next c' t hs =>
      cases h
      exact .print (elabE_sound s hs) (.inr ⟨t, rfl⟩)
  | .matchE s arms, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    exact elabMatch_sound (fun _ _ h => elabE_sound s h) (fun _ _ _ h => elabArms_sound arms h) h
  | .loop b, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' T' hb =>
    split at h <;> try contradiction
    next c'' hf =>
    cases h
    exact .loop (elabB_sound b hb) hf
  | .whileE c b, K, Δ, exp, ce, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next cc hc =>
    split at h <;> try contradiction
    next cb T' hb =>
    split at h <;> try contradiction
    next cb' hf =>
    cases h
    exact .whileE (elabE_sound c hc) (elabB_sound b hb) hf
  | .forE x a b body, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next hx =>
    split at h
    next hbare =>
      split at h <;> try contradiction
      next cb t hb =>
      split at h <;> try contradiction
      next ca A ha =>
      split at h <;> try contradiction
      next hA =>
      subst hA
      split at h <;> try contradiction
      next c' T' hbody =>
      split at h <;> try contradiction
      next c'' hf =>
      cases h
      exact .forLit hbare (elabE_sound b hb) (elabE_sound a ha) (bindOk_iff.mp hx)
        (elabB_sound body hbody) hf
    next hbare =>
      split at h <;> try contradiction
      next ca t ha =>
      split at h <;> try contradiction
      next cb B hb =>
      split at h <;> try contradiction
      next hB =>
      subst hB
      split at h <;> try contradiction
      next c' T' hbody =>
      split at h <;> try contradiction
      next c'' hf =>
      cases h
      exact .forE (by simpa using hbare) (elabE_sound a ha) (elabE_sound b hb) (bindOk_iff.mp hx)
        (elabB_sound body hbody) hf
  | .brk, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next hk =>
    cases h
    exact .brk hk
  | .cont, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next hk =>
    cases h
    exact .cont hk
  | .ret s, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next R hR =>
    split at h <;> try contradiction
    next c' T' hs =>
    split at h <;> try contradiction
    next c'' hf =>
    cases h
    exact .ret hR (elabE_sound s hs) hf
  | .retUnit, K, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next hk =>
    cases h
    exact .retUnit hk

theorem elabFs_sound {G : Globals} :
    ∀ (fs : SFields) {Δ : Locals} {d : GStruct} {order : List Nat} {args : Core.Args},
      elabFs G Δ d fs = some (order, args) → ElabFs G Δ d fs order args
  | .nil, Δ, d, order, args, h => by
    simp only [elabFs, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    exact .nil
  | .cons f s rest, Δ, d, order, args, h => by
    simp only [elabFs] at h
    split at h <;> try contradiction
    next i hi =>
    split at h <;> try contradiction
    next g T hT =>
    split at h <;> try contradiction
    next c T' hs =>
    split at h <;> try contradiction
    next hT' =>
    subst hT'
    split at h <;> try contradiction
    next order' args' hr =>
    cases h
    exact .cons hi hT (elabE_sound s hs) (elabFs_sound rest hr)

theorem elabAs_sound {G : Globals} :
    ∀ (as : SArgs) {Δ : Locals} {Ts : List Ty} {args : Core.Args},
      elabAs G Δ Ts as = some args → ElabAs G Δ Ts as args
  | .nil, Δ, [], args, h => by
    simp only [elabAs, Option.some.injEq] at h
    subst h
    exact .nil
  | .nil, Δ, _ :: _, args, h => by simp [elabAs] at h
  | .cons s rest, Δ, [], args, h => by simp [elabAs] at h
  | .cons s rest, Δ, T :: Ts, args, h => by
    simp only [elabAs] at h
    split at h <;> try contradiction
    next c T' hs =>
    split at h <;> try contradiction
    next hT =>
    subst hT
    split at h <;> try contradiction
    next args' hr =>
    cases h
    exact .cons (elabE_sound s hs) (elabAs_sound rest hr)

theorem elabArms_sound {G : Globals} :
    ∀ (arms : SArms) {K : Ctl} {Δ : Locals} {exp : Option Ty} {sc : Scrut} {seen : List CPat}
      {cs : List CArm}, elabArms G K Δ exp sc seen arms = some cs → ElabArms G K Δ exp sc seen arms cs
  | .nil, K, Δ, exp, sc, seen, cs, h => by
    simp only [elabArms, Option.some.injEq] at h
    subst h
    exact .nil
  | .cons p s rest, K, Δ, exp, sc, seen, cs, h => by
    simp only [elabArms] at h
    split at h <;> try contradiction
    next cp Δ' hp =>
    split at h <;> try contradiction
    next c T hs =>
    split at h <;> try contradiction
    next cs' hr =>
    cases h
    exact .cons hp (elabE_sound s hs) (elabArms_sound rest hr)

theorem elabB_sound {G : Globals} :
    ∀ (b : SBlock) {K : Ctl} {Δ : Locals} {dead : Bool} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      elabB G K Δ dead exp b = some (c, T) → ElabB G K Δ dead exp b c T
  | .nil, K, Δ, dead, exp, c, T, h => by
    simp only [elabB] at h
    split at h
    next hd =>
      cases h
      subst hd
      exact .nilDead
    next hd =>
      cases h
      simp only [Bool.not_eq_true] at hd
      subst hd
      exact .nil
  | .tail s, K, Δ, dead, exp, c, T, h => by
    simp only [elabB] at h
    exact .tail (elabE_sound s h)
  | .stmt true s rest, K, Δ, dead, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next c' A hs =>
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .stmt (elabE_sound s hs) (elabB_sound rest hr)
  | .stmt false s rest, K, Δ, dead, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next hb =>
    split at h <;> try contradiction
    next c' A hs =>
    split at h <;> try contradiction
    next hA =>
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .stmtNoSemi hb.1 hb.2 (elabE_sound s hs) hA (elabB_sound rest hr)
  | .letS m x none s rest, K, Δ, dead, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next hx =>
    split at h <;> try contradiction
    next c' A hs =>
    split at h <;> try contradiction
    next hA =>
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .letS hx (elabE_sound s hs) hA (elabB_sound rest hr)
  | .letS m x (some ann) s rest, K, Δ, dead, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next hx =>
    split at h <;> try contradiction
    next A hA =>
    split at h <;> try contradiction
    next c' A' hs =>
    split at h <;> try contradiction
    next c'' hf =>
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .letTy hx hA (elabE_sound s hs) hf (elabB_sound rest hr)
end

end ElabProof

end RustSpec
