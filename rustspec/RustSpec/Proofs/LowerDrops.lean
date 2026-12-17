import RustSpec.Impl.LowerDrops
import RustSpec.Spec.Statements
/-!
# `lowerDrops` keeps the behaviour

The proof is a simulation: we run a Core expression and its lowering side by side,
with handlers that agree (`HR`: the Drops handler gives the Core handler's result
whenever that result is not `stuck`), and show that the two runs match (`eval_sim`).
Then the handlers built with the same fuel agree (`handlers_sim`), and so do whole
programs.

## The invariant

**Normal results.** A Drops frame matches a Core environment (`FR`) when it has the
same environment, and the flag of every declared variable says whether the variable
holds a value: true when it is live, false when it was moved out. An expression that
finishes gives the same value and the same trace on both sides, from matching states
to matching states.

**Early exits.** The lowering of an expression knows two lists of variables, innermost
first: `brk`, the variables whose scopes a `break` or `continue` leaves (those between
it and its loop), and `ret`, those that a `return` leaves (all the scopes of the body).
Core ends these scopes one at a time while the exit travels outwards, through the
`M.ensure` of each scope. The lowered program instead drops their variables before it
leaves, and the scope ends that it passes on the way out only find moved variables.

So when Core leaves from environment `ρ`, we look at what Core still does on its way
out (`exitK`): end the scopes of the exit's list in order, from `ρ`, and, after a
`return` in a `Drop` impl, also drop the returned value and take `self` out of slot 0.
The match (`Rel`, `XRel`) says:
* if that ends with environment `ρ'`, the lowered program leaves in the same way, with
  the same trace, from a frame whose environment is `ρ'` except that the variables of
  the list are moved instead of absent (`XR`). After `break` and `continue`, the flags
  of all other variables still match too, because the loop goes on; after a `return`
  no flag is read any more, and none is claimed;
* if that panics or runs out of fuel, so does the lowered program, with the same trace.
  The drops happen in the same order on both sides, so a panic in the middle of the
  list is the same panic: Core stops on its way out, Drops before it leaves;
* if that gets stuck, nothing is claimed.

This is about the scope the induction hypothesis speaks of: the hypothesis for the body
of a `let x` uses the lists with `x` in front, and one step outwards (`scope_sim`) ends
`x` on both sides: Core drops it or forgets it, Drops finds it moved and makes it absent.
Then the lists without `x` describe the rest of the way out. The lists need no invariant
of their own: a repeated variable, or one that is absent when the exit starts, makes
Core's way out stuck.

Exits from operands and arguments make Core stuck (`M.noExit`), so nothing is claimed
about them.
-/
namespace RustSpec.LowerDropsProof
open RustSpec LowerDrops

set_option linter.unusedSimpArgs false

/-! ## The monad, applied to a state and a trace -/

/-- What `bind` does with the outcome of its first computation. -/
private def _root_.RustSpec.Out.andThen (o : Out σ α) (f : α → σ → Trace → Out σ β) :
    Out σ β :=
  match o with
  | .ok (a, s) tr => f a s tr
  | .exit x s tr => .exit x s tr
  | .panic tr => .panic tr
  | .timeout tr => .timeout tr
  | .stuck => .stuck

/-- Change the state of an outcome. -/
private def _root_.RustSpec.Out.mapS (g : σ → τ) : Out σ α → Out τ α
  | .ok (a, s) tr => .ok (a, g s) tr
  | .exit x s tr => .exit x (g s) tr
  | .panic tr => .panic tr
  | .timeout tr => .timeout tr
  | .stuck => .stuck

/-- What `M.ensure` does with the outcome of its computation. -/
private def _root_.RustSpec.Out.ens (o : Out σ α) (c : M σ Unit) : Out σ α :=
  match o with
  | .ok (a, s) tr => (c s tr).andThen fun _ s tr => .ok (a, s) tr
  | .exit x s tr => (c s tr).andThen fun _ s tr => .exit x s tr
  | .panic tr => .panic tr
  | .timeout tr => .timeout tr
  | .stuck => .stuck

private def _root_.RustSpec.Out.noEx : Out σ α → Out σ α
  | .exit _ _ _ => .stuck
  | r => r

private def _root_.RustSpec.Out.catchRet : Out σ Val → Out σ Val
  | .exit (.ret v) s tr => .ok (v, s) tr
  | r => r

private def _root_.RustSpec.Out.toRes : Out σ α → Res α
  | .ok (a, _) tr => .ok a tr
  | .exit _ _ _ => .stuck
  | .panic tr => .panic tr
  | .timeout tr => .timeout tr
  | .stuck => .stuck

theorem bind_app (m : M σ α) (f : α → M σ β) (s : σ) (tr : Trace) :
    (m >>= f) s tr = (m s tr).andThen (fun a s tr => f a s tr) := by
  show M.bind m f s tr = _
  unfold M.bind Out.andThen
  cases m s tr <;> rfl

section
variable {σ α β : Type} {f : α → σ → Trace → Out σ β} {s : σ} {tr : Trace}
@[simp] theorem andThen_ok : (Out.ok (a, s) tr).andThen f = f a s tr := rfl
@[simp] theorem andThen_exit : (Out.exit x s tr : Out σ α).andThen f = .exit x s tr := rfl
@[simp] theorem andThen_panic : (Out.panic tr : Out σ α).andThen f = .panic tr := rfl
@[simp] theorem andThen_timeout : (Out.timeout tr : Out σ α).andThen f = .timeout tr := rfl
@[simp] theorem andThen_stuck : (Out.stuck : Out σ α).andThen f = .stuck := rfl
end

theorem andThen_assoc (o : Out σ α) (f : α → σ → Trace → Out σ β)
    (g : β → σ → Trace → Out σ γ) :
    (o.andThen f).andThen g = o.andThen fun a s tr => (f a s tr).andThen g := by
  cases o with
  | ok p tr => obtain ⟨a, s⟩ := p; rfl
  | exit x s tr => rfl
  | panic tr => rfl
  | timeout tr => rfl
  | stuck => rfl

