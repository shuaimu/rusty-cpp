# Arc port — ✅ Phase C smoke test passes on full transpiled body

Vendored `library/alloc/src/sync.rs` (4936 LOC) → transpiled to
`transpiled/arc_port/arc_port.cppm`, patched through
`docs/arc_port/post_transpile_patch.py`, compiled into
`libarc_port.a`. `tests/arc_port_module_test.cpp` runs 6 cases
(new_ + strong_count, clone increments refcount, multiple clones,
move keeps refcount, downgrade → weak_count, Weak::clone) — all
pass against the transpiled body.

The legacy bridge stub (`transpiled/arc_port/arc_port_stub.cppm` →
hand-written `rusty::Arc<T>`) has been retired.

## Regenerating, and what guards the drop paths

`transpiled/arc_port/arc_port.cppm` must be exactly what the pipeline
produces (`cmp` clean, 0/0 lines in regen_diff.sh's report):

```bash
cargo build --release -p rusty-cpp-transpiler      # target/release/rusty-cpp-transpiler
TMPDIR=<scratch> bash docs/port_regen/regen_diff.sh arc_port --keep
cp <scratch>/regen_arc_port.*/out/arc_port.cppm transpiled/arc_port/
```

Never hand-edit the vendored file. Before 1db369a2 the mutable deref shims
(`T& operator*()`, `T* operator->()`, `get()`), the in-place `Arc::make`
and `Weak`'s default constructor were edits to the vendored file
(b00442e5, ae978d96); the 1db369a2 re-vendoring regenerated from
transpiler + patcher and dropped them, and its `make` moved `T` again. They
are patcher rules now, with required anchors.

What guards the block-freeing paths:
- a rule that must apply fails the patcher (exit 2) when its anchor is
  missing (`PatchAnchorMissing`);
- `check_drop_paths` fails it (exit 3) when `~Arc`, `drop_slow`, `~Weak`,
  `~UniqueArc`, `~UniqueArcUninit`, `new_in`, `UniqueArc::new_in`,
  `make_mut`, `try_unwrap`,
  `into_inner` or `Weak::inner` lost what sync.rs requires: the
  forgotten-flag and dangling early returns, the `fetch_sub(1, Release)`
  and its test, the acquire fence, deallocation through the stored
  allocator, no default-constructed allocator (the file may hold exactly
  one `A{}`, in `Weak()`), no `is_dangling` stub;
- `post_transpile_patch.py --check-drop-paths transpiled/arc_port` runs the
  same check over the vendored file; `transpiler/tests/vendored_port_drop_paths.rs`
  runs it in the cargo suite;
- `tests/arc_port_alloc_accounting_test.cpp` counts blocks (a counting
  allocator whose instances own a share of their ledger, a move-only
  allocator, counting aligned `operator new`/`delete` for Global),
  allocator instances and value drops, including clones, upgrades and drops
  racing on four threads; `arc_port_alloc_accounting_asan_test` is the same
  file under ASan/LSan, where the assignment-aliasing scenarios would be
  heap-use-after-free. `gate.sh --with-cache` runs both.

### What the audit against 1db369a2^ and sync.rs fixed

- `is_dangling` was stubbed to `false`, so `Weak::new()` and a default Weak
  were treated as live blocks: dropping one ran `fetch_sub` on address
  `usize::MAX + 8` and crashed (measured: ASan SEGV in `Atomic::fetch_sub`).
  It is rc.rs's `addr == usize::MAX` test now.
- Default-constructed allocators: the patcher rewrote drop_slow's and
  ~UniqueArc's temporary Weak, and every `rusty::clone(..alloc)` (clone,
  downgrade, upgrade, Weak::clone, UniqueArc::downgrade) to `A{}`. A
  stateful allocator's block was freed through a default instance.
  drop_slow and ~UniqueArc now drop a guard that borrows the owner's
  allocator, as sync.rs's `Weak<T, &A>` does, so dropping an Arc needs no
  `A: Clone`; the clones are the transpiler's.
- `acquire!(..)` (sync.rs's local macro) was emitted as
  `// TODO: acquire!(...)`: ~Arc, ~Weak, try_unwrap and into_inner had no
  acquire fence after the last release decrement. They have
  `rusty::sync::atomic::fence(Acquire)` now.
- `Weak::upgrade` did not compile (`Atomic::try_update`, Rust 1.95's name
  for `fetch_update`, was missing from the runtime); the runtime has it.
- `Arc::new_in`, `try_new_in` and `UniqueArc::new_in` spelled their Box
  `Box<ArcInner<T>>` (Global) and called a `Box::into_unique` the runtime
  lacks (so UniqueArc had no constructor that compiled); they allocate
  through `alloc` now.
- `make_mut` with only Weaks outstanding copied the value's bytes into the
  fresh block (a relocation C++ does not have for a non-trivially-copyable
  T) and never dropped the old Arc's allocator (sync.rs `ptr::write`s over
  it). It move-constructs the value, destroys the moved-from one, and
  destroys the old allocator before the write.
