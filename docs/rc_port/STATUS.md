# Rc port — ✅ Phase C smoke test passes on full transpiled body

`transpiled/rc_port/rc_port.cppm` (5107 LOC from `library/alloc/src/rc.rs`)
builds clean and powers `rusty::rc::Rc<T, A>` + `rusty::Rc<T, A>`. The
~20 codified patches in `post_transpile_patch.py` cover the surface;
`librc_port.a` builds today and `tests/rc_port_module_test.cpp` is the
Phase C smoke test (constructs `Rc<int>(42)` + clone).

The bridge stub (`rc_port_stub.cppm`) that re-exported the hand-written
`rusty::Rc<T>` has been retired — the transpiler-side blockers (Box T
deduction, generic match-arm unwrap, etc.) all landed upstream.

## Regenerating, and what guards the drop paths

`transpiled/rc_port/rc_port.cppm` must be exactly what the pipeline produces:

```bash
cargo build --release -p rusty-cpp-transpiler      # target/release/rusty-cpp-transpiler
TMPDIR=<scratch> bash docs/port_regen/regen_diff.sh rc_port --keep
cp <scratch>/regen_rc_port.*/out/rc_port.cppm transpiled/rc_port/
```

Never hand-edit the vendored file: the next regeneration drops the edit.
That is how `~Weak`'s deallocation was lost. ee176106 added it to the
vendored file by hand, the patcher still wrote a decrement-only `~Weak`, and
1feb432b regenerated without it, so every Rc leaked its block. A fix belongs in
the transpiler or in `post_transpile_patch.py`. Run the patcher once, on fresh
transpiler output: it is not fully idempotent (the orphan-impl wrap and one
comment rewrite apply again on a second run).

What guards the block-freeing paths:
- the patcher fails (exit 2) when a required rule finds no anchor, instead
  of skipping;
- `check_drop_paths` fails the patcher (exit 3) when `~Rc`, `~Weak`,
  `~UniqueRc`, `~UniqueRcUninit`, `drop_slow`, `make_mut`, `try_unwrap` or
  `try_new_in` lost what rc.rs requires: the forgotten-flag and dangling
  early returns, the decrement, the `== 0` test, deallocation through the
  stored allocator, no default-constructed allocator, no allocator clone in
  `drop_slow`, `make_mut`'s `dec_strong` / `dec_weak` and `try_unwrap`'s
  `dec_strong`. In `drop_slow` it also checks the order: the guard that frees
  the block is declared before the value drop, its scope is still open there,
  and nothing outside it frees the block first;
- `regen_diff.sh` exits with the patcher's status;
- `post_transpile_patch.py --check-drop-paths transpiled/rc_port` runs the
  same check read-only over the vendored file, and the transpiler's cargo
  suite runs that (`transpiler/tests/vendored_port_drop_paths.rs`), so
  `gate.sh` sees it (its `cd transpiler && cargo test --release`). CI's
  `cargo test` runs only the root package's tests, not this one;
- `tests/rc_port_alloc_accounting_test.cpp` counts blocks (a counting
  allocator whose instances own a share of their ledger, and counting
  aligned `operator new`/`delete` for Global), allocator instances, value
  drops and assignment aliasing. CMake also builds it under ASan/LSan as
  `rc_port_alloc_accounting_asan_test`; `gate.sh --with-cache` runs both.

### Where the port departs from rc.rs, on purpose

- `drop_slow`: rc.rs drops a temporary `Weak { ptr, alloc: &self.alloc }`
  (a `Weak<T, &A>`). The port's `Weak<T, A>` owns its allocator, so the patcher
  writes that borrowed Weak's drop as a local guard over the Rc's own
  allocator. Dropping an `Rc<T, A>` needs no `A: Clone`, as in Rust.
- `make_mut` with only Weaks outstanding: rc.rs `ptr::write`s the fresh Rc
  over the old one and so never drops the old Rc's allocator (a clone of it
  went into the fresh Rc). For a stateful allocator that leaks one instance.
  The port destroys the old allocator before the write. It also move-
  constructs the value into the fresh block and destroys the moved-from value
  in place, where rc.rs relocates bytes.
