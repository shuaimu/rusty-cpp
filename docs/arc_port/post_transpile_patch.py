#!/usr/bin/env python3
"""Post-transpile patches for the arc_port C++20 module port.

arc.rs is the atomics-heavy sibling of rc.rs — almost the same shape.
We re-use the rc_port patcher's namespace fixups verbatim. The deeper
blockers (Arc<T, A> two-template-arg vs hand-written rusty::Arc<T>,
Cluster A regression, NonNull::cast<>, missing memory-ordering
helpers) are arc-specific and aren't addressed here. See STATUS.md
for the punch list.

Usage:
    python3 post_transpile_patch.py <cpp_out_dir>
    python3 post_transpile_patch.py --check-drop-paths <patched_dir>   # read-only
"""

import re
import sys
from pathlib import Path


ARC_FILE = "arc_port.cppm"


def patch_namespace_using_prefix(cpp_out: Path) -> int:
    """Same namespace-fixup as rc_port: borrow/string/Vec/ptr::Alignment/
    mem::MaybeUninit re-qualification."""
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text

    text = re.sub(r"using ::?std::borrow::", "using rusty::borrow::", text)
    text = re.sub(r"using ::string::", "using rusty::", text)
    text = re.sub(r"^using rusty::Vec;", "using ::Vec;", text, flags=re.MULTILINE)
    text = re.sub(r"(?<![A-Za-z0-9_])rusty::Vec<", "::Vec<", text)

    # Inject `import vec_port.vec;` right after the `export module
    # arc_port;` line so the `::Vec` references resolve at module
    # scope. Mirrors the rc_port patcher.
    if "import vec_port.vec;" not in text and "export module arc_port;" in text:
        text = text.replace(
            "export module arc_port;\n",
            "export module arc_port;\n\nimport vec_port.vec;  // patcher-injected for ::Vec\n",
            1)

    # `is_dangling(ptr)` — rc.rs's `pub(crate) fn is_dangling(ptr) -> bool {
    # ptr.cast::<()>().addr() == usize::MAX }`, which sync.rs imports from
    # `crate::rc` (not vendored here): the sentinel `Weak::new()` points at.
    # Rewrite each call site to that comparison. (This rule used to write a
    # literal `false`, so a `Weak::new()` / default Weak was treated as a
    # live block: dropping one ran `fetch_sub` at address usize::MAX + 8 and
    # crashed.) Use balanced paren walk so we don't get fooled by nested
    # calls.
    def _rewrite_is_dangling(text_in: str) -> str:
        out = []
        i = 0
        marker = "is_dangling("
        while i < len(text_in):
            j = text_in.find(marker, i)
            if j == -1:
                out.append(text_in[i:])
                break
            # Make sure preceding char isn't part of an identifier
            # (avoid matching `xis_dangling`).
            if j > 0 and (text_in[j - 1].isalnum() or text_in[j - 1] == '_'):
                out.append(text_in[i:j + len(marker)])
                i = j + len(marker)
                continue
            out.append(text_in[i:j])
            depth = 1
            k = j + len(marker)
            while k < len(text_in) and depth > 0:
                ch = text_in[k]
                if ch == '(':
                    depth += 1
                elif ch == ')':
                    depth -= 1
                k += 1
            arg = text_in[j + len(marker):k - 1]
            out.append(f"(reinterpret_cast<std::uintptr_t>({arg}) == std::numeric_limits<std::uintptr_t>::max())")
            i = k
        return "".join(out)
    text = _rewrite_is_dangling(text)
    text = text.replace("std::ptr::Alignment", "rusty::ptr::Alignment")
    text = text.replace("rusty::mem::MaybeUninit", "rusty::MaybeUninit")
    text = re.sub(
        r"(?<![A-Za-z0-9_:])mem::MaybeUninit",
        "rusty::MaybeUninit", text)
    text = re.sub(
        r"^using rusty::borrow::(Cow|ToOwned);$",
        r"// using rusty::borrow::\1; — borrow module not vendored",
        text, flags=re.MULTILINE)

    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_drop_misplaced_module_imports(cpp_out: Path) -> int:
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = re.sub(
        r"^import arc_port\.\w+;\s*$",
        "// import arc_port.<sub>; — sub-module not vendored",
        text, flags=re.MULTILINE)
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_arc_specific(cpp_out: Path) -> int:
    """Arc-specific rewrites (atop the namespace-prefix patches).

    Mirrors many rc_port rules — see docs/rc_port/post_transpile_patch.py
    for the prose explanations. Each rule below is the arc-side variant.
    """
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text

    # `using ::rc::is_dangling;` / `using ::Vec;` — these reference
    # things in the global namespace that don't exist. Comment out.
    text = re.sub(
        r"^using ::rc::is_dangling;\s*$",
        "// using ::rc::is_dangling; — rc module not vendored; "
        "arc_port has its own is_dangling helper if needed",
        text, flags=re.MULTILINE)
    text = re.sub(
        r"^using ::Vec;\s*$",
        "// using ::Vec; — Vec comes from vec_port via include path",
        text, flags=re.MULTILINE)

    # `rusty::sync::atomic::Atomic<size_t>` — main moved Atomic into
    # `detail::` namespace; concrete aliases like `AtomicUsize` remain
    # at the public path. Rewrite uses to the detail-qualified name.
    text = re.sub(
        r"rusty::sync::atomic::Atomic<",
        "rusty::sync::atomic::detail::Atomic<",
        text)

    # `rusty::Weak<T, A>` inside this file refers to the arc-side
    # Weak struct that lives in the same TU (arc_port::Weak). The
    # transpiler emitted `rusty::Weak` because Rust's sync.rs uses
    # `Weak` as a bare name (imported at module scope). Re-qualify
    # to `arc_port::Weak`.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])rusty::Weak<",
        "arc_port::Weak<",
        text)

    # `, rusty::alloc::Global)` — Global is a type, not a value.
    # Brace-init the default value.
    text = re.sub(r"\brusty::alloc::Global\)", "rusty::alloc::Global{})", text)
    text = re.sub(r"\brusty::alloc::Global,", "rusty::alloc::Global{},", text)
    text = re.sub(
        r"\brusty::alloc::Global\.allocate",
        "rusty::alloc::Global{}.allocate", text)

    # `, ::cast))` — Rust passed a cast helper function. We don't
    # have one; pass a passthrough lambda.
    text = re.sub(
        r",\s*::cast\)",
        ", [](auto&& __x) { return std::forward<decltype(__x)>(__x); })",
        text)

    # `::data_offset<...>` — free helper in arc_port namespace; drop
    # the `::` prefix so name lookup finds it locally.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])::data_offset<",
        "data_offset<",
        text)

    # `Arc<T, A>::arcinner_layout_for_value_layout(...)` — same
    # pattern as rc_port's `rc_inner_layout_for_value_layout`: free
    # helper, not a member.
    text = re.sub(
        r"\bArc<T,\s*A>::arcinner_layout_for_value_layout\b",
        "arcinner_layout_for_value_layout",
        text)

    # `::arcinner_layout_for_value_layout(...)` — same helper, this
    # time qualified with global `::`. The function is defined in the
    # `arc_port` namespace, so drop the leading `::`.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])::arcinner_layout_for_value_layout\b",
        "arcinner_layout_for_value_layout",
        text)

    # `Layout::for_value_raw(p)` — Rust's "compute Layout from raw
    # pointer". For sized types this is equivalent to
    # `Layout::for_value(*p)`. Our rusty::alloc::Layout exposes
    # `for_value(const T&)`. Use a balanced-paren walk because the
    # arg can itself contain calls (e.g. `std::move(ptr)`).
    def _rewrite_for_value_raw(text_in: str) -> str:
        out = []
        i = 0
        marker = "Layout::for_value_raw("
        while i < len(text_in):
            j = text_in.find(marker, i)
            if j == -1:
                out.append(text_in[i:])
                break
            out.append(text_in[i:j])
            depth = 1
            k = j + len(marker)
            while k < len(text_in) and depth > 0:
                ch = text_in[k]
                if ch == '(':
                    depth += 1
                elif ch == ')':
                    depth -= 1
                k += 1
            arg = text_in[j + len(marker):k - 1]
            # `rusty::alloc::Layout::for_value<T>()` is a no-arg
            # template. Deduce T from `decltype(*(arg))`.
            out.append(
                f"Layout::for_value<std::remove_cvref_t<decltype(*({arg}))>>()")
            i = k
        return "".join(out)
    text = _rewrite_for_value_raw(text)
    # Same shape inside `unsafe { Layout :: for_value_raw (inner) }`
    # blocks (whitespace + the `unsafe` block leaking through). Strip
    # the unsafe block too.
    text = re.sub(
        r"unsafe\s*\{\s*Layout\s*::\s*for_value_raw\s*\(([^()]+)\)\s*\}",
        r"Layout::for_value(*(\1))",
        text)

    # `rusty::alloc::Global.deallocate(...)` — same shape as the
    # `Global.allocate` rule above; Global is a type, not a value.
    text = re.sub(
        r"\brusty::alloc::Global\.deallocate",
        "rusty::alloc::Global{}.deallocate", text)

    # `auto size_of_val = size_of_val(...)` — local variable shadows
    # the free function it's initialized from. Rename the local to
    # avoid the self-reference error. The variable is used a few
    # lines later inside the same function; rename uses too. We
    # localize this to the `make_mut` body where it appears.
    text = re.sub(
        r"auto size_of_val = size_of_val\(",
        "auto __size_of_val_v = size_of_val(",
        text)
    text = re.sub(
        r"std::move\(size_of_val\)\)",
        "std::move(__size_of_val_v))",
        text)

    # `ptr::from_ref(x)` — Rust intrinsic that turns `&T` into
    # `*const T`. In C++ the input is already `T&`; the address-of
    # gives us the pointer.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])ptr::from_ref\(",
        "(&",  # opening half; closing paren of original stays
        text)
    # That leaves a trailing extra `)`. Re-balance by collapsing
    # `(&(EXPR))` to a single layer with explicit address-of. We
    # rely on the typical emission pattern from sync.rs which is
    # `ptr::from_ref(rusty::detail::deref_if_pointer_like(this_))`
    # → `(&rusty::detail::deref_if_pointer_like(this_))`. Good.

    # `Arc<T, A>::template is<T>(((*this))))` — `Arc::is` is the
    # dyn-Any downcast check. Not implemented in arc_port and unused
    # by smoke tests. Match the exact 5-paren shape (3 from the
    # `(((*this)))` arg + 2 from `is<T>(...)` itself + closing if
    # condition) and replace with literal `false`.
    text = re.sub(
        r"Arc<T,\s*A>::template is<T>\(\(\(\(\*this\)\)\)\)\)",
        "false /* patcher: Arc::is<T>() stubbed */)",
        text)

    # Free-function `from(std::string_view)` overload collides with
    # the templated `from(std::span<const T>)` when T = char. The
    # smoke test doesn't go through string_view→Arc; stub the body.
    text = re.sub(
        r"static Arc<std::string_view> from\(std::string_view v\)\s*\{"
        r"(?:[^{}]|\{[^{}]*\})*\}",
        "// patcher: from(std::string_view) overload stubbed (signature collides)",
        text)
    # And the rusty::String overload that calls into it.
    text = re.sub(
        r"static Arc<std::string_view> from\(rusty::String v\)\s*\{[^}]*\}",
        "// patcher: from(rusty::String) overload stubbed (depends on from(string_view))",
        text)

    # `static Arc<std::span<const T>, A> from(::Vec<T, A> v)` — the
    # ::Vec<T, A> needs to resolve to vec_port::Vec; the body uses
    # `::Vec<...>::from_raw_parts_in` which is on vec_port::Vec.
    # Stub the body — smoke test doesn't exercise Arc<[T]> from Vec.
    text = re.sub(
        r"static Arc<std::span<const T>,\s*A> from\(::Vec<T,\s*A> v\)\s*\{"
        r"(?:[^{}]|\{[^{}]*\})*\}",
        "// patcher: from(::Vec<T,A>) overload stubbed (Arc<[T]> ← Vec path unused)",
        text)

    # `rusty::Arc<T, A>` — only the two-template-arg form leaked out
    # of `library/alloc/src/sync.rs` and clashes with our hand-written
    # single-arg `rusty::Arc<T>`. Rewrite ONLY the two-arg shape to
    # arc_port::Arc; leave single-arg `rusty::Arc<X>` (used by
    # rusty_ext::to_arc_slice etc.) alone.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])rusty::Arc<([^<>,]+),\s*([^<>]+)>",
        r"arc_port::Arc<\1, \2>",
        text)

    # `const auto x = rusty::Box<ArcInner<T>>::new_(...)` followed by
    # `(std::move(x)).leak()` — moving from a const-bound variable
    # then calling non-const `leak()` fails. Drop the `const` on
    # `auto x = Box<ArcInner<T>>::new_/try_new`.
    text = re.sub(
        r"const auto x = rusty::Box<ArcInner<T>>::(new_|try_new)\(",
        r"auto x = rusty::Box<ArcInner<T>>::\1(",
        text)

    # The allocator is NOT replaced by a default-constructed `A{}` any more.
    # These rules used to turn drop_slow's / ~UniqueArc's temporary
    # `Weak<T, A>(this->ptr, &this->alloc)` and every
    # `rusty::clone(this->alloc)` / `rusty::clone(this_.alloc)` /
    # `rusty::clone(other.alloc)` into `A{}` (rusty::clone was ambiguous on
    # Global then; it no longer is): a stateful allocator's block was freed
    # through a default instance, and clone / downgrade / upgrade /
    # Weak::clone / UniqueArc::downgrade handed out default allocators.
    # The clones stay as the transpiler emits them; drop_slow and ~UniqueArc
    # are rewritten by patch_arc_drop_paths below.

    # `NonZeroUsize::MAX` — same as rc_port. Our NonZero<T> doesn't
    # expose MAX; construct from numeric_limits.
    text = re.sub(
        r"rusty::clone\(rusty::clone\(NonZeroUsize::MAX\)\)",
        "rusty::num::NonZero<size_t>(std::numeric_limits<size_t>::max())",
        text)
    text = re.sub(
        r"\bNonZeroUsize::MAX\b",
        "rusty::num::NonZero<size_t>(std::numeric_limits<size_t>::max())",
        text)

    # `return /* write!(f, "(Weak)") */;` — non-void return without a
    # value. Replace with default Ok-return.
    text = re.sub(
        r'return /\* write!\(f , "\(Weak\)"\) \*/;',
        'return rusty::fmt::Result::Ok({});',
        text)

    # `::data_offset_alignment(...)` — free helper in arc_port
    # namespace; drop the `::` prefix.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])::data_offset_alignment\b",
        "data_offset_alignment",
        text)

    # `__TemplateArgs<T>::arg_0` — Cluster A SFINAE artifact from the
    # transpiler's `assume_init` impl on `Arc<MaybeUninit<T>>`. We
    # never use that path; stub the whole `assume_init` method body.
    # Match the signature + brace-balanced body and replace.
    def _delete_method(text_in: str, sig_pattern: str, replacement_comment: str) -> str:
        """Delete a full method (signature + body) replacing with a
        comment. The signature pattern must match the text right up
        to the opening `{`.
        """
        out = []
        i = 0
        while i < len(text_in):
            m = re.search(sig_pattern, text_in[i:])
            if not m:
                out.append(text_in[i:])
                break
            start = i + m.start()
            sig_end = i + m.end()
            brace = text_in.find("{", sig_end)
            if brace == -1:
                out.append(text_in[i:])
                break
            depth = 1
            k = brace + 1
            while k < len(text_in) and depth > 0:
                ch = text_in[k]
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                k += 1
            out.append(text_in[i:start])
            out.append(replacement_comment)
            i = k
        return "".join(out)
    # Drop the entire `assume_init` method (and `UniqueArc::assume_init`)
    # — its return type `Arc<typename __TemplateArgs<T>::arg_0, A>`
    # triggers implicit instantiation of `__TemplateArgs<string_view>`
    # etc. which we don't specialize. Smoke tests don't need it.
    text = _delete_method(
        text,
        r"(?:Unique)?Arc<typename __TemplateArgs<T>::arg_0,\s*A>\s+assume_init\(\)\s*",
        "/* patcher: assume_init method deleted (Cluster A SFINAE) */")

    # `~Weak()` is sync.rs's own body: the transpiler lowers
    # `let inner = if let Some(inner) = self.inner() { inner } else { return };`
    # as a statement now (it used to emit `_iflet_value0.emplace(return)`,
    # and this patcher replaced the whole destructor). Its `acquire!` and
    # `Layout::for_value_raw` are handled by the rules around it.

    # `acquire!(x)` — sync.rs's local macro, `atomic::fence(Acquire)` (an
    # acquire load of `x` under ThreadSanitizer). The transpiler does not
    # expand it and leaves `// TODO: acquire!(...)`, so the last
    # `fetch_sub(1, Release)` in ~Arc / ~Weak / into_inner and try_unwrap's
    # CAS had no acquire edge: the thread that destroys the value or frees
    # the block need not see the other threads' writes (x86's locked RMW
    # hides it; aarch64 does not).
    text = text.replace(
        "// TODO: acquire!(...)",
        "rusty::sync::atomic::fence(rusty::sync::atomic::Ordering::Acquire);  // sync.rs: acquire!(..)")

    # `ptr::slice_from_raw_parts_mut` → `rusty::from_raw_parts_mut`.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])ptr::slice_from_raw_parts_mut\b",
        "rusty::from_raw_parts_mut",
        text)

    # `hint::spin_loop()` (bare) → no-op. The standalone `hint`
    # namespace isn't visible here; spin_loop is a perf hint we can
    # safely no-op for correctness.
    text = re.sub(
        r"(?<![A-Za-z0-9_:])hint::spin_loop\(\);",
        "(void)0;  // patcher: hint::spin_loop() no-oped",
        text)
    # `rusty::hint::assert_unchecked(…)` → `(void)0`.
    text = re.sub(
        r"\brusty::hint::assert_unchecked\([^;]*\);",
        "(void)0;",
        text)

    # `NonNull<u8>::as_non_null_ptr()` — we expose `as_non_null_ptr`
    # only on the CastProxy, not directly. The transpiled call is
    # `recv.as_non_null_ptr()`. Stub via reinterpret-cast.
    text = re.sub(
        r"\.as_non_null_ptr\(\)",
        ".as_ptr()  /* patcher: as_non_null_ptr → as_ptr */",
        text)

    # `(rusty::)?ptr::addr_eq(a, b)` — pointer-address comparison
    # intrinsic. Use plain `==` on cast-to-uintptr values. The emit
    # appears both fully-qualified and via the file-scope
    # `using rusty::ptr` brought into scope.
    text = re.sub(
        r"(?:rusty::)?ptr::addr_eq\(([^,]+),\s*([^)]+)\)",
        r"(reinterpret_cast<std::uintptr_t>(\1) == reinterpret_cast<std::uintptr_t>(\2))",
        text)

    # `STATIC_INNER_SLICE.inner` is a struct value, not a pointer.
    # The addr_eq rewrite above reinterpret_casts it to uintptr,
    # which doesn't compile. Take the address-of first. Runs AFTER
    # addr_eq so the `reinterpret_cast` shape exists to match.
    text = re.sub(
        r"reinterpret_cast<std::uintptr_t>\(STATIC_INNER_SLICE\.inner\)",
        "reinterpret_cast<std::uintptr_t>(&STATIC_INNER_SLICE.inner)",
        text)

    # NOTE: earlier patcher iterations had a self-destructive
    # `Box<auto>::try_new(` ↔ `Box<std::remove_cvref_t<decltype(`
    # rewrite + "revert" pair that corrupted the transpiler's
    # already-correct `Box<decltype(...)>::into_unique(...)` emit.
    # Removed once codegen.rs learned `try_new` / `try_new_in` /
    # `new_in` etc. in the explicit Box arg-inference branch
    # (alongside `new` / `new_` / `make`).
    #
    # `Box<auto>::new_uninit()` (zero-arg) inside `Default::default()` —
    # only one site survives codegen.rs. The surrounding shape is
    # `Box<decltype(Box<auto>::new_uninit())>::write_(Box<auto>::new_uninit(),
    # ArcInner<T>{...})`. Rust deduces T from the second arg; we can
    # do the same by replacing both `Box<auto>` with the concrete
    # `Box<MaybeUninit<ArcInner<T>>>` here.
    text = re.sub(
        r"rusty::Box<std::remove_cvref_t<decltype\(\(rusty::Box<auto>::new_uninit\(\)\)\)>>::write_"
        r"\(rusty::Box<auto>::new_uninit\(\),\s*ArcInner<T>\{",
        "rusty::Box<rusty::MaybeUninit<ArcInner<T>>>::write_("
        "rusty::Box<rusty::MaybeUninit<ArcInner<T>>>::new_uninit(), "
        "ArcInner<T>{",
        text)

    # Stub the orphan `provide(rusty::error::Request&)` method — the
    # Request type isn't in our rusty::error.
    text = re.sub(
        r"void provide\(rusty::error::Request& req\) const \{[^}]*\}",
        "void provide(const auto&) const {}  // patcher: Error::provide stubbed",
        text,
        flags=re.DOTALL)

    # Free-function `from(arc_port::Arc<T, A>)` — same shape as the
    # rc_port `from(VecDeque)` issue: emitted at file scope without
    # template prefix.
    text = re.sub(
        r"^static auto from\(arc_port::Arc<T, A> other\)\s*\{[^}]*?\n\}",
        "// patcher: free-fn from(Arc<T,A>) stubbed (template params not in scope)",
        text,
        flags=re.MULTILINE | re.DOTALL)

    # serde-de prelude visit_byte_buf — same stub shape as rc_port.
    STUBBED_VISIT_BYTE_BUF = (
        "rusty::Result<Value, E> visit_byte_buf(auto&&) "
        "{ return rusty::Result<Value, E>::Err(E{}); }"
    )
    if STUBBED_VISIT_BYTE_BUF not in text:
        text = re.sub(
            r"rusty::Result<Value, E> visit_byte_buf\([^)]+\)\s*\{[^}]*\}",
            STUBBED_VISIT_BYTE_BUF,
            text)

    # 2026-10 transpiler spellings.
    text = text.replace("rusty::ptr::slice_from_raw_parts_mut", "rusty::from_raw_parts_mut")
    text = re.sub(r"(?<![A-Za-z0-9_:])string::String\b", "rusty::String", text)
    text = text.replace(
        "rusty::Box<ArcInner>::write_(rusty::Box<ArcInner>::new_uninit()",
        "rusty::Box<rusty::MaybeUninit<ArcInner<T>>>::write_(rusty::Box<rusty::MaybeUninit<ArcInner<T>>>::new_uninit()")
    if "borrow::Cow<" in text and "// patcher: Cow stub" not in text:
        wrap = "namespace rusty::port::sync {\n"
        if wrap in text:
            text = text.replace(wrap, wrap + "namespace borrow { template<class T> struct Cow; }  // patcher: Cow stub (borrow module not vendored)\n", 1)
    if text != original:
        path.write_text(text)
        return 1
    return 0


