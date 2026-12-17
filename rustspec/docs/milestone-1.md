# Milestone 1: a small Rust, specified, compiled and proved

Goal: a compiler for a small subset of Rust in which **the spec is the source of
truth**. Bugs are fixed in the spec, and the compiler is proved to follow it.

```
source text ──parse──> Surface ──elaborate──> Core ──lowerDrops──> Drops ──flatten──> Flat
                                              │check│
```

| Level | What it makes explicit |
|---|---|
| Surface | nothing: the program as written |
| Core | types, copy or move, implicit derefs, resolved names |
| Drops | every drop, and the flags that say whether one is needed |
| Flat | every intermediate result and the order of evaluation |

Core, Drops and Flat each have an interpreter that *is* their definition. The
Drops and Flat interpreters are also sanitizers: a double drop, a use of a dropped
value, or a leak is an error (`stuck`), not a silent success.

## Assumptions made without asking (Shuai: please confirm or correct)

1. **Simple inference.** Type information flows left to right only. `Vec::new()`
   style "known later" inference is rejected, not guessed.
2. **No borrow checker.** There are no references in this milestone, apart from
   `&mut self` in `Drop`. Use after move *is* checked.
3. **Safe Rust only.** No C++ output: the result is the Flat IR and its interpreter.
4. **Panic aborts** (`-C panic=abort`), so nothing is dropped after a panic.
   Unwinding comes later.
5. `impl Drop` and `println!("{}", x)` are in the subset although we had not
   discussed them: without them, drop order cannot be observed at all.
6. The spec is written as plain Lean functions and inductive rules. The custom
   `rule` notation is a time-limited experiment at the end (stretch goal S1).

## The subset

Every accepted program must be a real Rust program: the reference is rustc 1.95.0,
edition 2021, `-C panic=abort -C overflow-checks=on --cap-lints allow`.

**In:** `u8 i32 i64 u64 bool ()`; structs with named fields; `impl Drop`; `Box<T>`,
`Box::new`; functions and recursion; `let` / `let mut` with or without a type;
shadowing; assignment to variables, fields and `*b`; blocks; `if` / `else if` /
`else`; arithmetic, comparison, `&& || ! -`; `println!("{}", e)` for integers and
`bool`; field access through `Box` without writing `*`; line and block comments.

**Out (must be rejected, never mistranslated):** references, generics, traits other
than `Drop`, enums, `match`, loops, `return`, closures, macros, modules, casts,
compound assignment (`+=`), tuples, `let x;` without a value, moving out of a field
or a box (partial moves), places inside temporaries (`f().x`), recursive structs,
`unsafe`.

## What is proved, tested, trusted

| Part | Status in milestone 1 |
|---|---|
| Elaboration, checker, safety, both lowerings, whole compiler | **Proved**: the statements in `RustSpec/Spec/Statements.lean` |
| The spec matches real Rust | **Tested** against rustc; cannot be proved |
| Parser | **Tested**: print and reparse, and against rustc |
| Running out of stack | **Not modelled**: the interpreters recurse as deep as the fuel allows, while a real binary may abort with a stack overflow (also exit status 134). The test harness must count this separately from a panic |
| Lean's kernel and compiler, rustc as the reference | **Trusted** |

## Changing the spec

`RustSpec/Spec/` is frozen; `scripts/spec.sha256` records it and the gate checks it.

- A proof that does not go through is **not** a reason to change the spec.
- The only reason is a **counterexample**: a concrete program where the spec
  disagrees with rustc, or a concrete input that makes a statement false.
- Workers never edit `RustSpec/Spec/`. They write the counterexample to
  `docs/spec-issues/<name>.md` and report it. The coordinator decides, records the
  decision in `docs/spec-changes.md`, updates the hash, and re-runs everything that
  depends on the change.

## Fixed names

