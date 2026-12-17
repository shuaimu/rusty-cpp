import RustSpec.Impl.Compile
import RustSpec.Proofs.Elab
import RustSpec.Proofs.Check
import RustSpec.Proofs.Safety
import RustSpec.Proofs.LowerDrops
import RustSpec.Proofs.Flatten
/-!
# The whole compiler is correct

Puts the theorems about the passes together. `compile` is in `Impl/Compile.lean`; the
`rustspec` executable runs that same function.
-/
namespace RustSpec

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