- `try_new_in`, `from_box_in`, `clone_from_ref_in`, `try_clone_from_ref_in`,
  `UniqueRc::new_in`, `try_unwrap`: hand ports (the port Box has no raw-parts
  API; `Clone::clone` is copy construction).

### Entry points that do not compile when instantiated

They fail at compile time, never at run time. Measured with one
`-fsyntax-only` probe each against the vendored BMI:
- `Rc<int>::map(rc, f)`: a `MaybeUninit<int>*` where a `const int*` is
  expected;
- `Rc<std::string>::from(std::span<const std::string>)` (rc.rs's
  `From<&[T]>` for a non-`Copy` T): the impl is instantiated with
  `A = std::string`;
- `Rc<int>::copy_from_slice(std::span<const int>)`: an `RcInner<span>*`
  where an `RcInner<int>*` is expected;
- `Rc<G>::new_cyclic(f)`: a `MaybeUninit<G>` where a `Weak<G>` is
  expected;
- `Rc<std::string>::new_uninit()` + `assume_init()`:
  `__TemplateArgs<MaybeUninit<std::string>>` is not specialized.

No test instantiates the `Rc<str>` / `Rc<dyn Any>` paths, the other
`new_uninit*` / `new_zeroed*` / `allocate_for_layout` entry points or
`~UniqueRcUninit`, so they are at most compile-checked as templates.

`increment_strong_count` / `decrement_strong_count` compile (the runtime's
`rusty::clone` has an overload for `ManuallyDrop`, rc.rs's derived `Clone`;
it is not a `clone()` member, which would change how `Result` and
`push_collect_item` copy a `ManuallyDrop`) and so does `Rc::try_new` (the
runtime's `Box::try_new`); the accounting test instantiates both.

### Assignment

The transpiler's copy / move assignment of a Drop type takes the right side
first (`Rc _rusty_rhs(other.clone()); this->~Rc(); new (this)
Rc(std::move(_rusty_rhs));`), as Rust's `*place = value` does. It used to
destroy `*this` first, so `a = *a->next` / `a = std::move(*a->next)` (the
right side inside the node `a` last owns) read freed memory once ~Weak frees
blocks again. The accounting test's assignment scenario is the guard (the
ASan build reports heap-use-after-free with the old operators). The
temporary is `_rusty_rhs`, or `_rusty_rhs_` for a struct named `_rusty_rhs`.

A pinned struct (`PhantomPinned`, deleted move constructor) keeps the
destroy-first copy assignment, `this->~T(); new (this) T(other.clone());`:
its clone cannot be moved in from a temporary. The old value's Drop runs
before Clone there, the reverse of Rust, and a right side inside `*this` is
not supported. Only a generic pinned Clone struct reaches that operator (a
class template instantiates it on use); a non-generic one does not compile
at all, because its copy constructor delegates to the deleted move
constructor. With the temporary form, the generic struct's copy assignment
would stop compiling where it is used, so the exception stays.

### Known open items

- Copy-assigning an Rc over a last owner whose value's destructor throws:
  `Rc _rusty_rhs(other.clone()); this->~Rc(); new (this) Rc(..)` never reaches
  the placement new, so the left side is left destroyed, pointing at a freed
  block (a review probe, ASan: the next `Rc::strong_count` on it is a
  heap-use-after-free). Rust's `*place = value` writes the new value even
  when the old value's drop panics. The move assignment is `noexcept`, so
  there the throw calls std::terminate. The destroy-first operators had the
  same shape.
