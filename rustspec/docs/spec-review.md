# Review of the milestone 1 spec (W8)

Reviewer: W8. Spec reviewed: `RustSpec/Spec/` as frozen at `f0b9b174`, then re-checked
after spec change 1 (`76006ffb`) and spec change 2 (`27aab8ae`). Reference: rustc
1.95.0, `--edition 2021 -C panic=abort -C overflow-checks=on --cap-lints allow`, and
the Rust Reference shipped with it (`rust-docs`).

## Summary

- **Seven issues filed**, `docs/spec-issues/w8-1.md` .. `w8-7.md`. The two that made us
  accept programs rustc rejects or runs differently (w8-1, w8-2) and three of the
  others are fixed by spec changes 1 and 2; w8-4 is documented as not modelled; w8-7
  (low) is left to the parser (see `spec-changes.md`).
- **Everything else in Basic, Core, Typing, Surface and Elab agrees with rustc** on
  every program tried: 118 rustc programs, about 45 of them translated to Core
  by hand and run with `Core.run`, and 57 run end to end through the real
  `elaborate`, `checkProgram`, `Core.run` and `lowerDrops`/`Drops.run`. Evaluation order
  (including the places whose base changes during the right side), drop order,
  arithmetic edge cases, literal typing, expected types, mutability and name spaces
  all match.
- **The theorem statements are the right ones** after change 2, with two remarks below
  (`DropsCorrect` quantifies over ill-typed programs; `main`'s result is not
  checked). No constructor binds a variable by accident (all printed and read).
- **Readability**: section 4 lists the places the owner will stumble on, with rewrites.

### How to re-run

```bash
cd rustspec; export PATH=$HOME/.elan/bin:$PATH TMPDIR=<scratch>
docs/spec-review/run-rustc.sh                    # all rustc programs: status and output
lake build
for f in Eval Pipeline Accepts Sanitizers Statements; do lake env lean docs/spec-review/$f.lean; done
```

All five Lean files check silently (every `#guard` holds, every proof goes through) on
`a978c749`. The `#guard`s state rustc's output, so a disagreement is an error.

| File | What it holds |
|---|---|
| `docs/spec-review/rs/*.rs` | the rustc programs (`e*` order and drops, `a*` arithmetic, `t*` literal typing, `n*` names, `m*` mutability, `p*` panics, `x*` other) |
| `docs/spec-review/run-rustc.sh` | compiles and runs them with the reference flags |
| `docs/spec-review/Eval.lean` | hand translations into Core, run with `Core.run`, compared with rustc's output |
| `docs/spec-review/Pipeline.lean` | the same programs as Surface trees, through `elaborate`, `checkProgram`, `Core.run`, `lowerDrops`, `Drops.run` |
| `docs/spec-review/Accepts.lean` | proofs of `ElabProg` and `WTProgram` for concrete programs (shows the hypotheses are satisfiable, and was the proof for w8-1, w8-2, w8-5) |
| `docs/spec-review/Sanitizers.lean` | the Flat leak-check counterexample (w8-3), now caught |
| `docs/spec-review/Statements.lean` | `CompilerCorrect (fun _ => none)` holds; `CompilerComplete (fun _ => none)` does not |

## 1. Every rule and definition

Columns: **compared with** names the Rust Reference section (`R:`) and the rustc
programs (`rs/` names, prefix omitted); **verdict** is *agrees*, *rejects more*
(we reject a program rustc accepts; allowed when it follows from the documented
subset or the inference rule), or an issue number.

### Basic.lean