class PatchAnchorMissing(Exception):
    """A rule that MUST apply found nothing to apply to. A silent no-op is how
    the hand fixes were lost before: the 1db369a2 re-vendoring dropped the
    mutable deref shims, the in-place `make` and Weak's default constructor,
    which had been edits to the vendored file, not rules."""


def _replace_fn_body(text: str, sig_re: str, new_body: str, close: str) -> tuple[str, bool]:
    """Replace the body of the function whose signature LINE matches sig_re
    (multiline regex, the line ends with `{`). `close` is the line that ends
    the function (`    }` for an in-class member, `}` for an out-of-line
    definition). Idempotent when new_body is already there."""
    m = re.search(sig_re, text, flags=re.M)
    if not m:
        return text, False
    start = m.end()
    end = text.find("\n" + close + "\n", start)
    if end == -1:
        return text, False
    current = text[start + 1:end + 1]
    if current == new_body:
        return text, False
    return text[:start + 1] + new_body + text[end + 1:], True


def _require_fn_body(text: str, sig_re: str, new_body: str, close: str, name: str) -> str:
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


# sync.rs's `Weak { ptr: self.ptr, alloc: &self.alloc }` in Arc::drop_slow and
# `impl Drop for UniqueArc`: a `Weak<T, &A>` that BORROWS the allocator and,
# going out of scope (also while T's destructor unwinds), drops the implicit
# weak reference and frees the block when it was the last one. The port's
# `Weak<T, A>` owns its allocator, so a temporary one needs a clone (A: Clone,
# which these drops do not require) or a default-constructed allocator (the
# wrong one; this patcher used to pass that). The guard is that borrowed
# Weak's drop, through the owner's own allocator.
def _borrowed_weak_guard(owner: str, value_field: str) -> str:
    return (
        "        struct BorrowedWeak {\n"
        f"            {owner}& owner;\n"
        "            ~BorrowedWeak() noexcept(false) {\n"
        "                auto& inner = *rusty::as_ptr(owner.ptr);\n"
        "                if (inner.weak.fetch_sub(1, rusty::sync::atomic::Ordering::Release) == 1) {\n"
        "                    rusty::sync::atomic::fence(rusty::sync::atomic::Ordering::Acquire);  // sync.rs: acquire!(inner.weak)\n"
        "                    rusty::deref_call(owner.alloc, rusty::detail::__mdisp_deallocate{}, rusty::ptr::cast(owner.ptr), Layout::for_value(inner));\n"
        "                }\n"
        "            }\n"
        "        };\n"
        "        const BorrowedWeak _weak{*this};\n"
        "        // @unsafe\n"
        "        {\n"
        f"            rusty::ptr::drop_in_place(&(*rusty::as_ptr(this->ptr)).{value_field});\n"
        "        }\n"
    )


