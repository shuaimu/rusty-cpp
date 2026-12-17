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

/-- Where `matchUnbox` applies, `matchPlace` does not: its arms would have to move, and
under `matchPlace` on a path no arm may. -/
theorem place_arms_none {G : Globals} {K : Ctl} {Δ Δ' : Locals} {exp : Option Ty} {sarms : SArms}
    {eid : Nat} {cs : List CArm} {arms : Locals → Scrut → Option (List CArm)}
    (ha' : ∀ Δ' scr cs, arms Δ' scr = some cs → ElabArms G K Δ' exp scr [] sarms cs)
    (harms : ElabArms G K Δ' exp (.enum eid true true) [] sarms cs)
    (hmov : ∃ a ∈ cs, ∃ k bs, a.pat = .variant k true bs) :
    arms Δ (.enum eid false false) = none := by
  cases hx : arms Δ (.enum eid false false) with
  | none => rfl
  | some cs' =>
    have := arms_cross sarms harms (ha' _ _ _ hx)
    rw [anyMoving_iff.mpr hmov] at this
    contradiction

theorem elabMatch_complete {G : Globals} {K : Ctl} {Δ : Locals} {exp : Option Ty} {s : SExpr}
    {sarms : SArms} {sc : Option (Core.Expr × Ty)} {arms : Locals → Scrut → Option (List CArm)}
    {c : Core.Expr} {T : Ty}
    (hs : ∀ c T, ElabE G K Δ none s c T → sc = some (c, T))
    (ha : ∀ Δ' scr cs, ElabArms G K Δ' exp scr [] sarms cs → arms Δ' scr = some cs)
    (ha' : ∀ Δ' scr cs, arms Δ' scr = some cs → ElabArms G K Δ' exp scr [] sarms cs)
    (h : ElabE G K Δ exp (.matchE s sarms) c T) : elabMatch G Δ s sc arms = some (c, T) := by
  cases h with
  | matchPlace hp harms hcov hca =>
    simp [elabMatch, placeOf, elabP_complete hp, ha _ _ _ harms, finishPlace, hcov, hca]
  | matchUnbox hp hpath hsc harms hmov hcov hca =>
    have hnone := place_arms_none (Δ := Δ) ha' harms hmov
    have hm : ∀ (ps : List Proj) (b : Bool), ps ≠ [] → (ps.isEmpty && b) = false := by
      intro ps b hps; cases ps <;> simp_all
    simp [elabMatch, placeOf, elabP_complete hp, hm _ _ hpath, hnone, hpath, hs _ _ hsc,
      ha _ _ _ harms, anyMoving_iff.mpr hmov, finishOwned, hcov, hca]
  | matchValue hplace hsc harms hcov hca =>
    simp [elabMatch, placeOf_none hplace, hs _ _ hsc, ha _ _ _ harms, finishOwned, hcov, hca]
  | matchInt hsc harms hcov hca =>
    cases hpl : placeOf s with
    | none => simp [elabMatch, hpl, hs _ _ hsc, ha _ _ _ harms, finishInt, hcov, hca]
    | some sp =>
      have := placeOf_some hpl
      subst this
      obtain ⟨v, p, hp⟩ := elabPlace_elabP hsc
      simp [elabMatch, placeOf, hp, hs _ _ hsc, ha _ _ _ harms, finishInt, hcov, hca]

mutual
theorem elabE_complete {G : Globals} :
    ∀ (s : SExpr) {K : Ctl} {Δ : Locals} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      ElabE G K Δ exp s c T → elabE G K Δ exp s = some (c, T)
  | .int neg n suf, K, Δ, exp, c, T, h => by
    cases h with
    | int ht hr =>
      subst ht
      simp only [elabE]
      exact ite_eq_left hr
  | .bool b, K, Δ, exp, c, T, h => by cases h; rfl
  | .unit, K, Δ, exp, c, T, h => by cases h; rfl
  | .place sp, K, Δ, exp, c, T, h => by
    simp only [elabE]
    exact elabPlace_complete h
  | .un .neg s, K, Δ, exp, c, T, h => by
    cases h with
    | neg hs ht => simp [elabE, elabE_complete s hs, ht]
  | .un .not s, K, Δ, exp, c, T, h => by
    cases h with
    | not hs => simp [elabE, elabE_complete s hs]
  | .bin (.op op) a b, K, Δ, exp, c, T, h => by
    cases h with
    | arith hop ha hb => simp [elabE, hop, elabE_complete a ha, elabE_complete b hb]
    | cmpInt hop ha hb => simp [elabE, hop, elabE_complete a ha, elabE_complete b hb]
    | cmpBool hop ha hb =>
      have hop' : op.isArith = false := by rcases hop with rfl | rfl <;> rfl
      simp [elabE, hop', hop, elabE_complete a ha, elabE_complete b hb]
  | .bin .and a b, K, Δ, exp, c, T, h => by
    cases h with
    | and ha hb => simp [elabE, elabE_complete a ha, elabE_complete b hb]
  | .bin .or a b, K, Δ, exp, c, T, h => by
    cases h with
    | or ha hb => simp [elabE, elabE_complete a ha, elabE_complete b hb]
  | .structLit s fields, K, Δ, exp, c, T, h => by
    cases h with
    | structLit hs hd hf hn hl => simp [elabE, hs, hd, elabFs_complete fields hf, hn, hl]
  | .variant e v args, K, Δ, exp, c, T, h => by
    cases h with
    | variant hn hd hk hT ha => simp [elabE, hn, hd, hk, hT, elabAs_complete args ha]
  | .boxNew s, K, Δ, exp, c, T, h => by
    cases h with
    | boxNew hs hT => simp [elabE, elabE_complete s hs, hT]
  | .call f args, K, Δ, exp, c, T, h => by
    cases h with
    | call hf hi hd ha => simp [elabE, hf, hi, hd, elabAs_complete args ha]
  | .ite c t e, K, Δ, exp, ce, T, h => by
    cases h with
    | ite hc ht he hf₁ hf₂ =>
      simp [elabE, elabE_complete c hc, elabB_complete t ht, elabB_complete e he, hf₁, hf₂]
  | .ifOnly c t, K, Δ, exp, ce, T, h => by
    cases h with
    | ifOnly hc ht hf => simp [elabE, elabE_complete c hc, elabB_complete t ht, hf]
  | .block b, K, Δ, exp, c, T, h => by
    cases h with
    | block hb => simp [elabE, elabB_complete b hb]
  | .assign sp s, K, Δ, exp, c, T, h => by
    cases h with
    | assign hp hm hn hs hf =>
      simp only [elabE, elabP_complete hp]
      rw [ite_eq_left ⟨hm, hn⟩]
      simp [elabE_complete s hs, hf]
  | .opAssign op sp s, K, Δ, exp, c, T, h => by
    cases h with
    | opAssign hp hm hop hs => simp [elabE, elabP_complete hp, hm, hop, elabE_complete s hs]
  | .print s, K, Δ, exp, c, T, h => by
    cases h with
    | print hs hT =>
      rcases hT with rfl | ⟨t, rfl⟩ <;> simp [elabE, elabE_complete s hs]
  | .matchE s arms, K, Δ, exp, c, T, h => by
    simp only [elabE]
    exact elabMatch_complete (fun _ _ h => elabE_complete s h)
      (fun _ _ _ h => elabArms_complete arms h) (fun _ _ _ h => elabArms_sound arms h) h
  | .loop b, K, Δ, exp, c, T, h => by
    cases h with
    | loop hb hf => simp [elabE, elabB_complete b hb, hf]
  | .whileE c b, K, Δ, exp, ce, T, h => by
    cases h with
    | whileE hc hb hf => simp [elabE, elabE_complete c hc, elabB_complete b hb, hf]
  | .forE x a b body, K, Δ, exp, c, T, h => by
    cases h with
    | forLit hbare hb ha hx hbody hf =>
      simp [elabE, bindOk_iff.mpr hx, hbare, elabE_complete b hb, elabE_complete a ha,
        elabB_complete body hbody, hf]
    | forE hbare ha hb hx hbody hf =>
      simp [elabE, bindOk_iff.mpr hx, hbare, elabE_complete b hb, elabE_complete a ha,
        elabB_complete body hbody, hf]
  | .brk, K, Δ, exp, c, T, h => by
    cases h with
    | brk hk => simp [elabE, hk]
  | .cont, K, Δ, exp, c, T, h => by
    cases h with
    | cont hk => simp [elabE, hk]
  | .ret s, K, Δ, exp, c, T, h => by
    cases h with
    | ret hR hs hf => simp [elabE, hR, elabE_complete s hs, hf]
  | .retUnit, K, Δ, exp, c, T, h => by
    cases h with
    | retUnit hk => simp [elabE, hk]

theorem elabFs_complete {G : Globals} :
    ∀ (fs : SFields) {Δ : Locals} {d : GStruct} {order : List Nat} {args : Core.Args},
      ElabFs G Δ d fs order args → elabFs G Δ d fs = some (order, args)
  | .nil, Δ, d, order, args, h => by cases h; rfl
  | .cons f s rest, Δ, d, order, args, h => by
    cases h with
    | cons hi hT hs hr => simp [elabFs, hi, hT, elabE_complete s hs, elabFs_complete rest hr]

theorem elabAs_complete {G : Globals} :
    ∀ (as : SArgs) {Δ : Locals} {Ts : List Ty} {args : Core.Args},
      ElabAs G Δ Ts as args → elabAs G Δ Ts as = some args
  | .nil, Δ, Ts, args, h => by cases h; rfl
  | .cons s rest, Δ, Ts, args, h => by
    cases h with
    | cons hs hr => simp [elabAs, elabE_complete s hs, elabAs_complete rest hr]

theorem elabArms_complete {G : Globals} :
    ∀ (arms : SArms) {K : Ctl} {Δ : Locals} {exp : Option Ty} {sc : Scrut} {seen : List CPat}
      {cs : List CArm}, ElabArms G K Δ exp sc seen arms cs → elabArms G K Δ exp sc seen arms = some cs
  | .nil, K, Δ, exp, sc, seen, cs, h => by cases h; rfl
  | .cons p s rest, K, Δ, exp, sc, seen, cs, h => by
    cases h with
    | cons hp hs hr => simp [elabArms, hp, elabE_complete s hs, elabArms_complete rest hr]

theorem elabB_complete {G : Globals} :
    ∀ (b : SBlock) {K : Ctl} {Δ : Locals} {dead : Bool} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      ElabB G K Δ dead exp b c T → elabB G K Δ dead exp b = some (c, T)
  | .nil, K, Δ, dead, exp, c, T, h => by cases h <;> rfl
  | .tail s, K, Δ, dead, exp, c, T, h => by
    cases h with
    | tail hs => simp [elabB, elabE_complete s hs]
  | .stmt true s rest, K, Δ, dead, exp, c, T, h => by
    cases h with
    | stmt hs hr => simp [elabB, elabE_complete s hs, elabB_complete rest hr]
  | .stmt false s rest, K, Δ, dead, exp, c, T, h => by
    cases h with
    | stmtNoSemi hb hn hs hA hr =>
      simp [elabB, hb, hn, elabE_complete s hs, hA, elabB_complete rest hr]
  | .letS m x none s rest, K, Δ, dead, exp, c, T, h => by
    cases h with
    | letS hx hs hA hr => simp [elabB, hx, elabE_complete s hs, hA, elabB_complete rest hr]
  | .letS m x (some ann) s rest, K, Δ, dead, exp, c, T, h => by
    cases h with
    | letTy hx hA hs hf hr =>
      simp [elabB, hx, hA, elabE_complete s hs, hf, elabB_complete rest hr]
end

/-! ## Functions -/

theorem elabFn_sound {G : Globals} {it : SItem} {d : Core.FnDef}
    (h : elabFn G it = some d) : ElabFn G it d := by
  cases it with
  | fn name ps sret body =>
    simp only [elabFn] at h
    split at h <;> try contradiction
    next Ts R hTs hR =>
    split at h <;> try contradiction
    next hself =>
    split at h <;> try contradiction
    next c T hb =>
    split at h <;> try contradiction
    next c' hf =>
    cases h
    exact .mk hTs hR hself (elabB_sound _ hb) hf
  | struct _ _ => simp [elabFn] at h
  | enum _ _ => simp [elabFn] at h
  | dropImpl _ _ => simp [elabFn] at h

theorem elabFn_complete {G : Globals} {it : SItem} {d : Core.FnDef}
    (h : ElabFn G it d) : elabFn G it = some d := by
  cases h with
  | mk hTs hR hself hb hf =>
    simp only [elabFn, hTs, hR, elabB_complete _ hb]
    rw [ite_eq_left hself]
    simp [hf]

theorem elabFns_sound {G : Globals} :
    ∀ {its : List SItem} {ds : List Core.FnDef}, elabFns G its = some ds → Pairwise₂ (ElabFn G) its ds
  | [], ds, h => by
    simp only [elabFns, Option.some.injEq] at h
    subst h
    exact .nil
  | it :: its, ds, h => by
    simp only [elabFns] at h
    split at h <;> try contradiction
    next d ds' hd hds =>
    cases h
    exact .cons (elabFn_sound hd) (elabFns_sound hds)

theorem elabFns_complete {G : Globals} :
    ∀ {its : List SItem} {ds : List Core.FnDef}, Pairwise₂ (ElabFn G) its ds → elabFns G its = some ds
  | _, _, .nil => rfl
  | _, _, .cons h hs => by simp [elabFns, elabFn_complete h, elabFns_complete hs]

/-! ## Structs and their `Drop` impls -/

theorem findDrop_none {n : String} :
    ∀ {prog : SProgram}, findDrop n prog = none → ∀ b, SItem.dropImpl n b ∉ prog
  | [], _, b, hm => by simp at hm
  | .dropImpl n' b' :: rest, h, b, hm => by
    simp only [findDrop] at h
    split at h <;> try contradiction
    next hne =>
    rcases List.mem_cons.mp hm with he | hm
    · cases he; exact hne rfl
    · exact findDrop_none h b hm
  | .struct _ _ :: rest, h, b, hm | .enum _ _ :: rest, h, b, hm | .fn _ _ _ _ :: rest, h, b, hm => by
    simp only [findDrop] at h
    rcases List.mem_cons.mp hm with he | hm
    · cases he
    · exact findDrop_none h b hm

theorem findDrop_some {n : String} {b : SBlock} :
    ∀ {prog : SProgram}, findDrop n prog = some b → SItem.dropImpl n b ∈ prog
  | [], h => by simp [findDrop] at h
  | .dropImpl n' b' :: rest, h => by
    simp only [findDrop] at h
    split at h
    next he => cases h; subst he; exact List.mem_cons_self
    next => exact List.mem_cons_of_mem _ (findDrop_some h)
  | .struct _ _ :: rest, h | .enum _ _ :: rest, h | .fn _ _ _ _ :: rest, h => by
    simp only [findDrop] at h
    exact List.mem_cons_of_mem _ (findDrop_some h)

/-- With distinct `Drop` impl names, membership determines the impl. -/
theorem findDrop_of_mem {n : String} {b : SBlock} :
    ∀ {prog : SProgram}, (prog.filterMap SItem.dropName?).Nodup →
      SItem.dropImpl n b ∈ prog → findDrop n prog = some b
  | [], _, hm => by simp at hm
  | .dropImpl n' b' :: rest, hnd, hm => by
    simp only [List.filterMap_cons, SItem.dropName?, List.nodup_cons] at hnd
    simp only [findDrop]
    rcases List.mem_cons.mp hm with he | hm
    · cases he; simp
    · split
      next he =>
        subst he
        exact absurd ((List.mem_filterMap (f := SItem.dropName?)).mpr ⟨_, hm, rfl⟩) hnd.1
      next => exact findDrop_of_mem hnd.2 hm
  | .struct _ _ :: rest, hnd, hm | .enum _ _ :: rest, hnd, hm | .fn _ _ _ _ :: rest, hnd, hm => by
    simp only [List.filterMap_cons, SItem.dropName?] at hnd
    simp only [findDrop]
    rcases List.mem_cons.mp hm with he | hm
    · cases he
    · exact findDrop_of_mem hnd hm

/-- `globals` accepts only programs with at most one `Drop` impl per name. -/
theorem globals_dropNodup {prog : SProgram} {G : Globals} (h : globals prog = some G) :
    (prog.filterMap SItem.dropName?).Nodup := by
  unfold globals at h
  simp only [Option.bind_eq_bind, Option.bind_eq_some_iff] at h
  obtain ⟨u, hu, -⟩ := h
  exact (guard_some.mp hu).2.2

theorem elabStruct_sound {G : Globals} {prog : SProgram} {sid : Nat} {d : GStruct}
    {c : Core.StructDef} (h : elabStruct G prog sid d = some c) : ElabStruct G prog sid d c := by
  unfold elabStruct at h
  split at h
  next hf =>
    cases h
    exact .plain (findDrop_none hf)
  next b hf =>
    split at h <;> try contradiction
    next c T hb =>
    split at h <;> try contradiction
    next c' hc =>
    cases h
    exact .drop (findDrop_some hf) (elabB_sound _ hb) hc

theorem elabStruct_complete {G : Globals} {prog : SProgram} {sid : Nat} {d : GStruct}
    {c : Core.StructDef} (hnd : (prog.filterMap SItem.dropName?).Nodup)
    (h : ElabStruct G prog sid d c) : elabStruct G prog sid d = some c := by
  cases h with
  | plain hn =>
    unfold elabStruct
    cases hf : findDrop d.name prog with
    | none => rfl
    | some b => exact absurd (findDrop_some hf) (hn b)
  | drop hm hb hc =>
    unfold elabStruct
    rw [findDrop_of_mem hnd hm]
    simp [elabB_complete _ hb, hc]

theorem elabStructs_sound {G : Globals} {prog : SProgram} :
    ∀ {k : Nat} {ds : List GStruct} {cs : List Core.StructDef},
      elabStructs G prog k ds = some cs →
      cs.length = ds.length ∧
        ∀ (j : Nat) (d : GStruct) (c : Core.StructDef),
          ds[j]? = some d → cs[j]? = some c → ElabStruct G prog (k + j) d c
  | k, [], cs, h => by
    simp only [elabStructs, Option.some.injEq] at h
    subst h
    simp
  | k, d :: ds, cs, h => by
    simp only [elabStructs] at h
    split at h <;> try contradiction
    next c cs' hc hcs =>
    cases h
    obtain ⟨hl, hall⟩ := elabStructs_sound hcs
    refine ⟨by simp [hl], ?_⟩
    intro j d' c' hd hc'
    cases j with
    | zero =>
      simp only [List.getElem?_cons_zero, Option.some.injEq] at hd hc'
      subst hd hc'
      exact elabStruct_sound hc
    | succ j =>
      simp only [List.getElem?_cons_succ] at hd hc'
      have := hall j d' c' hd hc'
      rwa [show k + 1 + j = k + (j + 1) by omega] at this

theorem elabStructs_complete {G : Globals} {prog : SProgram}
    (hnd : (prog.filterMap SItem.dropName?).Nodup) :
    ∀ {k : Nat} {ds : List GStruct} {cs : List Core.StructDef},
      cs.length = ds.length →
      (∀ (j : Nat) (d : GStruct) (c : Core.StructDef),
          ds[j]? = some d → cs[j]? = some c → ElabStruct G prog (k + j) d c) →
      elabStructs G prog k ds = some cs
  | k, [], [], _, _ => rfl
  | k, d :: ds, c :: cs, hl, hall => by
    have h0 : elabStruct G prog k d = some c := by
      simpa using elabStruct_complete hnd (hall 0 d c rfl rfl)
    have hrest := elabStructs_complete hnd (k := k + 1) (ds := ds) (cs := cs)
      (by simpa using hl) (fun j d' c' hd hc => by
        have := hall (j + 1) d' c' (by simpa using hd) (by simpa using hc)
        rwa [show k + (j + 1) = k + 1 + j by omega] at this)
    simp [elabStructs, h0, hrest]
  | k, [], _ :: _, hl, _ => by simp at hl
  | k, _ :: _, [], hl, _ => by simp at hl

/-! ## Programs -/

theorem elaborate_sound {s : SProgram} {P : Core.Program} (h : elaborate s = some P) :
    ElabProg s P := by
  unfold elaborate at h
  split at h <;> try contradiction
  next G hG =>
  split at h <;> try contradiction
  next structs fns main hs hf hm =>
  split at h <;> try contradiction
  next m hmain =>
  split at h <;> try contradiction
  next hpr =>
  cases h
  obtain ⟨hl, hall⟩ := elabStructs_sound hs
  exact ⟨⟨G, hG, hl, fun i d c hd hc => by simpa using hall i d c hd hc, rfl, elabFns_sound hf,
    hm, m, hmain, hpr.1, hpr.2⟩⟩

theorem elaborate_complete {s : SProgram} {P : Core.Program} (h : ElabProg s P) :
    elaborate s = some P := by
  obtain ⟨G, hG, hl, hstructs, henums, hfns, hmain, m, hm, hp, hr⟩ := h.globals
  have hs : elabStructs G s 0 G.structs = some P.structs :=
    elabStructs_complete (globals_dropNodup hG) hl
      (fun j d c hd hc => by simpa using hstructs j d c hd hc)
  unfold elaborate
  obtain ⟨structs, enums, fns, main⟩ := P
  simp only at henums hm hmain hp hr hs hfns
  subst henums
  simp [hG, hs, elabFns_complete hfns, hmain, hm, hp, hr]

end ElabProof

namespace Theorems

theorem elabCorrect : Statements.ElabCorrect elaborate :=
  fun _ _ => ⟨ElabProof.elaborate_sound, ElabProof.elaborate_complete⟩

end Theorems

end RustSpec