- `~Weak` is sync.rs's body (the transpiler lowers the if-let-else-return
  now); the patcher's hand-written replacement had no acquire fence.
- `into_inner`, `into_raw_with_allocator`, `from_raw*`, `clone_from_ref_in`,
  `try_new_in` and `try_clone_from_ref_in` did not compile when
  instantiated (ManuallyDrop receivers, `byte_sub` on a raw pointer, the
  UniqueArcUninit clone dance, the Global-typed Box); they take rc_port's
  hand ports.
- Assignment (`a = *a->next`) destroyed `*this` before reading the right
  side; the transpiler now takes the right side first.

### Not ported / not instantiated

- The static-slice `Default` lanes (`Arc<str>`, `Arc<CStr>`, `Arc<[T]>`)
  are no longer emitted as free functions; the patcher rule that stubbed them
  finds nothing.
- `Arc::from(&str)` / `from(String)` / `from(Vec<T>)`, `assume_init`,
  `Arc::is::<U>()` stay stubbed (see the rules).
- No test instantiates `Arc::new_cyclic`, `new_uninit*`, `Arc<[T]>`,
  `Arc<dyn Any>` or `UniqueArc` beyond new_in / downgrade / into_arc /
  drop.

### Known open items

Found by a review of this port and not repaired on this branch. The evidence
is the review's probes unless a line says otherwise.

- **ThreadSanitizer cannot see the acquire fences.** sync.rs's `acquire!(x)`
  is spelled `rusty::sync::atomic::fence(Acquire)` (six sites:
  arc_port.cppm:3788, 3800, 3962, 4150, 4534, 4862). The placement is right
  for ordinary builds, but TSan does not model fences, and sync.rs itself
  switches to `x.load(Acquire)` under `cfg(sanitize = "thread")`. With LLVM
  22.1.8 TSan, every cross-thread last drop reports a data race (2 warnings
  in the last-drop probe, 5 in the threaded one, on libstdc++ and libc++);
  the same code with acquire loads instead of the fences reports 0, and
  making the release decrements Relaxed turns it red again. No in-tree test
  runs arc_port under TSan, and the ASan accounting test still passes with
  `into_inner`'s decrement made Relaxed.
- **`make_mut` with only Weaks outstanding is not exception-safe.** After the
  CAS sets strong 1 -> 0 it materializes the implicit `_weak` (sync.rs's
  order) and only then move-constructs the value into the fresh Arc. sync.rs
  copies bytes, which cannot fail; the port's move can throw. If it does,
  unwinding drops `_weak` while the Arc still points at the block with
  strong 0: the last other Weak frees the block, and the Arc's destructor
  then runs `fetch_sub` on freed memory (ASan: heap-use-after-free in
  `Atomic::fetch_sub` from `~Arc`). rc_port builds the fresh Rc first and is
  not affected.
- **`into_inner`'s `None` path leaks one allocator instance**, as sync.rs's
  ManuallyDrop does: allocator instances left over equal the number of `None`
  results (1 single-threaded; 2800 after 400 eight-thread rounds). The
  identical inherited leak in `make_mut` was fixed here; this one is not, and
  the accounting test does not count it.
- **`Weak::upgrade`'s overflow check aborts instead of unwinding.**
  `checked_increment` throws `std::logic_error("Arc counter overflow")`
  inside `Atomic::try_update` / `fetch_update`, which are `noexcept`
  (include/rusty/sync/atomic.hpp), so the process terminates (exit 134).
  sync.rs's `assert!` panics, which unwinds.
