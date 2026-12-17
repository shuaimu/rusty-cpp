# Roadmap after milestone 2

A draft for Shuai to change. Milestones 3 and 4 are planned in some detail, the later ones
only in outline, because each one changes what we know about the next.

## What real code needs

`tools/census` lists the language features that each function uses, over 5,987 functions
outside tests in 13 crates of the transpiler's test matrix, `serde_json` and Rust's own
`alloc` library. How many of them use a feature:

| Feature | | Feature | | Feature | |
|---|---|---|---|---|---|
| methods | 93% | everyday syntax¹ | 40% | strings | 14% |
| generics | 89% | explicit lifetimes | 26% | slices, arrays | 11% |
| traits | 80% | `Vec`, `Rc`, ... | 25% | closures | 11% |
| references | 74% | `unsafe` | 20% | const generics | 4% |
| `Option`, `Result`, `?` | 41% | iterators | 17% | `dyn` | 1% |

¹ `usize` and other integer types, casts, tuples, richer patterns, `assert!` and `panic!`.

How many functions use only supported features after each milestone, in the order below:

| After milestone | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 |
|---|---|---|---|---|---|---|---|---|---|
| All | 0% | 1% | 5% | 23% | 38% | 49% | 59% | 73% | 98% |
| `tap` | 0 | 0 | 0 | 77 | **100** | 100 | 100 | 100 | 100 |
| `either` | 0 | 0 | 10 | 32 | 89 | 90 | 97 | 99 | 100 |
| `itertools` | 0 | 0 | 2 | 28 | 47 | 82 | 86 | 88 | 99 |
| `semver` | 0 | 12 | 19 | 35 | 41 | 42 | 67 | 80 | 92 |
| `arrayvec` | 0 | 0 | 2 | 4 | 4 | 4 | 4 | 91 | 98 |

What this says: no single feature opens the door. References, generics and traits together
are the core of real Rust, and until all three are there we can run almost no real code. So
milestones 3 to 5 are judged by their proofs and by generated programs, and the first real
crate comes after milestone 6.

The numbers are estimates. The scan looks at syntax only, does not follow calls, and does
not expand macros. A function counted as covered can still call one that is not.

## Milestones

| | Adds | Size | Main risk |
|---|---|---|---|
| 3 | References, borrow checking, methods | very large | the memory model and the borrow rules |
| 4 | Generics, `Option`, `Result`, `?` | medium | inference; copying code per type |
| 5 | Traits, operators, `derive` | very large | choosing the right impl |
| 6 | Everyday syntax, modules, macros; **first real crate** | large, easy to split | volume |
| 7 | Closures, iterators | medium | capture rules |
| 8 | Slices, arrays, strings | medium | ranges, bounds, UTF-8 |
| 9 | `unsafe`, raw pointers, const generics | very large | what counts as undefined behaviour |
| 10 | `Vec`, `Rc`, maps: compile `alloc` itself | large | size of the input |

C++ output is not in this table on purpose; see "Decisions".

### Milestone 3: references and methods

**In:** `&T`, `&mut T`, `&x.f`, `&mut *x`; references in parameters, results, structs and
locals; lifetime parameters and the usual elision; methods, `&self`, `&mut self`,
associated functions; automatic borrowing and dereferencing in method calls; `match` and
`if let` through a reference.

**New in the spec:**
- *Memory.* Today each function has private numbered variables. A reference has to point
  into another function's frame, so the semantics needs memory with addresses. Using a
  reference to something that is gone or moved is `stuck`.
- *Borrow rules.* A judgement that says which loans are active where. The theorem is:
  an accepted program never uses a dangling reference. Whether we reject everything that
  rustc rejects cannot be proved, only tested. Rejecting more than rustc is fine.
- *Temporaries.* `&make()` needs the real rules for how long a temporary lives. Milestone 2
  avoids the question; here it has to be answered.

**First step, before the plan is fixed: an experiment on paper and in Lean** with three
designs, on ten small programs each, half of them rejected by rustc:
1. memory with addresses, and a check of active loans at each point, like rustc;
2. the same memory, with simpler rules based on scopes, which reject more;
3. the functional view of the Aeneas project, where a `&mut` is a value that is given back
   at the end of the borrow. No addresses, so proofs are easier, but it is further from C++.

I expect 1, because `unsafe` in milestone 9 needs addresses anyway.

**Cost to expect:** memory changes every interpreter, so the proofs of milestones 1 and 2
have to be reworked, not only extended.

### Milestone 4: generics, `Option`, `Result`

**In:** type parameters on functions, structs, enums and impls; generic methods;
`Option<T>`, `Result<T, E>` and `?`; inference that can use later information
(`let mut x = None;`).

- A new pass makes one copy of each generic function per use, as rustc does, with the
  theorem that this keeps the behaviour.