ARC_DROP_SLOW_BODY = _borrowed_weak_guard("Arc", "data")
UNIQUE_ARC_DROP_BODY = "        if (_rusty_forgotten) { return; }\n" + _borrowed_weak_guard("UniqueArc", "data")

ARC_NEW_IN_BODY = """        // Port: sync.rs boxes the ArcInner with `Box::new_in(ArcInner { .. },
        // alloc)` and takes it apart with `Box::into_unique`. The emitter
        // spells that Box `Box<ArcInner<T>>` (Global) where Rust infers
        // `Box<ArcInner<T>, A>`, and the port Box has no into_unique, so the
        // ArcInner is allocated through `alloc` directly, as Box::new_in
        // would, and the Arc keeps `alloc`: the last Weak frees through it.
        constexpr auto layout = rusty::alloc::Layout::for_value<ArcInner<T>>();
        auto mem = alloc.allocate(layout);
        if (mem.is_err()) {
            rusty::alloc::handle_alloc_error(layout);
        }
        auto* inner = ::new (static_cast<void*>(std::move(mem).unwrap().as_ptr())) ArcInner<T>{.strong = rusty::sync::atomic::AtomicUsize::new_(1), .weak = rusty::sync::atomic::AtomicUsize::new_(1), .data = std::move(data)};
        // @unsafe
        {
            return Arc<T, A>::from_inner_in(rusty::ptr::NonNull<ArcInner<T>>::new_unchecked(inner), std::move(alloc));
        }
"""

