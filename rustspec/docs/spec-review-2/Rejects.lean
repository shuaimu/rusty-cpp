import RustSpec.Spec.Typing
/-!
# P8: the typing rules reject these Core programs

`Core.run` runs some of them to the end (l04, l07), so it is the typing rules alone that
stand between them and acceptance; rustc rejects them all. Each Core program is what the
elaborator (`RustSpec/Impl/Elab.lean`) gives for `rs/<name>.rs`, and a proof shows that
no typing derivation exists for its `main`.

Run with: `lake env lean docs/spec-review-2/Rejects.lean`
-/
open RustSpec RustSpec.Core

namespace P8

/-- `struct D { id: i32 }` with a `Drop` impl that prints `id`. -/
def structD : StructDef :=
  ⟨[.int .i32], some (.seq (.print (.copy ⟨0, [.field 0]⟩)) .unit)⟩
def mkD (n : Int) : Expr := .mkStruct 0 [0] (.cons (.int .i32 n) .nil)

/-! ## l07: `let x = D { id: 1 }; while take(x) {}` (rustc: E0382, value moved in a previous
iteration). The condition moves `x` in every round. -/

def l07body : Expr :=
  .letE 0 (.struct 0) (mkD 1) <|
    .loop true (.ite (.call 0 (.cons (.move 0) .nil)) .unit (.coerce .unit .brk))
def l07 : Program :=
  ⟨[structD], [], [⟨[.struct 0], .bool, .bool false⟩, ⟨[], .unit, l07body⟩], 1⟩

theorem l07_rejected : ∀ K Γ I T I', ¬ HasTy l07 K Γ I l07body T I' := by
  intro K Γ I T I' h
  cases h with
  | letE _ _ hb =>
  cases hb with
  | loop hL hbody hL' =>
  cases hbody with
  | ite hc ht he =>
  generalize Ty.bool = B at hc
  cases hc with
  | call hf hargs =>
  simp [l07] at hf
  subst hf
  cases hargs with
  | cons hm hrest =>
  cases hrest
  cases hm with
  | move _ hinit _ =>
  cases ht
  cases he with
  | coerce hbrk =>
  cases hbrk
  -- `L` holds `x` at the start of a round, but the round ends without it.
  have := hL' 0 hinit
  simp [Inits.both, Inits.set] at this

/-! ## x16: `let x = E::V(D { id: 1 }); let y = x; match x { _ => println!("{}", 0) }`
(rustc accepts: a `_` pattern does not read `x`). The spec rejects it: `HasTy.matchE` needs
`x` to hold a value. A case of rejecting more. -/

def x16body : Expr :=
  .letE 0 (.enum 0) (.mkEnum 0 0 (.cons (mkD 1) .nil)) <|
    .letE 1 (.enum 0) (.move 0) <|
      .matchE ⟨0, []⟩ (.wild (.print (.int .i32 0)))
def x16 : Program := ⟨[structD], [[[.struct 0], []]], [⟨[], .unit, x16body⟩], 0⟩

theorem x16_rejected : ∀ K Γ I T I', ¬ HasTy x16 K Γ I x16body T I' := by
  intro K Γ I T I' h
  cases h with
  | letE _ _ hb =>
  cases hb with
  | letE _ hm hb2 =>
  cases hm
  cases hb2 with
  | matchE _ hinit _ _ _ _ =>
  simp [Inits.set] at hinit

/-! ## l04: `let x = D { id: 1 }; let mut i = 0; loop { i += 1; if i > 2 { break; }
if i == 1 { take(x); continue; } }` (rustc: E0382, value moved in a previous iteration).
`continue` needs everything that holds a value at the start of a round, and `x` does not
hold one after `take(x)`. -/

def i32v (x : Nat) : Expr := .copy ⟨x, []⟩
def l04body : Expr :=
  .letE 0 (.struct 0) (mkD 1) <| .letE 1 (.int .i32) (.int .i32 0) <| .loop true <|
    .seq (.letE 2 (.int .i32) (.int .i32 1) (.assign ⟨1, []⟩ (.bin .add (i32v 1) (i32v 2)))) <|
    .seq (.ite (.bin .gt (i32v 1) (.int .i32 2)) (.coerce .unit (.seq .brk (.loop false .unit))) .unit) <|
    .ite (.bin .eq (i32v 1) (.int .i32 1))
      (.coerce .unit (.seq (.call 0 (.cons (.move 0) .nil)) (.seq .cont (.loop false .unit))))
      .unit
def l04 : Program :=
  ⟨[structD], [], [⟨[.struct 0], .unit, .unit⟩, ⟨[], .unit, l04body⟩], 1⟩

theorem l04_rejected : ∀ K Γ I T I', ¬ HasTy l04 K Γ I l04body T I' := by
  intro K Γ I T I' h
  cases h with
  | letE _ _ hb =>
  cases hb with
  | letE _ _ hb =>
  cases hb with
  | loop _ hbody _ =>
  cases hbody with
  | seq h1 h2 =>
  -- `i += 1` touches `i` and a hidden variable only
  cases h1 with
  | letE _ hi ha =>
  cases hi
  cases ha with
  | assignPath _ hne => exact absurd rfl hne
  | assignVar _ hadd =>
  cases hadd with
  | bin ha hb _ =>
  cases ha
  cases hb
  cases h2 with
  | seq h3 h4 =>
  -- `if i > 2 { break; }`
  cases h3 with
  | ite hc ht he =>
  cases hc with
  | bin ha hb _ =>
  cases ha
  cases hb
  cases he
  cases ht with
  | coerce hs =>
  cases hs with
  | seq hbrk hfor =>
  cases hbrk
  cases hfor
  -- `if i == 1 { take(x); continue; }`
  cases h4 with
  | ite hc ht _ =>
  cases hc with
  | bin ha hb _ =>
  cases ha
  cases hb
  cases ht with
  | coerce hs =>
  cases hs with
  | seq hcall hrest =>
  generalize Ty.unit = U at hcall
  cases hcall with
  | call hf hargs =>
  simp [l04] at hf
  subst hf
  cases hargs with
  | cons hm hnil =>
  cases hnil
  cases hm with
  | move _ hx _ =>
  cases hrest with
  | seq hcont _ =>
  cases hcont with
  | cont hK hL =>
  simp at hK
  subst hK
  have := hL 0
  simp [Inits.both, Inits.set, Inits.all] at hx this
  -- the move needs `x` at the start of the round; `continue` needs it not to be there
  simp [this] at hx

#print axioms l04_rejected
#print axioms l07_rejected
#print axioms x16_rejected

end P8