theorem andThen_pure (o : Out σ Unit) : (o.andThen fun _ s tr => .ok ((), s) tr) = o := by
  cases o with
  | ok p tr => obtain ⟨⟨⟩, s⟩ := p; rfl
  | exit x s tr => rfl
  | panic tr => rfl
  | timeout tr => rfl
  | stuck => rfl

section
variable {σ τ α : Type} {g : σ → τ} {s : σ} {tr : Trace}
@[simp] theorem mapS_ok : (Out.ok (a, s) tr).mapS g = .ok (a, g s) tr := rfl
@[simp] theorem mapS_exit : (Out.exit x s tr : Out σ α).mapS g = .exit x (g s) tr := rfl
@[simp] theorem mapS_panic : (Out.panic tr : Out σ α).mapS g = .panic tr := rfl
@[simp] theorem mapS_timeout : (Out.timeout tr : Out σ α).mapS g = .timeout tr := rfl
@[simp] theorem mapS_stuck : (Out.stuck : Out σ α).mapS g = .stuck := rfl
end

section
variable {σ α : Type} {c : M σ Unit} {s : σ} {tr : Trace}
@[simp] theorem ens_ok : (Out.ok (a, s) tr).ens c = (c s tr).andThen fun _ s tr => .ok (a, s) tr :=
  rfl
@[simp] theorem ens_exit : (Out.exit x s tr : Out σ α).ens c =
    (c s tr).andThen fun _ s tr => .exit x s tr := rfl
@[simp] theorem ens_panic : (Out.panic tr : Out σ α).ens c = .panic tr := rfl
@[simp] theorem ens_timeout : (Out.timeout tr : Out σ α).ens c = .timeout tr := rfl
@[simp] theorem ens_stuck : (Out.stuck : Out σ α).ens c = .stuck := rfl

@[simp] theorem noEx_ok : (Out.ok (a, s) tr).noEx = .ok (a, s) tr := rfl
@[simp] theorem noEx_exit : (Out.exit x s tr : Out σ α).noEx = .stuck := rfl
@[simp] theorem noEx_panic : (Out.panic tr : Out σ α).noEx = .panic tr := rfl
@[simp] theorem noEx_timeout : (Out.timeout tr : Out σ α).noEx = .timeout tr := rfl
@[simp] theorem noEx_stuck : (Out.stuck : Out σ α).noEx = .stuck := rfl

@[simp] theorem catchRet_ok : (Out.ok (a, s) tr).catchRet = .ok (a, s) tr := rfl
@[simp] theorem catchRet_brk : (Out.exit .brk s tr).catchRet = .exit .brk s tr := rfl
@[simp] theorem catchRet_cont : (Out.exit .cont s tr).catchRet = .exit .cont s tr := rfl
@[simp] theorem catchRet_ret : (Out.exit (.ret v) s tr).catchRet = .ok (v, s) tr := rfl
@[simp] theorem catchRet_panic : (Out.panic tr : Out σ Val).catchRet = .panic tr := rfl
@[simp] theorem catchRet_timeout : (Out.timeout tr : Out σ Val).catchRet = .timeout tr := rfl
@[simp] theorem catchRet_stuck : (Out.stuck : Out σ Val).catchRet = .stuck := rfl

@[simp] theorem toRes_ok : (Out.ok (a, s) tr).toRes = .ok a tr := rfl
@[simp] theorem toRes_exit : (Out.exit x s tr : Out σ α).toRes = .stuck := rfl
@[simp] theorem toRes_panic : (Out.panic tr : Out σ α).toRes = .panic tr := rfl
@[simp] theorem toRes_timeout : (Out.timeout tr : Out σ α).toRes = .timeout tr := rfl
@[simp] theorem toRes_stuck : (Out.stuck : Out σ α).toRes = .stuck := rfl