| Name | Type | File |
|---|---|---|
| `RustSpec.parseProgram` | `String → Except String Surface.SProgram` | `RustSpec/Impl/Parser.lean` |
| `RustSpec.printProgram` | `Surface.SProgram → String` | `RustSpec/Impl/Print.lean` |
| `RustSpec.elaborate` | `Surface.SProgram → Option Core.Program` | `RustSpec/Impl/Elab.lean` |
| `RustSpec.checkProgram` | `Core.Program → Bool` | `RustSpec/Impl/Check.lean` |
| `RustSpec.lowerDrops` | `Core.Program → Drops.Program` | `RustSpec/Impl/LowerDrops.lean` |
| `RustSpec.flatten` | `Drops.Program → Flat.Program` | `RustSpec/Impl/Flatten.lean` |
| `RustSpec.compile` | `Surface.SProgram → Option Flat.Program` | `RustSpec/Impl/Compile.lean` |
| `RustSpec.Theorems.*` | one theorem per statement | `RustSpec/Proofs/*.lean` |

Command line: `rustspec run [--level core|drops|flat] [--fuel N] FILE.rs` prints one
event per line. Exit status: 0 finished, 134 panic, 2 rejected (stderr says by which
phase), 3 out of fuel, 4 stuck. `rustspec dump --level L FILE.rs` prints a level.

## Work packages

| | Package | Files | Done when |
|---|---|---|---|
| W1 | Parser, printer, command line | `Impl/Parser`, `Impl/Print`, `Main.lean` | every in-subset construct parses; everything on the "out" list is rejected; `parse (print p) = p` on generated programs |
| W2 | Elaborator | `Impl/Elab`, `Proofs/Elab` | `Theorems.elabCorrect` |
| W3 | Checker | `Impl/Check`, `Proofs/Check` | `Theorems.checkSound`, `Theorems.checkComplete` |
| W4 | Safety | `Proofs/Safety` | `Theorems.safety`, `Theorems.fuelMono` |
| W5 | Writing out the drops | `Impl/LowerDrops`, `Proofs/LowerDrops` | `Theorems.dropsCorrect` |
| W6 | Flattening | `Impl/Flatten`, `Proofs/Flatten` | `Theorems.flatCorrect` |
| W7 | Testing against rustc | `difftest/` | see below |
| W8 | Independent review of the spec | `docs/spec-review.md` | every rule compared with the Rust Reference and with rustc runs; issues filed with counterexamples |
| C | Integration (coordinator) | `Compile`, gate | `Theorems.compilerCorrect`, `Theorems.compilerComplete`; the gate passes |

W1 to W8 only depend on `RustSpec/Spec/`, so they run at the same time.

**W7 in detail.** A generator makes random programs of the subset that rustc should
accept, biased toward moves, conditional moves, shadowing, nested scopes, nested
assignment, and `Drop` impls that print. For each program, the output and exit status
must agree between the rustc binary and all three interpreters. A second generator
breaks valid programs (use after move, wrong type, missing `mut`, duplicate names):
whatever we accept, rustc must accept. Failures are shrunk automatically. The harness
proves its worth on **seeded bugs**: copies of the spec with one rule broken, such as
dropping before evaluating in `p = e`, dropping fields in reverse, or dropping
variables in declaration order. It must catch every one.

## Definition of done

`scripts/gate.sh` passes, run by the coordinator on a clean checkout:

1. `lake build` succeeds with no warning about `sorry`, and the root imports every module.
2. The spec files match `scripts/spec.sha256`.
3. `scripts/Gate.lean` type-checks: each theorem proves exactly its frozen statement for
   the real passes, and uses no axioms beyond `propext`, `Classical.choice`, `Quot.sound`.
4. No `sorry`, `axiom`, `native_decide`, `unsafe`, `implemented_by`, `extern`, or
   `partial` in `Impl/` and `Proofs/` (the parser may use `partial`).
5. Every hand-written test passes, including those of the parser and the spec review; at least 5,000 generated valid programs agree with
   rustc, 2,000 broken ones are treated soundly, and all seeded bugs are caught.

**Result (2026-12-16): passed** on a clean checkout of `d6af3450`. In
addition, at `3b2d6bba`, 5,000 valid and 3,000 broken programs from a seed not used before
(`--seed 20261216`): no disagreement with rustc.

## Stretch goals, only after the gate passes

- **S1.** The `rule` notation: write typing, running and lowering of five constructs
  once each, generate the definitions, and prove them equal to the handwritten ones.
  Stop if it is not clearly more readable than plain Lean.
- **S2.** Prove `parse (print p) = p`.

## After milestone 1

Enums and `match`; partial moves and temporaries; references with two-phase places;
`return` and loops; generics and traits; unwinding; then C++ output.
