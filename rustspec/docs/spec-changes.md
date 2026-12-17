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

## 2. The leak check, statements without `;`, and a compiler that rejects everything (2026-12-16, found by W8)

- **Leak check (w8-3).** `Flat.FnDef.slots` was filled in by the flattener and bounded the
  leak check at the end of a function. Counterexample, run by the coordinator: a body that
  never drops a box gives `stuck` with `slots := 2` but `done` with `slots := 0`, so
  `FlatCorrect` could hold for a flattener that loses drops. Decision: the field is gone;
  `FnDef.bound` computes the number from the body. (W6's flattener had filled it in
  correctly.)
- **Statements without `;` (w8-5).** The rules allowed any `()` expression to stand without
  `;`, such as `println!("{}", 1) println!("{}", 2)`, which is not Rust. Decision: only `if`
  and blocks (`SExpr.isBlockLike`).
- **Completeness (w8-6).** `CompilerCorrect` holds for `fun _ => none`. Decision: a ninth
  statement, `CompilerComplete`: every program that has a meaning and is well formed is
  accepted.
- **Stack overflow (w8-4).** Very deep recursion aborts a real binary with the same exit
  status as a panic. Not a rule; documented in milestone-1.md, and the test harness has to
  tell the two apart.

Not changed: no level objects if `main` returns a value that needs dropping. `WTProgram`
requires `main` to return `()`, so this cannot happen in an accepted program.

Redone: one test and two proof steps in the elaborator; W6's leak-check step.

## Considered, no change: names are arbitrary strings (w8-7, 2026-12-16)

The rules accept a tree with a variable named `fn` or `1x`. Such a tree has no source
text. Decision: the spec stays as it is, and it is the **parser's** duty that every name
is a Rust identifier and not a keyword; W1 tests this. For stretch goal S2 the statement
will need that condition on the names of the tree.

## 3. Easier to read, same meaning (2026-12-16, from W8's readability notes)

Comments and names only: a short guide to the Lean notation and a better explanation of
fuel at the top of `Basic.lean`, comments on the hard rules, and three renames in
`Elab.lean` (`exp` → `expected`, `reserved` → `notStructNames`, `bottoms` →
`reachesLeaf`). No definition changed, and no proof had to be touched.

Left for later, because they change definitions: named fields for `ElabProg`, splitting
`globals`, a helper for `buildStruct` (R4, R6, R12 in `spec-review.md`).

# Milestone 2

## Considered, no change: moves in dead code (p3-1, 2026-12-17)

`return; let y = x; let z = x;` is accepted by rustc, which drops unreachable code before
borrow checking, and rejected by us. This only rejects more, and only for code that never
runs. Decision: keep the rule, and list it in `milestone-2.md`.

## Considered, no change: `if let _ = e` (p1-1, 2026-12-17)

The parser turns it into a `match` with an arm after `_`, which the rules refuse. rustc
accepts it with a warning. Decision: keep the rule and list it in `milestone-2.md`.

## Second review (p8-1, p8-2, 2026-12-17): no rule changed

The review (`spec-review-2.md`) compared 194 programs with rustc at all three levels and
found none that we accept and rustc rejects, and none that behaves differently.

- p8-1: `mut _` and the difference between `V` and `V()` are, like w8-7, the parser's duty.
  A proof about the parser and printer has to exclude `mut _`.
- p8-2: the missing restrictions are now listed in `milestone-2.md`. No change of rules.
- Wording notes R1, R2, R4 and R6 to R15 are applied, or were already covered by a comment.
  Only comments changed. R3 (an inductive type instead of two booleans) and R5 (two
  functions named `takesAll`) are not: the comments explain both well enough.

## Frozen for the proofs of milestone 2 (2026-12-17)

From here on, a rule changes only because of a counterexample, as in milestone 1.

## p7-1 and p7-2 (2026-12-17): no rule changed

Found by the random broken programs, after the freeze. Both reject more than rustc, and only
programs with code that can never run: an assignment to a variable without `mut` there, and
`{ return 7; 8 };` as the last statement of a function. Listed in `milestone-2.md`.