ARC_MAKE_MUT_BODY = """    Arc<T, A>* this_shadow1 = &this_;
    if (((*this_shadow1)).inner().strong.compare_exchange(1, 0, rusty::sync::atomic::Ordering::Acquire, rusty::sync::atomic::Ordering::Relaxed).is_err()) {
        // Other Arcs: clone the value into a fresh allocation from a clone
        // of the same allocator (sync.rs: clone_from_ref_in(&**this,
        // this.alloc.clone())).
        *this_shadow1 = Arc<T, A>::clone_from_ref_in(rusty::detail::deref_if_pointer_like(*this_shadow1), rusty::clone((*this_shadow1).alloc));
    } else if (((*this_shadow1)).inner().weak.load(rusty::sync::atomic::Ordering::Relaxed) != 1) {
        // sync.rs: the strong count is already 0 (the CAS above); only Weaks
        // share the block. `_weak` is this Arc's implicit weak reference; it
        // frees the old block if no other Weak is left.
        const auto _weak = Weak<T, A>((*this_shadow1).ptr, rusty::clone((*this_shadow1).alloc));
        // Port: sync.rs copies the value's bytes into a fresh allocation
        // (UniqueArcUninit + a byte copy), a relocation C++ does not have for
        // a non-trivially-copyable T. Move-construct the value into a fresh
        // Arc from a clone of the same allocator and destroy the moved-from
        // value in place: it is destroyed exactly once.
        ArcInner<T>* old = rusty::as_ptr((*this_shadow1).ptr);
        Arc<T, A> fresh = Arc<T, A>::new_in(std::move(old->data), rusty::clone((*this_shadow1).alloc));
        // @unsafe
        {
            rusty::ptr::drop_in_place(&old->data);
            // sync.rs's `ptr::write(this, ..)` never drops the old Arc's
            // allocator; destroy it, then write the fresh Arc over the dead
            // object (an allocator instance leak otherwise).
            std::destroy_at(std::addressof((*this_shadow1).alloc));
            rusty::ptr::write_(*this_shadow1, std::move(fresh));
        }
    } else {
        // The only reference of either kind: bump the strong count back up.
        ((*this_shadow1)).inner().strong.store(1, rusty::sync::atomic::Ordering::Release);
    }
    // @unsafe
    {
        return Arc<T, A>::get_mut_unchecked((*this_shadow1));
    }
"""

