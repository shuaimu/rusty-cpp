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

theorem Env.set_set (ρ : Env) (x : Nat) (s s' : Slot) : (ρ.set x s).set x s' = ρ.set x s' := by
  funext y; simp only [Env.set_app]; split <;> rfl

/-! ## Ending a list of scopes -/

/-- Run `f` on each variable of the list, in order. -/
def seqAll (f : Nat → M Env Unit) : List Nat → M Env Unit
  | [] => pure ()
  | x :: xs => do f x; seqAll f xs

/-- Core ends the scopes of these variables. -/
abbrev endScopes (H : Handlers) : List Nat → M Env Unit := seqAll (Core.endScope H)
/-- Drops ends the scopes of these variables. -/
abbrev endCleans : List Nat → M Env Unit := seqAll Drops.endClean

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

theorem Core.endParams_eq (H : Handlers) : ∀ n, Core.endParams H n = endScopes H (params n)
  | 0 => rfl
  | n + 1 => by
      show (do Core.endScope H n; Core.endParams H n) = (do Core.endScope H n; endScopes H (params n))
      rw [Core.endParams_eq H n]

theorem Drops.endParams_eq : ∀ n, Drops.endParams n = endCleans (params n)
  | 0 => rfl
  | n + 1 => by
      show (do Drops.endClean n; Drops.endParams n) = (do Drops.endClean n; endCleans (params n))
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

end RustSpec.LowerDropsProof
