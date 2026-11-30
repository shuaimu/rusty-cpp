#!/usr/bin/env python3
"""Post-transpile patches for the rc_port C++20 module port.

Same shape as docs/cell_port/post_transpile_patch.py: each patch
addresses a specific cluster of errors documented in STATUS.md.
Not fully idempotent (the orphan-impl wrap and one comment rewrite apply
again on a second run): run it once, on fresh transpiler output.

Usage:
    python3 post_transpile_patch.py <cpp_out_dir>
    python3 post_transpile_patch.py --check-drop-paths <patched_dir>   # read-only
"""

import re
import sys
from pathlib import Path


RC_FILE = "rc_port.cppm"


def patch_namespace_using_prefix(cpp_out: Path) -> int:
    """Rewrite cross-crate namespace imports that landed at bare or
    ::std::-prefixed paths. The vendored Rust paths `std::borrow::*`,
    `string::*`, `core::ptr::Alignment` need `rusty::` qualification."""
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text

    # `using ::std::borrow::X;` and `using std::borrow::X;` — Rust paths
    # leaking as C++ `std::borrow::` (which doesn't exist).
    text = re.sub(r"using ::?std::borrow::", "using rusty::borrow::", text)

    # `using ::string::X;` — should be `using rusty::X;` since rusty's
    # String is at the top level of the namespace (not in a `string`
    # sub-namespace).
    text = re.sub(r"using ::string::", "using rusty::", text)

    # `using rusty::Vec;` — Vec is at global `::Vec<T,A>` after the
    # VecLegacy retirement, not in the rusty namespace.
    text = re.sub(r"^using rusty::Vec;", "using ::Vec;", text, flags=re.MULTILINE)

    # Same for `rusty::Vec<…>` type references in the body — Vec is now
    # global. Substitute everywhere it appears as a type prefix.
    text = re.sub(r"(?<![A-Za-z0-9_])rusty::Vec<", "::Vec<", text)

    # `std::ptr::Alignment` → `rusty::ptr::Alignment` (transpiler
    # treated `core::ptr` as if it lived in C++ `std::`).
    text = text.replace("std::ptr::Alignment", "rusty::ptr::Alignment")

    # `rusty::mem::MaybeUninit` → `rusty::MaybeUninit` (it's defined
    # at rusty's top level, not in `rusty::mem`). Also handle bare
    # `mem::MaybeUninit` for body sites where the transpiler dropped
    # the rusty:: prefix.
    text = text.replace("rusty::mem::MaybeUninit", "rusty::MaybeUninit")
    text = re.sub(
        r"(?<![A-Za-z0-9_:])mem::MaybeUninit",
        "rusty::MaybeUninit", text)

    # `rusty::borrow::Cow`/`ToOwned` and `rusty::Cow`/`ToOwned`
    # references — we don't vendor `core::borrow` so stub the using
    # decls. They're decorative imports; the actual rc_port surface
    # we care about doesn't depend on Cow conversions.
    text = re.sub(
        r"^using rusty::borrow::(Cow|ToOwned);$",
        r"// using rusty::borrow::\1; — borrow module not vendored",
        text, flags=re.MULTILINE)

    # `rusty::Rc<T, A>` / `rusty::Weak<T, A>` — these qualify to the
    # hand-written single-template-arg rusty::Rc<T> which doesn't
    # accept two args. Inside rc_port, the local two-arg `Rc<T, A>`
    # is the right reference. Drop the `rusty::` prefix.
    text = re.sub(r"(?<![A-Za-z0-9_])rusty::Rc<", "Rc<", text)
    text = re.sub(r"(?<![A-Za-z0-9_])rusty::Weak<", "Weak<", text)

    # `rusty::alloc::Global` used as a value instead of a type. Two
    # cases:
    #   - bare `rusty::alloc::Global)` (passed as an argument) →
    #     `rusty::alloc::Global{})` (default-construct an instance).
    #   - `rusty::alloc::Global.method(...)` (called as if instance) →
    #     `rusty::alloc::Global{}.method(...)`.
    text = re.sub(
        r"(?<![A-Za-z0-9_]):?:?rusty::alloc::Global\)",
        "rusty::alloc::Global{})", text)
    text = re.sub(
        r"(?<![A-Za-z0-9_]):?:?rusty::alloc::Global\.",
        "rusty::alloc::Global{}.", text)

    # Inject `import vec_port.vec;` into the module preamble so `::Vec`
    # references resolve. The transpiler emits cross-port imports
    # inline only when it knows the Cargo dep; for our offline pipeline
    # the patcher has to wire it up. Insert right after the
    # `export module rc_port;` line.
    if "import vec_port.vec;" not in text and "export module rc_port;" in text:
        text = text.replace(
            "export module rc_port;\n",
            "export module rc_port;\n\nimport vec_port.vec;  // patcher-injected for ::Vec\n",
            1)

    # `visit_byte_buf(::Vec<uint8_t>)` in the serde-de prelude lives in
    # the GMF, where module imports haven't kicked in — `Vec` isn't
    # visible. Same approach binary_heap_port took: stub the body.
    # Match the function signature flexibly to survive prefix-rewrite
    # iterations.
    text = re.sub(
        r"rusty::Result<Value, E> visit_byte_buf\([^)]+\)\s*\{[^}]*\}",
        "rusty::Result<Value, E> visit_byte_buf(auto&&) { return rusty::Result<Value, E>::Err(E{}); }",
        text)

    # One-arg `Rc<T>` / `Weak<T>` forward decls — local two-arg
    # template doesn't accept them. Targeted to the rusty_ext slot
    # `Rc<std::span<const T>> to_rc_slice(` shape that the transpiler
    # emits for to_rc_slice / to_arc_slice. Single literal match.
    text = text.replace(
        "Rc<std::span<const T>> to_rc_slice(",
        "Rc<std::span<const T>, rusty::alloc::Global> to_rc_slice(")
    text = text.replace(
        "Weak<std::span<const T>> to_weak_slice(",
        "Weak<std::span<const T>, rusty::alloc::Global> to_weak_slice(")

    # `rusty::ptr::slice_from_raw_parts_mut` and bare `ptr::*` — our
    # header surfaces it as top-level `rusty::from_raw_parts_mut`
    # (not in the `ptr` sub-namespace).
    text = text.replace(
        "rusty::ptr::slice_from_raw_parts_mut",
        "rusty::from_raw_parts_mut")
    text = re.sub(
        r"(?<![A-Za-z0-9_:])ptr::slice_from_raw_parts_mut",
        "rusty::from_raw_parts_mut", text)

    # Cluster A regression: `rusty::Box<auto>::FACTORY(RcInner<T>{...})`
    # — auto in template argument. The constructor argument's type IS
    # the box's value type, so substitute auto with the explicit type.
    # Uniform pattern in rc_port: arg is always RcInner<T> or ManuallyDrop.
    for factory in ("try_new", "new_in", "try_new_in", "write_"):
        text = text.replace(
            f"rusty::Box<auto>::{factory}(RcInner",
            f"rusty::Box<RcInner<T>>::{factory}(RcInner")
    # 2026-10 transpiler: `rusty::Box<RcInner>::write_(rusty::Box<RcInner>::new_uninit(), RcInner<T>{…})`
    # (the struct literal's bare path); the MaybeUninit box is the owner.
    text = text.replace(
        "rusty::Box<RcInner>::write_(rusty::Box<RcInner>::new_uninit()",
        "rusty::Box<rusty::MaybeUninit<RcInner<T>>>::write_(rusty::Box<rusty::MaybeUninit<RcInner<T>>>::new_uninit()")
    # `Box<auto>::new_uninit()` returns Box<MaybeUninit<T>>.
    text = text.replace(
        "rusty::Box<auto>::new_uninit()",
        "rusty::Box<rusty::MaybeUninit<RcInner<T>>>::new_uninit()")
    # `Box<auto>::write_(MaybeUninit-box, RcInner<T>{})` — the
    # MaybeUninit-box has been substituted above, so Box<auto> here is
    # the MaybeUninit one (write_ is a method on MaybeUninit-box).
    text = text.replace(
        "rusty::Box<auto>::write_(rusty::Box<rusty::MaybeUninit<RcInner<T>>>",
        "rusty::Box<rusty::MaybeUninit<RcInner<T>>>::write_(rusty::Box<rusty::MaybeUninit<RcInner<T>>>")
    # `Box<auto>::into_raw_with_allocator(boxed)` / `into_unique(boxed)`
    # / `allocator(boxed)` — operate on existing Box<RcInner<T>> so
    # template arg is RcInner<T>.
    for op in ("into_raw_with_allocator", "into_unique", "allocator",
               "from_raw_in"):
        text = text.replace(
            f"rusty::Box<auto>::{op}(",
            f"rusty::Box<RcInner<T>>::{op}(")

    # Bare `::cast` (used as a function reference, typical pattern is
    # `.map_err(::cast)` or `.map(::cast)`) — replace with an identity
    # lambda so the call site at least type-checks. Phase B compile
    # only; the runtime path may need different handling for Phase C.
    text = text.replace(
        ", ::cast)",
        ", cast_identity_stub)")

    # `::data_offset<X>(...)` — qualified to global namespace, but the
    # actual decl is in rc_port. Drop the `::` so unqualified lookup
    # finds the in-namespace definition.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])::data_offset<",
        "data_offset<", text)

    # `NonNull<auto>::as_ptr(this_.ptr)` — Cluster A. `this_.ptr` is
    # NonNull<RcInner<T>>, so NonNull<auto> should be NonNull<RcInner<T>>.
    text = text.replace(
        "NonNull<auto>::as_ptr(this_.ptr)",
        "NonNull<RcInner<T>>::as_ptr(this_.ptr)")

    # `rusty::ptr::addr_eq` and bare `ptr::addr_eq` — not surfaced;
    # replace with rusty::ptr::eq which we just added.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])(rusty::)?ptr::addr_eq\(",
        "rusty::ptr::eq(", text)

    # `rusty::ptr::from_ref` / `ptr::from_ref` — replace with
    # addr_of_temp which gives `T*` for `const T&`.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])(rusty::)?ptr::from_ref\(",
        "rusty::addr_of_temp(", text)

    # `size_of_val(x)` Rust intrinsic — auto-deduces type via decltype.
    # The transpiled line `auto size_of_val = size_of_val(x)` is invalid
    # (variable shadows the intrinsic). Inject a sizeof fallback.
    text = re.sub(
        r"auto size_of_val = size_of_val\(([^)]+)\)",
        r"auto size_of_val = sizeof(decltype(\1))",
        text)

    # `Rc<T,A>::template is<T>(...)` — Rust trait `.is::<U>()` for
    # downcast checking on Any. We don't surface this method; the
    # call is in a Rust-only `Any` downcast path. Stub with false so
    # the surrounding branch becomes dead.
    text = re.sub(
        r"Rc<T, A>::template is<[^>]+>\([^)]+\)",
        "false /* Rc::is::<U>() trait method stubbed */",
        text)

    # `::rc_inner_layout_for_value_layout(...)` — bare qualifier, the
    # decl is inside Rc<T,A> as static member. Use Rc<T,A>::.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])::rc_inner_layout_for_value_layout\(",
        "rc_inner_layout_for_value_layout(", text)

    # `Layout::for_value_raw(ptr)` — our `rusty::alloc::Layout` only
    # surfaces `for_value`. Rename: for_value_raw is the unsafe variant
    # that takes a raw pointer; we approximate with for_value(*ptr).
    text = re.sub(
        r"Layout::for_value_raw\(([^)]+)\)",
        r"Layout::for_value(*\1)",
        text)

    # `rusty::num::NonZero<size_t>::MAX` — missing static member.
    # Substitute with the type's max value.
    text = text.replace(
        "rusty::num::NonZero<size_t>::MAX",
        "rusty::num::NonZero<size_t>::new_(SIZE_MAX).unwrap()")
    text = text.replace(
        "rusty::num::NonZero<unsigned long>::MAX",
        "rusty::num::NonZero<unsigned long>::new_(SIZE_MAX).unwrap()")
    # Then inject the helper lambda at the top of the module (just
    # after the namespace open). Idempotent.
    cast_stub = ("namespace { inline constexpr auto cast_identity_stub = "
                 "[](auto&& x) { return std::forward<decltype(x)>(x); }; "
                 "}\n")
    if "cast_identity_stub" in text and cast_stub not in text:
        # Add right after `namespace rc_port {`.
        for wrap in ("namespace rusty::port::rc {\n", "namespace rc_port {\n"):
            if wrap in text:
                text = text.replace(wrap, wrap + cast_stub + "\n", 1)
                break

    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_drop_misplaced_module_imports(cpp_out: Path) -> int:
    """Same shape as cell_port: transpiler emits late `import
    rc_port.lazy/once/etc.;` for submodules we haven't vendored.
    Comment them and the dependent re-exports."""
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r"^import rc_port\.\w+;\s*$",
        "// import rc_port.<sub>; — sub-module not vendored",
        text, flags=re.MULTILINE)
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_global_helper_calls(cpp_out: Path) -> int:
    """Helpers that live in `rc_port` namespace at file scope but
    get called with extra qualifier prefixes:

    - `::is_dangling<...>(ptr)` → `is_dangling<...>(ptr)`
    - `::data_offset_alignment(...)` → `data_offset_alignment(...)`
      Both free templates live in `rc_port::` namespace.
    - `Rc<T, A>::rc_inner_layout_for_value_layout(...)` →
      `rc_inner_layout_for_value_layout(...)`
      `Rc<T,A>` has no such static method; it's a free helper.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(r"(?<![A-Za-z0-9_:])::is_dangling<", "is_dangling<", text)
    text = re.sub(
        r"(?<![A-Za-z0-9_:])::data_offset_alignment\(",
        "data_offset_alignment(",
        text,
    )
    text = re.sub(
        r"\bRc<T,\s*A>::rc_inner_layout_for_value_layout\b",
        "rc_inner_layout_for_value_layout",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_stubbed_trait_method_syntax(cpp_out: Path) -> int:
    """The transpiler stubs `Rc::is::<U>()` (turbofish trait-method
    call) as `false /* … */` but leaves the original closing parens
    that were part of the surrounding `if (!(rusty::detail::deref(...))) {`
    expression — yielding `if (false /* … */)))) {` with 4 closing
    parens. Strip the extras.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r"if \(false /\* Rc::is::<U>\(\) trait method stubbed \*/\)\)\)\) \{",
        "if (false /* Rc::is::<U>() trait method stubbed */) {",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_non_zero_max(cpp_out: Path) -> int:
    """`NonZeroUsize::MAX` — our `rusty::num::NonZero<T>` doesn't
    expose a `MAX` constant. Rewrite the call to construct a NonZero
    with `numeric_limits<size_t>::max()` directly, without the
    `rusty::clone(rusty::clone(...))` wrap from the transpiler emit
    (which becomes ambiguous on NonZero, as it has a deleted copy
    plus a `clone()` method that rusty::clone matches twice).
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r"rusty::clone\(rusty::clone\(NonZeroUsize::MAX\)\)",
        "rusty::num::NonZero<size_t>(std::numeric_limits<size_t>::max())",
        text,
    )
    # Catch any bare leftover.
    text = re.sub(
        r"\bNonZeroUsize::MAX\b",
        "rusty::num::NonZero<size_t>(std::numeric_limits<size_t>::max())",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_empty_fmt_return(cpp_out: Path) -> int:
    """`fmt()` method body emits `return /* write!(f, "(Weak)") */;`
    after the transpiler comments out the `write!` macro — yielding a
    return-no-value from a non-void function. Substitute a default
    Ok-return so the method type-checks.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r'return /\* write!\(f , "\(Weak\)"\) \*/;',
        'return rusty::fmt::Result::Ok({});',
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_stub_orphan_impls(cpp_out: Path) -> int:
    """The transpiler emits "orphan impl" free functions for impls
    whose host type lives in another TU (Pin, T, I, etc.). These
    functions reference `T`/`I` and `(*this)` outside a class scope,
    which is invalid C++.

    Wrap each orphan block (from `// TODO orphan impl:` marker
    through the next blank-line + `// TODO orphan` marker or the
    namespace-close) in a `#if 0 … #endif` so they don't compile.
    Doesn't touch the rest of the file.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    lines = path.read_text().splitlines(keepends=True)
    n = len(lines)
    out: list[str] = []
    i = 0
    changed = False
    while i < n:
        if lines[i].startswith("// TODO orphan impl:"):
            # Find the end of this orphan block — first match of:
            #   - next `// TODO orphan impl:`
            #   - `export template<typename T>` at column 0 (real defs)
            #   - `template<typename T>` at column 0 followed by a
            #     `bool is_dangling`/`size_t data_offset_alignment`
            #     (the real free helpers that should NOT be stubbed)
            #   - end of file / namespace close
            j = i + 1
            while j < n:
                line = lines[j]
                # The real free helpers begin with `export template`
                # OR with a non-comment, non-indented signature that
                # is one of our known helpers. Use a conservative
                # cutoff: real helpers start with `export ` at col 0.
                if (
                    line.startswith("// TODO orphan impl:")
                    or line.startswith("export ")
                    or line.startswith("} // namespace")
                ):
                    break
                j += 1
            # Wrap [i..j) in #if 0 … #endif
            out.append("#if 0  // patcher: orphan-impl block stubbed\n")
            out.extend(lines[i:j])
            out.append("#endif  // patcher: end orphan-impl stub\n")
            i = j
            changed = True
            continue
        out.append(lines[i])
        i += 1
    if changed:
        path.write_text("".join(out))
        return 1
    return 0


def patch_is_dangling_addr(cpp_out: Path) -> int:
    """`(reinterpret_cast<const std::tuple<>*>(ptr))->addr()` — Rust
    casts `*const T` to `*const ()` then calls `.addr()` to get the
    raw integer. In C++ we can `reinterpret_cast<size_t>(ptr)`
    directly; no intermediate `()` cast needed.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r"\(reinterpret_cast<const (?:std::tuple<>|rusty::Unit)\*>\((\w+)\)\)->addr\(\)",
        r"reinterpret_cast<size_t>(\1)",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_stub_assume_init(cpp_out: Path) -> int:
    """`Rc<typename __TemplateArgs<T>::arg_0, A> assume_init() { … }`
    inside the Rc class body — the return type depends on
    `__TemplateArgs<T>` which isn't specialized for `string_view`,
    `span<const u8>`, etc. The method is meant only for T =
    MaybeUninit<X>, but C++ instantiates the signature whenever
    Rc<T> is instantiated (because methods of class templates are
    instantiated on demand, but the return-type SFINAE here doesn't
    cover all paths).

    Easiest fix: change the return type to `auto` so the dependent
    type is only resolved when the method is actually called.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    # Anchor with leading whitespace to avoid matching inside
    # UniqueRc<typename …>.
    text = re.sub(
        r"(?<=[\s])Rc<typename __TemplateArgs<T>::arg_0, A> assume_init\(\)",
        "auto assume_init()",
        text,
    )
    # Same for UniqueRc.
    text = re.sub(
        r"(?<=[\s])UniqueRc<typename __TemplateArgs<T>::arg_0, A> assume_init\(\)",
        "auto assume_init()",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_layout_field_access(cpp_out: Path) -> int:
    """`rusty::alloc::Layout` has `size` and `align` as fields, not
    methods (see include/rusty/alloc.hpp:24-25). The transpiler emits
    method-call syntax `.size()` / `.align()` from Rust. Rewrite to
    field-access shape.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(r"\blayout\.size\(\)", "layout.size", text)
    text = re.sub(r"\blayout\.align\(\)", "layout.align", text)
    if text != original:
        path.write_text(text)
        return 1
    return 0