ARC_TRY_NEW_IN_BODY = """        // Port: as new_in, through `alloc` directly (the emitted
        // `Box<ArcInner<T>>::try_new_in` + `Box::into_unique` is Global-typed
        // and the port Box has no into_unique).
        constexpr auto layout = rusty::alloc::Layout::for_value<ArcInner<T>>();
        auto mem = alloc.allocate(layout);
        if (mem.is_err()) {
            return rusty::Result<Arc<T, A>, rusty::alloc::AllocError>::Err(rusty::alloc::AllocError{});
        }
        auto* inner = ::new (static_cast<void*>(std::move(mem).unwrap().as_ptr())) ArcInner<T>{.strong = rusty::sync::atomic::AtomicUsize::new_(1), .weak = rusty::sync::atomic::AtomicUsize::new_(1), .data = std::move(data)};
        return rusty::Result<Arc<T, A>, rusty::alloc::AllocError>::Ok(
            Arc<T, A>::from_inner_in(rusty::ptr::NonNull<ArcInner<T>>::new_unchecked(inner), std::move(alloc)));
"""

UNIQUE_ARC_NEW_IN_BODY = """        // Port: as Arc::new_in, through `alloc` directly (the emitted
        // `Box<ArcInner<T>>::new_in` + `Box::into_unique` is Global-typed and
        // the port Box has no into_unique). sync.rs: strong 0 (unique), weak 1
        // (the UniqueArc's own, so the block outlives its Weaks).
        constexpr auto layout = rusty::alloc::Layout::for_value<ArcInner<T>>();
        auto mem = alloc.allocate(layout);
        if (mem.is_err()) {
            rusty::alloc::handle_alloc_error(layout);
        }
        auto* inner = ::new (static_cast<void*>(std::move(mem).unwrap().as_ptr())) ArcInner<T>{.strong = rusty::sync::atomic::AtomicUsize::new_(0), .weak = rusty::sync::atomic::AtomicUsize::new_(1), .data = std::move(data)};
        return UniqueArc<T, A>(rusty::ptr::NonNull<ArcInner<T>>::new_unchecked(inner), rusty::PhantomData<ArcInner<T>>{}, rusty::PhantomData<std::add_pointer_t<T>>{}, std::move(alloc));
"""

ARC_CLONE_FROM_REF_IN_BODY = """    // Port: Clone::clone is copy construction; the UniqueArcUninit /
    // clone_to_uninit byte dance does not compile in the port (as rc_port's).
    return Arc<T, A>::new_in(T(value), std::move(alloc));
"""
ARC_TRY_CLONE_FROM_REF_IN_BODY = """    // Port: as clone_from_ref_in.
    return Arc<T, A>::try_new_in(T(value), std::move(alloc));
"""