- `Option`, `Result` and their methods are written in our own Rust subset as a small
  **prelude**, compiled like any other code. Nothing about them is built in. What needs
  closures, like `map`, waits for milestone 7.
- Inference becomes real unification. The spec says which typings are valid; the algorithm
  only has to be proved to find one that is, and the same one as rustc in tests.

### Milestone 5: traits

**In:** traits with default methods, associated types and constants, bounds, supertraits,
generic impls; operators (`Add`, `PartialEq`, `Deref`, `Index`, ...), `Clone`, `Copy`,
`From`; `derive` for the common ones; `Drop` for enums and generic types. No `dyn` yet.

- The heart is one rule: which impl does a trait bound select? The spec states it as a
  relation, and we prove that at most one impl can match.
- The old transpiler's most stubborn bugs are in this area, so it gets its own review and
  its own generator before any proof, as in phase A of milestone 2.

### Milestone 6: everyday syntax, and the first real crate

**In:** `usize` and all integer types, casts, tuples, constants, nested patterns, guards,
`|`, labels, `break` with a value, struct variants; `assert!`, `panic!`; modules, `use`,
visibility; macros, by running `cargo expand` first, as the transpiler does today.

- Many small, independent pieces: a good fit for many workers at once. Easy ones can move
  forward as fillers while a hard milestone waits for a decision.
- **Goal: `tap` compiles unchanged and passes its own tests**, then as much as possible of
  `either`.

### Milestones 7 to 10, in outline

- **7, closures and iterators.** A closure becomes a struct with its captured variables
  plus a trait impl, so it adds little to Core. `for` over any iterator. Goal: most of
  `itertools` and `indexmap`.
- **8, slices, arrays, strings.** References that carry a length; checked indexing. Goal:
  most of `semver`.
- **9, `unsafe`.** The theorems already have the right shape: "if the program has no
  undefined behaviour, the output behaves the same". What is new is deciding what undefined
  behaviour means for raw pointers; Miri can serve as the reference in tests. Goal:
  `arrayvec` and `smallvec`.
- **10, the standard library.** Compile Rust's own `alloc` instead of writing `Vec` and `Rc`
  by hand.

Later or never: `dyn` (1% of functions), threads, `async`, floating point, unwinding after
a panic.

## How every milestone runs

1. Scan and probe: what do the target crates use, and what does rustc really do?
2. Phase A: spec, unproved passes, tests against rustc, independent review.
3. Phase B: freeze the spec, prove.
4. Done when the gate passes on a clean checkout, including all earlier tests.

**The cost of the proofs, looked at after milestone 2.** The question was whether to
generate passes from the rules before milestone 3.

| | Milestone 1 | Milestone 2 | Growth |
|---|---|---|---|
| Spec, lines | 1,321 | 1,965 | 49% |
| Proofs, lines | 4,399 | 7,488 | 70% |

Each proof took its worker between 11 and 42 minutes, the statements did not change, and
the proof of the whole compiler needed no edit at all. So: **not needed before milestone
3.** Milestone 3 replaces the memory model, which touches every interpreter, so we look
again after its first experiment.

## Decisions for Shuai

1. **When does C++ come back?** Three choices:
   - *Early and small:* after milestone 3, a simple printer from Flat to C++, tested but not
     proved. It shows early whether our references and drops fit C++. **Recommended.**
   - *After milestone 6,* together with the first real crate.
   - *Last,* after the Rust side is complete.
2. **What is the C++ for?** If people only need to run it or call it through a small
   interface, printing Flat is enough. If C++ programmers should read it or use Rust's
   generics as C++ templates, then we must not copy generic code per type in milestone 4
   without also keeping the generic form. This one should be settled before milestone 4.
3. **Is `tap`, then `either`, the right first goal,** or is there a crate that matters more?
4. **Should code that never runs be checked like rustc does it?** We check code after
   `return`, `break` or `continue` for moves and `mut`; rustc checks only its types. In one
   run of 2,000 broken programs, this explains 103 of the 228 that rustc accepts and we
   reject. So far the decision was to keep it simple, since such code is rare when people
   write it. It is less rare in expanded macros, so milestone 6 at the latest should change
   it: dead code is checked for its types and then left out of Core (`spec-issues/p3-1.md`,
   option 1; also removes p7-1 and p7-2).

## Repeating the numbers

```bash
cd tools/census && cargo build --release --offline
target/release/census "refs,methods,lifetimes;generics,option/result;traits;small syntax,modules,own macros;closures,iterators;slices,strings;unsafe,const generics;std types;formatting,dyn;async,floats" NAME=SRC_DIR ...
```

The groups between `;` are milestones 3 to 10, then the rest. `SRC_DIR` is a crate's `src`.
