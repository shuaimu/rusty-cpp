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

The induction hypothesis speaks of the innermost scope: for the body of a `let x` it
uses the lists with `x` in front. One step outwards (`scope_sim`) ends `x` on both sides:
Core drops it or forgets it, Drops finds it moved and makes it absent. Then the lists
without `x` describe the rest of the way out. Nothing about the lists is carried along
while evaluating: when Core's way out succeeds, its list has no repeated variable (the
second end of a variable finds it absent and gets stuck), and `XR` records that, because
the Drops side needs it to peel the variables off one at a time.

Exits from operands and arguments make Core stuck (`M.noExit`), so nothing is claimed
about them.

**Function bodies.** A function body is lowered with both lists equal to its parameters,
its outermost scopes. `scope_sim` for those scopes leads to the empty lists, where a
`return` is caught in the same way on both sides (`top_sim`). A `Drop` impl starts
with empty lists, and its lowered `return` itself drops the value and moves `self` out,
as Core does after catching it (`runDropImpl_sim`).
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

theorem Rel.mono {V W : α → β → Prop} {oC : Out Env α} {oD : Out Drops.Frame β}
    (h : Rel H self brk ret V oC oD) (hVW : ∀ a b, V a b → W a b) :
    Rel H self brk ret W oC oD := by
  match oC, h with
  | .ok (a, ρ) tr, ⟨b, fr, h1, hv, hr⟩ => exact ⟨b, fr, h1, hVW a b hv, hr⟩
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


/-! ## Small facts used by the evaluation lemma -/

theorem seqAll_single (f : Nat → M Env Unit) (x : Nat) : seqAll f [x] = f x := by
  funext ρ tr
  rw [seqAll_cons]
  exact andThen_pure _

/-- `dropIfLive x` gives `()` whenever it finishes, so it is `dropVars [x]`. -/
theorem eval_dropIfLive (H : Handlers) (x : Nat) (fr : Drops.Frame) (tr : Trace) :
    Drops.eval H (dropIfLive x) fr tr = Drops.eval H (dropVars [x]) fr tr := by
  simp only [dropVars, dropIfLive, Drops.eval, bind_app, get_app, andThen_ok, pure_app,
    andThen_assoc]
  cases hf : fr.flags x
  · simp
  · simp only [ite_true, andThen_assoc, bind_app, pure_app, andThen_ok]
    generalize Drops.onEnv (Drops.dropAt H ⟨x, []⟩) fr tr = o
    match o with
    | .ok ((), s) tr => simp
    | .exit _ _ _ => simp
    | .panic _ => simp
    | .timeout _ => simp
    | .stuck => simp

theorem eval_setFlags (H : Handlers) : ∀ (xs : List Nat) (e : Drops.Expr) (fr : Drops.Frame)
    (tr : Trace), Drops.eval H (setFlags xs e) fr tr =
      Drops.eval H e { fr with flags := fun y => if y ∈ xs then true else fr.flags y } tr
  | [], e, fr, tr => by simp [setFlags]
  | x :: xs, e, fr, tr => by
      simp only [setFlags, Drops.eval, bind_app, setFlag_app, pure_app, andThen_ok,
        expectUnit_unit]
      rw [eval_setFlags H xs e]
      congr 2
      funext y
      by_cases h1 : y ∈ xs <;> by_cases h2 : y = x <;> simp [h1, h2]

theorem variantAt_cases (p : Place) (ρ : Env) (tr : Trace) :
    Core.variantAt p ρ tr = .stuck ∨ ∃ k fs, Core.variantAt p ρ tr = .ok ((k, fs), ρ) tr := by
  simp only [Core.variantAt, bind_app, get_app, andThen_ok]
  cases h1 : ρ p.slot with
  | live v =>
    dsimp only
    cases h2 : v.read p.path with
    | some w =>
      cases w with
      | enum _ k fs => right; exact ⟨k, fs, rfl⟩
      | _ => left; rfl
    | none => left; rfl
  | moved => left; rfl
  | absent => left; rfl

theorem bindFields_cases (moves : Bool) (fs : List Val) : ∀ (bs : Core.Binds) (ρ : Env)
    (tr : Trace), Core.bindFields Core.declare moves fs bs ρ tr = .stuck ∨
    ∃ ρ1, Core.bindFields Core.declare moves fs bs ρ tr = .ok ((), ρ1) tr ∧
      (∀ y, y ∈ bs.map (·.2) → ρ y = .absent ∧ ∃ v, ρ1 y = .live v) ∧
      (∀ y, y ∉ bs.map (·.2) → ρ1 y = ρ y)
  | [], ρ, tr => Or.inr ⟨ρ, rfl, by simp, fun _ _ => rfl⟩
  | (i, x) :: bs, ρ, tr => by
      simp only [Core.bindFields]
      cases hi : fs[i]? with
      | none => left; rfl
      | some v =>
        simp only
        split
        · simp only [Core.declare, bind_app, get_app, andThen_ok]
          cases hx : ρ x with
          | absent =>
            simp only [put_app, andThen_ok]
            rcases bindFields_cases moves fs bs (ρ.set x (.live v)) tr with h | ⟨ρ1, h1, h2, h3⟩
            · left; exact h
            · right
              have hxbs : x ∉ bs.map (·.2) := fun hm => by
                have := (h2 x hm).1; rw [Env.set_eq] at this; cases this
              refine ⟨ρ1, h1, fun y hy => ?_, fun y hy => ?_⟩
              · simp only [List.map_cons, List.mem_cons] at hy
                rcases hy with rfl | hy
                · exact ⟨hx, v, by rw [h3 _ hxbs, Env.set_eq]⟩
                · have hyx : y ≠ x := fun e => hxbs (e ▸ hy)
                  obtain ⟨a, b⟩ := h2 y hy
                  rw [Env.set_ne _ _ hyx] at a
                  exact ⟨a, b⟩
              · simp only [List.map_cons, List.mem_cons, not_or] at hy
                rw [h3 y hy.2, Env.set_ne _ _ hy.1]
          | live _ => left; rfl
          | moved => left; rfl
        · left; rfl