def patch_arc_drop_paths(cpp_out: Path) -> int:
    """Hand ports: drop_slow / ~UniqueArc (the borrowed-allocator guard);
    new_in / try_new_in / UniqueArc::new_in (through the owner's own
    allocator); make_mut (move,
    not a byte copy, and no leaked allocator instance); clone_from_ref_in /
    try_clone_from_ref_in (copy construction); data_offset; from_raw's and
    data_ptr's address arithmetic; the ManuallyDrop derefs of into_inner /
    into_raw_with_allocator. Each anchor is required."""
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    text = _require_fn_body(text, r"^    void drop_slow\(\) \{$", ARC_DROP_SLOW_BODY, "    }", "Arc::drop_slow")
    text = _require_fn_body(text, r"^    ~UniqueArc\(\) noexcept\(false\) \{$", UNIQUE_ARC_DROP_BODY, "    }", "~UniqueArc")
    text = _require_fn_body(text, r"^    static Arc<T, A> new_in\(T data, A alloc\) \{$", ARC_NEW_IN_BODY, "    }", "Arc::new_in")
    text = _require_fn_body(text, r"^    static rusty::Result<Arc<T, A>, rusty::alloc::AllocError> try_new_in\(T data, A alloc\) \{$",
                            ARC_TRY_NEW_IN_BODY, "    }", "Arc::try_new_in")
    text = _require_fn_body(text, r"^    static UniqueArc<T, A> new_in\(T data, A alloc\) \{$",
                            UNIQUE_ARC_NEW_IN_BODY, "    }", "UniqueArc::new_in")
    # make_mut / clone_from_ref_in / try_clone_from_ref_in are defined out
    # of line.
    text = _require_fn_body(text, r"^T& Arc<T, A>::make_mut\(Arc<T, A>& this_\) \{$",
                            ARC_MAKE_MUT_BODY, "}", "Arc::make_mut")
    text = _require_fn_body(text, r"^Arc<T, A> Arc<T, A>::clone_from_ref_in\(const T& value, A alloc\) \{$",
                            ARC_CLONE_FROM_REF_IN_BODY, "}", "Arc::clone_from_ref_in")
    text = _require_fn_body(text, r"^rusty::Result<Arc<T, A>, rusty::alloc::AllocError> Arc<T, A>::try_clone_from_ref_in\(const T& value, A alloc\) \{$",
                            ARC_TRY_CLONE_FROM_REF_IN_BODY, "}", "Arc::try_clone_from_ref_in")
    # data_offset<T>: T is sized here, the value's offset inside ArcInner<T>
    # (the transpiled Alignment::of_val_raw route is an intrinsic the port
    # lacks; rc_port's rule).
    text = _require_fn_body(text, r"^size_t data_offset\(std::add_pointer_t<std::add_const_t<T>> ptr\) \{$",
                            "    // Port: T is always sized here — the value's offset inside ArcInner<T>.\n"
                            "    (void)ptr;\n"
                            "    return offsetof(ArcInner<T>, data);\n", "}", "data_offset")
    # from_raw*: `ptr.byte_sub(offset)` / UniqueArcUninit::data_ptr's
    # `byte_add` on a raw pointer are address arithmetic (rc_port's rules).
    text = re.sub(
        r"rusty::detail::ptr_cast<std::add_pointer_t<ArcInner<T>>>\(ptr->byte_sub\(std::move\(offset\)\)\)",
        "reinterpret_cast<std::add_pointer_t<ArcInner<T>>>(reinterpret_cast<std::uintptr_t>(ptr) - offset)",
        text)
    text = text.replace(
        "rusty::detail::ptr_cast<std::add_pointer_t<T>>(rusty::as_ptr(this->ptr)->byte_add(std::move(offset)))",
        "reinterpret_cast<std::add_pointer_t<T>>(reinterpret_cast<std::uintptr_t>(rusty::as_ptr(this->ptr)) + offset)")
    # `NonNull::as_ptr(x)` emitted as a static call of the member.
    text = re.sub(
        r"std::remove_cvref_t<decltype\(\(([A-Za-z_][\w.>-]*)\)\)>::as_ptr\(\1\)",
        r"\1.as_ptr()",
        text)
    # into_inner / into_raw_with_allocator: rust's method-call autoderef and
    # deref coercion through the ManuallyDrop shadow; the emitter passes or
    # calls on the ManuallyDrop itself (transpiler follow-up, as rc_port's).
    text = _require_replace(text,
        "        if (this_shadow1.inner().strong.fetch_sub(1, rusty::sync::atomic::Ordering::Release) != 1) {\n",
        "        if ((*this_shadow1).inner().strong.fetch_sub(1, rusty::sync::atomic::Ordering::Release) != 1) {\n",
        "Arc::into_inner: ManuallyDrop receiver")
    text = _require_replace(text,
        "        auto inner = rusty::ptr::read(&Arc<T, A>::get_mut_unchecked(this_shadow1));\n",
        "        auto inner = rusty::ptr::read(&Arc<T, A>::get_mut_unchecked(*this_shadow1));\n",
        "Arc::into_inner: ManuallyDrop argument")
    text = _require_replace(text,
        "        auto ptr_shadow1 = Arc<T, A>::as_ptr(this_shadow1);\n",
        "        auto ptr_shadow1 = Arc<T, A>::as_ptr(*this_shadow1);\n",
        "Arc::into_raw_with_allocator: ManuallyDrop argument")
    if text != original:
        path.write_text(text)
        return 1
    return 0


