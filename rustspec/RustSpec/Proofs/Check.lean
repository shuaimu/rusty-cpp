import RustSpec.Impl.Check
import RustSpec.Spec.Statements
/-!
# The checker decides `WTProgram`

`Check.expr` is proved to follow `HasTy` in both directions, by mutual
structural recursion on the expression:

* `expr_sound`: if it returns `(T, ys)` from the state `den xs`, then
  `HasTy … (den xs) e T (den ys)`.
* `expr_complete`: if `HasTy … I e T I'` and `den xs = I`, then it returns some
  `(T, ys)` with `den ys = I'`. (The rules are syntax directed, so the
  derivation can be inverted one step at a time.)
-/
namespace RustSpec.Check
open RustSpec Core

/-! ## The list representation of `Inits` -/

theorem den_ins (x : Nat) (xs : List Nat) : den (ins x xs) = (den xs).set x true := by
  funext y
  by_cases hy : y = x <;> by_cases hx : x ∈ xs <;> simp_all [den, ins, Inits.set]

theorem den_del (x : Nat) (xs : List Nat) : den (del x xs) = (den xs).set x false := by
  funext y
  by_cases hy : y = x <;> simp_all [den, del, Inits.set, List.mem_filter]

theorem den_meet (xs ys : List Nat) : den (meet xs ys) = (den xs).both (den ys) := by
  funext y
  simp [den, meet, Inits.both, List.mem_filter]

theorem den_range (Ts : List Ty) : den (List.range Ts.length) = Inits.ofParams Ts := by
  funext y
  simp [den, Inits.ofParams, List.mem_range]

theorem den_mem {xs : List Nat} {x : Nat} : den xs x = true ↔ x ∈ xs := by
  simp [den]

/-! ## Paths and operators -/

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
  | .field _ :: _, .box _, _ | .deref :: _, .int _, _ | .deref :: _, .bool, _
  | .deref :: _, .unit, _ | .deref :: _, .struct _, _ => by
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
    | unit | struct _ | box _ => simp [binTy] at h
  · intro h
    cases h with
    | arith ha => simp [binTy, ha]
    | cmpInt ha => simp [binTy, ha]
    | eqBool => rfl
    | neBool => rfl

/-! ## Soundness of `expr` -/

mutual
theorem expr_sound {P : Program} (e : Expr) : ∀ {Γ : Ctx} {xs : List Nat} {T : Ty} {ys : List Nat},
    expr P Γ xs e = some (T, ys) → HasTy P Γ (den xs) e T (den ys) := by
  match e with
  | .int t i =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next hi => cases h; exact .int hi
    · cases h
  | .bool b => intro Γ xs T ys h; simp only [expr] at h; cases h; exact .bool
  | .unit => intro Γ xs T ys h; simp only [expr] at h; cases h; exact .unit
  | .copy p =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next R hR =>
      split at h
      · next hx =>
        split at h
        · next U hU =>
          split at h
          · next hc => cases h; exact .copy hR (den_mem.2 hx) ((pathTy_iff _ _ _).1 hU) hc
          · cases h
        · cases h
      · cases h
    · cases h
  | .move x =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next U hU =>
      split at h
      · next hc => cases h; rw [den_del]; exact .move hU (den_mem.2 hc.1) hc.2
      · cases h
    · cases h
  | .un .neg e =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next t zs he =>
      split at h
      · next hs => cases h; exact .neg (expr_sound e he) hs
      · cases h
    · cases h
  | .un .not e =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next zs he => cases h; exact .not (expr_sound e he)
    · cases h
  | .bin op a b =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next A ys₁ ha =>
      split at h
      · next B ys₂ hb =>
        split at h
        · next hAB =>
          subst hAB
          split at h
          · next R hR =>
            cases h
            exact .bin (expr_sound a ha) (expr_sound b hb) ((binTy_iff _ _ _).1 hR)
          · cases h
        · cases h
      · cases h
    · cases h
  | .mkStruct sid order args =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next d hd =>
      split at h
      · next hc =>
        split at h
        · next Ts hTs =>
          split at h
          · next Us zs hargs =>
            split at h
            · next hU =>
              subst hU; cases h
              exact .mkStruct hd hc.1 hc.2 hTs (exprs_sound args hargs)
            · cases h
          · cases h
        · cases h
      · cases h
    · cases h
  | .boxNew e =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next U zs he => cases h; exact .boxNew (expr_sound e he)
    · cases h
  | .call f args =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next d hd =>
      split at h
      · next Us zs hargs =>
        split at h
        · next hU => subst hU; cases h; exact .call hd (exprs_sound args hargs)
        · cases h
      · cases h
    · cases h
  | .ite c t e =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next C zs hc =>
      split at h
      · next hC =>
        subst hC
        split at h
        · next T₁ zs₁ T₂ zs₂ ht he =>
          split at h
          · next hT =>
            subst hT; cases h; rw [den_meet]
            exact .ite (expr_sound c hc) (expr_sound t ht) (expr_sound e he)
          · cases h
        · cases h
      · cases h
    · cases h
  | .letE x U init body =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next hx =>
      split at h
      · next U' ys₁ hi =>
        split at h
        · next hU =>
          subst hU
          split at h
          · next R zs hb =>
            cases h; rw [den_del]
            have hb' := expr_sound body hb
            rw [den_ins] at hb'
            exact .letE hx (expr_sound init hi) hb'
          · cases h
        · cases h
      · cases h
    · cases h
  | .seq a b =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next A ys₁ ha => exact .seq (expr_sound a ha) (expr_sound b h)
    · cases h
  | .assign ⟨x, []⟩ e =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next U hU =>
      split at h
      · next V zs he =>
        split at h
        · next hV => subst hV; cases h; rw [den_ins]; exact .assignVar hU (expr_sound e he)
        · cases h
      · cases h
    · cases h
  | .assign ⟨x, q :: qs⟩ e =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next R hR =>
      split at h
      · next U hU =>
        split at h
        · next V zs he =>
          split at h
          · next hc =>
            obtain ⟨rfl, hm⟩ := hc
            cases h
            exact .assignPath hR (List.cons_ne_nil _ _) ((pathTy_iff _ _ _).1 hU)
              (expr_sound e he) (den_mem.2 hm)
          · cases h
        · cases h
      · cases h
    · cases h
  | .print e =>
    intro Γ xs T ys h
    simp only [expr] at h
    split at h
    · next U zs he =>
      split at h
      · next hp =>
        cases h
        exact .print (expr_sound e he) (by cases U <;> simp_all [printable])
      · cases h
    · cases h