theorem openArm_cases (p : Place) (fs : List Val) (moves : Bool) (bs : Core.Binds) (ρ : Env)
    (tr : Trace) : Core.openArm Core.declare p fs moves bs ρ tr = .stuck ∨
    ∃ ρ1, Core.openArm Core.declare p fs moves bs ρ tr = .ok ((), ρ1) tr ∧
      (∀ y, y ∈ bs.map (·.2) → ∃ v, ρ1 y = .live v) ∧
      (moves = true → ρ1 p.slot = .moved) ∧
      (∀ y, y ∉ bs.map (·.2) → (moves = true → y ≠ p.slot) → ρ1 y = ρ y) := by
  unfold Core.openArm
  cases moves with
  | false =>
    simp only [Bool.false_eq_true, ite_false]
    rcases bindFields_cases false fs bs ρ tr with h | ⟨ρ1, h1, h2, h3⟩
    · left; exact h
    · right
      exact ⟨ρ1, h1, fun y hy => (h2 y hy).2, fun h => by simp at h, fun y hy _ => h3 y hy⟩
  | true =>
    simp only [ite_true]
    split
    · simp only [bind_app, Core.takeSlot, get_app, andThen_ok]
      cases hx : ρ p.slot with
      | live v =>
        simp only [bind_app, put_app, andThen_ok, pure_app]
        rcases bindFields_cases true fs bs (ρ.set p.slot .moved) tr with h | ⟨ρ1, h1, h2, h3⟩
        · left; exact h
        · right
          have hxbs : p.slot ∉ bs.map (·.2) := fun hm => by
            have := (h2 _ hm).1; rw [Env.set_eq] at this; cases this
          refine ⟨ρ1, h1, fun y hy => (h2 y hy).2, fun _ => ?_, fun y hy hne => ?_⟩
          · rw [h3 _ hxbs, Env.set_eq]
          · rw [h3 y hy, Env.set_ne _ _ (hne (by trivial))]
      | moved => left; rfl
      | absent => left; rfl
    · left; rfl