| Definition | Compared with | Verdict |
|---|---|---|
| `IntTy.min/max/signed/inRange` | R: types/numeric; `a05` `a06` `a07` `a15` `a16` `a18` | agrees |
| `Ty`, `Ty.isCopy` (int, bool, `()` are Copy; structs, boxes move) | R: special-types-and-traits (Copy); `e13` `e19` `x04` `x07` | agrees (structs have no `derive(Copy)` in the subset) |
| `Val`, `Val.needsDrop`, `Val.isCopy`, `hole` | Drops/Flat use | agrees; `needsDrop` is true for every struct, even one with nothing to drop. That is consistent across levels (it costs fuel at all three) |
| `Slot` (`absent` / `moved` / `live`), `Env`, `Env.ofArgs` | Core use | agrees |
| `Event`, `Trace` (newest first), `Obs` | `println!` of integers and `bool` | agrees; see readability R1 for "newest first" |
| `Res`, `M` and its operations | Lean | correct |
| `checked` | R: operator-expr, int-overflow; `a05`..`a07` `a10` `a11` `a16` `a18` | agrees (overflow panics, also when rustc could see it at compile time: `--cap-lints allow` turns `arithmetic_overflow` and `unconditional_panic` into run-time panics, `a10`..`a14`) |
| `evalUn .neg` (signed only, `-MIN` panics) | R: int-overflow.unary-neg; `a03` `a14` | agrees |
| `evalUn .not` (bool only) | `t15` | rejects more: rustc's `!5` is bitwise not (`-6`); typing rejects it |
| `evalInt .div` (truncates, `/0` and `MIN / -1` panic) | R: arith-logic (`/` truncates), int-overflow.div; `a01` `a04` `a08` `a12` `a13` | agrees |
| `evalInt .rem` (sign of the dividend, `%0` and `MIN % -1` panic) | R: "remainder defined with truncating division ... same sign as the dividend"; int-overflow.div ("`/` or `%` ... smallest integer ... `-1`"); `a02` `a04` `a09` `a17` | agrees |
| `evalInt` comparisons, `evalBin` | `e02` `x08` `t16` | agrees; `<` etc. on `bool` rejects more (`t16`) |
| `printVal` | `println!("{}", ..)` everywhere | agrees (decimal, `true`/`false`) |
| `Proj`, `Place`, `Val.read`, `Val.write` | Core use | correct |
| `buildStruct` (evaluate in written order, store in declaration order) | R: struct-expr ("evaluated in the order written"); `e04` `e11` | agrees |
| `Handlers`, `Handlers.outOfFuel`, fuel | `Eval.lean` (fuel section) | correct; fuel bounds the *nesting depth* of calls and drops, not the number of steps (100 sequential calls run at fuel 2). See readability R5 |
| `dropAll`, `dropGlue` (`Drop::drop` first, then fields in declaration order, then the box's content) | R: destructors ("The fields of a struct are dropped in declaration order"); `e11` `e17` `e18` `e24` `m06` `x03` | agrees, including a `Drop` impl that assigns droppable fields (the new value is dropped afterwards, `e18` `m06`) |

### Core.lean

| Definition | Compared with | Verdict |
|---|---|---|
| `Expr`, `Args`, `StructDef`, `FnDef`, `Program` | Elab output | correct |
| `readCopy`, `takeSlot` | `e13` `e19` | agrees |
| `declare` | Elab slot numbering (`Pipeline.lean`) | correct; slots are reused across sibling scopes, see R9 |
| `endScope` | R: destructors (drop at scope end unless moved); `e08` `e22` | agrees |
| `assignTo` (old value dropped after the right side, not at all if moved out) | R: expr.assign ("The assigned value operand is evaluated first, followed by the assignee expression ... first dropping the value at the assigned place, unless the place is an uninitialized local variable"); `e14` `e15` `e16` `e19` `e20` | agrees |
| `eval .bin` (left operand fully evaluated, its value kept, before the right) | R: expressions, operand order ("evaluated left to right"); temporaries for operands; `e01` `e02` (`x + { x = 5; x }` is 6) | agrees |
| `eval .call`, `evalArgs` | `e03` (`f(x, { x = 5; x })` is `f(1, 5)`) | agrees |
| `eval .mkStruct` | `e04` | agrees |
| `eval .boxNew` | `e07` `e24` | agrees |
| `eval .ite` | `x06` `e16` | agrees |
| `eval .letE` (value of the body survives, then `x` is dropped) | R: destructors (reverse order of declaration); `e08` (shadowing: `0 3 2 1`) `e12` `p02` `p05` | agrees |
| `eval .seq` (the statement's value is dropped at the `;`) | R: temporaries dropped at the end of the statement; `e12` `e13` (`x;` moves `x` and drops it at once, as the Reference's own `moved;` example) `x03` | agrees |
| `eval .assign` with a place whose base changes in the right side | `e05` (`s.a = { s = other; 1 }`: `1 100 2 2`), `e06` `e07` (`*b = { b = Box::new(2); 3 }`), `e20` `e21` | agrees: the place is resolved after the right side, in the new value |
| `eval .print` | all | agrees |
| `endParams` (last parameter first, after the body's locals) | R: destructors, "Scopes of function parameters" and the `patterns_in_parameters` example; `e09` `e10` | agrees |
| `runFn` | `e09` `e10` | agrees |
| `runDropImpl` (body, its result dropped, then `self` handed back for the fields) | `e11` `e17` `e18` `m06` `p03` | agrees |
| `handlers`, `run` | panic and fuel: `p01` `p03` `a*`; `Eval.lean` fuel section | agrees: a panic drops nothing (`-C panic=abort`); stack overflow is not modelled (w8-4) |

### Typing.lean

| Definition | Compared with | Verdict |
|---|---|---|
| `Ctx`, `Inits`, `Inits.both` | rustc's move checker: `e16` `e22` `e23`, rejected cases in `Pipeline.lean` | agrees (move on one side of an `if`, or in the right of `&&`, makes the variable unusable after; reassignment makes it usable again) |
| `PathTy` | field and box access | correct |
| `BinTy` | `evalBin` | correct |
| `HasTy.int/bool/unit` | | correct |
| `HasTy.copy`, `HasTy.move` | `e13` `e19`; use after move is rejected (`Pipeline.lean`) | agrees |
| `HasTy.neg/not/bin` | | correct |
| `HasTy.mkStruct` (every field once) | `g01` (E0063) `g02` (E0560) `g03` (E0062) | agrees |
| `HasTy.boxNew/call/ite/seq/print` | | correct |
| `HasTy.letE` (`Γ x = none`: fresh slot) | Elab numbering | correct for every elaborated program (each `let` gets the number of locals in scope, which is not in `Γ`) |
| `HasTy.assignVar` (no requirement on `I x`; reinitializes) | `e15` `e19` `e20` | agrees |
| `HasTy.assignPath` (root must be initialized *after* the right side) | `m05` (E0382 "assign to part of moved value"), `e20` `e21` (move then reinitialize inside the right side: accepted by rustc) | agrees |
| `keepsSelf` | `Drop::drop(&mut self)` cannot move or replace `self` | agrees (Elab never produces a violation; `*self = ..` rejects more) |
| `WTFn`, `WTDropImpl`, `WTProgram` | | correct; satisfiable (`Accepts.lean` proves it for a program); allows harmless nonsense (struct types out of range, recursive structs) that has no values |

### Surface.lean

| Definition | Compared with | Verdict |
|---|---|---|
| `STy`, `SPlace`, `SBinOp`, `SExpr`, `SFields`, `SArgs`, `SBlock`, `SParam`, `SItem` | the subset in `milestone-1.md` | covers it; names are any `String` (w8-7) |
| `SExpr.int` with `neg` | R: literal-expr and int-overflow ("these most negative expressions are also ignored by the overflowing_literals lint"); `a15` `a19` | agrees; rustc also folds `-(2147483648)` and `- 2147483648` to `i32::MIN` (`a19`). If the parser produces `.un .neg` for the parenthesized form, we reject it: rejects more |
| `SBlock.stmt false` (no `;`) | Rust statement grammar | was w8-5 (any `()` expression); fixed by change 2 (`SExpr.isBlockLike`) |

### Elab.lean

| Definition | Compared with | Verdict |
|---|---|---|
| inference rule (left to right, literal takes the expected integer type, else `i32`) | R: literal-expr ("If the integer type can be uniquely determined from the surrounding program context ... Otherwise ... `i32`"); `t01`..`t13` `t17` | agrees where accepted (checked that every `some T` passed as expected type is enforced by the rule that passes it, so a literal never gets a type rustc would not give it). Rejects more: literal on the left fixed by the right (`t05` `t06`), type fixed by a later use (`t07`), `else` branch fixing the `then` literal (`t08`), `5 / z` with `z: u64` (`a08`), all from the documented rule |
| `Globals`, `struct?`, `fn?` | | correct |
| `reserved` (struct names only) | `n11` (`Option`, `Vec`, `Some`, `main`, `Copy` as struct names), `x09` | agrees; rejects more for `struct u8 {..}` (`x09`), `struct String`, etc., which rustc allows |
| `notVariables` (since change 1) | `n03`..`n08` `n13` `n14` `n15` `n20` `n21` | fixes w8-1, w8-2; `Box`, `String`, `Vec`, `Option`, `drop`, `size_of` stay usable as variables, as in rustc |
| `resolveTy`, item name helpers | | correct |
| `mentions`, `acyclic` | recursive structs | rejects more: also `struct A { b: Box<A> }` (legal Rust, but no value can be built without enums) |
| `globals` (duplicate items, fields, parameters, Drop impls; unknown types) | `g04` (E0428) `g05` (E0124) `g06` (E0415) `g07` (E0425) `g09` (E0119) | agrees |
| `Local`, `Locals.find/push` | shadowing: `e08` `e10` `n17` | agrees |
| `FieldOf` (auto-deref through boxes) | R: field-expr autoderef; `e07` `e24` `m06` | agrees |
| `ElabP` | `*b`, `s.a`, `b.a`, `(*b).a`, `self.b.c` | agrees |
| `litTy`, `litVal`, `expBox` | see inference rule | agrees |
| `ElabE.int` | `a15` `t14` (E0600: `-` on `u8`), out-of-range literals (`t09`: rustc prints `-1294967296` under `--cap-lints allow`) | agrees; rejects out-of-range literals, which rustc only lints |
| `ElabE.copy`, `ElabE.move` (whole variables only, never `self`) | `e13` `e19`; moving out of a box or a field is out of the subset | agrees |
| `ElabE.neg` | `t14` | agrees |
| `ElabE.not` | `t15` | rejects more (`!` on integers) |
| `ElabE.arith`, `ElabE.cmpInt`, `ElabE.cmpBool` | `t04` (`1 + x`, `x: u8`, expected `u8`: panics as `u8`) `t17` (`let x: i64 = 2147483647 + 1` is `2147483648`) `t05` `t16` | agrees; rejects more as listed |
| `ElabE.and/or` (short circuit as `if`) | R: lazy boolean ("only evaluates its right-hand operand when..."); `e23` | agrees |
| `ElabE.structLit` | `e04` `e11` | agrees |
| `ElabE.boxNew` (expected type of the content) | `t01` | agrees |
| `ElabE.call` (a local hides the function) | `n01` `n02` (E0618) `n09` `n10` `n12` `n16` `n19` | agrees |
| `ElabE.ite` (else expects what the `if` expects, else the `then` type) | `t02` `x06` `t08` | agrees; rejects more (`t08`) |
| `ElabE.ifOnly` (branch must be `()`) | `g08` (E0317) | agrees |
| `ElabE.block` | `t03` `p02` `p05` | agrees |
| `ElabE.assign` (`mut` on the root variable, never `self` as a whole) | `m01` (E0384) `m02` `m03` `m07` (E0594) `m04` `m08` `m06` | agrees |
| `ElabE.print` (no expected type) | `t09` | agrees |
| `ElabFs`, `ElabAs` | `t10` `t11` | agrees |
| `ElabB.nil/tail/stmt` | `e12` | agrees |
| `ElabB.stmtNoSemi` | `p04`, `x11` | was w8-5, fixed by change 2 |
| `ElabB.letS/letTy` | `n03`..`n08` `n13` `n14` | was w8-1, w8-2, fixed by change 1; w8-7 open (keywords) |
| `paramLocals`, `selfLocals`, `ElabFn` | `e09` `e10` `m08` `n08` | agrees |
| `ElabStruct`, `Pairwise₂`, `ElabProg` | | correct; functional (at most one Core program per source), as `ElabCorrect` requires |

### Drops.lean, Flat.lean (compared with Core, for question 2)

| Definition | Verdict |
|---|---|
| `Drops.endClean`, `storeAt`, `dropAt`, `expectUnit` | catch every leak and double drop I could construct: overwriting or ending the scope of something that needs a drop, dropping a hole or a moved variable, reading a hole |
| `Drops.eval`, `runFn`, `handlers` | no gap: every variable comes from `letE` (checked at its end) or is a parameter (checked by `endParams`) |
| `Flat.exec`, `allClean`, `runFn` | was w8-3 (`slots` trusted); since change 2 `FnDef.bound` is computed and covers every slot a statement or operand names |
| `run` at all levels | the value `main` returns is not checked; harmless because `WTProgram` makes it `()` (left alone by change 2) |

### Statements.lean

| Statement | Verdict |
|---|---|
| `ElabCorrect` | right: the `↔` also makes `ElabProg` single-valued and decidable, both true |
| `CheckSound`, `CheckComplete` | right |
| `Safety` | right; hypothesis satisfiable (`Accepts.lean`) |
| `FuelMono` | right; the `≠ .stuck` hypothesis is not needed (a stuck run stays stuck with more fuel) but harmless |
| `DropsCorrect`, `FlatCorrect` | right and strong (equal observation at *every* fuel, so a timeout never hides a difference). Note: they cover ill-typed Core programs too, so a lowering may not trust the type written in `letE` (W5's does not) |
| `CompilerCorrect` | was w8-6 (true for a compiler that accepts nothing); `CompilerComplete` added by change 2 |

## 2. Findings, by severity

1. **w8-1, high, fixed (change 1).** `let Some = 1; println!("{}", Some);` (also
   `None`, `Ok`, `Err`, and parameters) was accepted and printed `1`; rustc: E0530 /
   E0308. Proved accepted in `Accepts.lean` before the fix; rejected by `elaborate`
   after it.
2. **w8-2, high, fixed (change 1).** `_` was an ordinary variable. rustc drops
   `let _ = D{1};` at once (`1 0`, we gave `0 1`) and `let _ = x;` does not move `x`
   (`0 2 1`, we gave `0 1 2`).
3. **w8-3, medium, fixed (change 2).** Flat's leak check trusted `FnDef.slots`; a
   flattening that never drops a box and says `slots := 0` had the same observation
   as the Drops program at every fuel.
4. **w8-6, medium, fixed (change 2).** `CompilerCorrect (fun _ => none)` is provable;
   nothing frozen said the composed compiler accepts anything.
5. **w8-4, medium, documented (change 2).** Deep recursion (`f(100000000)`) and a
   `Drop` impl that builds its own type: rustc aborts with *stack overflow*, exit 134,
   the same status as a panic; the spec finishes or times out. Not a rule; W7 must tell
   the two apart.
6. **w8-5, low, fixed (change 2).** Statements without `;` were allowed for any `()`
   expression (`println!(..) println!(..)`), which is not Rust.
7. **w8-7, low, open.** Names are any string: `let fn = 1;`, `let true = 1;`,
   `let crate`, `"1x"`, `""` are accepted by the rules; rustc rejects the printed
   forms. Parser traps: `struct S;` is not `struct S {}` (a unit struct is a value, so
   `let S = 1;` is E0308), and `r#x` is the same identifier as `x`.
8. **Not filed, design notes.**
   - `DropsCorrect`/`FlatCorrect` quantify over all programs whose run is not stuck,
     not only well-typed ones. Example: Core `letE 0 i32 (E {}) ()` with `E: Drop`
     runs the drop; a lowering that skips drops of variables declared `i32` would be
     stuck. So the lowering must decide drops at run time (flags), never from the
     declared type. W5's lowering does this (`Sanitizers.lean`, `illTyped`: Core and
     the lowered program both print 42); worth one sentence in Statements.lean.
   - `main`'s result is never checked for a leak (`Sanitizers.lean`, `mainLeaksD`):
     harmless while `WTProgram` requires `()`.
   - `Drops` cannot express "drop each field, then forget the shell" (a struct whose
     fields are all holes still `needsDrop`, and dropping it hits the holes;
     `Sanitizers.lean`, `shellD`, is stuck). Not needed
     in milestone 1 (only assignment drops a field, and it refills it); it will be
     needed for partial moves.
9. **Rejects more, not issues** (rustc accepts; we reject; allowed): left-to-right
   inference (`t05` `t06` `t07` `t08` `a08`); `!` on integers (`t15`); `<` on `bool`
   (`t16`); `-(2147483648)` if parsed as negation of a literal (`a19`); out-of-range
   literals that rustc wraps under `--cap-lints allow` (`t09`); struct names that
   shadow primitives (`x09`); recursive structs through `Box`; `println!` of a `Box`
   (`x10`); `*self = ..` in a `Drop` impl. The first two of these are inside the
   subset as `milestone-1.md` words it ("`! -`", "comparison"); say in the subset that
   `!` is for `bool` only and `<` etc. for integers only.

## 3. The theorem statements (question 2), details

- **No accidental binders.** I printed every inductive and structure of the spec
  (`#print`) and read the type of each constructor: every implicit variable is one the
  rule means to quantify (the unused field name `g` in `FieldOf.here` and
  `ElabFs.cons` is harmless).
- **Satisfiable hypotheses.** `Accepts.lean` proves `ElabProg` and `WTProgram` for real
  programs, and `Pipeline.lean` runs 34 accepted programs through the merged passes.
- **`stuck`.** `Safety` says well-formed Core never gets stuck, so the `≠ .stuck`
  hypotheses of `DropsCorrect` and `FlatCorrect` are always met in the compiler's use.
- **`timeout`.** Every correctness statement is an equality at *every* fuel, including
  the trace at a timeout, so a lowering cannot hide a difference behind a timeout. A
  forgotten drop of a value is observable through fuel only when that drop is the first
  thing to run out (dropping anything non-`Copy` at fuel 0 times out), which is why the
  leak checks are still needed (w8-3).
- **Sanitizers.** After change 2 I found no leak or double drop the Drops or Flat
  interpreters miss, apart from `main`'s result (above).
- **What is not stated (by design).** Nothing relates Core to rustc; that is W7's
  testing, and section 1 is the hand-run part of it.

## 4. Readability (question 3)

The owner reads the spec by hand and does not know Lean well. In order of how much
they would help:

**R1. `Trace` is newest first** (`Basic.lean`). Every reader has to remember to read
traces backwards, and every test reverses them. Rewrite: keep the list oldest first and
append, or add right under the definition: "`[.int 3, .int 2, .int 1]` means the
program printed 1, then 2, then 3."

**R2. A short "how to read this Lean" box** at the top of `Basic.lean` or in
`milestone-1.md`, covering the eight notations the spec uses:
`⟨x, []⟩` (build a structure: here the place `{ slot := x, path := [] }`),
`.int t i` (a constructor of the expected type), `xs[i]?` (the `i`-th element, or
`none`), `(·.name = s)` (the function `fun d => d.name = s`), `← m` inside `do`
(run `m` and use its result), `a <|> b` (`a` if it is `some`, else `b`),
`∀ x ∈ xs, ...`, and implicit arguments (any unbound name in a rule, like `Γ` or `T`,
means "for every").

**R3. Name the expected type** (`Elab.lean`). `exp` reads as "expression" or
"exponent". Rename it `expected`, and replace `exp <|> some T` in `ElabE.ite` by a
named helper:
```lean
/-- The `else` branch expects what the whole `if` expects; if that is nothing,
the type of the `then` branch. -/
def elseExpected (expected : Option Ty) (thenTy : Ty) : Option Ty :=
  match expected with | some T => some T | none => some thenTy
```

**R4. `ElabProg` is one field holding six facts** (`Elab.lean`). Its only field is
called `globals` but holds everything. Rewrite as named fields:
```lean
structure ElabProg (prog : SProgram) (P : Core.Program) : Prop where
  G : Globals
  globals : globals prog = some G
  structs : Pairwise₂ (fun (i, d) c => ElabStruct G prog i d c) (G.structs.enum) P.structs
  fns     : Pairwise₂ (ElabFn G) (prog.filter (·.fnName?.isSome)) P.fns
  main    : G.fn? "main" = some P.main
  mainSig : ∃ m, G.fns[P.main]? = some m ∧ m.params = [] ∧ m.ret = .unit
```
(`G` as a field of a `Prop` structure needs `∃`, so in practice: a structure
`ElabProgWith G prog P` with these fields, and `ElabProg prog P := ∃ G, ElabProgWith G prog P`.)

**R5. What fuel means** (`Basic.lean`, first paragraph). "Only a function call or a
drop uses fuel" suggests a budget that each call spends. In fact fuel bounds how
deeply calls and drops *nest*: 100 calls in a row run with fuel 2 (`Eval.lean`). Add:
"With fuel `n`, a chain of `n` calls or drops nested inside each other runs out. A
program that recurses forever times out at every fuel; any other program finishes for
some fuel."

**R6. `buildStruct`** (`Basic.lean`) is one dense line
(`(List.range vs.length).mapM (fun i => (order.idxOf? i).bind (vs[·]?))`). Add an
example to the comment: "`S { b: e₁, a: e₂ }` with `struct S { a, b }`: `order = [1, 0]`,
the values come as `[v₁, v₂]`, and the struct is stored as `[v₂, v₁]`." Or define the
field lookup by name:
```lean
/-- The value written for field `i`: the one at the position where `order` says `i`. -/
def valueOfField (order : List Nat) (vs : List Val) (i : Nat) : Option Val :=
  match order.idxOf? i with | some k => vs[k]? | none => none
```

**R7. `Core.assignTo`** reads the frame twice (`(← M.get)` in the `match` and again in
the branches) and the reader has to know that `M.lift` cannot change it. Rewrite with
one `let ρ ← M.get` and a comment: "the drop runs in its own frame, so `ρ` is still
current afterwards"; add "a moved-out variable can be assigned as a whole, never in
part" above the `| _, _ => M.stuck` case.

**R8. `keepsSelf`'s double negation** (`Typing.lean`):
`(p.slot != 0 || !p.path.isEmpty)` → `!(p.slot == 0 && p.path.isEmpty)` with the
comment "not `self = ..`".

**R9. Slot numbering** (`Elab.lean`, `Locals`). "The next free slot is the length" is
right, but the consequence surprises: in `let x = { let y = 1; y };` both `x` and `y`
get slot 0, and two sibling blocks reuse the same slots. One sentence: "A slot is
reused once its variable's scope has ended; `HasTy.letE`'s `Γ x = none` checks that
this never clashes."

**R10. Two name lists** (`Elab.lean`). `reserved` applies to struct names only, while
its comment says "a program may not redefine them"; functions *may* be called `u8`.
Rename it `notStructNames` (or say "struct names") next to `notVariables`.

**R11. `acyclic`** (`Elab.lean`): the helper `bottoms` and the counting argument are
hard to check by eye. Rename to `reachesLeaf` and spell out: "`reachesLeaf k s`: every
path of struct fields starting at `s` ends within `k` steps. With `n` structs, a path of
`n + 1` steps must repeat a struct, i.e. go around a cycle."

**R12. `globals`** uses `filterMapM` with branches returning `some none` ("fine,
nothing here"), which is hard to read. Split it: first `prog.filterMap` to collect the
struct items, then `mapM` to resolve their field types.

**R13. The judgements' argument lists.** `HasTy P Γ I e T I'` and
`ElabE G Δ exp s c T` have six arguments each. The headers explain them; repeat a
one-line reading above the three trickiest constructors (`HasTy.letE`,
`HasTy.assignPath`, `ElabE.ite`), e.g. for `letE`: "the body sees `x`; afterwards `x`
is out of scope, so it no longer counts as holding a value".

**R14. `Core.Expr.letE x ty init body`**: the comment `let x: ty = init; body` hides
that `body` is the *rest of the block*. Say so; it is why `letE` is an expression.

**R15. `SExpr.int`'s `neg` flag** (`Surface.lean`): "with the `-` written directly
before it" leaves `- 5` and `-(5)` open. Say: "`neg` is set when the literal is the
operand of a unary minus, as for `-5`; that is how `i32::MIN` can be written. Whether
the parser also sets it for `-(5)` only matters for `MIN`, which rustc accepts both
ways."

**R16. Small things.** In `Typing.lean` the module comment joins two sentences on one
long line ("...side of an `if`. This one judgement is both...");
`FuelMono`'s `(∀ tr, Core.run n P ≠ .timeout tr)` reads better as a helper
`Obs.finished`; `Drops.runFn` starts every flag at `false`, including the parameters'
(the lowering has to set them), which is worth a comment; `CompilerCorrect`'s
uniqueness clause follows from `ElabCorrect`, say "(restated for the reader)".