@[simp] theorem pure_app (a : α) : (pure a : M σ α) s tr = .ok (a, s) tr := rfl
@[simp] theorem get_app : (M.get : M σ σ) s tr = .ok (s, s) tr := rfl
@[simp] theorem put_app (s' : σ) : (M.put s' : M σ Unit) s tr = .ok ((), s') tr := rfl
@[simp] theorem stuck_app : (M.stuck : M σ α) s tr = .stuck := rfl
@[simp] theorem panic_app : (M.panic : M σ α) s tr = .panic tr := rfl
@[simp] theorem timeout_app : (M.timeout : M σ α) s tr = .timeout tr := rfl
@[simp] theorem exit_app : (M.exit x : M σ α) s tr = .exit x s tr := rfl
@[simp] theorem emit_app (e : Event) : (M.emit e : M σ Unit) s tr = .ok ((), s) (e :: tr) := rfl
end

theorem ensure_app (m : M σ α) (c : M σ Unit) (s : σ) (tr : Trace) :
    M.ensure m c s tr = (m s tr).ens c := by
  unfold M.ensure Out.ens
  cases m s tr <;> rfl

theorem noExit_app (m : M σ α) (s : σ) (tr : Trace) : M.noExit m s tr = (m s tr).noEx := by
  unfold M.noExit Out.noEx
  cases m s tr <;> rfl

theorem catchReturn_app (m : M σ Val) (s : σ) (tr : Trace) :
    M.catchReturn m s tr = (m s tr).catchRet := by
  unfold M.catchReturn Out.catchRet
  cases m s tr with
  | exit x s tr => cases x <;> rfl
  | _ => rfl

theorem runIn_app (m : M σ α) (s : σ) (tr : Trace) : M.runIn m s tr = (m s tr).toRes := by
  unfold M.runIn Out.toRes
  cases m s tr <;> rfl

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
  unfold Drops.onEnv Out.mapS
  cases m fr.env tr <;> rfl

theorem setFlag_app (x : Nat) (b : Bool) (fr : Drops.Frame) (tr : Trace) :
    Drops.setFlag x b fr tr =
      .ok ((), { fr with flags := fun y => if y = x then b else fr.flags y }) tr := rfl

theorem Env.set_app (ρ : Env) (x : Nat) (s : Slot) (y : Nat) :
    ρ.set x s y = if y = x then s else ρ y := rfl

theorem Env.set_eq (ρ : Env) (x : Nat) (s : Slot) : ρ.set x s x = s := by
  simp [Env.set_app]

theorem Env.set_ne (ρ : Env) (s : Slot) (h : y ≠ x) : ρ.set x s y = ρ y := by
  simp [Env.set_app, h]

theorem Env.set_set (ρ : Env) (x : Nat) (s s' : Slot) : (ρ.set x s).set x s' = ρ.set x s' := by
  funext y; simp only [Env.set_app]; split <;> rfl

/-! ## Ending a list of scopes -/

/-- Run `f` on each variable of the list, in order. -/
def seqAll (f : Nat → M Env Unit) : List Nat → M Env Unit
  | [] => pure ()
  | x :: xs => do f x; seqAll f xs


theorem seqAll_nil (f : Nat → M Env Unit) (ρ : Env) (tr : Trace) :
    seqAll f [] ρ tr = .ok ((), ρ) tr := rfl

theorem seqAll_cons (f : Nat → M Env Unit) (x : Nat) (xs : List Nat) (ρ : Env) (tr : Trace) :
    seqAll f (x :: xs) ρ tr = (f x ρ tr).andThen fun _ ρ tr => seqAll f xs ρ tr := by
  simp only [seqAll, bind_app]

theorem seqAll_append (f : Nat → M Env Unit) : ∀ (A B : List Nat) (ρ : Env) (tr : Trace),
    seqAll f (A ++ B) ρ tr = (seqAll f A ρ tr).andThen fun _ ρ tr => seqAll f B ρ tr
  | [], B, ρ, tr => rfl
  | x :: A, B, ρ, tr => by
      rw [List.cons_append, seqAll_cons, seqAll_cons, andThen_assoc]
      congr 1
      funext _ ρ tr
      exact seqAll_append f A B ρ tr

theorem closeArm_eq (f : Nat → M Env Unit) : ∀ bs : Core.Binds,
    Core.closeArm f bs = seqAll f (armVars bs)
  | [] => rfl
  | (i, x) :: bs => by
      funext ρ tr
      have h : armVars ((i, x) :: bs) = armVars bs ++ [x] := by simp [armVars]
      simp only [Core.closeArm, bind_app]
      rw [h, seqAll_append, closeArm_eq f bs]
      congr 1
      funext _ ρ tr
      rw [seqAll_cons]
      exact (andThen_pure _).symm

theorem Core.endParams_eq (H : Handlers) : ∀ n, Core.endParams H n = seqAll (Core.endScope H) (params n)
  | 0 => rfl
  | n + 1 => by
      show (do Core.endScope H n; Core.endParams H n) = (do Core.endScope H n; seqAll (Core.endScope H) (params n))
      rw [Core.endParams_eq H n]

theorem Drops.endParams_eq : ∀ n, Drops.endParams n = seqAll Drops.endClean (params n)
  | 0 => rfl
  | n + 1 => by
      show (do Drops.endClean n; Drops.endParams n) = (do Drops.endClean n; seqAll Drops.endClean (params n))
      rw [Drops.endParams_eq n]

theorem mem_params : ∀ n y, y ∈ params n ↔ y < n
  | 0, y => by simp [params]
  | n + 1, y => by
      simp only [params, List.mem_cons, mem_params n y]
      omega

theorem nodup_params : ∀ n, (params n).Nodup
  | 0 => List.nodup_nil
  | n + 1 => List.nodup_cons.mpr ⟨fun h => Nat.lt_irrefl n ((mem_params n n).mp h), nodup_params n⟩

theorem mem_armVars (bs : Core.Binds) (y : Nat) : y ∈ armVars bs ↔ y ∈ bs.map (·.2) := by
  simp [armVars]


/-! ## Matching frames and handlers -/

/-- A Drops frame matches a Core environment: same environment, and the flag of
every declared variable says whether it holds a value. -/
structure FR (ρ : Env) (fr : Drops.Frame) : Prop where
  env : fr.env = ρ
  live : ∀ x v, ρ x = .live v → fr.flags x = true
  moved : ∀ x, ρ x = .moved → fr.flags x = false

/-- The frame Drops leaves with, against the environment Core reaches after ending
the scopes of `L` on its way out: the same, except that the variables of `L` are moved
instead of absent. If `strong`, the flags of the other variables still match. -/
structure XR (strong : Bool) (L : List Nat) (ρ : Env) (fr : Drops.Frame) : Prop where
  nodup : L.Nodup
  inL : ∀ y, y ∈ L → ρ y = .absent ∧ fr.env y = .moved
  outL : ∀ y, y ∉ L → fr.env y = ρ y
  live : strong = true → ∀ y v, y ∉ L → ρ y = .live v → fr.flags y = true
  moved : strong = true → ∀ y, y ∉ L → ρ y = .moved → fr.flags y = false

theorem XR.toFR (h : XR true [] ρ fr) : FR ρ fr :=
  ⟨funext fun y => h.outL y (List.not_mem_nil),
   fun y v hy => h.live rfl y v List.not_mem_nil hy,
   fun y hy => h.moved rfl y List.not_mem_nil hy⟩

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

/-- The Drops handlers do what the Core handlers do, whenever those are not
stuck, and let loops go around as often. -/
structure HR (HC HD : Handlers) : Prop where
  call : ∀ f vs tr, HC.call f vs tr ≠ .stuck → HD.call f vs tr = HC.call f vs tr
  drop : ∀ v tr, HC.drop v tr ≠ .stuck → HD.drop v tr = HC.drop v tr
  rounds : HD.rounds = HC.rounds

/-! ## The way out of an exit -/

/-- The variables whose scopes an exit leaves. -/
def exitList (brk ret : List Nat) : Exit → List Nat
  | .ret _ => ret
  | _ => brk

/-- After `break` and `continue` the loop goes on, so the flags matter. -/
def strongExit : Exit → Bool
  | .ret _ => false
  | _ => true

/-- What Core does after the scopes, in a function body: nothing. In a `Drop` impl, a
`return` then drops the returned value and takes `self` out (`Core.runDropImpl`). -/
def exitPost (H : Handlers) (self : Bool) : Exit → M Env Exit
  | .ret v => if self then do M.lift (H.drop v); let w ← Core.takeSlot 0; pure (.ret w)
              else pure (.ret v)
  | x => pure x

/-- What Core still does on its way out of an exit. -/
def exitK (H : Handlers) (self : Bool) (brk ret : List Nat) (x : Exit) : M Env Exit := do
  seqAll (Core.endScope H) (exitList brk ret x)
  exitPost H self x

theorem exitK_app (H : Handlers) (self : Bool) (brk ret : List Nat) (x : Exit) (ρ : Env)
    (tr : Trace) : exitK H self brk ret x ρ tr =
      (seqAll (Core.endScope H) (exitList brk ret x) ρ tr).andThen fun _ ρ tr => exitPost H self x ρ tr := by
  simp only [exitK, bind_app]

theorem exitList_append (A brk ret : List Nat) (x : Exit) :
    exitList (A ++ brk) (A ++ ret) x = A ++ exitList brk ret x := by
  cases x <;> rfl

theorem exitK_append (H : Handlers) (self : Bool) (A brk ret : List Nat) (x : Exit) (ρ : Env)
    (tr : Trace) : exitK H self (A ++ brk) (A ++ ret) x ρ tr =
      (seqAll (Core.endScope H) A ρ tr).andThen fun _ ρ tr => exitK H self brk ret x ρ tr := by
  rw [exitK_app, exitList_append, seqAll_append, andThen_assoc]
  rfl

/-- Outcomes of a Core exit's way out, against a Drops outcome. -/
def XRel (strong : Bool) (L : List Nat) : Out Env Exit → Out Drops.Frame β → Prop
  | .ok (x, ρ) tr, o => ∃ fr, o = .exit x fr tr ∧ XR strong L ρ fr
  | .panic tr, o => o = .panic tr
  | .timeout tr, o => o = .timeout tr
  | _, _ => True

/-- A Core outcome against a Drops outcome. If Core is stuck, nothing is claimed. -/
def Rel (H : Handlers) (self : Bool) (brk ret : List Nat) (V : α → β → Prop) :
    Out Env α → Out Drops.Frame β → Prop
  | .ok (a, ρ) tr, o => ∃ b fr, o = .ok (b, fr) tr ∧ V a b ∧ FR ρ fr
  | .exit x ρ tr, o => XRel (strongExit x) (exitList brk ret x) (exitK H self brk ret x ρ tr) o
  | .panic tr, o => o = .panic tr
  | .timeout tr, o => o = .timeout tr
  | .stuck, _ => True

section
variable {H : Handlers} {self : Bool} {brk ret : List Nat}

theorem Rel.ok {V : α → β → Prop} (hv : V a b) (hr : FR ρ fr) :
    Rel H self brk ret V (.ok (a, ρ) tr) (.ok (b, fr) tr) := ⟨b, fr, rfl, hv, hr⟩

theorem XRel.andThen {K : Out Env Exit} {o : Out Drops.Frame β}
    {g : β → Drops.Frame → Trace → Out Drops.Frame δ} (h : XRel s L K o) :
    XRel s L K (o.andThen g) := by
  match K, h with
  | .ok (x, ρ) tr, ⟨fr, h1, h2⟩ => subst h1; exact ⟨fr, rfl, h2⟩
  | .panic tr, h => simp only [XRel] at h; subst h; rfl
  | .timeout tr, h => simp only [XRel] at h; subst h; rfl
  | .exit _ _ _, _ => trivial
  | .stuck, _ => trivial

theorem Rel.andThen {oC : Out Env α} {oD : Out Drops.Frame β}
    {f : α → Env → Trace → Out Env γ} {g : β → Drops.Frame → Trace → Out Drops.Frame δ}
    {V : α → β → Prop} {W : γ → δ → Prop}
    (h : Rel H self brk ret V oC oD)
    (hf : ∀ a b ρ fr tr, V a b → FR ρ fr → Rel H self brk ret W (f a ρ tr) (g b fr tr)) :
    Rel H self brk ret W (oC.andThen f) (oD.andThen g) := by
  match oC, h with
  | .ok (a, ρ) tr, ⟨b, fr, h1, hv, hr⟩ => subst h1; exact hf a b ρ fr tr hv hr
  | .exit x ρ tr, h => exact XRel.andThen h
  | .panic tr, h => simp only [Rel] at h; subst h; rfl
  | .timeout tr, h => simp only [Rel] at h; subst h; rfl
  | .stuck, _ => trivial

theorem Rel.noEx {V : α → β → Prop} {oC : Out Env α} {oD : Out Drops.Frame β}
    (h : Rel H self brk ret V oC oD) (brk' ret' : List Nat) :
    Rel H self brk' ret' V oC.noEx oD.noEx := by
  match oC, h with
  | .ok (a, ρ) tr, ⟨b, fr, h1, hv, hr⟩ => subst h1; exact ⟨b, fr, rfl, hv, hr⟩
  | .exit x ρ tr, _ => trivial
  | .panic tr, h => simp only [Rel] at h; subst h; rfl
  | .timeout tr, h => simp only [Rel] at h; subst h; rfl
  | .stuck, _ => trivial

/-- Core's `coerce`: stuck if its operand finishes. -/
theorem Rel.coerce {oC : Out Env Val} {oD : Out Drops.Frame Val}
    (h : Rel H self brk ret Eq oC oD) :
    Rel H self brk ret Eq (oC.andThen fun _ _ _ => .stuck) oD := by
  match oC, h with
  | .ok (a, ρ) tr, _ => trivial
  | .exit x ρ tr, h => exact h
  | .panic tr, h => exact h
  | .timeout tr, h => exact h
  | .stuck, _ => trivial

theorem Rel.lift {f g : Trace → Res α} (h : f tr ≠ .stuck → g tr = f tr) (hr : FR ρ fr) :
    Rel H self brk ret Eq ((M.lift f : M Env α) ρ tr) ((M.lift g : M Drops.Frame α) fr tr) := by
  rw [lift_app, lift_app]
  cases hf : f tr with
  | ok a tr' => rw [h (by simp [hf]), hf]; exact Rel.ok rfl hr
  | panic tr' => rw [h (by simp [hf]), hf]; rfl
  | timeout tr' => rw [h (by simp [hf]), hf]; rfl
  | stuck => trivial

/-- A computation that does not use the state gives the same result whatever the
state is. -/
def Uniform (m : (σ : Type) → M σ α) : Prop :=
  ∃ f : Trace → Res α, ∀ (σ : Type) (s : σ) tr, m σ s tr = M.lift f s tr

theorem Rel.uniform {m : (σ : Type) → M σ α} (hm : Uniform m) (hr : FR ρ fr) :
    Rel H self brk ret Eq (m Env ρ tr) (m Drops.Frame fr tr) := by
  obtain ⟨f, hf⟩ := hm
  rw [hf, hf]
  exact Rel.lift (fun _ => rfl) hr
end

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

theorem uniform_expectUnit (v : Val) : Uniform (fun σ => (expectUnit v : M σ Unit)) := by
  unfold expectUnit
  split
  · exact uniform_pure _
  · exact uniform_stuck

theorem uniform_unbox (v : Val) : Uniform (fun σ => (unbox v : M σ Val)) := by
  unfold unbox
  split
  · exact uniform_pure _
  · exact uniform_stuck

@[simp] theorem expectUnit_unit (s : σ) (tr : Trace) :
    (expectUnit .unit : M σ Unit) s tr = .ok ((), s) tr := rfl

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
  | .deref :: _, .struct _ _, _, _, h | .deref :: _, .hole, _, _, h
  | .field _ :: _, .enum _ _ _, _, _, h | .deref :: _, .enum _ _ _, _, _, h => by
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
  | .deref :: _, .struct _ _, _, _, h | .deref :: _, .hole, _, _, h
  | .field _ :: _, .enum _ _ _, _, _, h | .deref :: _, .enum _ _ _, _, _, h => by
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
  | .deref :: _, .struct _ _, _, _, _, h | .deref :: _, .hole, _, _, _, h
  | .field _ :: _, .enum _ _ _, _, _, _, h | .deref :: _, .enum _ _ _, _, _, _, h => by
      simp [Val.write] at h


/-! ## Ending scopes -/

theorem seqAll_ne_exit {f : Nat → M Env Unit}
    (hf : ∀ x ρ tr y ρ' tr', f x ρ tr ≠ .exit y ρ' tr') :
    ∀ (L : List Nat) (ρ : Env) (tr : Trace) y ρ' tr', seqAll f L ρ tr ≠ .exit y ρ' tr'
  | [], ρ, tr, y, ρ', tr' => by simp [seqAll_nil]
  | x :: L, ρ, tr, y, ρ', tr' => by
      rw [seqAll_cons]
      have := hf x ρ tr
      generalize f x ρ tr = o at this
      match o, this with
      | .ok ((), ρ1) tr1, _ => exact seqAll_ne_exit hf L ρ1 tr1 y ρ' tr'
      | .exit y' ρ1 tr1, h => exact absurd rfl (h y' ρ1 tr1)
      | .panic _, _ => simp
      | .timeout _, _ => simp
      | .stuck, _ => simp

theorem lift_ne_exit (f : Trace → Res α) (s : σ) (tr : Trace) (y ρ' tr') :
    (M.lift f : M σ α) s tr ≠ .exit y ρ' tr' := by
  rw [lift_app]; split <;> simp

theorem endScope_ne_exit (H : Handlers) (x : Nat) (ρ : Env) (tr : Trace) (y ρ' tr') :
    Core.endScope H x ρ tr ≠ .exit y ρ' tr' := by
  simp only [Core.endScope, bind_app, get_app, andThen_ok]
  cases ρ x with
  | live v => simp only [bind_app, put_app, andThen_ok]; exact lift_ne_exit _ _ _ _ _ _
  | moved => simp
  | absent => simp

theorem endClean_ne_exit (x : Nat) (ρ : Env) (tr : Trace) (y ρ' tr') :
    Drops.endClean x ρ tr ≠ .exit y ρ' tr' := by
  simp only [Drops.endClean, bind_app, get_app, andThen_ok]
  cases ρ x with
  | live v => by_cases hv : v.needsDrop = true <;> simp [hv]
  | moved => simp
  | absent => simp

theorem endScopes_ne_exit (H : Handlers) :
    ∀ (L : List Nat) (ρ : Env) (tr : Trace) y ρ' tr',
      seqAll (Core.endScope H) L ρ tr ≠ .exit y ρ' tr' :=
  seqAll_ne_exit (endScope_ne_exit H)

theorem endCleans_ne_exit :
    ∀ (L : List Nat) (ρ : Env) (tr : Trace) y ρ' tr',
      seqAll Drops.endClean L ρ tr ≠ .exit y ρ' tr' :=
  seqAll_ne_exit endClean_ne_exit

/-- Drops ends scopes whose variables are all moved. -/
theorem endCleans_ok : ∀ (A : List Nat) (σ : Env) (tr : Trace), A.Nodup →
    (∀ y, y ∈ A → σ y = .moved) →
    ∃ σ', seqAll Drops.endClean A σ tr = .ok ((), σ') tr ∧
      ∀ y, σ' y = if y ∈ A then .absent else σ y
  | [], σ, tr, _, _ => ⟨σ, rfl, fun y => by simp⟩
  | x :: A, σ, tr, hn, hm => by
      obtain ⟨hx, hn'⟩ := List.nodup_cons.mp hn
      have hxm : σ x = .moved := hm x (by simp)
      obtain ⟨σ', h1, h2⟩ := endCleans_ok A (σ.set x .absent) tr hn' (fun y hy => by
        rw [Env.set_ne _ _ (show y ≠ x from fun h => hx (h ▸ hy))]; exact hm y (by simp [hy]))
      refine ⟨σ', ?_, fun y => ?_⟩
      · rw [seqAll_cons]
        simp only [Drops.endClean, bind_app, get_app, andThen_ok, hxm, put_app]
        exact h1
      · rw [h2 y, Env.set_app]
        by_cases hy : y ∈ A <;> by_cases hyx : y = x <;> simp_all

