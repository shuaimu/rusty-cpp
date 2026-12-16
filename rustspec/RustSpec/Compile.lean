import RustSpec.Impl.Elab
import RustSpec.Impl.Check
import RustSpec.Impl.LowerDrops
import RustSpec.Impl.Flatten
import RustSpec.Proofs.Elab
import RustSpec.Proofs.Check
import RustSpec.Proofs.Safety
import RustSpec.Proofs.LowerDrops
import RustSpec.Proofs.Flatten
/-!
# The whole compiler, and its correctness

Puts the passes together, and their theorems. Nothing new is proved here.
-/
namespace RustSpec

/-- Elaborate, check, write out the drops, flatten. -/
def compile (s : Surface.SProgram) : Option Flat.Program :=
  match elaborate s with
  | none => none
  | some P => if checkProgram P then some (flatten (lowerDrops P)) else none

namespace Theorems

theorem compilerCorrect : Statements.CompilerCorrect compile := by
  intro s F h
  unfold compile at h
  split at h
  · contradiction
  next P hP =>
    split at h
    next hc =>
      cases h
      have hE := (elabCorrect s P).1 hP
      refine ⟨P, hE, fun Q hQ => ?_, fun n => ?_⟩
      · have := (elabCorrect s Q).2 hQ
        rw [hP] at this; exact (Option.some.inj this).symm
      · have hs := safety P (checkSound P hc) n
        have hd := dropsCorrect P n hs
        exact ⟨(flatCorrect _ n (hd ▸ hs)).trans hd, hs⟩
    next => contradiction

theorem compilerComplete : Statements.CompilerComplete compile := by
  intro s P hE hW
  simp [compile, (elabCorrect s P).2 hE, checkComplete P hW]

end Theorems
end RustSpec