- A move constructor that throws while `new_in` / `try_new_in` moves the value
  into the freshly allocated block leaks the block (a review probe: 24 bytes
  in 1 allocation under LSan). `Box::new_in` has the same allocate-then-
  construct shape and the same leak at dbfe3b9b (measured: 32032 bytes in
  1001 allocations for 1001 throws of a 32-byte payload, with dbfe3b9b's
  headers and with this branch's). Rust's moves cannot fail.
- `from_box_in` takes a clone of the Box's allocator (`rusty::clone(
  src.allocator())`), where rc.rs moves it into the Rc, so it requires a
  copyable allocator: with a move-only one it does not compile ("call to
  deleted constructor").
- The vendored ports other than rc_port keep the destroy-first assignment
  operators until they are next regenerated. In `transpiled/` at this
  commit: alloc 57, vec_port 14, vec_deque_port 13, vec_tests_port 12,
  vec_deque_tests_port 9, arc_port 7, btree_port 7, binary_heap_port 5,
  std_port 5, hashbrown_port 4, linked_list_port 2, string_port 2,
  rc_tests_port 1, rc_port 0.
- A defaulted (memberwise) assignment of a non-Drop struct that holds an Rc
  still assigns member by member; `node = *node.next_holder` can free the
  source between two members, as with std::shared_ptr.

### Follow-ups

- `transpiled/rc_tests_port` cannot be regenerated: the transpiler exits 101
  on `Rc<auto>::new_cyclic(...)` (an `auto` template argument leaks from the
  closure's return type), as it did before this branch.
  The 61-test suite is usable only as vendored.
- `let x = if let P(v) = e { v } else { return .. };` (rc.rs's `~Weak`) is
  lowered as let-else, `auto&& s = e; static_assert(..); if (!(s.is_some()))
  { return ..; } decltype(auto) x = s.unwrap();`, for `Some` / `Ok` / `Err`,
  an immutable untyped `x` and a then branch that is exactly `v`. The output
  compiles only when `e` is a temporary, such as rc.rs's `self.inner()`,
  which returns the Option by value. Over a place, `unwrap()` would move the
  payload out and empty it, where Rust borrows (an `&mut Option<T>`
  parameter, or a method returning one) or copies (a Copy payload in a
  field), so the `static_assert` rejects every lvalue scrutinee when the C++
  is compiled. That includes a by-value parameter or local, which Rust
  moves whole. Every other if-let value
  that reaches this lowering with a `return` tail as its else (`{ v + 1 }`,
  `let mut x`, an `.as_mut()` scrutinee) keeps the old form, which does not
  compile (`.emplace(return ..)`), and carries a `TODO transpiler` hand slot.
  A typed `let x: T = if let ..` never reaches it: it takes the ternary
  lowering, `(... ? v : return ..)`, which does not compile either.
- The semicolon form, `else { return ..; }`, is a statement, not a tail, and
  keeps the default-initialized lowering it had before this branch: it needs
  a default-constructible type, and it copies an `&T` payload (for a Clone +
  Drop `U`, a probe ran 2 Clone and 3 Drop calls per evaluation where Rust
  runs none).
- A bare `break` / `continue` else branch in an if-let value takes the
  ternary lowering and emits `(... ? v : continue)`, which does not compile.
- Deref coercion of a `ManuallyDrop` at a call argument (`&**x`) is patched
  only at `Rc::into_raw_with_allocator` and `UniqueRc::unwrap`.
- The transpiler no longer emits the `impl Default` free functions of
  `Rc<T>`, `Rc<str>`, `Rc<[T]>` and `Weak<T>` (their `impls_Default` markers
  stay true); `rusty::default_like` reaches the members `Rc::default_` and
  `Weak::default_`.



Vendored `library/alloc/src/rc.rs` (5094 LOC) →
`transpiled/rc_port/rc_port.cppm`. Patcher pipeline started; library
still does not build clean. Phase B requires either substantial
transpiler-side fixes or extensive hand-port work.

## Pipeline summary

| Stage | Status |
|---|---|
| 1. Source acquisition | ✅ |
| 2. Prep | ✅ |
| 3. Transpile | ✅ |
| 4. Patcher | 🟡 **1 patch applied** — namespace prefix fixups (`std::borrow::` → comments out, `string::String` → `rusty::String`, `rusty::Vec<>` → `::Vec<>`, `rusty::mem::MaybeUninit` → `rusty::MaybeUninit`). |
| 5. Build | 🔴 **Blocked** — see below |

## Patcher patches (1 active)

`post_transpile_patch.py` does namespace prefix fixups:
- `using ::std::borrow::Cow/ToOwned;` → commented out (we don't vendor `core::borrow`).
- `using ::string::String;` → `using rusty::String;`.
- `using rusty::Vec;` → `using ::Vec;` (Vec is global after VecLegacy retirement).
- `rusty::Vec<>` type refs → `::Vec<>`.
- `std::ptr::Alignment` → `rusty::ptr::Alignment`.
- `rusty::mem::MaybeUninit` and bare `mem::MaybeUninit` → `rusty::MaybeUninit`.

## Remaining Phase B blockers

1. **No `import vec_port.vec;` in rc_port** — the patcher now rewrites `rusty::Vec` to `::Vec` but `::Vec` isn't visible without the module import. Either:
   - Patcher should also inject `import vec_port.vec;` into the module preamble, OR
   - Re-transpile with a Cargo.toml that surfaces vec_port as a dependency so the transpiler emits the import.

2. **`Rc<T, A>` template arg count mismatch** — hand-written `rusty::Rc<T>` takes one template arg, but transpiled `Rc<T, Global>` passes two. Same shape for `Weak<T, A>`. Either:
   - Extend the hand-written `rusty::Rc<T>` to `rusty::Rc<T, A = Global>` (mirroring vec_port), OR
   - Hand-port the rc_port to its own `rc_port::Rc<T, A>` and stop aliasing to `rusty::Rc`.

3. **`.cast<>()` method not found on `NonNull<T>` etc.** — the transpiled code calls `.cast<U>()` to type-convert NonNull pointers. Our `rusty::ptr::NonNull<T>` doesn't surface a `cast<>()` method. Either:
   - Add `NonNull::cast<U>()` to `rusty/ptr.hpp` (simple), OR
   - Hand-rewrite the cast sites.

4. **Cluster A regression** — `'auto' not allowed in template argument` errors at line 3948+ indicate the transpiler's __TemplateArgs heuristic isn't applied to rc_port's absorbed methods. This is the same shape as the BTreeMap Cluster A bug that was fixed for btree_port. Needs the fix extended to cover rc.rs's helper-call sites.

5. **Cross-port dependencies** — rc_port references `rusty::Cell`, `rusty::UnsafeCell`, `rusty::Box`, all of which we have but with slightly different signatures than the rustc original expects. Each will surface as instantiation errors during full Phase B build.

## Predicted Phase B effort

The patcher fixes here are good for ~70% of the namespace issues. The
remaining work is substantive: **5-8 days** to extend `rusty::Rc<T, A>`,
add `NonNull::cast<>()`, wire the vec_port import, and chase the
Cluster A residue. By contrast cell_port reached Phase B/C in one
session because cell.rs is simpler (no allocator-generic + no
multi-arg smart-pointer template).

## Reproducing

```bash
# from .claude/worktrees/rusty-lib/
RUSTSRC=$(ls -d ~/.rustup/toolchains/*/lib/rustlib/src/rust/library/alloc/src/ | head -1)
mkdir -p /tmp/rc_port/rc_crate/src
cp $RUSTSRC/rc.rs /tmp/rc_port/rc_crate/src/lib.rs
cp docs/rc_port/Cargo.toml.template /tmp/rc_port/rc_crate/Cargo.toml
bash docs/rc_port/prep.sh /tmp/rc_port/rc_crate/src/lib.rs
./target/release/rusty-cpp-transpiler --crate /tmp/rc_port/rc_crate/Cargo.toml \
    --output-dir /tmp/rc_port/cpp_out --auto-namespace --in-umbrella-closure
cp /tmp/rc_port/cpp_out/*.cppm transpiled/rc_port/
python3 docs/rc_port/post_transpile_patch.py transpiled/rc_port/
```