/-! ## Dropping the variables of a list before an exit -/

/-- Core ending the scopes of `L`, from `ρ`, against Drops running `dropVars L`, from
`fr`. -/
def DV (L : List Nat) (ρ : Env) (fr : Drops.Frame) : Out Env Unit → Out Drops.Frame Val → Prop
  | .ok (_, ρ') tr, o => ∃ fr', o = .ok (.unit, fr') tr ∧ fr'.flags = fr.flags ∧ L.Nodup ∧
      (∀ y, y ∈ L → ρ y ≠ .absent ∧ ρ' y = .absent ∧ fr'.env y = .moved) ∧
      (∀ y, y ∉ L → ρ' y = ρ y ∧ fr'.env y = fr.env y)
  | .exit _ _ _, _ => False
  | .panic tr, o => o = .panic tr
  | .timeout tr, o => o = .timeout tr
  | .stuck, _ => True

theorem DV.cons {ρ : Env} {fr fr1 : Drops.Frame} {oC : Out Env Unit}
    {oD : Out Drops.Frame Val} (hx : ρ x ≠ .absent) (hfl : fr1.flags = fr.flags)
    (hfx : fr1.env x = .moved) (hfy : ∀ y, y ≠ x → fr1.env y = fr.env y)
    (h : DV L (ρ.set x .absent) fr1 oC oD) : DV (x :: L) ρ fr oC oD := by
  match oC, h with
  | .ok ((), ρ') tr, ⟨fr', h1, h2, h3, h4, h5⟩ =>
    have hxL : x ∉ L := fun hm => (h4 x hm).1 (by simp [Env.set_app])
    refine ⟨fr', h1, h2.trans hfl, List.nodup_cons.mpr ⟨hxL, h3⟩, fun y hy => ?_,
      fun y hy => ?_⟩
    · rcases List.mem_cons.mp hy with rfl | hy
      · refine ⟨hx, ?_, ?_⟩
        · rw [(h5 y hxL).1]; simp [Env.set_app]
        · rw [(h5 y hxL).2, hfx]
      · have hyx : y ≠ x := fun e => hxL (e ▸ hy)
        obtain ⟨a, b, c⟩ := h4 y hy
        refine ⟨?_, b, c⟩
        rw [Env.set_ne _ _ hyx] at a; exact a
    · have hyx : y ≠ x := fun e => hy (e ▸ List.mem_cons_self ..)
      have hyL : y ∉ L := fun h => hy (List.mem_cons_of_mem _ h)
      obtain ⟨a, b⟩ := h5 y hyL
      refine ⟨?_, b.trans (hfy y hyx)⟩
      rw [a, Env.set_ne _ _ hyx]
  | .exit _ _ _, h => exact h.elim
  | .panic tr, h => exact h
  | .timeout tr, h => exact h
  | .stuck, _ => trivial

variable {HC HD : Handlers}

theorem dropVars_sim (hH : HR HC HD) : ∀ (L : List Nat) (ρ : Env) (fr : Drops.Frame) (tr : Trace),
    (∀ y, (fr.env y = ρ y ∧ (∀ v, ρ y = .live v → fr.flags y = true) ∧
        (ρ y = .moved → fr.flags y = false)) ∨ (ρ y = .absent ∧ fr.env y = .moved)) →
    DV L ρ fr (seqAll (Core.endScope HC) L ρ tr) (Drops.eval HD (dropVars L) fr tr)
  | [], ρ, fr, tr, _ =>
      ⟨fr, rfl, rfl, List.nodup_nil, fun y h => absurd h List.not_mem_nil, fun _ _ => ⟨rfl, rfl⟩⟩
  | x :: L, ρ, fr, tr, hI => by
      have hI' : ∀ y, y ≠ x → ((fr.env y = (ρ.set x .absent) y ∧
          (∀ v, (ρ.set x .absent) y = .live v → fr.flags y = true) ∧
          ((ρ.set x .absent) y = .moved → fr.flags y = false)) ∨
          ((ρ.set x .absent) y = .absent ∧ fr.env y = .moved)) := fun y hyx => by
        rw [Env.set_ne _ _ hyx]; exact hI y
      rw [seqAll_cons]
      simp only [dropVars, dropIfLive, Drops.eval, Core.endScope, bind_app, get_app,
        andThen_ok]
      cases hρ : ρ x with
      | absent => exact trivial
      | moved =>
        have hfe : fr.env x = .moved ∧ fr.flags x = false := by
          rcases hI x with ⟨a, _, c⟩ | ⟨a, _⟩
          · rw [hρ] at a c; exact ⟨a, c rfl⟩
          · rw [hρ] at a; cases a
        simp only [hfe.2, put_app, andThen_ok, pure_app, expectUnit_unit, Bool.false_eq_true,
          ite_false]
        refine DV.cons (by simp [hρ]) rfl hfe.1 (fun _ _ => rfl) (dropVars_sim hH L _ fr tr ?_)
        intro y
        by_cases hyx : y = x
        · subst hyx; right; simp [Env.set_app, hfe.1]
        · exact hI' y hyx
      | live v =>
        have hfe : fr.env x = .live v ∧ fr.flags x = true := by
          rcases hI x with ⟨a, b, _⟩ | ⟨a, _⟩
          · rw [hρ] at a b; exact ⟨a, b v rfl⟩
          · rw [hρ] at a; cases a
        simp only [hfe.2, hfe.1, put_app, andThen_ok, pure_app, ite_true, onEnv_app,
          Drops.dropAt, bind_app, get_app, mapS_lift, andThen_assoc]
        cases hd : HC.drop v tr with
        | ok u tr1 =>
          rw [lift_app, lift_app, hH.drop v tr (by simp [hd]), hd]
          simp only [andThen_ok, pure_app, mapS_ok, expectUnit_unit]
          refine DV.cons (fr1 := { fr with env := fr.env.set x .moved }) (by simp [hρ]) rfl
            (Env.set_eq _ _ _) (fun y hy => Env.set_ne _ _ hy) (dropVars_sim hH L _ _ tr1 ?_)
          intro y
          by_cases hyx : y = x
          · subst hyx; right; simp [Env.set_app]
          · simp only [Env.set_ne _ _ hyx]
            have := hI' y hyx
            simp only [Env.set_ne _ _ hyx] at this
            exact this
        | panic tr1 =>
          rw [lift_app, lift_app, hH.drop v tr (by simp [hd]), hd]; rfl
        | timeout tr1 =>
          rw [lift_app, lift_app, hH.drop v tr (by simp [hd]), hd]; rfl
        | stuck => rw [lift_app, hd]; trivial


/-! ## One scope outwards -/

/-- The end of a scope whose variables are `A`: Core ends them, as the scope's `ensure`
does, both after a normal result and on the way out of an exit. The lowered body drops
them after a normal result (`after b d`, where `d` does `dropVars A`), and the scope's
`ensure` then finds them moved. -/
theorem scope_sim (hH : HR HC HD) (A : List Nat) {self : Bool} {brk ret : List Nat}
    {oC : Out Env Val} {b d : Drops.Expr} {fr : Drops.Frame} {tr : Trace}
    (hd : ∀ fr tr, Drops.eval HD d fr tr = Drops.eval HD (dropVars A) fr tr)
    (h : Rel HC self (A ++ brk) (A ++ ret) Eq oC (Drops.eval HD b fr tr)) :
    Rel HC self brk ret Eq (oC.ens (seqAll (Core.endScope HC) A))
      ((Drops.eval HD (.after b d) fr tr).ens (Drops.onEnv (seqAll Drops.endClean A))) := by
  have hafter : Drops.eval HD (.after b d) fr tr = (Drops.eval HD b fr tr).andThen fun v fr tr =>
      (Drops.eval HD (dropVars A) fr tr).noEx.andThen fun u fr tr =>
        (expectUnit u fr tr).andThen fun _ fr tr => .ok (v, fr) tr := by
    simp only [Drops.eval, bind_app, noExit_app, hd, pure_app]
  rw [hafter]
  generalize Drops.eval HD b fr tr = oD at h
  match oC, h with
  | .ok (v, ρ2) tr2, ⟨v', fr2, h1, hv, hfr⟩ =>
    subst h1; subst hv
    simp only [andThen_ok, ens_ok]
    have hdv := dropVars_sim hH A ρ2 fr2 tr2
      (fun y => Or.inl ⟨by rw [hfr.env], hfr.live y, hfr.moved y⟩)
    generalize seqAll (Core.endScope HC) A ρ2 tr2 = oS at hdv ⊢
    generalize Drops.eval HD (dropVars A) fr2 tr2 = oV at hdv ⊢
    match oS, hdv with
    | .ok ((), ρ3) tr3, ⟨fr3, h1, hfl, hnd, hin, hout⟩ =>
      subst h1
      obtain ⟨σ, hσ, hσy⟩ := endCleans_ok A fr3.env tr3 hnd (fun y hy => (hin y hy).2.2)
      simp only [noEx_ok, andThen_ok, expectUnit_unit, ens_ok, onEnv_app, hσ, mapS_ok]
      refine Rel.ok rfl ⟨funext fun y => ?_, fun y w hy => ?_, fun y hy => ?_⟩
      · show σ y = ρ3 y
        rw [hσy y]
        split
        · exact ((hin y ‹_›).2.1).symm
        · rw [(hout y ‹_›).2, (hout y ‹_›).1, hfr.env]
      · show fr3.flags y = true
        rw [hfl]
        by_cases hy' : y ∈ A
        · rw [(hin y hy').2.1] at hy; cases hy
        · rw [(hout y hy').1] at hy; exact hfr.live y w hy
      · show fr3.flags y = false
        rw [hfl]
        by_cases hy' : y ∈ A
        · rw [(hin y hy').2.1] at hy; cases hy
        · rw [(hout y hy').1] at hy; exact hfr.moved y hy
    | .exit _ _ _, h => exact h.elim
    | .panic tr3, h => simp only [DV] at h; subst h; rfl
    | .timeout tr3, h => simp only [DV] at h; subst h; rfl
    | .stuck, _ => trivial
  | .exit x ρ2 tr2, h =>
    simp only [Rel] at h
    rw [exitList_append, exitK_append] at h
    simp only [andThen_exit, ens_exit]
    have hne := endScopes_ne_exit HC A ρ2 tr2
    generalize seqAll (Core.endScope HC) A ρ2 tr2 = oS at h hne ⊢
    match oS, h with
    | .ok ((), ρ3) tr3, h =>
      simp only [andThen_ok] at h ⊢
      show XRel (strongExit x) (exitList brk ret x) (exitK HC self brk ret x ρ3 tr3) _
      generalize exitK HC self brk ret x ρ3 tr3 = oK at h ⊢
      match oK, h with
      | .ok (x', ρ') tr', ⟨fr', h1, hxr⟩ =>
        subst h1
        simp only [andThen_exit, ens_exit, onEnv_app]
        obtain ⟨hnA, hnL, hdisj⟩ := List.nodup_append.mp hxr.nodup
        obtain ⟨σ, hσ, hσy⟩ := endCleans_ok A fr'.env tr' hnA
          (fun y hy => (hxr.inL y (List.mem_append_left _ hy)).2)
        rw [hσ]
        simp only [mapS_ok, andThen_ok]
        refine ⟨_, rfl, hnL, fun y hy => ?_, fun y hy => ?_, fun hs y w hy hl => ?_,
          fun hs y hy hm => ?_⟩
        · have hyA : y ∉ A := fun hA => hdisj y hA y hy rfl
          refine ⟨(hxr.inL y (List.mem_append_right _ hy)).1, ?_⟩
          show σ y = .moved
          rw [hσy y]; simp only [hyA, ↓reduceIte]
          exact (hxr.inL y (List.mem_append_right _ hy)).2
        · show σ y = ρ' y
          rw [hσy y]
          split
          · exact ((hxr.inL y (List.mem_append_left _ ‹_›)).1).symm
          · exact hxr.outL y (fun hm => (List.mem_append.mp hm).elim ‹_› hy)
        · show fr'.flags y = true
          by_cases hyA : y ∈ A
          · rw [(hxr.inL y (List.mem_append_left _ hyA)).1] at hl; cases hl
          · exact hxr.live hs y w (fun hm => (List.mem_append.mp hm).elim hyA hy) hl
        · show fr'.flags y = false
          by_cases hyA : y ∈ A
          · rw [(hxr.inL y (List.mem_append_left _ hyA)).1] at hm; cases hm
          · exact hxr.moved hs y (fun hm => (List.mem_append.mp hm).elim hyA hy) hm
      | .panic tr', h => simp only [XRel] at h; subst h; rfl
      | .timeout tr', h => simp only [XRel] at h; subst h; rfl
      | .exit _ _ _, _ => trivial
      | .stuck, _ => trivial
    | .exit _ _ _, _ => exact absurd rfl (hne _ _ _)
    | .panic tr3, h => simp only [andThen_panic, XRel] at h ⊢; subst h; rfl
    | .timeout tr3, h => simp only [andThen_timeout, XRel] at h ⊢; subst h; rfl
    | .stuck, _ => trivial
  | .panic tr2, h => simp only [Rel] at h; subst h; rfl
  | .timeout tr2, h => simp only [Rel] at h; subst h; rfl
  | .stuck, _ => trivial

/-! ## Loops -/

theorem exitK_ret_ok {H : Handlers} (h : exitK H self brk ret (.ret v) ρ tr = .ok (x', ρ') tr') :
    ∃ w, x' = .ret w := by
  rw [exitK_app] at h
  generalize seqAll (Core.endScope H) _ ρ tr = o at h
  match o, h with
  | .ok ((), ρ1) tr1, h =>
    simp only [andThen_ok, exitPost] at h
    cases self with
    | false => simp only [Bool.false_eq_true, ite_false, pure_app, Out.ok.injEq, Prod.mk.injEq] at h
               exact ⟨v, h.1.1.symm⟩
    | true =>
      simp only [ite_true, bind_app, lift_app, Core.takeSlot, get_app, andThen_ok] at h
      cases hd : H.drop v tr1 with
      | ok u tr2 =>
        simp only [hd, andThen_ok] at h
        cases h0 : ρ1 0 with
        | live w =>
          simp only [h0, bind_app, put_app, andThen_ok, pure_app, Out.ok.injEq, Prod.mk.injEq] at h
          exact ⟨_, h.1.1.symm⟩
        | moved => simp [h0] at h
        | absent => simp [h0] at h
      | panic _ => simp [hd] at h
      | timeout _ => simp [hd] at h
      | stuck => simp [hd] at h
  | .exit _ _ _, h => simp at h
  | .panic _, h => simp at h
  | .timeout _, h => simp at h
  | .stuck, h => simp at h

theorem rounds_sim {self : Bool} {brk ret : List Nat} {bC : M Env Unit} {bD : M Drops.Frame Unit}
    (hb : ∀ ρ fr tr, FR ρ fr → Rel HC self [] ret (fun _ _ => True) (bC ρ tr) (bD fr tr)) :
    ∀ n ρ fr tr, FR ρ fr →
      Rel HC self brk ret (fun _ _ => True) (M.rounds bC n ρ tr) (M.rounds bD n fr tr)
  | 0, ρ, fr, tr, _ => rfl
  | n + 1, ρ, fr, tr, h => by
      have h1 := hb ρ fr tr h
      simp only [M.rounds]
      generalize bC ρ tr = oC at h1 ⊢
      generalize bD fr tr = oD at h1 ⊢
      match oC, h1 with
      | .ok ((), ρ') tr', ⟨_, fr', h2, _, hfr⟩ =>
        subst h2; exact rounds_sim hb n ρ' fr' tr' hfr
      | .exit .brk ρ' tr', h2 =>
        obtain ⟨fr', h3, hxr⟩ := h2
        subst h3; exact Rel.ok trivial hxr.toFR
      | .exit .cont ρ' tr', h2 =>
        obtain ⟨fr', h3, hxr⟩ := h2
        subst h3; exact rounds_sim hb n ρ' fr' tr' hxr.toFR
      | .exit (.ret v) ρ' tr', h2 =>
        show XRel false ret (exitK HC self brk ret (.ret v) ρ' tr') _
        have hk : ∀ {x' ρ'' tr''}, exitK HC self brk ret (.ret v) ρ' tr' = .ok (x', ρ'') tr'' →
            ∃ w, x' = .ret w := fun h => exitK_ret_ok h
        change XRel false ret (exitK HC self brk ret (.ret v) ρ' tr') oD at h2
        generalize exitK HC self brk ret (.ret v) ρ' tr' = oK at h2 hk ⊢
        match oK, h2 with
        | .ok (x', ρ'') tr'', ⟨fr', h3, hxr⟩ =>
          subst h3
          obtain ⟨w, rfl⟩ := hk rfl
          exact ⟨fr', rfl, hxr⟩
        | .panic _, h3 => simp only [XRel] at h3; subst h3; rfl
        | .timeout _, h3 => simp only [XRel] at h3; subst h3; rfl
        | .exit _ _ _, _ => trivial
        | .stuck, _ => trivial
      | .panic tr', h2 => simp only [Rel] at h2; subst h2; rfl
      | .timeout tr', h2 => simp only [Rel] at h2; subst h2; rfl
      | .stuck, _ => trivial

end RustSpec.LowerDropsProof