- **Entry points that do not compile when instantiated** (one
  `-fsyntax-only` probe each, both standard libraries):
  `UniqueArc::unwrap` and therefore `UniqueArc::map` ("no viable conversion
  from UniqueArc<V> to V"), `Arc::from(Box<T>)` ("use of undeclared
  identifier 'size_of_val'"), `Arc::new_cyclic` and `new_uninit`. The list
  above calls the last two "not instantiated" and `from(Box)` untested.
- **The textual drop-path check misses memory-order and count damage**:
  `upgrade` without its `n == 0` check, `upgrade`'s CAS made Relaxed,
  `into_inner`'s decrement made Relaxed and `make_mut` destroying the
  allocator twice all pass `--check-drop-paths`. The ASan accounting test
  catches the zero check and the double destroy, not the orderings.
- **`arc_port.cppm` no longer regenerates from this tree** (measured on this
  branch, rebased onto the rc fix): the transpiler there lowers sync.rs's
  `let inner = if let Some(inner) = self.inner() { inner } else { return };`
  as let-else (`auto&& _iflet_scrutinee0 = this->inner();
  static_assert(..); if (!(_iflet_scrutinee0.is_some())) { return; }
  decltype(auto) inner = ..`), while `check_drop_paths` still requires the
  old form's `else { return; }` in `~Weak`. `regen_diff.sh arc_port` exits
  3 with "Weak::drop: missing `else { return; }`", and the only differences
  from the vendored file are those `~Weak` lines (7 only in the vendored
  file, 4 only in the regeneration). The vendored file is this branch's,
  unchanged.

## Pipeline summary

| Stage | Status |
|---|---|
| 1. Source acquisition | ✅ |
| 2. Prep | ✅ |
| 3. Transpile | ✅ Zero errors, 7 hand-slots |
| 4. Patcher | ✅ |
| 5. Build | ✅ libarc_port.a + 6/6 smoke tests passing |

## Reproducing

```bash
RUSTSRC=$(ls -d ~/.rustup/toolchains/*/lib/rustlib/src/rust/library/alloc/src/ | head -1)
mkdir -p /tmp/arc_port/arc_crate/src
cp $RUSTSRC/sync.rs /tmp/arc_port/arc_crate/src/lib.rs
cp docs/arc_port/Cargo.toml.template /tmp/arc_port/arc_crate/Cargo.toml
bash docs/arc_port/prep.sh /tmp/arc_port/arc_crate/src/lib.rs
./target/release/rusty-cpp-transpiler --crate /tmp/arc_port/arc_crate/Cargo.toml \
    --output-dir /tmp/arc_port/cpp_out --auto-namespace --in-umbrella-closure
cp /tmp/arc_port/cpp_out/*.cppm transpiled/arc_port/
```

## How we got here

The original STATUS predicted "8–12 days" to land Phase B. The
actual path landed faster because we treated the remaining "rusty::
API gaps" as patcher rewrites on the transpiled call sites rather
than as new runtime surface to implement. The patcher now codifies:

- Cluster A `Box<auto>` family (try_new / try_new_in / new_in /
  new_uninit_in / etc.) — **resolved transpiler-side** in
  `transpiler/src/codegen.rs` so the patcher only has to deal with
  the single surviving `Box::new_uninit()` zero-arg site.
- `ptr::addr_eq(a, b)` → `reinterpret_cast<uintptr>` compare
  (with a special-case for `&STATIC_INNER_SLICE.inner` which is a
  struct value, not a pointer).
- `Layout::for_value_raw(p)` → `Layout::for_value<decltype(*p)>()`
  via a balanced-paren walker.
- `ptr::from_ref(x)` → `(&x)`.
- `Arc::is<U>()` and `assume_init` (Cluster A SFINAE `__TemplateArgs`)
  stubbed — smoke tests don't hit them.
- (superseded, see above) `is_dangling(ptr)` rewritten to literal
  `false`; it is the real sentinel test now.
- (superseded) `~Weak()` body rewritten by the patcher; it is sync.rs's
  body now.
- (retired) `Arc::downgrade()` rewritten as a CAS loop; its anchor stopped
  matching long ago and the transpiled body compiles.
- (superseded) `rusty::clone(..alloc)` → `A{}`; the clones stay.
- `rusty::Arc<T, A>` (two-template-arg leak from sync.rs) →
  `arc_port::Arc<T, A>` (single-arg `rusty::Arc<T>` left alone).
- Orphan `// TODO orphan impl:` blocks wrapped in `#if 0`.
- `using rusty::Vec;` → `using ::Vec;` + `import vec_port.vec;`
  injection so `::Vec<T>::from_iter` resolves.
- A handful of long-tail rewrites (NonZeroUsize::MAX,
  hint::spin_loop, fmt(Formatter&) write! macro stub, etc.) mirrored
  from the rc_port patcher.

## What's not exercised yet

The smoke test covers the refcount-bump paths (new_, clone,
downgrade, weak_count, strong_count, Weak::clone); the accounting test
covers upgrade, Weak::new, make, try_unwrap, into_inner, make_mut,
into_raw / increment_strong_count, new_in, UniqueArc and threads. Untested:
- `Arc::from(Box<T>)`, `Arc::from(Vec<T>)`, `Arc<[T]>` slice ctors
- `Arc::get_mut`
- `Arc<dyn Any>` downcast
- Cross-thread weak resurrection races beyond the accounting test's
  four-thread clone / upgrade loop

Extend the smoke test as those paths become useful.
