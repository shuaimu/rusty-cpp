# Milestone 2: loops and enums

Adds enums, `match`, loops and early exits to the language of milestone 1
(`milestone-1.md`), with the same guarantees: the nine statements in
`Spec/Statements.lean` keep their wording and must be proved again for the larger
language. The reference is the same rustc with the same flags.

## The subset grows by

- **Enums** with unit and tuple variants, also recursive through `Box`.
- **`match`** on enums and integers; `if let` and `while let`. Patterns are `_`, integer
  literals, and one variant whose fields are variables (also `mut x`) or `_`.
- **`loop`, `while`, `for x in a..b`**, `break`, `continue`, `return`.
- **Moving out of a box**: `*x`, which uses up the whole variable `x`.
- `+=` `-=` `*=` `/=` `%=` on integers. (Loops are awkward without them.)

**Still out, and must be rejected:** references, generics, traits other than `Drop`,
closures, tuples, casts, modules, `Option` and other library types; `impl Drop` for an
enum; struct variants `V { x: T }`; `derive`; `use E::*`; nested patterns, guards, `|`,
ranges and `@` in patterns, `bool` patterns, a plain variable as a pattern, struct
patterns, `let else`, `if let` chains; labels; `break` with a value; `a..=b` and all other
iterators; moving out of a struct field.

## Assumptions made without asking (Shuai: please confirm or correct)

1. `return`, `*x` on boxes, and `+=` are included although only loops and enums were
   agreed. `return` works like `break`; without `*x` no function could walk down a list.
2. **An arm takes all or nothing.** In `match e { E::B(x, _) => .. }`, Rust moves one field
   out and leaves the other in `e` until `e` goes out of scope. We reject an arm that
   moves some fields but leaves a field behind that is not `Copy`.
3. **A `match` on a temporary** (`match f() { .. }`) must not leave such a field behind at
   all. In Rust the rest of a temporary is dropped at the end of the whole *statement*.
4. **No early exit out of an operand, argument or field initializer**, as in
   `f(a, return)`. Rust then drops the arguments that are already computed.
5. A loop may go around at most as often as there is fuel (default 100,000); after that a
   run is reported as out of fuel, not as finished. Each loop counts for itself, so nested
   loops can run for a very long time before they run out.
6. Inference still goes left to right, with one exception: in `0..n`, the `0` gets the type
   of `n`. So `let x = if c { return 9 } else { 255 }; x` in a function that gives a `u8` is
   rejected: the `255` is already an `i32`.
7. Code that can never run, after `return`, `break` or `continue`, is still checked for use
   after move and for assignments to variables without `mut`. rustc checks only its types
   (`spec-issues/p3-1.md`, `p7-1.md`).
8. `if let _ = e` and `while let _ = e` are rejected (`spec-issues/p1-1.md`). rustc accepts
   them with a warning.
9. More that rustc accepts and we reject, found by the review (`spec-issues/p8-2.md`). None
   of it is common in real code:
   - exits in odd places: `let x = return;`, `Box::new(return)`, `0..(return)`, and
     `x = return 5;` or `{ return 7; 8 };` as the last statement of a function that gives a
     value (`p7-2.md`);
   - `match x { _ => .. }` when `x` has been moved;
   - using `x` in any arm of `match *x` when some arm moves, and `*x = ..` after `*x` was
     moved out;
   - an integer `match` without `_`, even if it lists every value; an arm that can never be
     reached, because it repeats another or follows `_`;
   - enums without variants, and variants with empty parentheses, `V()`;
   - a struct or enum named like a type of the standard library, such as `struct String`
     (from milestone 1, `spec-review.md`).

## How it is defined

- **Early exits** are a new outcome of running code, `Out.exit`, next to a normal result
  and a panic. `M.ensure` runs the end of a scope in both cases. `M.catchReturn` and
  `M.rounds` stop an exit; `M.noExit` forbids one.
- **Loops** use `Handlers.rounds`: at most as many rounds as there is fuel. All languages
  keep loops and `match` as structured code, so "same fuel, same observation" still holds.
- **The type `never`** belongs to expressions that do not finish. Core makes it explicit
  where one stands for a value of another type (`coerce`), so types stay unique.
- **Move checking in loops**: the rule asks for a set `L` of variables that hold a value at
  the start of every round. The checker has to find the largest one.
- **Drops**: an early exit has to clean up every scope it leaves *before* it exits. The
  Drops interpreter is stuck if a scope ends with something left to drop.

## Phases

Milestone 1 found its spec mistakes after the proofs were written. So this time:

- **Phase A: the spec against rustc, without proofs.** The passes are written and tested,
  the generators learn the new features, and an independent reviewer checks every rule.
  Ends when 5,000 generated programs agree and the review finds nothing new. The spec can
  still change. The proofs of milestone 1 do not build during this phase.
  **Ended on 2026-12-17:** 5,000 generated programs agree with rustc at all three levels,
  2,000 broken ones show no disagreement, and the review (`spec-review-2.md`) found no
  serious mistake.
- **Phase B: proofs.** The spec is frozen again, as in milestone 1. One worker per pass.
- **Done** when `scripts/gate.sh` passes on a clean checkout, with every check of milestone 1
  at the same amounts, plus planted bugs for the new features.

**Result (2026-12-17): passed** on a clean checkout of `31ceef04` in 22 minutes: nine
theorems, 5,000 valid and 2,000 broken programs without a disagreement, 31 of 31 planted
bugs caught. In addition, 5,000 valid and 3,000 broken programs from a seed not used before
(`--seed 20261217`): no disagreement with rustc. Later commits change only documents and
where a test script keeps its temporary files.

**Not covered:** no bug is planted in the parser or the checker. The programs that rustc
accepts and we reject were sorted by cause for seed 1 only.

## Work packages

| | Package | Phase A | Phase B |
|---|---|---|---|
| P1 | Parser, printer, command line | `Impl/Parser`, `Print`, `Driver`, `tests/parser` | |
| P2 | Elaborator | `Impl/Elab` | `elabCorrect` |
| P3 | Checker | `Impl/Check` | `checkSound`, `checkComplete` |
| P4 | Safety | | `safety`, `fuelMono` |
| P5 | Writing out the drops | `Impl/LowerDrops` | `dropsCorrect` |
| P6 | Flattening | `Impl/Flatten` | `flatCorrect` |
| P7 | Testing against rustc | `difftest/`, `tests/ok`, `reject`, `unsupported` | planted bugs |
| P8 | Spec review | `docs/spec-review-2.md` | statements |
| C | Coordinator | spec, merging | `compilerCorrect`, `compilerComplete`, gate |