theorem DV.noEx (h : DV L ρ fr oS oV) : DV L ρ fr oS oV.noEx := by
  match oS, h with
  | .ok ((), ρ') tr, ⟨fr', h1, h2⟩ => subst h1; exact ⟨fr', rfl, h2⟩
  | .exit _ _ _, h => exact h.elim
  | .panic _, h => simp only [DV] at h; subst h; rfl
  | .timeout _, h => simp only [DV] at h; subst h; rfl
  | .stuck, _ => trivial

/-- `break`, `continue`, and `return` in a function: the variables are dropped, then
the exit leaves. -/
theorem DV.exit {x : Exit} {β : Type} (hfr : FR ρ fr) (h : DV L ρ fr oS oV) :
    XRel s L (oS.andThen fun _ ρ tr => .ok (x, ρ) tr)
      (oV.andThen fun u fr tr =>
        (expectUnit u fr tr).andThen fun _ fr tr => (.exit x fr tr : Out Drops.Frame β)) := by
  match oS, h with
  | .ok ((), ρ') tr', ⟨fr', h1, hfl, hnd, hin, hout⟩ =>
    subst h1
    simp only [andThen_ok, expectUnit_unit]
    refine ⟨fr', rfl, hnd, fun y hy => ⟨(hin y hy).2.1, (hin y hy).2.2⟩, fun y hy => ?_,
      fun _ y w hy hl => ?_, fun _ y hy hm => ?_⟩
    · rw [(hout y hy).2, (hout y hy).1, hfr.env]
    · rw [(hout y hy).1] at hl; rw [hfl]; exact hfr.live y w hl
    · rw [(hout y hy).1] at hm; rw [hfl]; exact hfr.moved y hm
  | .exit _ _ _, h => exact h.elim
  | .panic _, h => simp only [DV] at h; subst h; rfl
  | .timeout _, h => simp only [DV] at h; subst h; rfl
  | .stuck, _ => trivial

theorem FR.dv (h : FR ρ fr) : ∀ y, (fr.env y = ρ y ∧ (∀ v, ρ y = .live v → fr.flags y = true) ∧
    (ρ y = .moved → fr.flags y = false)) ∨ (ρ y = .absent ∧ fr.env y = .moved) :=
  fun y => Or.inl ⟨by rw [h.env], h.live y, h.moved y⟩


theorem Core_eval_letE (H : Handlers) (x : Nat) (ty : Ty) (init body : Core.Expr) (ρ : Env)
    (tr : Trace) : Core.eval H (.letE x ty init body) ρ tr =
      (Core.eval H init ρ tr).andThen fun v ρ tr => (Core.declare x v ρ tr).andThen
        fun _ ρ tr => (Core.eval H body ρ tr).ens (Core.endScope H x) := by
  simp only [Core.eval, bind_app, ensure_app]

theorem Drops_eval_letE (H : Handlers) (x : Nat) (init body : Drops.Expr) (fr : Drops.Frame)
    (tr : Trace) : Drops.eval H (.letE x init body) fr tr =
      (Drops.eval H init fr tr).andThen fun v fr tr =>
        ((Core.declare x v fr.env tr).mapS fun ρ => { fr with env := ρ }).andThen fun _ fr tr =>
          (Drops.eval H body fr tr).ens (Drops.onEnv (Drops.endClean x)) := by
  simp only [Drops.eval, bind_app, ensure_app, onEnv_app]

theorem Drops_eval_seq_setFlag (H : Handlers) (x : Nat) (b : Bool) (e : Drops.Expr)
    (fr : Drops.Frame) (tr : Trace) : Drops.eval H (.seq (.setFlag x b) e) fr tr =
      Drops.eval H e { fr with flags := fun y => if y = x then b else fr.flags y } tr := by
  simp only [Drops.eval, bind_app, setFlag_app, pure_app, andThen_ok, expectUnit_unit]

/-! ## Evaluation -/

/-- Unfold both evaluators, and compute everything that uses no handler and needs no
case split. `step [h, ..]` also uses the given facts. -/
local syntax "step" : tactic
local syntax "step" "[" Lean.Parser.Tactic.simpLemma,* "]" : tactic
local macro_rules
  | `(tactic| step) => `(tactic| step [])
  | `(tactic| step [$xs,*]) => `(tactic| simp (config := { failIfUnchanged := false }) only [
      bind_app, noExit_app, ensure_app, onEnv_app, setFlag_app, pure_app, get_app, put_app,
      stuck_app, panic_app, exit_app, emit_app, andThen_ok, andThen_exit, andThen_panic,
      andThen_timeout, andThen_stuck, andThen_assoc, mapS_ok, mapS_exit, mapS_panic,
      mapS_timeout, mapS_stuck, mapS_lift, noEx_ok, noEx_exit, noEx_panic, noEx_timeout,
      noEx_stuck, expectUnit_unit, Core.eval, Drops.eval, Core.evalArgs, Drops.evalArgs,
      lowerE, lowerArgs, dropIfLive, Core.readCopy, Core.takeSlot, Core.declare,
      Core.assignTo, Drops.storeAt, Drops.dropAt, Env.set_app, ite_true, ite_false,
      eq_self_iff_true, Bool.false_eq_true, $xs,*])

mutual
theorem eval_sim (hH : HR HC HD) (self : Bool) : ∀ (e : Core.Expr) (brk ret : List Nat)
    (ρ : Env) (fr : Drops.Frame) (tr : Trace), FR ρ fr →
    Rel HC self brk ret Eq (Core.eval HC e ρ tr) (Drops.eval HD (lowerE self brk ret e) fr tr)
  | .int t i, _, _, ρ, fr, tr, h => by step; exact Rel.ok rfl h
  | .bool b, _, _, ρ, fr, tr, h => by step; exact Rel.ok rfl h
  | .unit, _, _, ρ, fr, tr, h => by step; exact Rel.ok rfl h
  | .copy p, _, _, ρ, fr, tr, h => by
      obtain ⟨rfl, hl, hm⟩ := h
      step
      cases hx : fr.env p.slot with
      | live v =>
        cases hr : v.read p.path with
        | some w =>
          by_cases hc : w.isCopy = true
          · step [hx, hr, hc]; exact Rel.ok rfl ⟨rfl, hl, hm⟩
          · step [hx, hr, hc]; trivial
        | none => step [hx, hr]; trivial
      | moved => step [hx]; trivial
      | absent => step [hx]; trivial
  | .move x, _, _, ρ, fr, tr, h => by
      obtain ⟨rfl, hl, hm⟩ := h
      step
      cases hx : fr.env x with
      | live v =>
        step [hx]
        exact Rel.ok rfl (FR.setSlot ⟨rfl, hl, hm⟩ x .moved false (by simp) (fun _ => rfl))
      | moved => step [hx]; trivial
      | absent => step [hx]; trivial
  | .un op e, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self e brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      exact Rel.uniform (uniform_evalUn op v) h1
  | .bin op a b, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (Rel.noEx (eval_sim hH self a brk ret ρ fr tr h) brk ret) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine Rel.andThen (Rel.noEx (eval_sim hH self b brk ret ρ1 fr1 tr1 h1) brk ret) ?_
      rintro w _ ρ2 fr2 tr2 rfl h2
      exact Rel.uniform (uniform_evalBin op v w) h2
  | .mkStruct sid order args, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (evalArgs_sim hH self args brk ret ρ fr tr h) ?_
      rintro vs _ ρ1 fr1 tr1 rfl h1
      exact Rel.uniform (uniform_buildStruct sid order vs) h1
  | .mkEnum eid k args, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (evalArgs_sim hH self args brk ret ρ fr tr h) ?_
      rintro vs _ ρ1 fr1 tr1 rfl h1
      exact Rel.ok rfl h1
  | .boxNew e, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self e brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      exact Rel.ok rfl h1
  | .unbox e, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self e brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      exact Rel.uniform (uniform_unbox v) h1
  | .call f args, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (evalArgs_sim hH self args brk ret ρ fr tr h) ?_
      rintro vs _ ρ1 fr1 tr1 rfl h1
      exact Rel.lift (hH.call f vs tr1) h1
  | .ite c t e, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self c brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      cases v with
      | bool b =>
        cases b
        · exact eval_sim hH self e brk ret ρ1 fr1 tr1 h1
        · exact eval_sim hH self t brk ret ρ1 fr1 tr1 h1
      | _ => trivial
  | .letE x ty init body, brk, ret, ρ, fr, tr, h => by
      simp only [lowerE]
      rw [Core_eval_letE, Drops_eval_letE]
      refine Rel.andThen (eval_sim hH self init brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl ⟨rfl, hl, hm⟩
      simp only [Core.declare, bind_app, get_app, andThen_ok]
      cases hx : fr1.env x with
      | live _ => simp only [hx, stuck_app, mapS_stuck, andThen_stuck]; trivial
      | moved => simp only [hx, stuck_app, mapS_stuck, andThen_stuck]; trivial
      | absent =>
        simp only [hx, put_app, mapS_ok, andThen_ok, Drops_eval_seq_setFlag]
        rw [← seqAll_single (Core.endScope HC) x, ← seqAll_single Drops.endClean x]
        exact scope_sim hH [x] (eval_dropIfLive HD x)
          (eval_sim hH self body (x :: brk) (x :: ret) _ _ tr1
            (FR.setSlot ⟨rfl, hl, hm⟩ x (.live v) true (fun _ _ => rfl) (by simp)))
  | .seq a b, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self a brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine Rel.andThen (Rel.lift (hH.drop v tr1) h1) ?_
      rintro _ _ ρ2 fr2 tr2 _ h2
      exact eval_sim hH self b brk ret ρ2 fr2 tr2 h2
  | .assign ⟨x, []⟩ e, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self e brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl ⟨rfl, hl, hm⟩
      cases hx : fr1.env x with
      | live old =>
        have hf := hl x old hx
        cases hd : HC.drop old tr1 with
        | ok u tr2 =>
          have hd' := hH.drop old tr1 (by simp [hd])
          step [hx, hf, Val.read, Val.write, lift_app, hd, hd']
          rw [Env.set_set]
          exact Rel.ok rfl (FR.setSlot ⟨rfl, hl, hm⟩ x (.live v) true (fun _ _ => rfl) (by simp))
        | panic tr2 =>
          have hd' := hH.drop old tr1 (by simp [hd])
          step [hx, hf, Val.read, Val.write, lift_app, hd, hd']; rfl
        | timeout tr2 =>
          have hd' := hH.drop old tr1 (by simp [hd])
          step [hx, hf, Val.read, Val.write, lift_app, hd, hd']; rfl
        | stuck => step [hx, hf, Val.read, Val.write, lift_app, hd]; trivial
      | moved =>
        step [hx, hm x hx]
        exact Rel.ok rfl (FR.setSlot ⟨rfl, hl, hm⟩ x (.live v) true (fun _ _ => rfl) (by simp))
      | absent => step [hx]; trivial
  | .assign ⟨x, pr :: ps⟩ e, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self e brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl ⟨rfl, hl, hm⟩
      cases hx : fr1.env x with
      | live old =>
        cases hr : old.read (pr :: ps) with
        | none => step [hx, hr]; trivial
        | some w =>
          obtain ⟨n1, hn1⟩ := Val.write_of_read _ old w .hole hr
          obtain ⟨n2, hn2⟩ := Val.write_of_read _ old w v hr
          cases hd : HC.drop w tr1 with
          | ok u tr2 =>
            have hd' := hH.drop w tr1 (by simp [hd])
            step [hx, hr, hn1, hn2, lift_app, hd, hd', Val.read_of_write _ _ _ _ hn1,
              Val.write_write _ _ _ _ v hn1, Val.needsDrop]
            rw [Env.set_set]
            exact Rel.ok rfl (FR.setLive ⟨rfl, hl, hm⟩ hx n2)
          | panic tr2 =>
            have hd' := hH.drop w tr1 (by simp [hd])
            step [hx, hr, hn1, hn2, lift_app, hd, hd']; rfl
          | timeout tr2 =>
            have hd' := hH.drop w tr1 (by simp [hd])
            step [hx, hr, hn1, hn2, lift_app, hd, hd']; rfl
          | stuck => step [hx, hr, hn1, hn2, lift_app, hd]; trivial
      | moved => step [hx]; trivial
      | absent => step [hx]; trivial
  | .print e, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (eval_sim hH self e brk ret ρ fr tr h) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine Rel.andThen (Rel.uniform (uniform_printVal v) h1) ?_
      rintro _ _ ρ2 fr2 tr2 _ h2
      exact Rel.ok rfl h2
  | .matchE p arms, brk, ret, ρ, fr, tr, h => by
      obtain ⟨rfl, hl, hm⟩ := h
      simp only [Core.eval, Drops.eval, lowerE, bind_app, onEnv_app]
      rcases variantAt_cases p fr.env tr with hv | ⟨k, fs, hv⟩
      · rw [hv]; trivial
      · rw [hv]
        simp only [andThen_ok, mapS_ok]
        exact evalArms_sim hH self arms brk ret p k fs fr.env { fr with env := fr.env } tr
          ⟨rfl, hl, hm⟩
  | .loop bk body, brk, ret, ρ, fr, tr, h => by
      simp only [Core.eval, Drops.eval, lowerE, bind_app, pure_app]
      rw [hH.rounds]
      refine Rel.andThen (rounds_sim (fun ρ fr tr h => ?_) HC.rounds ρ fr tr h) ?_
      · simp only [bind_app]
        refine Rel.andThen (eval_sim hH self body [] ret ρ fr tr h) ?_
        rintro v _ ρ1 fr1 tr1 rfl h1
        exact (Rel.uniform (uniform_expectUnit v) h1).mono fun _ _ _ => trivial
      · rintro _ _ ρ1 fr1 tr1 _ h1
        exact Rel.ok rfl h1
  | .brk, brk, ret, ρ, fr, tr, h => by
      simp only [Core.eval, Drops.eval, lowerE, bind_app, exit_app]
      show XRel true brk (exitK HC self brk ret .brk ρ tr) _
      rw [exitK_app]
      exact DV.exit h (dropVars_sim hH brk ρ fr tr h.dv)
  | .cont, brk, ret, ρ, fr, tr, h => by
      simp only [Core.eval, Drops.eval, lowerE, bind_app, exit_app]
      show XRel true brk (exitK HC self brk ret .cont ρ tr) _
      rw [exitK_app]
      exact DV.exit h (dropVars_sim hH brk ρ fr tr h.dv)
  | .ret e, brk, ret, ρ, fr, tr, h => by
      cases self with
      | false =>
        simp only [Core.eval, Drops.eval, lowerE, bind_app, exit_app, noExit_app, pure_app,
          andThen_assoc, andThen_ok, Bool.false_eq_true, ite_false]
        refine Rel.andThen (eval_sim hH false e brk ret ρ fr tr h) ?_
        rintro v _ ρ1 fr1 tr1 rfl h1
        show XRel false ret (exitK HC false brk ret (.ret v) ρ1 tr1) _
        rw [exitK_app]
        exact DV.exit h1 (DV.noEx (dropVars_sim hH ret ρ1 fr1 tr1 h1.dv))
      | true =>
        simp only [Core.eval, Drops.eval, lowerE, bind_app, exit_app, noExit_app, pure_app,
          andThen_assoc, andThen_ok, ite_true, onEnv_app, expectUnit_unit]
        refine Rel.andThen (eval_sim hH true e brk ret ρ fr tr h) ?_
        rintro v _ ρ1 fr1 tr1 rfl h1
        show XRel false ret (exitK HC true brk ret (.ret v) ρ1 tr1) _
        rw [exitK_app]
        have hdv := DV.noEx (dropVars_sim hH ret ρ1 fr1 tr1 h1.dv)
        change DV ret ρ1 fr1 (seqAll (Core.endScope HC) (exitList brk ret (.ret v)) ρ1 tr1) _ at hdv
        generalize seqAll (Core.endScope HC) (exitList brk ret (.ret v)) ρ1 tr1 = oS at hdv ⊢
        generalize (Drops.eval HD (dropVars ret) fr1 tr1).noEx = oV at hdv ⊢
        match oS, hdv with
        | .ok ((), ρ2) tr2, ⟨fr2, h2, hfl, hnd, hin, hout⟩ =>
          subst h2
          simp only [andThen_ok, expectUnit_unit, exitPost, ite_true, bind_app]
          cases hd : HC.drop v tr2 with
          | ok u tr3 =>
            have hd' := hH.drop v tr2 (by simp [hd])
            simp only [lift_app, hd, hd', andThen_ok, Core.takeSlot, bind_app, get_app]
            by_cases h0 : 0 ∈ ret
            · simp only [(hin 0 h0).2.1]; trivial
            · have e0 : fr2.env 0 = ρ2 0 := by rw [(hout 0 h0).2, (hout 0 h0).1, h1.env]
              cases hρ0 : ρ2 0 with
              | live w =>
                simp only [e0, hρ0, put_app, andThen_ok, pure_app, mapS_ok]
                refine ⟨_, rfl, hnd, fun y hy => ?_, fun y hy => ?_, fun hs => absurd hs (by simp),
                  fun hs => absurd hs (by simp)⟩
                · have hy0 : y ≠ 0 := fun e => h0 (e ▸ hy)
                  exact ⟨by rw [Env.set_ne _ _ hy0]; exact (hin y hy).2.1,
                    by show (fr2.env.set 0 .moved) y = .moved
                       rw [Env.set_ne _ _ hy0]; exact (hin y hy).2.2⟩
                · show (fr2.env.set 0 .moved) y = (ρ2.set 0 .moved) y
                  by_cases hy0 : y = 0
                  · subst hy0; rw [Env.set_eq, Env.set_eq]
                  · rw [Env.set_ne _ _ hy0, Env.set_ne _ _ hy0, (hout y hy).2, (hout y hy).1,
                      h1.env]
              | moved => simp only [e0, hρ0, stuck_app, mapS_stuck, andThen_stuck]; trivial
              | absent => simp only [e0, hρ0, stuck_app, mapS_stuck, andThen_stuck]; trivial
          | panic tr3 =>
            have hd' := hH.drop v tr2 (by simp [hd])
            simp only [lift_app, hd, hd', andThen_panic]; rfl
          | timeout tr3 =>
            have hd' := hH.drop v tr2 (by simp [hd])
            simp only [lift_app, hd, hd', andThen_timeout]; rfl
          | stuck => simp only [lift_app, hd, andThen_stuck]; trivial
        | .exit _ _ _, h => exact h.elim
        | .panic _, h => simp only [DV] at h; subst h; rfl
        | .timeout _, h => simp only [DV] at h; subst h; rfl
        | .stuck, _ => trivial
  | .coerce ty e, brk, ret, ρ, fr, tr, h => by
      simp only [Core.eval, lowerE, bind_app, stuck_app]
      exact Rel.coerce (eval_sim hH self e brk ret ρ fr tr h)

theorem evalArgs_sim (hH : HR HC HD) (self : Bool) : ∀ (as : Core.Args) (brk ret : List Nat)
    (ρ : Env) (fr : Drops.Frame) (tr : Trace), FR ρ fr →
    Rel HC self brk ret Eq (Core.evalArgs HC as ρ tr)
      (Drops.evalArgs HD (lowerArgs self brk ret as) fr tr)
  | .nil, _, _, ρ, fr, tr, h => by step; exact Rel.ok rfl h
  | .cons e rest, brk, ret, ρ, fr, tr, h => by
      step
      refine Rel.andThen (Rel.noEx (eval_sim hH self e brk ret ρ fr tr h) brk ret) ?_
      rintro v _ ρ1 fr1 tr1 rfl h1
      refine Rel.andThen (evalArgs_sim hH self rest brk ret ρ1 fr1 tr1 h1) ?_
      rintro vs _ ρ2 fr2 tr2 rfl h2
      exact Rel.ok rfl h2

theorem evalArms_sim (hH : HR HC HD) (self : Bool) : ∀ (arms : Core.Arms) (brk ret : List Nat)
    (p : Place) (k : Nat) (fs : List Val) (ρ : Env) (fr : Drops.Frame) (tr : Trace), FR ρ fr →
    Rel HC self brk ret Eq (Core.evalArms HC p k fs arms ρ tr)
      (Drops.evalArms HD p k fs (lowerArms self brk ret p.slot arms) fr tr)
  | .nil, _, _, p, k, fs, ρ, fr, tr, _ => by simp only [Core.evalArms, stuck_app]; trivial
  | .wild body, brk, ret, p, k, fs, ρ, fr, tr, h => by
      simp only [Core.evalArms, Drops.evalArms, lowerArms]
      exact eval_sim hH self body brk ret ρ fr tr h
  | .cons k' moves bs body rest, brk, ret, p, k, fs, ρ, fr, tr, h => by
      simp only [Core.evalArms, Drops.evalArms, lowerArms]
      by_cases hk : k' = k
      · simp only [hk, ite_true, eq_self_iff_true, bind_app, ensure_app, onEnv_app]
        obtain ⟨rfl, hl, hm⟩ := h
        rcases openArm_cases p fs moves bs fr.env tr with ho | ⟨ρ1, ho, hlive, hmv, hsame⟩
        · rw [ho]; trivial
        · rw [ho]
          simp only [andThen_ok, mapS_ok]
          rw [closeArm_eq, closeArm_eq]
          cases moves with
          | false =>
            simp only [Bool.false_eq_true, ite_false]
            rw [eval_setFlags]
            refine scope_sim hH (armVars bs) (fun _ _ => rfl)
              (eval_sim hH self body _ _ ρ1 _ tr ⟨rfl, fun y v hv => ?_, fun y hv => ?_⟩)
            · show (if y ∈ bs.map (·.2) then true else fr.flags y) = true
              by_cases hy : y ∈ bs.map (·.2)
              · simp [hy]
              · rw [hsame y hy (fun h => by simp at h)] at hv
                simp [hy, hl y v hv]
            · show (if y ∈ bs.map (·.2) then true else fr.flags y) = false
              by_cases hy : y ∈ bs.map (·.2)
              · obtain ⟨w, hw⟩ := hlive y hy; rw [hw] at hv; cases hv
              · rw [hsame y hy (fun h => by simp at h)] at hv
                simp [hy, hm y hv]
          | true =>
            simp only [ite_true, Drops.eval, bind_app, setFlag_app, pure_app, andThen_ok,
              expectUnit_unit]
            rw [eval_setFlags]
            refine scope_sim hH (armVars bs) (fun _ _ => rfl)
              (eval_sim hH self body _ _ ρ1 _ tr ⟨rfl, fun y v hv => ?_, fun y hv => ?_⟩)
            · show (if y ∈ bs.map (·.2) then true else
                (if y = p.slot then false else fr.flags y)) = true
              by_cases hy : y ∈ bs.map (·.2)
              · simp [hy]
              · by_cases hyx : y = p.slot
                · subst hyx; rw [hmv rfl] at hv; cases hv
                · rw [hsame y hy (fun _ => hyx)] at hv
                  simp [hy, hyx, hl y v hv]
            · show (if y ∈ bs.map (·.2) then true else
                (if y = p.slot then false else fr.flags y)) = false
              by_cases hy : y ∈ bs.map (·.2)
              · obtain ⟨w, hw⟩ := hlive y hy; rw [hw] at hv; cases hv
              · by_cases hyx : y = p.slot
                · simp only [hy, ↓reduceIte]; simp [hyx]
                · rw [hsame y hy (fun _ => hyx)] at hv
                  simp [hy, hyx, hm y hv]
      · simp only [hk, ite_false]
        exact evalArms_sim hH self rest brk ret p k fs ρ fr tr h
end


/-! ## Functions -/

/-- A function body catches its `return` inside the `ensure` that ends its parameters,
which is the same as outside, as long as ending them does not leave early itself. -/
theorem ens_catchRet {c : M σ Unit} (hc : ∀ s tr y s' tr', c s tr ≠ .exit y s' tr')
    (o : Out σ Val) : o.catchRet.ens c = (o.ens c).catchRet := by
  match o with
  | .ok (a, s) tr =>
    simp only [catchRet_ok, ens_ok]
    have := hc s tr
    generalize c s tr = oc at this
    match oc, this with
    | .ok ((), s') tr', _ => rfl
    | .exit y s' tr', h => exact absurd rfl (h y s' tr')
    | .panic _, _ => rfl
    | .timeout _, _ => rfl
    | .stuck, _ => rfl
  | .exit x s tr =>
    have := hc s tr
    cases x with
    | ret v =>
      simp only [catchRet_ret, ens_ok, ens_exit]
      generalize c s tr = oc at this
      match oc, this with
      | .ok ((), s') tr', _ => rfl
      | .exit y s' tr', h => exact absurd rfl (h y s' tr')
      | .panic _, _ => rfl
      | .timeout _, _ => rfl
      | .stuck, _ => rfl
    | brk =>
      simp only [catchRet_brk, ens_exit]
      generalize c s tr = oc at this
      match oc, this with
      | .ok ((), s') tr', _ => rfl
      | .exit y s' tr', h => exact absurd rfl (h y s' tr')
      | .panic _, _ => rfl
      | .timeout _, _ => rfl
      | .stuck, _ => rfl
    | cont =>
      simp only [catchRet_cont, ens_exit]
      generalize c s tr = oc at this
      match oc, this with
      | .ok ((), s') tr', _ => rfl
      | .exit y s' tr', h => exact absurd rfl (h y s' tr')
      | .panic _, _ => rfl
      | .timeout _, _ => rfl
      | .stuck, _ => rfl
  | .panic _ => rfl
  | .timeout _ => rfl
  | .stuck => rfl

theorem onEnv_ne_exit {m : M Env Unit} (hm : ∀ ρ tr y ρ' tr', m ρ tr ≠ .exit y ρ' tr') :
    ∀ fr tr y fr' tr', Drops.onEnv m fr tr ≠ .exit y fr' tr' := by
  intro fr tr y fr' tr'
  rw [onEnv_app]
  have := hm fr.env tr
  generalize m fr.env tr = o at this
  match o, this with
  | .ok ((), _) _, _ => simp
  | .exit y' ρ' tr'', h => exact absurd rfl (h y' ρ' tr'')
  | .panic _, _ => simp
  | .timeout _, _ => simp
  | .stuck, _ => simp

/-- At the top of a function body, outside every scope, the two runs give the same
result. -/
theorem top_sim {oC : Out Env Val} {oD : Out Drops.Frame Val}
    (h : Rel HC false [] [] Eq oC oD) (hc : oC.catchRet.toRes ≠ .stuck) :
    oD.catchRet.toRes = oC.catchRet.toRes := by
  match oC, h with
  | .ok (v, ρ) tr, ⟨v', fr, h1, hv, _⟩ => subst h1; subst hv; rfl
  | .exit (.ret v) ρ tr, h =>
    obtain ⟨fr, h1, _⟩ := h
    subst h1; rfl
  | .exit .brk ρ tr, _ => exact absurd rfl hc
  | .exit .cont ρ tr, _ => exact absurd rfl hc
  | .panic tr, h => simp only [Rel] at h; subst h; rfl
  | .timeout tr, h => simp only [Rel] at h; subst h; rfl
  | .stuck, _ => exact absurd rfl hc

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

theorem runFn_sim (hH : HR HC HD) (d : Core.FnDef) (vs : List Val) (tr : Trace)
    (hc : Core.runFn HC d vs tr ≠ .stuck) :
    Drops.runFn HD (lowerFn d) vs tr = Core.runFn HC d vs tr := by
  unfold Core.runFn at hc ⊢
  unfold Drops.runFn
  by_cases hlen : vs.length = d.params.length
  · rw [ite_eq_left hlen] at hc ⊢
    rw [ite_eq_left (show vs.length = (lowerFn d).nparams from hlen)]
    simp only [runIn_app, ensure_app, catchReturn_app] at hc ⊢
    simp only [lowerFn]
    rw [eval_setFlags, Core.endParams_eq, Drops.endParams_eq,
      ens_catchRet (endScopes_ne_exit HC _), ens_catchRet (onEnv_ne_exit (endCleans_ne_exit _))]
    rw [Core.endParams_eq, ens_catchRet (endScopes_ne_exit HC _)] at hc
    refine top_sim (HC := HC) ?_ hc
    have h0 := FR.ofArgs vs (fun y => if y ∈ params d.params.length then true else false)
      (fun y hy => by simp [mem_params, ← hlen, hy])
    have h1 := eval_sim hH false d.body (params d.params.length) (params d.params.length) _ _ tr h0
    exact scope_sim hH (params d.params.length) (fun _ _ => rfl)
      (by simpa only [List.append_nil] using h1)
  · rw [ite_eq_right hlen] at hc
    exact absurd rfl hc

theorem runDropImpl_sim (hH : HR HC HD) (body : Core.Expr) (self : Val) (tr : Trace)
    (hc : Core.runDropImpl HC body self tr ≠ .stuck) :
    Drops.runFn HD (lowerDropImpl body) [self] tr = Core.runDropImpl HC body self tr := by
  unfold Core.runDropImpl at hc ⊢
  unfold Drops.runFn
  rw [ite_eq_left (show [self].length = (lowerDropImpl body).nparams from rfl)]
  simp only [lowerDropImpl, runIn_app, ensure_app, catchReturn_app, bind_app] at hc ⊢
  rw [Drops_eval_seq_setFlag]
  simp only [Drops.eval, bind_app, pure_app, andThen_ok, andThen_assoc, expectUnit_unit,
    onEnv_app]
  have h0 := FR.ofArgs [self] (fun y => if y = 0 then true else false)
    (fun y hy => by simp at hy; simp [hy])
  have h := eval_sim hH true body [] [] _ _ tr h0
  generalize Core.eval HC body (Env.ofArgs [self]) tr = oC at h hc ⊢
  generalize Drops.eval HD (lowerE true [] [] body) _ tr = oD at h
  match oC, h with
  | .ok (r, ρ2) tr2, ⟨r', fr2, h1, hv, hfr⟩ =>
    subst h1; subst hv
    simp only [catchRet_ok, andThen_ok] at hc ⊢
    cases hd : HC.drop r tr2 with
    | ok u tr3 =>
      have hd' := hH.drop r tr2 (by simp [hd])
      simp only [lift_app, hd, hd', andThen_ok, Core.takeSlot, bind_app, get_app] at hc ⊢
      rw [hfr.env]
      cases h0 : ρ2 0 with
      | live w =>
        simp only [h0, put_app, andThen_ok, pure_app, mapS_ok, catchRet_ok, ens_ok, Drops.endParams,
          Drops.endClean, get_app, Env.set_eq, bind_app, andThen_ok, put_app, toRes_ok, onEnv_app]
      | moved => simp [h0] at hc
      | absent => simp [h0] at hc
    | panic tr3 =>
      have hd' := hH.drop r tr2 (by simp [hd])
      simp only [lift_app, hd, hd', andThen_panic, catchRet_panic, ens_panic, toRes_panic]
    | timeout tr3 =>
      have hd' := hH.drop r tr2 (by simp [hd])
      simp only [lift_app, hd, hd', andThen_timeout, catchRet_timeout, ens_timeout, toRes_timeout]
    | stuck => simp [lift_app, hd] at hc
  | .exit (.ret v) ρ2 tr2, h =>
    simp only [catchRet_ret, andThen_ok] at hc ⊢
    change XRel false [] (exitPost HC true (.ret v) ρ2 tr2) oD at h
    simp only [exitPost, ite_true, bind_app] at h
    cases hd : HC.drop v tr2 with
    | ok u tr3 =>
      simp only [lift_app, hd, andThen_ok, Core.takeSlot, bind_app, get_app] at hc h ⊢
      cases h0 : ρ2 0 with
      | live w =>
        simp only [h0, put_app, andThen_ok, pure_app] at h ⊢
        obtain ⟨fr', h1, hxr⟩ := h
        subst h1
        have he : fr'.env 0 = .moved := by
          rw [hxr.outL 0 List.not_mem_nil, Env.set_eq]
        simp only [andThen_exit, catchRet_ret, ens_ok, onEnv_app, Drops.endParams,
          Drops.endClean, get_app, bind_app, andThen_ok, he, put_app, pure_app, mapS_ok,
          toRes_ok]
      | moved => simp [h0] at hc
      | absent => simp [h0] at hc
    | panic tr3 =>
      simp only [lift_app, hd, andThen_panic] at h ⊢
      simp only [XRel] at h; subst h; rfl
    | timeout tr3 =>
      simp only [lift_app, hd, andThen_timeout] at h ⊢
      simp only [XRel] at h; subst h; rfl
    | stuck => simp [lift_app, hd] at hc
  | .exit .brk ρ2 tr2, _ => simp at hc
  | .exit .cont ρ2 tr2, _ => simp at hc
  | .panic tr2, h => simp only [Rel] at h; subst h; rfl
  | .timeout tr2, h => simp only [Rel] at h; subst h; rfl
  | .stuck, _ => simp at hc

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
  | enum eid k fs => exact dropAll_sim hH fs tr hc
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
  | 0 => ⟨fun _ _ _ _ => rfl, fun _ _ _ => rfl, rfl⟩
  | n + 1 => by
    have hH := handlers_sim P n
    refine ⟨fun f vs tr hc => ?_, fun v tr hc => ?_, rfl⟩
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
