# rustspec

A compiler for a small part of Rust, written in Lean 4 and proved to follow a written
specification. The specification is the source of truth: when the compiler and the spec
agree but Rust behaves differently, the spec is what gets fixed.

    source text → Surface → Core → Drops → Flat
              parse    elaborate  lowerDrops  flatten

Surface is the program as written. Core makes every type, copy and move explicit. Drops
also writes out every drop, with flags for conditional moves. Flat is a simple
three-address form. There is no C++ output yet.

The language so far: integers, `bool`, structs, enums, `Box`, `Drop`, functions, `if`,
`match`, loops, and `break`, `continue` and `return`. Nothing is borrowed yet: there are no
references. `docs/milestone-2.md` lists what is missing and where we are stricter than Rust.

## Use

Needs [elan](https://github.com/leanprover/elan); it picks the Lean version from
`lean-toolchain`.

    export PATH=$HOME/.elan/bin:$PATH
    lake build
    .lake/build/bin/rustspec run FILE.rs                  # also --level core|drops|flat
    .lake/build/bin/rustspec dump --level flat FILE.rs    # also surface|core|drops

`run` exits with 0 (finished), 134 (panic), 2 (rejected), 3 (out of fuel) or 1 (usage).
Exit 4 means undefined behaviour; the theorems say that this cannot happen.

## Where things are

| Path | What |
|---|---|
| `RustSpec/Spec/` | The specification. Start with `Basic`, `Core`, `Statements`. |
| `RustSpec/Impl/` | The parser, the compiler passes, and `compile`, which joins the passes |
| `RustSpec/Compile.lean` | The theorem about `compile` |
| `RustSpec/Proofs/` | The proofs |
| `difftest/`, `tests/` | Comparison with rustc, and hand-written cases |
| `docs/milestone-1.md`, `milestone-2.md` | The plans, the supported subset, and what has to be trusted |
| `docs/roadmap.md` | What could come next, and what real crates need |
| `docs/spec-changes.md` | Every change to the spec, and why |
| `docs/spec-review.md`, `spec-review-2.md` | The independent reviews of the spec |

## Checks

    scripts/gate.sh           # everything, about 25 minutes
    scripts/gate.sh --quick   # fewer generated programs, no planted bugs

The gate checks that the spec matches `scripts/spec.sha256`, that each theorem proves
exactly the statement in `Spec/Statements.lean` without gaps, and that the compiler
agrees with rustc.

**Not proved:** the parser, the printer, the command line, and that the specification
matches real Rust. Tests cover these. The command line runs `compile`, the same function
that the theorems are about.

## Changing the spec

1. Find a program where the spec and rustc differ, and add it to `tests/`.
2. Change `RustSpec/Spec/`, then run `lake build`: Lean shows which passes and proofs
   no longer hold. Fix those.
3. Write the reason in `docs/spec-changes.md`, and update the checksums:
   `sha256sum RustSpec/Spec/*.lean > scripts/spec.sha256`.
4. Run `scripts/gate.sh`.
