# Spec changes

Newest last. Each entry: the counterexample, the decision, what had to be redone.

## 1. Names that cannot be variables (2026-12-16, found by W8)

Counterexamples, both reproduced with rustc 1.95.0 by the coordinator:

- `fn main() { let Some = 1; println!("{}", Some); }`: the rules accepted it, rustc
  rejects it (E0530; E0308 for `None`). Same for `None`, `Ok`, `Err`, and parameters.
- `let _ = D { id: 1 };`: the rules made `_` an ordinary variable, dropped at the end
  of the scope; rustc drops the value at once, and `let _ = x;` does not move `x`.

Decision: `notVariables` in `Spec/Elab.lean` lists these names and `self`; `letS`,
`letTy` and `ElabFn.mk` refuse them. `let _ = e;` is therefore outside milestone 1.
This only rejects more programs.

Redone: the same three tests in `Impl/Elab.lean`. `Proofs/Elab.lean` and all other
proofs rebuilt without change.