# `impl Drop for Weak` is deliberately NOT patched any more. A rule here used
# to replace the whole `~Weak()` body (the transpiler lowered rc.rs's
# `let inner = if let Some(inner) = self.inner() { inner } else { return };`
# to `_iflet_value0.emplace(return)`), and the replacement stopped after
# `inner.dec_weak()`: it never freed the RcInner block when the weak count
# reached zero. Rc's last drop frees through drop_slow's temporary Weak, so
# every Rc allocation of the port leaked. ee176106 fixed the VENDORED FILE by
# hand ("Port fix (was a leak)") without fixing this rule, and the 1feb432b
# re-vendoring, which regenerates from transpiler + patcher alone, silently
# dropped the fix again. The transpiler now lowers a diverging else branch as
# a statement, so its ~Weak is rc.rs's: decrement, and deallocate through
# `self.alloc` when the weak count is 0. check_drop_paths() below refuses an
# output whose ~Weak (or any other block-freeing path) lost that.


def patch_uniquerc_destructor(cpp_out: Path) -> int:
    """`~UniqueRc()` calls `(*this).deref_mut()` (rc.rs:
    `drop_in_place(DerefMut::deref_mut(self))`), but the port's `UniqueRc`
    exposes the value through `operator*`, not `deref_mut`. Destroy the
    VALUE in place, as drop_slow does. (The rule used to pass
    `this->ptr.as_ptr()`, an `RcInner<T>*`: that destroyed the counters too
    and then read the weak count out of the destroyed object.)
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r"drop_in_place\(\(\*this\)\.deref_mut\(\)\);",
        "rusty::ptr::drop_in_place(&(*rusty::as_ptr(this->ptr)).value);",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_rcinner_methods(cpp_out: Path) -> int:
    """`RcInner<T>` has only `strong`/`weak` fields (typed
    `rusty::Cell<size_t>`) — no methods. But the rest of the
    transpiled body calls `inner().inc_strong()`, `inner().dec_strong()`,
    `inner().strong()` (count), and weak equivalents. Those are the
    `RcInnerPtr` trait methods that Rust impls for `RcInner<T>` but
    the transpiler emits as a separate (abstract) class instead of
    actual trait impls on `RcInner`.

    Surface fixes:
      • Inject `inc_strong/dec_strong/inc_weak/dec_weak` methods
        into `RcInner<T>` (the field names don't conflict).
      • Rewrite `.strong()` → `.strong.get()` and `.weak()` →
        `.weak.get()` to read the cell value via field access
        (since adding a `strong()` method would clash with the
        `strong` field name in C++).
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text

    # Also inject the same methods into `WeakInner` (a sibling
    # type that holds references to the cells rather than owning
    # them — but the patched method bodies still work because the
    # field type is `const Cell<size_t>&`).
    WEAK_METHODS = (
        "    // patcher: WeakInner inc/dec methods injected\n"
        "    void inc_strong() const { this->strong.set(this->strong.get() + 1); }\n"
        "    void dec_strong() const { this->strong.set(this->strong.get() - 1); }\n"
        "    void inc_weak()   const { this->weak.set(this->weak.get() + 1); }\n"
        "    void dec_weak()   const { this->weak.set(this->weak.get() - 1); }\n"
    )
    # Use a more-specific marker for the WeakInner injection so it
    # doesn't share the marker namespace with the RcInner one below.
    if "WeakInner" in text and "// patcher: WeakInner inc/dec methods injected" not in text:
        # WeakInner is non-templated. Find its body and inject before `};`.
        m = re.search(
            r"struct WeakInner \{[^}]*?\n\};",
            text,
            flags=re.DOTALL,
        )
        if m:
            new_block = m.group(0).replace("\n};", "\n" + WEAK_METHODS + "};")
            text = text.replace(m.group(0), new_block, 1)

    # 1. Inject methods into RcInner<T>. Find the struct's closing
    # `};` (the first one after `template<typename T>\nstruct RcInner {`).
    METHODS = (
        "    // patcher: RcInner inc/dec methods injected\n"
        "    void inc_strong() const { this->strong.set(this->strong.get() + 1); }\n"
        "    void dec_strong() const { this->strong.set(this->strong.get() - 1); }\n"
        "    void inc_weak()   const { this->weak.set(this->weak.get() + 1); }\n"
        "    void dec_weak()   const { this->weak.set(this->weak.get() - 1); }\n"
    )
    if "// patcher: RcInner inc/dec methods injected" not in text:
        lines = text.splitlines(keepends=True)
        out: list[str] = []
        i = 0
        n = len(lines)
        in_rcinner = False
        depth = 0
        while i < n:
            ln = lines[i]
            if (
                ln.startswith("template<typename T>")
                and i + 1 < n
                and lines[i + 1].startswith("struct RcInner {")
            ):
                in_rcinner = True
                out.append(ln)
                i += 1
                out.append(lines[i])
                depth = 1
                i += 1
                continue
            if in_rcinner:
                # Track brace depth; insert methods before depth → 0.
                opens = ln.count("{")
                closes = ln.count("}")
                # If this line closes the struct (depth would drop to 0),
                # inject methods before it.
                if depth - closes == 0 and closes >= 1:
                    out.append(METHODS)
                    out.append(ln)
                    in_rcinner = False
                    i += 1
                    continue
                depth += opens - closes
                out.append(ln)
                i += 1
                continue
            out.append(ln)
            i += 1
        text = "".join(out)

    # 2. Rewrite call-site `.strong()` → `.strong.get()` and
    # `.weak()` → `.weak.get()`. We can use a bare `\.strong\(\)` /
    # `\.weak\(\)` regex because the dot-prefix guarantees we're not
    # matching `inc_strong()` / `dec_strong()` / `strong_ref()` /
    # similar — those have an underscore (or `_ref`) between `.` and
    # `strong`/`weak`, not a literal `.strong(` / `.weak(`.
    text = re.sub(r"(?<!__self)\.strong\(\)", ".strong.get()", text)
    text = re.sub(r"(?<!__self)\.weak\(\)",   ".weak.get()",   text)

    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_nonnull_auto_static_calls(cpp_out: Path) -> int:
    """`NonNull<auto>::as_ptr(this->ptr)` — transpiler emit of a Rust
    `NonNull::as_ptr(self.ptr)` static-method call left `auto` as a
    template argument, which C++ doesn't allow in template-argument
    position. NonNull also exposes `as_ptr` as a member method, so
    rewrite the call to `<recv>.as_ptr()` shape.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    # Match `NonNull<auto>::method(arg)` → `arg.method()`.
    text = re.sub(
        r"NonNull<auto>::as_ptr\(([^)]+)\)",
        r"\1.as_ptr()",
        text,
    )
    # 2026-10 transpiler: the owner is recovered from the argument as
    # `std::remove_cvref_t<decltype((this_.ptr))>::as_ptr(this_.ptr)` — still
    # a static-style call of a member; same member-call rewrite.
    text = re.sub(
        r"std::remove_cvref_t<decltype\(\(([A-Za-z_][\w.>-]*)\)\)>::as_ptr\(\1\)",
        r"\1.as_ptr()",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


DROP_SLOW_BODY = """        // Port: rc.rs builds `let _weak = Weak { ptr: self.ptr, alloc:
        // &self.alloc };`, a `Weak<T, &A>` that BORROWS the Rc's allocator and,
        // going out of scope (also while T's destructor unwinds), drops the
        // implicit weak reference and frees the block when it was the last.
        // The port's `Weak<T, A>` owns its allocator, so a temporary one needs
        // either a clone (A: Clone, which `Drop for Rc` does not require) or a
        // default-constructed allocator (the wrong one). This guard is that
        // borrowed Weak's drop, through the Rc's own allocator.
        struct DropSlowWeak {
            Rc& rc;
            ~DropSlowWeak() noexcept(false) {
                rc.inner().dec_weak();
                if (rc.inner().weak.get() == 0) {
                    rusty::deref_call(rc.alloc, rusty::detail::__mdisp_deallocate{}, rusty::ptr::cast(rc.ptr), Layout::for_value(*rusty::as_ptr(rc.ptr)));
                }
            }
        };
        const DropSlowWeak _weak{*this};
        // @unsafe
        {
            rusty::ptr::drop_in_place(&(*rusty::as_ptr(this->ptr)).value);
        }
"""


def patch_drop_slow_weak_ctor(cpp_out: Path) -> int:
    """`drop_slow()`: the transpiler emits rc.rs's temporary Weak as
    `Weak<T, A>(this->ptr, &this->alloc)`, the address of the allocator where
    the port's Weak takes one by value. Replace the body with DROP_SLOW_BODY,
    a guard that borrows the Rc's allocator as rc.rs's `Weak<T, &A>` does.

    History: this rule first passed a default-constructed `A{}` (the wrong
    allocator for a stateful A) and also rewrote every
    `rusty::clone(this->alloc)` / `rusty::clone(this_.alloc)` /
    `rusty::clone(other.alloc)` to `A{}` (rusty::clone was ambiguous on
    `Global` then; it no longer is), which silently swapped a stateful
    allocator for a default one in Rc::clone, downgrade, upgrade and
    Weak::clone. Those calls are left as the transpiler emits them. Then it
    passed `rusty::clone(this->alloc)`, which made dropping an Rc require a
    copyable allocator.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = _require_fn_body(text, r"^    void drop_slow\(\) \{$", DROP_SLOW_BODY, "    }", "drop_slow")
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_data_offset_stub(cpp_out: Path) -> int:
    """`data_offset<T>(ptr)` uses `rusty::ptr::Alignment::of_val_raw`
    which is a Rust intrinsic we don't expose. Stub the body to
    `std::abort()` — the function is only on init/dealloc paths
    that the smoke test doesn't exercise.

    Also: `Layout::padding_needed_for(align: usize)` expects `size_t`
    but the rc_port emit passes an `Alignment`. Convert via
    `.as_nonzero()` (returns the size_t value).
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r"return data_offset_alignment\(rusty::ptr::Alignment::of_val_raw\(ptr\)\);",
        "std::abort();  // patcher: Alignment::of_val_raw not available",
        text,
    )
    text = re.sub(
        r"layout\.padding_needed_for\(std::move\(alignment\)\)",
        "layout.padding_needed_for(alignment.as_nonzero())",
        text,
    )
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_dedupe_from_string_view(cpp_out: Path) -> int:
    """`static Rc<std::string_view> from(std::string_view v) { … }`
    duplicates the generic `static Rc<T, A> from(T t)` overload's
    signature when T = string_view, so clang reports
    "multiple overloads of 'from' instantiate to the same signature".
    Replace the specialized method (signature through matching `}`)
    with a single-line comment. The body has nested `// @unsafe { … }`
    blocks, so we need a balanced-brace walk, not a non-greedy regex.
    """
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    lines = path.read_text().splitlines(keepends=True)
    n = len(lines)
    out: list[str] = []
    i = 0
    changed = False
    sig = "static Rc<std::string_view> from(std::string_view v) {"
    while i < n:
        if sig in lines[i]:
            indent_match = re.match(r"^(\s*)", lines[i])
            indent = indent_match.group(1) if indent_match else "    "
            # Walk balanced braces from the `{` at end of signature.
            brace_col = lines[i].rfind("{")
            depth = 0
            j = i
            k = brace_col
            end_line = -1
            while j < n:
                chars = lines[j]
                while k < len(chars):
                    ch = chars[k]
                    if ch == "{":
                        depth += 1
                    elif ch == "}":
                        depth -= 1
                        if depth == 0:
                            end_line = j
                            break
                    k += 1
                if end_line >= 0:
                    break
                j += 1
                k = 0
            if end_line >= 0:
                out.append(
                    f"{indent}// patcher: dropped duplicate "
                    "`from(string_view)` — generic `from(T)` "
                    "covers this case\n"
                )
                i = end_line + 1
                changed = True
                continue
        out.append(lines[i])
        i += 1
    if changed:
        path.write_text("".join(out))
        return 1
    return 0


# The user-facing alias block after the namespace wrap: `rusty::rc::Rc`,
# `Weak`, `UniqueRc` mirror Rust's `std::rc::*`. Hand-written at the first
# vendoring; lost by every regen until this rule.
USER_FACING_ALIASES = """
// User-facing aliases: `rusty::rc::*` mirrors Rust's `std::rc::*`.
// End users don't observe the underlying `rusty::port::*` scaffolding.
export namespace rusty::rc {
    template<typename T, typename A = ::rusty::alloc::Global>
    using Rc = ::rusty::port::rc::Rc<T, A>;
    template<typename T, typename A = ::rusty::alloc::Global>
    using Weak = ::rusty::port::rc::Weak<T, A>;
    template<typename T, typename A = ::rusty::alloc::Global>
    using UniqueRc = ::rusty::port::rc::UniqueRc<T, A>;
}
"""


def patch_append_user_facing_aliases(cpp_out: Path) -> int:
    path = cpp_out / "rc_port.cppm"
    if not path.exists():
        return 0
    text = path.read_text()
    if "export namespace rusty::rc {" in text:
        return 0
    anchor = "} // namespace rusty::port::rc\n"
    if anchor not in text:
        return 0
    idx = text.rindex(anchor) + len(anchor)
    path.write_text(text[:idx] + USER_FACING_ALIASES + text[idx:])
    return 1


def patch_string_module_qualified_string(cpp_out: Path) -> int:
    """`use crate::string::String` in the single-file port: the transpiler
    spells the type `string::String` (the module does not exist here) while
    the file already carries `using rusty::String;`."""
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    new = re.sub(r"(?<![A-Za-z0-9_:])string::String\b", "rusty::String", text)
    if new == text:
        return 0
    path.write_text(new)
    return 1


def patch_from_raw_byte_sub(cpp_out: Path) -> int:
    """`ptr.byte_sub(offset)` on a raw `*const T` lowers to a member call a
    C++ pointer does not have; the RcInner<T>* is plain address arithmetic
    (the vendored hand-port)."""
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    new = re.sub(
        r"rusty::detail::ptr_cast<std::add_pointer_t<RcInner<T>>>\(ptr->byte_sub\(std::move\(offset\)\)\)",
        "reinterpret_cast<std::add_pointer_t<RcInner<T>>>(reinterpret_cast<std::uintptr_t>(ptr) - offset)",
        text)
    if new == text:
        return 0
    path.write_text(new)
    return 1


def patch_cow_stub(cpp_out: Path) -> int:
    """`impl From<Cow<'_, T>> for Rc<T>` names `borrow::Cow<T>`; the borrow
    module is not vendored. A forward declaration inside the wrap lets the
    (never instantiated) member template parse."""
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    marker = "// patcher: Cow stub (borrow module not vendored)"
    if marker in text or "borrow::Cow<" not in text:
        return 0
    wrap = "namespace rusty::port::rc {\n"
    if wrap not in text:
        return 0
    text = text.replace(wrap, wrap + "namespace borrow { template<class T> struct Cow; }  " + marker + "\n", 1)
    path.write_text(text)
    return 1


# ---------------------------------------------------------------------------
# 2026-10 re-baseline: the vendored rc_port carried HAND-WRITTEN bodies that
# no rule reproduced (lost on every regen). Each is codified here against
# the current transpiler's signature spelling. The ports stay compile+test
# targets, not byte-faithful std; see the comments inside each body.
# ---------------------------------------------------------------------------
VENDORED_FROM_BOX_IN_BODY = """        // Port: move the boxed value into a fresh Rc allocation (the
        // Rust byte-relocation dance needs Box raw-parts APIs the port
        // Box does not expose). The Rc is allocated from a clone of the
        // Box's allocator, as rc.rs allocates it from the Box's own.
        T value = std::move(rusty::detail::deref_if_pointer_like(src));
        return Rc<T, A>::new_in(std::move(value), rusty::clone(src.allocator()));
"""
VENDORED_UNIQUE_RC_NEW_IN_BODY = """        // Port: route through the healthy Rc allocation path, then
        // rewire the counters to UniqueRc's invariant (strong=0,
        // weak=1 — the implicit weak Rc already holds).
        auto rc_md = rusty::mem::manually_drop_new(Rc<T, A>::new_in(std::move(value), std::move(alloc)));
        Rc<T, A>& rc_ = *rc_md;
        rc_.inner().strong.set(static_cast<size_t>(0));
        A alloc_out = rusty::ptr::read(&rc_.alloc);
        return UniqueRc<T, A>(std::move(rc_.ptr), rusty::PhantomData<RcInner<T>>{}, rusty::PhantomData<std::add_pointer_t<T>>{}, std::move(alloc_out));
"""
VENDORED_MAKE_MUT_BODY = """        if (Rc<T, A>::strong_count(this_) != static_cast<size_t>(1)) {
            // Shared: clone the value into a fresh allocation from a clone
            // of the same allocator (rc.rs: clone_from_ref_in(&**this,
            // this.alloc.clone())).
            this_ = Rc<T, A>::clone_from_ref_in(rusty::detail::deref_if_pointer_like(this_), rusty::clone(this_.alloc));
        } else if (Rc<T, A>::weak_count(this_) != static_cast<size_t>(0)) {
            // Only Weaks share it: rc.rs moves the value's bytes into a fresh
            // allocation and leaves the old block to the Weaks (strong 0, so
            // they no longer upgrade; the last one frees it). The port has no
            // byte relocation, so it move-constructs the value into the fresh
            // block and then destroys the moved-from value in place: the value
            // is destroyed exactly once and the old block holds no live
            // object. (The port used to copy-construct here, and the old
            // value's destructor never ran.)
            RcInner<T>* old = rusty::as_ptr(this_.ptr);
            Rc<T, A> fresh = Rc<T, A>::new_in(std::move(old->value), rusty::clone(this_.alloc));
            // @unsafe
            {
                rusty::ptr::drop_in_place(&old->value);
                this_.inner().dec_strong();
                this_.inner().dec_weak();
                // rc.rs's `ptr::write(this, ..)` overwrites the old Rc without
                // dropping it, so the old Rc's allocator (already cloned into
                // the fresh one) is never dropped: an allocator instance leak,
                // invisible for Global. The port destroys it first, then
                // writes the fresh Rc over the dead object.
                std::destroy_at(std::addressof(this_.alloc));
                rusty::ptr::write(&this_, std::move(fresh));
            }
        }
        // @unsafe
        {
            return this_.ptr.as_mut().value;
        }
"""
VENDORED_CLONE_FROM_REF_IN_BODY = """        // Port: Clone::clone == copy-construct; the UniqueRcUninit
        // byte-clone dance needs raw-layout APIs the port lacks.
        return Rc<T, A>::new_in(T(value), std::move(alloc));
"""
VENDORED_TRY_NEW_IN_BODY = """        // Port: rc.rs does `Box::into_unique(Box::try_new_in(RcInner { .. },
        // alloc)?)`; the port Box has no into_unique, so the RcInner is
        // allocated through `alloc` directly, as Box::try_new_in would, and
        // the Rc keeps `alloc`: the last Weak frees the block through it.
        // (The port used to allocate through Global and keep a
        // default-constructed allocator, so a custom allocator's block was
        // freed through a default instance.)
        constexpr auto layout = rusty::alloc::Layout::for_value<RcInner<T>>();
        auto mem = alloc.allocate(layout);
        if (mem.is_err()) {
            return rusty::Result<Rc<T, A>, rusty::alloc::AllocError>::Err(rusty::alloc::AllocError{});
        }
        auto* inner = ::new (static_cast<void*>(std::move(mem).unwrap().as_ptr())) RcInner<T>{.strong = rusty::Cell<size_t>::new_(static_cast<size_t>(1)), .weak = rusty::Cell<size_t>::new_(static_cast<size_t>(1)), .value = std::move(value)};
        return rusty::Result<Rc<T, A>, rusty::alloc::AllocError>::Ok(
            Rc<T, A>::from_inner_in(rusty::ptr::NonNull<RcInner<T>>::new_unchecked(inner), std::move(alloc)));
"""
VENDORED_TRY_CLONE_FROM_REF_IN_BODY = """        // Port (ee176106's hand fix, lost by the 1feb432b re-vendoring):
        // Clone::clone == copy-construct, as clone_from_ref_in; the
        // UniqueRcUninit clone_to_uninit dance does not compile in the port.
        return Rc<T, A>::try_new_in(T(value), std::move(alloc));
"""
VENDORED_WEAK_DEFAULT_CTOR = """    // Port (hand-written-Weak compatibility, b00442e5; lost by the 1feb432b
    // re-vendoring): a default-constructed Weak is `Weak::new()`, the
    // dangling sentinel that never upgrades and frees nothing (rc.rs:
    // `impl<T> Default for Weak<T>`). C++ consumers declare `Weak<T> w{};`.
    Weak() requires std::is_default_constructible_v<A>
        : Weak(rusty::ptr::NonNull<RcInner<T>>::without_provenance(rusty::num::NonZero<size_t>(std::numeric_limits<size_t>::max())), A{}) {}
"""
VENDORED_TRY_UNWRAP_BODY = """        if (Rc<T, A>::strong_count(this_) == static_cast<size_t>(1)) {
            auto this_shadow1 = rusty::mem::manually_drop_new(std::move(this_));
            Rc<T, A>& rc_ = *this_shadow1;
            T val = rusty::ptr::read(const_cast<std::add_pointer_t<T>>(Rc<T, A>::as_ptr(rc_)));
            A alloc = rusty::ptr::read(&rc_.alloc);
            rc_.inner().dec_strong();
            const auto _weak = Weak<T, A>(std::move(rc_.ptr), std::move(alloc));
            return rusty::Result<T, Rc<T, A>>::Ok(std::move(val));
        } else {
            return rusty::Result<T, Rc<T, A>>::Err(std::move(this_));
        }
"""
VENDORED_RC_DEREF_SHIMS = """    // Hand-written-Arc-compatibility extensions. Rust's std::rc::Rc<T>
    // only allows immutable access through operator*; consumers needing
    // mutation go through Cell<T> / RefCell<T>. The hand-written legacy
    // `rusty::Rc<T>` exposed mutable access freely via `rc->`, so the
    // mako rrr codebase (and ported transaction protocols) call `rc->m`
    // and `rc.get()` directly. Surface these here to keep that code
    // building after the rusty::Rc alias was retargeted at this
    // transpiled port. @unsafe: this breaks Rust's aliasing invariants
    // if multiple Rc holders coexist with mutators.
    T& operator*() {
        return const_cast<T&>(this->inner().value);
    }
    const T* operator->() const {
        return &this->inner().value;
    }
    T* operator->() {
        return const_cast<T*>(&this->inner().value);
    }
    T* get() {
        return const_cast<T*>(&this->inner().value);
    }
    const T* get() const {
        return &this->inner().value;
    }
"""

# `Rc::make(args...)` / `Rc::make_with(factory)`: the runtime's in-place
# constructors, which the transpiler emits for `Rc::new(T::new(..))` when T
# cannot be moved (a `cpp_ctor` type, or a `PhantomPinned` one such as SRPC's
# `Reactor` and `Fiber`: codegen's proven_cpp_ctor_arc_make_target and
# proven_pinned_factory_make_with_target). `Rc::new_(T value)` moves its
# argument into the RcInner; these build T inside the allocation instead.
# They allocate exactly as `new_` does (`Box<RcInner<T>>`, leaked into the
# Rc), so drop_slow frees them the same way. The aggregate's `.value` is
# initialized from a prvalue, which C++17 elides: no move constructor is
# involved, and neither is RcInner's.
VENDORED_RC_IN_PLACE_FACTORIES = """    template<typename... Args>
    static Rc<T> make(Args&&... args) {
        return Rc<T, A>::from_inner(rusty::from_into<rusty::ptr::NonNull<RcInner<T>>>((rusty::Box<RcInner<T>>::emplace_with([&] { return RcInner<T>{.strong = rusty::Cell<size_t>::new_(static_cast<size_t>(1)), .weak = rusty::Cell<size_t>::new_(static_cast<size_t>(1)), .value = T(std::forward<Args>(args)...)}; })).leak()));
    }
    template<typename F>
    static Rc<T> make_with(F&& factory) {
        return Rc<T, A>::from_inner(rusty::from_into<rusty::ptr::NonNull<RcInner<T>>>((rusty::Box<RcInner<T>>::emplace_with([&] { return RcInner<T>{.strong = rusty::Cell<size_t>::new_(static_cast<size_t>(1)), .weak = rusty::Cell<size_t>::new_(static_cast<size_t>(1)), .value = std::forward<F>(factory)()}; })).leak()));
    }
"""


def _replace_fn_body(text: str, sig_re: str, new_body: str, close: str) -> tuple[str, bool]:
    """Replace the body of the function whose signature LINE matches sig_re
    (multiline regex, the line ends with `{`). `close` is the line that ends
    the function (`    }` for an in-class member, `}` for an out-of-line
    definition). Idempotent when new_body is already there."""
    m = re.search(sig_re, text, flags=re.M)
    if not m:
        return text, False
    start = m.end()  # just after the `{` line's newline
    end = text.find("\n" + close + "\n", start)
    if end == -1:
        return text, False
    current = text[start + 1:end + 1]
    if current == new_body:
        return text, False
    return text[:start + 1] + new_body + text[end + 1:], True


class PatchAnchorMissing(Exception):
    """A rule that MUST apply found nothing to apply to. A silent no-op is how
    the hand fixes were lost before (see check_drop_paths)."""


def _require_fn_body(text: str, sig_re: str, new_body: str, close: str, name: str) -> str:
    """_replace_fn_body, but the signature must exist: already applied is
    fine, missing is an error, not a skip."""
    if not re.search(sig_re, text, flags=re.M):
        raise PatchAnchorMissing(f"{name}: signature not found: {sig_re}")
    text, _ = _replace_fn_body(text, sig_re, new_body, close)
    return text


def _require_replace(text: str, old: str, new: str, name: str) -> str:
    """Replace the one occurrence of `old` by `new`; already applied is fine."""
    if old not in text and new in text:
        return text
    if text.count(old) != 1:
        raise PatchAnchorMissing(
            f"{name}: expected one occurrence, found {text.count(old)}: {old.strip()[:100]}")
    return text.replace(old, new, 1)


def patch_vendored_hand_ports(cpp_out: Path) -> int:
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = _require_fn_body(text, r"^    static Rc<T, A> from_box_in\(rusty::Box<T, A> src\) \{$",
                            VENDORED_FROM_BOX_IN_BODY, "    }", "from_box_in")
    text = _require_fn_body(text, r"^    static UniqueRc<T, A> new_in\(T value, A alloc\) \{$",
                            VENDORED_UNIQUE_RC_NEW_IN_BODY, "    }", "UniqueRc::new_in")
    # try_new_in: the Box raw-parts dance (`Box::into_unique(Box::try_new_in(..)?)`)
    # — the port Box has no such API; the vendored body allocates through
    # `alloc` itself. (Its `decltype((RUSTY_TRY_INTO(..)))` owner spelling
    # also crashed clang 22's BMI reader.)
    text = _require_fn_body(text, r"^    static rusty::Result<Rc<T, A>, rusty::alloc::AllocError> try_new_in\(T value, A alloc\) \{$",
                            VENDORED_TRY_NEW_IN_BODY, "    }", "try_new_in")
    # try_unwrap: `ptr::read(&**this)` / `this.inner()` over the ManuallyDrop
    # shadow — the emitter drops the ManuallyDrop deref on method receivers
    # and on `&**x` (transpiler follow-up); the vendored body binds the Rc&.
    text = _require_fn_body(text, r"^    static rusty::Result<T, Rc<T, A>> try_unwrap\(Rc<T, A> this_\) \{$",
                            VENDORED_TRY_UNWRAP_BODY, "    }", "try_unwrap")
    # make_mut / clone_from_ref_in / try_clone_from_ref_in are defined OUT OF
    # LINE by the 2026 transpiler; the body text is indentation-agnostic.
    text = _require_fn_body(text, r"^T& Rc<T, A>::make_mut\(Rc<T, A>& this_\) \{$",
                            VENDORED_MAKE_MUT_BODY, "}", "make_mut")
    text = _require_fn_body(text, r"^Rc<T, A> Rc<T, A>::clone_from_ref_in\(const T& value, A alloc\) \{$",
                            VENDORED_CLONE_FROM_REF_IN_BODY, "}", "clone_from_ref_in")
    # try_clone_from_ref_in had no rule, so the 1feb432b re-vendoring brought
    # back the transpiled UniqueRcUninit::try_new / clone_to_uninit body,
    # which does not compile once instantiated.
    text = _require_fn_body(text, r"^rusty::Result<Rc<T, A>, rusty::alloc::AllocError> Rc<T, A>::try_clone_from_ref_in\(const T& value, A alloc\) \{$",
                            VENDORED_TRY_CLONE_FROM_REF_IN_BODY, "}", "try_clone_from_ref_in")
    # `rc->field` / `rc.get()` ergonomic shims (mako consumers), inside Rc.
    if "T* operator->() {" not in text:
        text = _require_replace(text, "    ~Rc() noexcept(false) {\n",
                                VENDORED_RC_DEREF_SHIMS + "    ~Rc() noexcept(false) {\n",
                                "Rc deref shims")
    # In-place `make` / `make_with` (non-movable payloads), beside `new_`.
    if "static Rc<T> make_with(" not in text:
        anchor = "    template<typename F>\n    static Rc<T> new_cyclic(F data_fn) {\n"
        text = _require_replace(text, anchor, VENDORED_RC_IN_PLACE_FACTORIES + anchor,
                                "Rc::make / Rc::make_with")
    # Weak's default constructor (== Weak::new()), beside new_.
    if "    Weak() requires std::is_default_constructible_v<A>\n" not in text:
        anchor = "    static constexpr Weak<T> new_() {\n"
        text = _require_replace(text, anchor, VENDORED_WEAK_DEFAULT_CTOR + anchor,
                                "Weak default constructor")
    # Rc::into_raw_with_allocator: `Self::as_ptr(&this)` over the ManuallyDrop
    # shadow; the emitter passes the ManuallyDrop itself (no deref coercion at
    # a call argument; transpiler follow-up). UniqueRc::unwrap's
    # `ptr::read(&**this)` derefs once where Rust derefs twice.
    text = _require_replace(text,
        "        auto ptr_shadow1 = Rc<T, A>::as_ptr(this_shadow1);\n",
        "        auto ptr_shadow1 = Rc<T, A>::as_ptr(*this_shadow1);\n",
        "Rc::into_raw_with_allocator: ManuallyDrop deref")
    text = _require_replace(text,
        "        T val = rusty::ptr::read(rusty::addr_of_temp(rusty::detail::deref_if_pointer_like(this_shadow1)));\n",
        "        T val = rusty::ptr::read(const_cast<std::add_pointer_t<T>>(UniqueRc<T, A>::as_ptr(*this_shadow1)));\n",
        "UniqueRc::unwrap: ManuallyDrop deref")
    # try_allocate_for_layout: the counters are Cell<usize>; the emitter
    # typed `Cell::new(1)` from the literal.
    text = text.replace("std::conditional_t<true, Cell<int32_t>, T>::new_(1)",
                        "rusty::Cell<size_t>::new_(static_cast<size_t>(1))")
    # data_offset<T>: the value's offset inside RcInner<T> is `offsetof`; the
    # transpiled `data_offset_alignment(Alignment::of_val_raw(ptr))` route
    # computed a wrong offset (into_raw/from_raw round trip segfaulted).
    text = _require_fn_body(text, r"^size_t data_offset\(std::add_pointer_t<std::add_const_t<T>> ptr\) \{$",
                            "    // Port: T is always sized here — the value's offset inside RcInner<T>.\n"
                            "    (void)ptr;\n"
                            "    return offsetof(RcInner<T>, value);\n", "}", "data_offset")
    # UniqueRcUninit::data_ptr: `ptr.byte_add(offset)` on a raw pointer.
    text = text.replace(
        "rusty::detail::ptr_cast<std::add_pointer_t<T>>(rusty::as_ptr(this->ptr)->byte_add(std::move(offset)))",
        "reinterpret_cast<std::add_pointer_t<T>>(reinterpret_cast<std::uintptr_t>(rusty::as_ptr(this->ptr)) + offset)")
    if text == original:
        return 0
    path.write_text(text)
    return 1


def _fn_body(text: str, signature: str) -> str | None:
    """The balanced-brace body of the first function whose signature line
    contains `signature` (which ends with its opening `{`), or None."""
    i = text.find(signature)
    if i == -1:
        return None
    k = i + len(signature) - 1
    depth = 0
    for j in range(k, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[k:j + 1]
    return None


# The paths that free an RcInner block, and what each must still contain after
# transpiling + patching. They mirror rc.rs's `impl Drop for Weak / UniqueRc /
# UniqueRcUninit` and `Rc::drop_slow`. A rule (or a transpiler change) that
# strips one of these fails the regeneration here instead of leaking at run
# time: ee176106's hand-written ~Weak deallocation was lost exactly that way.
# A default-constructed allocator (`A{}`) standing in for the one the Rc holds.
DEFAULT_ALLOCATOR = r"(?<![\w:])A\{\}"
# drop_slow's guard over the Rc's allocator, and the value drop it must outlive.
DROP_SLOW_GUARD = "const DropSlowWeak _weak{*this};"
DROP_SLOW_VALUE_DROP = "rusty::ptr::drop_in_place(&(*rusty::as_ptr(this->ptr)).value);"
# Each entry: (name, signature line, substrings the body must contain,
# regexes it must not match).
DROP_PATH_REQUIREMENTS = [
    ("Weak::drop", "    ~Weak() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",   # a moved-from / forgotten Weak frees nothing
        "this->inner()",                       # a dangling Weak::new() has no block,
        ".is_some())) { return; }",            # and frees nothing
        "dec_weak",
        "== 0",                                # frees only when the weak count reaches 0
        "rusty::deref_call(this->alloc, rusty::detail::__mdisp_deallocate{}",  # through its own allocator
    ], [r"emplace\(return\)"]),
    ("UniqueRc::drop", "    ~UniqueRc() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",
        "rusty::ptr::drop_in_place(&(*rusty::as_ptr(this->ptr)).value);",
        "dec_weak",
        "== 0",
        "rusty::deref_call(this->alloc, rusty::detail::__mdisp_deallocate{}",
    ], [r"drop_in_place\(this->ptr\.as_ptr\(\)\)"]),
    ("UniqueRcUninit::drop", "    ~UniqueRcUninit() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",
        "__mdisp_deallocate",
    ], []),
    ("Rc::drop", "    ~Rc() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",
        "dec_strong",
        "== 0",
        "this->drop_slow();",                  # the last strong reference drops the value and the implicit weak
    ], []),
    ("Rc::drop_slow", "    void drop_slow() {", [
        # rc.rs's `Weak { ptr: self.ptr, alloc: &self.alloc }`: a guard that
        # borrows the Rc's allocator, drops the implicit weak reference and
        # frees the block at weak == 0, also when T's destructor unwinds.
        "rc.inner().dec_weak();",
        "if (rc.inner().weak.get() == 0) {",
        "rusty::deref_call(rc.alloc, rusty::detail::__mdisp_deallocate{}",
        DROP_SLOW_GUARD,
        DROP_SLOW_VALUE_DROP,                  # and _check_drop_slow_order: guard first, still in scope
    ], [DEFAULT_ALLOCATOR, r"rusty::clone\(this->alloc\)"]),
    ("Rc::make_mut", "T& Rc<T, A>::make_mut(Rc<T, A>& this_) {", [
        "rusty::clone(this_.alloc)",           # both arms allocate from the Rc's own allocator
        "std::move(old->value)",               # weakly shared: the value moves, it is not copied
        "rusty::ptr::drop_in_place(&old->value);",
        # The old block keeps only its Weaks: strong goes to 0 (they no longer
        # upgrade) and the implicit weak goes, so the last Weak frees it.
        "this_.inner().dec_strong();",
        "this_.inner().dec_weak();",
        "std::destroy_at(std::addressof(this_.alloc));",
    ], [DEFAULT_ALLOCATOR]),
    ("Rc::try_unwrap", "    static rusty::Result<T, Rc<T, A>> try_unwrap(Rc<T, A> this_) {", [
        "rc_.inner().dec_strong();",           # the value left: strong 1 -> 0 before the implicit weak goes
        "Weak<T, A>(std::move(rc_.ptr), std::move(alloc))",
    ], []),
    ("Rc::try_new_in", "    static rusty::Result<Rc<T, A>, rusty::alloc::AllocError> try_new_in(T value, A alloc) {", [
        "alloc.allocate(layout)",
        "std::move(alloc)",
    ], [DEFAULT_ALLOCATOR, r"\(void\)alloc"]),
]


def _check_drop_slow_order(body: str) -> list[str]:
    """drop_slow's order is the point: the value is dropped, then the block is
    freed. The guard that frees it must be declared BEFORE the value drop (so
    it also runs when T's destructor unwinds) and its scope must still be open
    there (a guard in a `{ }` of its own frees the block before the value is
    dropped: a use-after-free). Nothing outside the guard may free the block
    before the value drop."""
    problems = []
    g = body.find(DROP_SLOW_GUARD)
    d = body.find(DROP_SLOW_VALUE_DROP)
    if g == -1 or d == -1:
        return problems  # the substring requirements report these
    if g > d:
        problems.append("Rc::drop_slow: the guard is declared after the value drop "
                        "(T's destructor unwinding would leak the block)")
        return problems
    depth = 0
    for ch in body[g:d]:
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth < 0:
                problems.append("Rc::drop_slow: the guard's scope closes before the value "
                                "drop (the block is freed first)")
                break
    s = body.find("struct DropSlowWeak {")
    e = body.find("\n        };\n", s) if s != -1 else -1
    outside = body[:s] + body[e:] if s != -1 and e != -1 else body
    cut = outside.find(DROP_SLOW_VALUE_DROP)
    if "__mdisp_deallocate" in outside[:cut]:
        problems.append("Rc::drop_slow: a deallocation outside the guard precedes the value drop")
    return problems


def check_drop_paths(cpp_out: Path) -> list[str]:
    path = cpp_out / RC_FILE
    if not path.exists():
        return [f"{path} does not exist"]
    text = path.read_text()
    problems = []
    for name, signature, required, forbidden in DROP_PATH_REQUIREMENTS:
        body = _fn_body(text, signature)
        if body is None:
            problems.append(f"{name}: `{signature.strip()}` not found")
            continue
        for needle in required:
            if needle not in body:
                problems.append(f"{name}: missing `{needle}`")
        for pattern in forbidden:
            m = re.search(pattern, body)
            if m:
                problems.append(f"{name}: contains `{m.group(0)}`")
        if name == "Rc::drop_slow":
            problems.extend(_check_drop_slow_order(body))
    return problems


def patch_rc_inner_ptr_module_linkage(cpp_out: Path) -> int:
    """`trait RcInnerPtr` is private, so the transpiler puts its interface class
    in an anonymous namespace (TU-local). The exported `RcInner<T>` / the
    adapters derive from it, so a CONSUMER TU that instantiates them needs the
    base's vtable — "undefined reference to vtable for (anonymous
    namespace)::RcInnerPtr" (the parity matrix's smallvec row). Give the class
    module linkage: drop the anonymous-namespace wrapper around its forward
    declaration and its definition."""
    path = cpp_out / RC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = text.replace("namespace {\nclass RcInnerPtr;\n}\n", "class RcInnerPtr;\n", 1)
    # the tier-1 concept's own one-line forward declaration (a second,
    # anonymous-namespace entity would make the name ambiguous afterwards)
    text = text.replace("namespace { class RcInnerPtr; }", "class RcInnerPtr;")
    head = "namespace {\nclass RcInnerPtr {\n"
    i = text.find(head)
    if i != -1:
        end = text.find("\n};\n}\n", i)
        if end != -1:
            text = text[:i] + "class RcInnerPtr {\n" + text[i + len(head):end] + "\n};\n" + text[end + len("\n};\n}\n"):]
    if text == original:
        return 0
    path.write_text(text)
    return 1


def main() -> int:
    # `--check-drop-paths <dir>` only runs check_drop_paths over an already
    # patched port (the vendored transpiled/rc_port/), read-only. The
    # transpiler's cargo suite runs it (transpiler/tests/vendored_port_drop_paths.rs),
    # so a hand edit or a regeneration that loses a block-freeing path fails
    # `cargo test`, not only a manual regen_diff.sh run.
    check_only = len(sys.argv) == 3 and sys.argv[1] == "--check-drop-paths"
    if not check_only and len(sys.argv) != 2:
        print(__doc__)
        return 1
    cpp_out = Path(sys.argv[-1])
    if not cpp_out.exists():
        print(f"error: {cpp_out} does not exist")
        return 1
    if check_only:
        problems = check_drop_paths(cpp_out)
        for p in problems:
            print(f"error: drop path check: {p}", file=sys.stderr)
        if problems:
            return 3
        print(f"rc_port drop paths checked: {len(DROP_PATH_REQUIREMENTS)}")
        return 0

    patches = [
        ("namespace using prefix", patch_namespace_using_prefix),
        ("drop misplaced module imports", patch_drop_misplaced_module_imports),
        ("global helper calls", patch_global_helper_calls),
        ("stubbed Rc::is::<U>() syntax", patch_stubbed_trait_method_syntax),
        ("NonZeroUsize::MAX", patch_non_zero_max),
        ("empty fmt return", patch_empty_fmt_return),
        ("dedupe Rc::from(string_view)", patch_dedupe_from_string_view),
        ("stub orphan-impl free functions", patch_stub_orphan_impls),
        ("is_dangling ptr.addr()", patch_is_dangling_addr),
        ("assume_init return-type → auto", patch_stub_assume_init),
        ("Layout::size() field-access", patch_layout_field_access),
        ("UniqueRc destructor deref_mut", patch_uniquerc_destructor),
        ("data_offset<T> Alignment::of_val_raw", patch_data_offset_stub),
        ("RcInner inc_/dec_/strong/weak methods", patch_rcinner_methods),
        ("drop_slow: a guard over the Rc's own allocator drops the implicit weak", patch_drop_slow_weak_ctor),
        ("NonNull<auto>::as_ptr", patch_nonnull_auto_static_calls),
        ("append user-facing rusty::rc aliases", patch_append_user_facing_aliases),
        ("string::String → rusty::String", patch_string_module_qualified_string),
        ("from_raw: ptr.byte_sub → address arithmetic", patch_from_raw_byte_sub),
        ("Cow forward-declaration stub", patch_cow_stub),
        ("RcInnerPtr: module linkage (consumers reference its vtable)", patch_rc_inner_ptr_module_linkage),
        ("vendored hand-ports: from_box_in / UniqueRc::new_in / try_new_in / try_unwrap / make_mut / clone_from_ref_in / try_clone_from_ref_in / deref shims / in-place make / Weak() / ManuallyDrop derefs / counters / data_offset / data_ptr",
            patch_vendored_hand_ports),
    ]

    total = 0
    for name, fn in patches:
        try:
            n = fn(cpp_out)
        except PatchAnchorMissing as e:
            print(f"error: rule '{name}' did not apply: {e}", file=sys.stderr)
            return 2
        if n:
            print(f"  applied: {name}")
        total += n

    print(f"rc_port patches applied: {total}")
    problems = check_drop_paths(cpp_out)
    if problems:
        for p in problems:
            print(f"error: drop path check: {p}", file=sys.stderr)
        return 3
    print(f"rc_port drop paths checked: {len(DROP_PATH_REQUIREMENTS)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