def patch_arc_ergonomic_shims(cpp_out: Path) -> int:
    """Hand-written-Arc compatibility (`include/rusty/arc.hpp`'s shape), for
    consumers (mako rrr, ported transaction protocols):
      - `Arc<T>::make(args...)` constructs T IN PLACE inside the ArcInner
        allocation (ae978d96), so T need not be movable; `Arc::new_(T)`
        moves its argument in;
      - `arc->m`, `*arc`, `arc.get()`, mutable and const (b00442e5). Rust's
        Arc gives shared access only; the mutable ones are @unsafe: they
        break Rust's aliasing rules when several Arcs share the value, as
        the hand-written Arc did;
      - `Weak<T> w{};` == `Weak::new()` (b00442e5), the dangling sentinel.
    The 1db369a2 re-vendoring dropped all of these except the const
    `operator->` (they were edits to the vendored file, not rules) and put
    back a `make` that moves. Anchors are required (PatchAnchorMissing)."""
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    original = text
    sentinel = "    // patcher: ergonomic shims (make / operator-> / get)\n"
    if sentinel not in text:
        anchor = "    static Arc<T> new_(T data) {\n"
        shims = (
            sentinel
            + "    template<typename... Args>\n"
            "    static Arc<T, A> make(Args&&... args) {\n"
            "        return Arc<T, A>::from_inner(rusty::from_into<rusty::ptr::NonNull<ArcInner<T>>>((rusty::Box<ArcInner<T>>::emplace_with([&] { return ArcInner<T>{.strong = rusty::sync::atomic::AtomicUsize::new_(1), .weak = rusty::sync::atomic::AtomicUsize::new_(1), .data = T(std::forward<Args>(args)...)}; })).leak()));\n"
            "    }\n"
            "    const T* operator->() const { return &this->inner().data; }\n"
            "    T* operator->() { return const_cast<T*>(&this->inner().data); }\n"
            "    T& operator*() { return const_cast<T&>(this->inner().data); }\n"
            "    T* get() { return const_cast<T*>(&this->inner().data); }\n"
            "    const T* get() const { return &this->inner().data; }\n"
            "\n"
        )
        text = _require_replace(text, anchor, shims + anchor, "Arc shims")
    weak_ctor = (
        "    // Port (hand-written-Weak compatibility, b00442e5; lost by the\n"
        "    // 1db369a2 re-vendoring): a default-constructed Weak is\n"
        "    // `Weak::new()`, the dangling sentinel that never upgrades and frees\n"
        "    // nothing. C++ consumers declare `Weak<T> w{};`.\n"
        "    Weak() requires std::is_default_constructible_v<A>\n"
        "        : Weak(rusty::ptr::NonNull<ArcInner<T>>::without_provenance(rusty::num::NonZero<size_t>(std::numeric_limits<size_t>::max())), A{}) {}\n"
    )
    if weak_ctor not in text:
        anchor = "    static constexpr Weak<T> new_() {\n"
        text = _require_replace(text, anchor, weak_ctor + anchor, "Weak default constructor")
    if text != original:
        path.write_text(text)
        return 1
    return 0


# The paths that free an ArcInner block, and what each must still contain
# after transpiling + patching (sync.rs's `impl Drop for Arc / Weak /
# UniqueArc / UniqueArcUninit` and `Arc::drop_slow`). A rule or transpiler
# change that strips one fails the regeneration (exit 3), and
# transpiler/tests/vendored_port_drop_paths.rs runs the same check over the
# vendored file (`--check-drop-paths`).
DEFAULT_ALLOCATOR = r"(?<![\w:])A\{\}"
ACQUIRE = "rusty::sync::atomic::fence(rusty::sync::atomic::Ordering::Acquire);"
DROP_PATH_REQUIREMENTS = [
    ("Arc::drop", "    ~Arc() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",
        "strong.fetch_sub(1, rusty::sync::atomic::Ordering::Release) != 1",
        ACQUIRE,
        "this->drop_slow();",
    ], [r"TODO: acquire"]),
    ("Arc::drop_slow", "    void drop_slow() {", [
        "inner.weak.fetch_sub(1, rusty::sync::atomic::Ordering::Release) == 1",
        ACQUIRE,
        "rusty::deref_call(owner.alloc, rusty::detail::__mdisp_deallocate{}",
        "const BorrowedWeak _weak{*this};",
        "rusty::ptr::drop_in_place(&(*rusty::as_ptr(this->ptr)).data);",
    ], [DEFAULT_ALLOCATOR, r"rusty::clone\(this->alloc\)"]),
    ("Weak::drop", "    ~Weak() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",
        "else { return; }",                    # a dangling Weak::new() has no block
        "fetch_sub(1, rusty::sync::atomic::Ordering::Release)",
        "== 1",
        ACQUIRE,
        "rusty::deref_call(this->alloc, rusty::detail::__mdisp_deallocate{}",
    ], [r"emplace\(return\)", r"TODO: acquire"]),
    ("UniqueArc::drop", "    ~UniqueArc() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",
        "inner.weak.fetch_sub(1, rusty::sync::atomic::Ordering::Release) == 1",
        ACQUIRE,
        "rusty::deref_call(owner.alloc, rusty::detail::__mdisp_deallocate{}",
        "rusty::ptr::drop_in_place(&(*rusty::as_ptr(this->ptr)).data);",
    ], [DEFAULT_ALLOCATOR, r"rusty::clone\(this->alloc\)"]),
    ("UniqueArcUninit::drop", "    ~UniqueArcUninit() noexcept(false) {", [
        "if (_rusty_forgotten) { return; }",
        "__mdisp_deallocate",
    ], []),
    ("Arc::new_in", "    static Arc<T, A> new_in(T data, A alloc) {", [
        "alloc.allocate(layout)",
        "std::move(alloc)",
    ], [DEFAULT_ALLOCATOR]),
    ("UniqueArc::new_in", "    static UniqueArc<T, A> new_in(T data, A alloc) {", [
        "alloc.allocate(layout)",
        "std::move(alloc)",
    ], [DEFAULT_ALLOCATOR]),
    ("Arc::make_mut", "T& Arc<T, A>::make_mut(Arc<T, A>& this_) {", [
        "std::move(old->data)",
        "rusty::ptr::drop_in_place(&old->data);",
        "std::destroy_at(std::addressof((*this_shadow1).alloc));",
    ], [DEFAULT_ALLOCATOR, r"copy_nonoverlapping"]),
    ("Arc::try_unwrap", "    static rusty::Result<T, Arc<T, A>> try_unwrap(Arc<T, A> this_) {", [
        ACQUIRE,
    ], [r"TODO: acquire"]),
    ("Arc::into_inner", "    static rusty::Option<T> into_inner(Arc<T, A> this_) {", [
        ACQUIRE,
    ], [r"TODO: acquire"]),
    ("Weak::inner", "    rusty::Option<WeakInner> inner() const {", [
        "== std::numeric_limits<std::uintptr_t>::max()",   # Weak::new() is dangling: no block
    ], [r"is_dangling stubbed"]),
]
# Default-constructed allocators the port may still write: none outside the
# Weak default constructor (a dangling Weak, no block).
GLOBAL_FORBIDDEN = [r"is_dangling stubbed", r"TODO: acquire"]


def _fn_body(text: str, signature: str) -> str | None:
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


