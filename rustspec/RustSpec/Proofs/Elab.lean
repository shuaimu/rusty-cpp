import RustSpec.Impl.Elab
import RustSpec.Spec.Statements
/-!
# The elaborator follows the rules

`Theorems.elabCorrect`: `elaborate s = some P` exactly when `ElabProg s P`.

For every judgement there are two lemmas:
* `…_sound`: what the function returns satisfies the judgement;
* `…_complete`: whatever the judgement allows, the function returns.

Completeness also shows that the rules are deterministic: the function returns
one result, so the judgement allows at most one. The only rule that needs a
fact from outside its own premises is `ElabStruct.drop`, which finds the `Drop`
impl by membership in the item list: there it is `globals` that guarantees the
impl names are distinct (`globals_dropNodup`). Name lookup (`Locals.find`,
innermost first, so shadowing is resolved) and the parameter scope
(`paramLocals`) are functions of the spec that the elaborator calls unchanged,
so they need no lemma.
-/
namespace RustSpec
open Surface Elab

namespace ElabProof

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
  | .int _, _, _, h | .bool, _, _, h | .unit, _, _, h => by simp [fieldOf] at h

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

/-! ## Expressions, fields, arguments, blocks -/

mutual
theorem elabE_sound {G : Globals} :
    ∀ (s : SExpr) {Δ : Locals} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      elabE G Δ exp s = some (c, T) → ElabE G Δ exp s c T
  | .int neg n suf, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next hc =>
    cases h
    exact .int rfl hc.1 hc.2
  | .bool b, Δ, exp, c, T, h => by
    simp only [elabE, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    exact .bool
  | .unit, Δ, exp, c, T, h => by
    simp only [elabE, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    exact .unit
  | .place sp, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next v p T' hp =>
    split at h
    next hcopy =>
      cases h
      exact .copy (elabP_sound hp) hcopy
    next hnc =>
      split at h <;> try contradiction
      next hm =>
      cases h
      obtain ⟨slot, path⟩ := p
      obtain ⟨hpath, hself⟩ := hm
      simp only at hpath
      subst hpath
      exact .move (elabP_sound hp) (by simpa using hnc) hself
  | .un .neg s, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' t hs =>
    split at h <;> try contradiction
    next ht =>
    cases h
    exact .neg (elabE_sound s hs) ht
  | .un .not s, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' hs =>
    cases h
    exact .not (elabE_sound s hs)
  | .bin (.op op) a b, Δ, exp, c, T, h => by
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
  | .bin .and a b, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next ca ha =>
    split at h <;> try contradiction
    next cb hb =>
    cases h
    exact .and (elabE_sound a ha) (elabE_sound b hb)
  | .bin .or a b, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next ca ha =>
    split at h <;> try contradiction
    next cb hb =>
    cases h
    exact .or (elabE_sound a ha) (elabE_sound b hb)
  | .structLit s fields, Δ, exp, c, T, h => by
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
  | .boxNew s, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' T' hs =>
    cases h
    exact .boxNew (elabE_sound s hs)
  | .call f args, Δ, exp, c, T, h => by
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
  | .ite c t e, Δ, exp, ce, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next cc hc =>
    split at h <;> try contradiction
    next ct T1 ht =>
    split at h <;> try contradiction
    next cE T2 he =>
    split at h <;> try contradiction
    next hT =>
    subst hT
    cases h
    exact .ite (elabE_sound c hc) (elabB_sound t ht) (elabB_sound e he)
  | .ifOnly c t, Δ, exp, ce, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next cc hc =>
    split at h <;> try contradiction
    next ct ht =>
    cases h
    exact .ifOnly (elabE_sound c hc) (elabB_sound t ht)
  | .block b, Δ, exp, c, T, h => by
    simp only [elabE] at h
    exact .block (elabB_sound b h)
  | .assign sp s, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next v p T' hp =>
    split at h <;> try contradiction
    next hm =>
    split at h <;> try contradiction
    next c' T'' hs =>
    split at h <;> try contradiction
    next hT =>
    subst hT
    cases h
    exact .assign (elabP_sound hp) hm.1 hm.2 (elabE_sound s hs)
  | .print s, Δ, exp, c, T, h => by
    simp only [elabE] at h
    split at h <;> try contradiction
    next c' hs =>
      cases h
      exact .print (elabE_sound s hs) (.inl rfl)
    next c' t hs =>
      cases h
      exact .print (elabE_sound s hs) (.inr ⟨t, rfl⟩)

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

theorem elabB_sound {G : Globals} :
    ∀ (b : SBlock) {Δ : Locals} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      elabB G Δ exp b = some (c, T) → ElabB G Δ exp b c T
  | .nil, Δ, exp, c, T, h => by
    simp only [elabB, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    exact .nil
  | .tail s, Δ, exp, c, T, h => by
    simp only [elabB] at h
    exact .tail (elabE_sound s h)
  | .stmt true s rest, Δ, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next c' A hs =>
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .stmt (elabE_sound s hs) (elabB_sound rest hr)
  | .stmt false s rest, Δ, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next hb =>
    split at h <;> try contradiction
    next c' hs =>
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .stmtNoSemi hb (elabE_sound s hs) (elabB_sound rest hr)
  | .letS m x none s rest, Δ, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next hx =>
    split at h <;> try contradiction
    next c' A hs =>
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .letS hx (elabE_sound s hs) (elabB_sound rest hr)
  | .letS m x (some ann) s rest, Δ, exp, c, T, h => by
    simp only [elabB] at h
    split at h <;> try contradiction
    next hx =>
    split at h <;> try contradiction
    next A hA =>
    split at h <;> try contradiction
    next c' A' hs =>
    split at h <;> try contradiction
    next hA' =>
    subst hA'
    split at h <;> try contradiction
    next cr T' hr =>
    cases h
    exact .letTy hx hA (elabE_sound s hs) (elabB_sound rest hr)
end

mutual
theorem elabE_complete {G : Globals} :
    ∀ (s : SExpr) {Δ : Locals} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      ElabE G Δ exp s c T → elabE G Δ exp s = some (c, T)
  | .int neg n suf, Δ, exp, c, T, h => by
    cases h with
    | int ht hr hs =>
      subst ht
      simp only [elabE]
      exact ite_eq_left ⟨hr, hs⟩
  | .bool b, Δ, exp, c, T, h => by cases h; rfl
  | .unit, Δ, exp, c, T, h => by cases h; rfl
  | .place sp, Δ, exp, c, T, h => by
    cases h with
    | copy hp hc => simp [elabE, elabP_complete hp, hc]
    | move hp hc hn => simp [elabE, elabP_complete hp, hc, hn]
  | .un .neg s, Δ, exp, c, T, h => by
    cases h with
    | neg hs ht => simp [elabE, elabE_complete s hs, ht]
  | .un .not s, Δ, exp, c, T, h => by
    cases h with
    | not hs => simp [elabE, elabE_complete s hs]
  | .bin (.op op) a b, Δ, exp, c, T, h => by
    cases h with
    | arith hop ha hb => simp [elabE, hop, elabE_complete a ha, elabE_complete b hb]
    | cmpInt hop ha hb => simp [elabE, hop, elabE_complete a ha, elabE_complete b hb]
    | cmpBool hop ha hb =>
      have hop' : op.isArith = false := by rcases hop with rfl | rfl <;> rfl
      simp [elabE, hop', hop, elabE_complete a ha, elabE_complete b hb]
  | .bin .and a b, Δ, exp, c, T, h => by
    cases h with
    | and ha hb => simp [elabE, elabE_complete a ha, elabE_complete b hb]
  | .bin .or a b, Δ, exp, c, T, h => by
    cases h with
    | or ha hb => simp [elabE, elabE_complete a ha, elabE_complete b hb]
  | .structLit s fields, Δ, exp, c, T, h => by
    cases h with
    | structLit hs hd hf hn hl => simp [elabE, hs, hd, elabFs_complete fields hf, hn, hl]
  | .boxNew s, Δ, exp, c, T, h => by
    cases h with
    | boxNew hs => simp [elabE, elabE_complete s hs]
  | .call f args, Δ, exp, c, T, h => by
    cases h with
    | call hf hi hd ha => simp [elabE, hf, hi, hd, elabAs_complete args ha]
  | .ite c t e, Δ, exp, ce, T, h => by
    cases h with
    | ite hc ht he =>
      simp only [elabE, elabE_complete c hc, elabB_complete t ht, elabB_complete e he]
      simp
  | .ifOnly c t, Δ, exp, ce, T, h => by
    cases h with
    | ifOnly hc ht => simp [elabE, elabE_complete c hc, elabB_complete t ht]
  | .block b, Δ, exp, c, T, h => by
    cases h with
    | block hb => simp [elabE, elabB_complete b hb]
  | .assign sp s, Δ, exp, c, T, h => by
    cases h with
    | assign hp hm hn hs =>
      simp only [elabE, elabP_complete hp]
      rw [ite_eq_left ⟨hm, hn⟩]
      simp [elabE_complete s hs]
  | .print s, Δ, exp, c, T, h => by
    cases h with
    | print hs hT =>
      rcases hT with rfl | ⟨t, rfl⟩ <;> simp [elabE, elabE_complete s hs]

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

theorem elabB_complete {G : Globals} :
    ∀ (b : SBlock) {Δ : Locals} {exp : Option Ty} {c : Core.Expr} {T : Ty},
      ElabB G Δ exp b c T → elabB G Δ exp b = some (c, T)
  | .nil, Δ, exp, c, T, h => by cases h; rfl
  | .tail s, Δ, exp, c, T, h => by
    cases h with
    | tail hs => simp [elabB, elabE_complete s hs]
  | .stmt true s rest, Δ, exp, c, T, h => by
    cases h with
    | stmt hs hr => simp [elabB, elabE_complete s hs, elabB_complete rest hr]
  | .stmt false s rest, Δ, exp, c, T, h => by
    cases h with
    | stmtNoSemi hb hs hr => simp [elabB, hb, elabE_complete s hs, elabB_complete rest hr]
  | .letS m x none s rest, Δ, exp, c, T, h => by
    cases h with
    | letS hx hs hr => simp [elabB, hx, elabE_complete s hs, elabB_complete rest hr]
  | .letS m x (some ann) s rest, Δ, exp, c, T, h => by
    cases h with
    | letTy hx hA hs hr => simp [elabB, hx, hA, elabE_complete s hs, elabB_complete rest hr]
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
    next c R' hb =>
    split at h <;> try contradiction
    next hR' =>
    subst hR'
    cases h
    exact .mk hTs hR hself (elabB_sound _ hb)
  | struct _ _ => simp [elabFn] at h
  | dropImpl _ _ => simp [elabFn] at h

theorem elabFn_complete {G : Globals} {it : SItem} {d : Core.FnDef}
    (h : ElabFn G it d) : elabFn G it = some d := by
  cases h with
  | mk hTs hR hself hb =>
    simp only [elabFn, hTs, hR, elabB_complete _ hb]
    split
    next => simp
    next h => exact absurd hself h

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
  | .struct _ _ :: rest, h, b, hm => by
    simp only [findDrop] at h
    rcases List.mem_cons.mp hm with he | hm
    · cases he
    · exact findDrop_none h b hm
  | .fn _ _ _ _ :: rest, h, b, hm => by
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
  | .struct _ _ :: rest, h => by
    simp only [findDrop] at h
    exact List.mem_cons_of_mem _ (findDrop_some h)
  | .fn _ _ _ _ :: rest, h => by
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
  | .struct _ _ :: rest, hnd, hm => by
    simp only [List.filterMap_cons, SItem.dropName?] at hnd
    simp only [findDrop]
    rcases List.mem_cons.mp hm with he | hm
    · cases he
    · exact findDrop_of_mem hnd hm
  | .fn _ _ _ _ :: rest, hnd, hm => by
    simp only [List.filterMap_cons, SItem.dropName?] at hnd
    simp only [findDrop]
    rcases List.mem_cons.mp hm with he | hm
    · cases he
    · exact findDrop_of_mem hnd hm

/-- `globals` accepts only programs with at most one `Drop` impl per name. -/
theorem globals_dropNodup {prog : SProgram} {G : Globals} (h : globals prog = some G) :
    (prog.filterMap SItem.dropName?).Nodup := by
  unfold globals at h
  simp only [bind, Option.bind] at h
  split at h
  · contradiction
  · next heq =>
    simp only [guard] at heq
    split at heq
    · next hc => exact hc.2.2
    · simp [failure] at heq

theorem elabStruct_sound {G : Globals} {prog : SProgram} {sid : Nat} {d : GStruct}
    {c : Core.StructDef} (h : elabStruct G prog sid d = some c) : ElabStruct G prog sid d c := by
  unfold elabStruct at h
  split at h
  next hf =>
    cases h
    exact .plain (findDrop_none hf)
  next b hf =>
    split at h <;> try contradiction
    next c' hb =>
    cases h
    exact .drop (findDrop_some hf) (elabB_sound _ hb)

theorem elabStruct_complete {G : Globals} {prog : SProgram} {sid : Nat} {d : GStruct}
    {c : Core.StructDef} (hnd : (prog.filterMap SItem.dropName?).Nodup)
    (h : ElabStruct G prog sid d c) : elabStruct G prog sid d = some c := by
  cases h with
  | plain hn =>
    unfold elabStruct
    cases hf : findDrop d.name prog with
    | none => rfl
    | some b => exact absurd (findDrop_some hf) (hn b)
  | drop hm hb =>
    unfold elabStruct
    rw [findDrop_of_mem hnd hm]
    simp [elabB_complete _ hb]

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
  exact ⟨⟨G, hG, hl, fun i d c hd hc => by simpa using hall i d c hd hc, elabFns_sound hf, hm,
    m, hmain, hpr.1, hpr.2⟩⟩

theorem elaborate_complete {s : SProgram} {P : Core.Program} (h : ElabProg s P) :
    elaborate s = some P := by
  obtain ⟨G, hG, hl, hstructs, hfns, hmain, m, hm, hp, hr⟩ := h.globals
  have hs : elabStructs G s 0 G.structs = some P.structs :=
    elabStructs_complete (globals_dropNodup hG) hl
      (fun j d c hd hc => by simpa using hstructs j d c hd hc)
  unfold elaborate
  simp [hG, hs, elabFns_complete hfns, hmain, hm, hp, hr]

end ElabProof

namespace Theorems

theorem elabCorrect : Statements.ElabCorrect elaborate :=
  fun _ _ => ⟨ElabProof.elaborate_sound, ElabProof.elaborate_complete⟩

end Theorems

end RustSpec