theorem exprs_sound {P : Program} (as : Args) : ∀ {Γ : Ctx} {xs : List Nat} {Ts : List Ty}
    {ys : List Nat}, exprs P Γ xs as = some (Ts, ys) → HasTys P Γ (den xs) as Ts (den ys) := by
  match as with
  | .nil => intro Γ xs Ts ys h; simp only [exprs] at h; cases h; exact .nil
  | .cons e rest =>
    intro Γ xs Ts ys h
    simp only [exprs] at h
    split at h
    · next T zs he =>
      split at h
      · next Us ws hr => cases h; exact .cons (expr_sound e he) (exprs_sound rest hr)
      · cases h
    · cases h
end

/-! ## Completeness of `expr` -/

mutual
theorem expr_complete {P : Program} (e : Expr) : ∀ {Γ : Ctx} {I : Inits} {T : Ty} {I' : Inits},
    HasTy P Γ I e T I' → ∀ xs, den xs = I → ∃ ys, expr P Γ xs e = some (T, ys) ∧ den ys = I' := by
  match e with
  | .int t i =>
    intro Γ I T I' h xs hx
    cases h with | int hi => exact ⟨xs, by simp [expr, hi], hx⟩
  | .bool b =>
    intro Γ I T I' h xs hx
    cases h with | bool => exact ⟨xs, by simp [expr], hx⟩
  | .unit =>
    intro Γ I T I' h xs hx
    cases h with | unit => exact ⟨xs, by simp [expr], hx⟩
  | .copy p =>
    intro Γ I T I' h xs hx
    cases h with
    | copy hR hI hp hc =>
      subst hx
      exact ⟨xs, by simp [expr, hR, den_mem.1 hI, (pathTy_iff _ _ _).2 hp, hc], rfl⟩
  | .move x =>
    intro Γ I T I' h xs hx
    cases h with
    | move hT hI hc =>
      subst hx
      exact ⟨del x xs, by simp [expr, hT, den_mem.1 hI, hc], den_del x xs⟩
  | .un .neg e =>
    intro Γ I T I' h xs hx
    cases h with
    | neg he hs =>
      obtain ⟨ys, h1, h2⟩ := expr_complete e he xs hx
      exact ⟨ys, by simp [expr, h1, hs], h2⟩
  | .un .not e =>
    intro Γ I T I' h xs hx
    cases h with
    | not he =>
      obtain ⟨ys, h1, h2⟩ := expr_complete e he xs hx
      exact ⟨ys, by simp [expr, h1], h2⟩
  | .bin op a b =>
    intro Γ I T I' h xs hx
    cases h with
    | bin ha hb hop =>
      obtain ⟨ys, h1, h2⟩ := expr_complete a ha xs hx
      obtain ⟨zs, h3, h4⟩ := expr_complete b hb ys h2
      exact ⟨zs, by simp [expr, h1, h3, (binTy_iff _ _ _).2 hop], h4⟩
  | .mkStruct sid order args =>
    intro Γ I T I' h xs hx
    cases h with
    | mkStruct hd hn hl hTs hargs =>
      obtain ⟨ys, h1, h2⟩ := exprs_complete args hargs xs hx
      exact ⟨ys, by simp [expr, hd, hn, hl, hTs, h1], h2⟩
  | .boxNew e =>
    intro Γ I T I' h xs hx
    cases h with
    | boxNew he =>
      obtain ⟨ys, h1, h2⟩ := expr_complete e he xs hx
      exact ⟨ys, by simp [expr, h1], h2⟩
  | .call f args =>
    intro Γ I T I' h xs hx
    cases h with
    | call hd hargs =>
      obtain ⟨ys, h1, h2⟩ := exprs_complete args hargs xs hx
      exact ⟨ys, by simp [expr, hd, h1], h2⟩
  | .ite c t e =>
    intro Γ I T I' h xs hx
    cases h with
    | ite hc ht he =>
      obtain ⟨ys, h1, h2⟩ := expr_complete c hc xs hx
      obtain ⟨zs₁, h3, h4⟩ := expr_complete t ht ys h2
      obtain ⟨zs₂, h5, h6⟩ := expr_complete e he ys h2
      exact ⟨meet zs₁ zs₂, by simp [expr, h1, h3, h5], by rw [den_meet, h4, h6]⟩
  | .letE x U init body =>
    intro Γ I T I' h xs hx
    cases h with
    | letE hx' hi hb =>
      obtain ⟨ys, h1, h2⟩ := expr_complete init hi xs hx
      obtain ⟨zs, h3, h4⟩ := expr_complete body hb (ins x ys) (by rw [den_ins, h2])
      exact ⟨del x zs, by simp [expr, hx', h1, h3], by rw [den_del, h4]⟩
  | .seq a b =>
    intro Γ I T I' h xs hx
    cases h with
    | seq ha hb =>
      obtain ⟨ys, h1, h2⟩ := expr_complete a ha xs hx
      obtain ⟨zs, h3, h4⟩ := expr_complete b hb ys h2
      exact ⟨zs, by simp [expr, h1, h3], h4⟩
  | .assign ⟨x, []⟩ e =>
    intro Γ I T I' h xs hx
    cases h with
    | assignVar hT he =>
      obtain ⟨ys, h1, h2⟩ := expr_complete e he xs hx
      exact ⟨ins x ys, by simp [expr, hT, h1], by rw [den_ins, h2]⟩
    | assignPath hR hne => exact absurd rfl hne
  | .assign ⟨x, q :: qs⟩ e =>
    intro Γ I T I' h xs hx
    cases h with
    | assignPath hR hne hp he hI =>
      obtain ⟨ys, h1, h2⟩ := expr_complete e he xs hx
      subst h2
      exact ⟨ys, by simp [expr, hR, (pathTy_iff _ _ _).2 hp, h1, den_mem.1 hI], rfl⟩
  | .print e =>
    intro Γ I T I' h xs hx
    cases h with
    | print he hT =>
      obtain ⟨ys, h1, h2⟩ := expr_complete e he xs hx
      refine ⟨ys, ?_, h2⟩
      rcases hT with rfl | ⟨t, rfl⟩ <;> simp [expr, h1, printable]

theorem exprs_complete {P : Program} (as : Args) : ∀ {Γ : Ctx} {I : Inits} {Ts : List Ty}
    {I' : Inits}, HasTys P Γ I as Ts I' → ∀ xs, den xs = I →
    ∃ ys, exprs P Γ xs as = some (Ts, ys) ∧ den ys = I' := by
  match as with
  | .nil =>
    intro Γ I Ts I' h xs hx
    cases h with | nil => exact ⟨xs, rfl, hx⟩
  | .cons e rest =>
    intro Γ I Ts I' h xs hx
    cases h with
    | cons he hr =>
      obtain ⟨ys, h1, h2⟩ := expr_complete e he xs hx
      obtain ⟨zs, h3, h4⟩ := exprs_complete rest hr ys h2
      exact ⟨zs, by simp [exprs, h1, h3], h4⟩
end

/-! ## Whole programs -/

theorem body_iff {P : Program} {Ts : List Ty} {b : Expr} {ret : Ty} :
    body P Ts b ret = true ↔ ∃ I, HasTy P (.ofParams Ts) (.ofParams Ts) b ret I := by
  constructor
  · intro h
    simp only [body] at h
    split at h
    · next T ys hb =>
      have ht := expr_sound b hb
      rw [den_range] at ht
      have hT : T = ret := by simpa using h
      subst hT
      exact ⟨_, ht⟩
    · cases h
  · rintro ⟨I, hI⟩
    obtain ⟨ys, h1, _⟩ := expr_complete b hI (List.range Ts.length) (den_range Ts)
    simp [body, h1]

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