def check_drop_paths(cpp_out: Path) -> list[str]:
    path = cpp_out / ARC_FILE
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
    for pattern in GLOBAL_FORBIDDEN:
        n = len(re.findall(pattern, text))
        if n:
            problems.append(f"file: {n} occurrence(s) of `{pattern}`")
    # A default-constructed allocator anywhere but the dangling-Weak
    # constructor stands in for the one the Arc holds.
    n = len(re.findall(DEFAULT_ALLOCATOR, text))
    if n != 1:
        problems.append(f"file: {n} default-constructed allocator(s) `A{{}}`, expected 1 (Weak())")
    return problems


def patch_arc_traits_specializations(cpp_out: Path) -> int:
    """Inject `is_send` / `is_sync` template specializations for the
    transpiled `Arc<T, A>` / `Weak<T, A>` at the tail of arc_port.cppm,
    in `namespace rusty`. Mirrors the rules in `include/rusty/traits.hpp`
    for the hand-written `rusty::Arc<T>`: both Send and Sync iff
    `T : Send + Sync`. Idempotent via sentinel comment.

    These have to live here (not in traits.hpp) because the transpiled
    types are owned by the arc_port module purview, and C++20 forbids
    forward-declaring those names from the global module fragment."""
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    sentinel = "// patcher: is_send/is_sync specializations for Arc<T, A> / Weak<T, A>"
    if sentinel in text:
        return 0
    # Anchor on the closing of `namespace rusty::port::sync`. Append
    # after it so we're at module-purview scope but outside the wrap.
    anchor = "} // namespace rusty::port::sync"
    if anchor not in text:
        return 0
    block = (
        "\n"
        + sentinel + "\n"
        "namespace rusty {\n"
        "    template<typename T, typename A>\n"
        "    struct is_send<::rusty::port::sync::Arc<T, A>>\n"
        "        : std::bool_constant<is_send<T>::value && is_sync<T>::value> {};\n"
        "    template<typename T, typename A>\n"
        "    struct is_sync<::rusty::port::sync::Arc<T, A>>\n"
        "        : std::bool_constant<is_send<T>::value && is_sync<T>::value> {};\n"
        "    template<typename T, typename A>\n"
        "    struct is_send<::rusty::port::sync::Weak<T, A>>\n"
        "        : std::bool_constant<is_send<T>::value && is_sync<T>::value> {};\n"
        "    template<typename T, typename A>\n"
        "    struct is_sync<::rusty::port::sync::Weak<T, A>>\n"
        "        : std::bool_constant<is_send<T>::value && is_sync<T>::value> {};\n"
        "} // namespace rusty\n"
    )
    path.write_text(text.replace(anchor, anchor + block, 1))
    return 1


def patch_stub_orphan_impls(cpp_out: Path) -> int:
    """The transpiler emits "orphan impl" free functions for impls
    whose host type lives outside this TU (Pin, T, I, etc.). They
    reference `this` / `(*this)` / `T` at namespace scope, which is
    invalid C++. Wrap each `// TODO orphan impl:` block in `#if 0`
    so they don't compile.
    """
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    lines = path.read_text().splitlines(keepends=True)
    n = len(lines)
    out: list[str] = []
    i = 0
    changed = False
    while i < n:
        if lines[i].startswith("// TODO orphan impl:"):
            j = i + 1
            while j < n:
                line = lines[j]
                if (
                    line.startswith("// TODO orphan impl:")
                    or line.startswith("export ")
                    or line.startswith("} // namespace")
                    or line.startswith("namespace ")
                ):
                    break
                j += 1
            out.append("#if 0  // patcher: orphan-impl block stubbed\n")
            out.extend(lines[i:j])
            out.append("#endif  // patcher: orphan-impl block end\n")
            i = j
            changed = True
            continue
        out.append(lines[i])
        i += 1
    if changed:
        path.write_text("".join(out))
        return 1
    return 0


def patch_static_slice_default_lanes(cpp_out: Path) -> int:
    """`impl Default for Arc<str>` / `Arc<CStr>` / `Arc<[T]>` share a static
    `ArcInner` (STATIC_INNER_SLICE) through raw-pointer casts the port cannot
    express (`NonNull::from(&static.inner)`, `(*ManuallyDrop).clone()`). The
    vendored port never carried them; keep the declared lane functions
    defined (an undefined `inline` is an error) with a panicking body."""
    path = cpp_out / ARC_FILE
    if not path.exists():
        return 0
    text = path.read_text()
    n = 0
    for self_ty in ("std::string_view", "rusty::ffi::CStr", "std::span<const T>"):
        esc = re.escape(self_ty)
        sig = re.compile(
            r"^    (?:export )?inline Arc<" + esc + r"> default_\(Default_::impl_::tag, rusty::self_tag<Arc<"
            + esc + r">>\) \{\n",
            re.M,
        )
        pos = 0
        while True:
            m = sig.search(text, pos)
            if not m:
                break
            end = text.find("\n    }\n", m.end())
            if end == -1:
                break
            if "patcher: static-slice Default" in text[m.end():end]:
                pos = end
                continue
            body = (
                "        // patcher: static-slice Default (STATIC_INNER_SLICE raw-pointer casts) not ported\n"
                "        rusty::panic::do_panic(\"Arc<" + self_ty + ">::default() is not ported\");\n"
            )
            text = text[:m.end()] + body + text[end + 1:]
            pos = m.end() + len(body)
            n += 1
    if n:
        path.write_text(text)
    return n


def main() -> int:
    # `--check-drop-paths <dir>`: only check_drop_paths over an already
    # patched port (the vendored transpiled/arc_port/), read-only.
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
        print(f"arc_port drop paths checked: {len(DROP_PATH_REQUIREMENTS)}")
        return 0

    patches = [
        ("namespace using prefix", patch_namespace_using_prefix),
        ("drop misplaced module imports", patch_drop_misplaced_module_imports),
        ("arc-specific rewrites", patch_arc_specific),
        ("drop_slow / ~UniqueArc borrowed-allocator guard, new_in, make_mut", patch_arc_drop_paths),
        ("arc ergonomic shims (make / operator-> / get / Weak())", patch_arc_ergonomic_shims),
        ("arc is_send / is_sync specializations (Arc<T,A>, Weak<T,A>)", patch_arc_traits_specializations),
        ("stub orphan impls", patch_stub_orphan_impls),
        ("static-slice Default lanes → panic bodies", patch_static_slice_default_lanes),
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

    print(f"arc_port patches applied: {total}")
    problems = check_drop_paths(cpp_out)
    if problems:
        for p in problems:
            print(f"error: drop path check: {p}", file=sys.stderr)
        return 3
    print(f"arc_port drop paths checked: {len(DROP_PATH_REQUIREMENTS)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
