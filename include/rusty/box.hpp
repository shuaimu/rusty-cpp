#ifndef RUSTY_BOX_HPP
#define RUSTY_BOX_HPP

#include <algorithm>
#include <concepts>
#include <iterator>     // for std::begin/std::end/std::distance (Box::from(span))
#include <new>          // for placement new
#include <span>         // boxed-slice model: Box<std::span<T>>
#include <string_view>
#include <type_traits>  // for std::enable_if, std::is_convertible, std::is_same
#include <utility>  // for std::move, std::forward
#include <rusty/alloc.hpp>
#include <rusty/dyn_adapter.hpp>  // Box<U> -> Box<dyn Trait> for foreign implementors
#include <rusty/maybe_uninit.hpp>  // Box::new_uninit / Box::write_

// Box<T> - A smart pointer for heap-allocated values with single ownership
// Equivalent to Rust's Box<T>
//
// Guarantees:
// - Single ownership (no copying)
// - Automatic deallocation when Box goes out of scope
// - Move semantics only
// - Null state after move

// @safe
namespace rusty {

namespace detail {
// Boxed-slice detection for Box<std::span<T>> (the C++ model of Rust's
// `Box<[T]>`) — gates Box::from(slice).
template<typename S>
struct is_std_span : std::false_type {};
template<typename E, std::size_t N>
struct is_std_span<std::span<E, N>> : std::true_type {};
template<typename S>
inline constexpr bool is_std_span_v = is_std_span<S>::value;

template<typename S>
struct span_element {};
template<typename E, std::size_t N>
struct span_element<std::span<E, N>> {
    using type = E;
};
} // namespace detail

template<typename Container>
decltype(auto) as_slice(Container&& container);


template<typename T, typename A = rusty::alloc::Global>
class Box {
private:
    T* ptr;
    // Stored allocator. `[[no_unique_address]]` collapses A to zero bytes
    // whenever A is empty (the common case: A = rusty::alloc::Global), so
    // sizeof(Box<T>) stays equal to sizeof(T*) on all major compilers.
    [[no_unique_address]] A alloc_;

    template<typename, typename> friend class Box;

    // Private constructor for faithful factories that have already obtained
    // raw bytes from `alloc_inst.allocate(...)` and placement-new'd a `T`
    // into them. The Box now owns both the live `T` and the allocator that
    // produced its storage.
    Box(T* p, A alloc_inst) noexcept(std::is_nothrow_move_constructible_v<A>)
        : ptr(p), alloc_(std::move(alloc_inst)) {}

    // The single drop+deallocate path used by the destructor and by move
    // assignment. Safe to call on a moved-from Box (ptr == nullptr).
    void drop_in_place_and_deallocate() noexcept {
        if (ptr != nullptr) {
            ptr->~T();
            alloc_.deallocate(
                rusty::NonNull<std::uint8_t>::from(
                    reinterpret_cast<std::uint8_t*>(ptr)),
                rusty::alloc::Layout::for_value<T>());
            ptr = nullptr;
        }
    }

public:
    // Detection marker for type-erasure wrappers (rusty::io::DynWrite
    // unwraps a Box argument to dispatch on the inner writer).
    using rusty_box_inner = T;

    // Constructors
    // No default constructor - Box must always own a value (non-nullable)
    Box() = delete;

    // @unsafe — caller promises `p` was allocated via a default-constructed
    // `A`'s allocate path. For A = Global on standard stdlib implementations
    // this is equivalent to a pointer obtained from `::operator new` of the
    // same size/alignment.
    // @lifetime: owned
    explicit Box(T* p)
        noexcept(std::is_nothrow_default_constructible_v<A>)
        requires std::is_default_constructible_v<A>
        : ptr(p), alloc_() {}

    // Factory method - Box::new_() (Rust's Box::new, renamed because `new` is a C++ keyword)
    // @lifetime: owned
    static Box new_(T value) requires std::is_default_constructible_v<A> {
        return new_in(std::move(value), A{});
    }

    // `Box::<dyn Trait>::new(value)` for an implementor the trait's crate
    // never saw: box the value in the interface's generic owning adapter
    // (see the unsize-coercion constructor below).
    // @lifetime: owned
    template<typename U,
             typename Adapter = typename detail::dyn_adapter_for<T, std::remove_cvref_t<U>>::type>
        requires (!std::is_convertible_v<std::remove_cvref_t<U>*, T*>
                  && std::is_default_constructible_v<A>)
    static Box new_(U&& value) {
        return Box(Box<Adapter, A>::new_(Adapter(std::forward<U>(value))));
    }

    // Rust `Box::<T>::new_uninit() -> Box<MaybeUninit<T>>`: heap storage for
    // a T without constructing it. Pair with `Box::write_` — the
    // write-into-fresh-uninit idiom the stdlib alloc port's Rc/Arc
    // constructors use.
    // @lifetime: owned
    static Box<rusty::MaybeUninit<T>, A> new_uninit()
        requires std::is_default_constructible_v<A>
    {
        return Box<rusty::MaybeUninit<T>, A>::new_(rusty::MaybeUninit<T>());
    }

    // Rust `Box::<T>::new_uninit_in(alloc) -> Box<MaybeUninit<T>, A>` —
    // allocator-parameterized twin of new_uninit (the allocator is a
    // zero-state tag in this runtime; it participates only in the type).
    // @lifetime: owned
    template<typename A2>
    static Box<rusty::MaybeUninit<T>, A> new_uninit_in(A2&&)
    {
        return Box<rusty::MaybeUninit<T>, A>::new_(rusty::MaybeUninit<T>());
    }

    // Rust `Box::<MaybeUninit<U>>::assume_init(self) -> Box<U>`: re-type the
    // SAME allocation once the caller has initialized the storage.
    // @lifetime: owned
    template<typename TT = T, typename U = typename rusty::detail::maybe_uninit_inner<TT>::type>
    Box<U, A> assume_init() {
        rusty::MaybeUninit<U>* slot = this->into_raw();
        return Box<U, A>::from_raw(reinterpret_cast<U*>(slot));
    }

    // Rust `Box::<[MaybeUninit<U>]>::assume_init(self) -> Box<[U]>` (vec's
    // `into_boxed_slice` → `RawVec::into_box`): the boxed-slice model owns the
    // SPAN object, so re-type the span over the same buffer.
    // @lifetime: owned
    template<typename TT = T>
        requires rusty::detail::is_std_span_v<TT>
            && requires { typename rusty::detail::maybe_uninit_inner<
                   typename rusty::detail::span_element<TT>::type>::type; }
    auto assume_init() {
        using Uninit = typename rusty::detail::span_element<TT>::type;
        using U = typename rusty::detail::maybe_uninit_inner<Uninit>::type;
        TT* old_span = this->into_raw();
        std::span<U> re(reinterpret_cast<U*>(old_span->data()), old_span->size());
        alloc_.deallocate(
            rusty::NonNull<std::uint8_t>::from(reinterpret_cast<std::uint8_t*>(old_span)),
            rusty::alloc::Layout::for_value<TT>());
        return Box<std::span<U>, A>::new_(re);
    }

    // Rust `Box::<[T]>::from_raw_in(slice, alloc)` (vec's `into_box`): adopt
    // the slice as the boxed-slice model does — the Box owns the span object;
    // the element buffer rides along (the allocator is a zero-state tag here).
    // @unsafe
    // @lifetime: owned
    template<typename S, typename A2>
        requires rusty::detail::is_std_span_v<T> && std::is_constructible_v<T, S>
    static Box from_raw_in(S slice, A2&&) {
        return new_(T(slice));
    }

    // Rust `Box::<MaybeUninit<U>>::write(boxed, value) -> Box<U>`: construct
    // the value into the uninit storage and re-type the SAME allocation
    // (MaybeUninit<U> is alignas(U) storage of sizeof(U) — layout-identical).
    // A static template over U so it resolves from ANY `Box<...>::write_`
    // owner spelling the emitter produces (incl. decltype-derived owners).
    // @lifetime: owned
    template<typename U>
    static Box<U> write_(Box<rusty::MaybeUninit<U>> boxed, U value) {
        rusty::MaybeUninit<U>* slot = boxed.into_raw();
        slot->write(std::move(value));
        return Box<U>::from_raw(reinterpret_cast<U*>(slot));
    }

    // Rust's `Box::new_in(value, alloc)` — faithful: ask `alloc_inst` for raw
    // bytes sized for T, placement-new T into them, store both the pointer and
    // the allocator. Destruction undoes exactly this.
    // @lifetime: owned
    static Box new_in(T value, A alloc_inst) {
        constexpr auto layout = rusty::alloc::Layout::for_value<T>();
        auto result = alloc_inst.allocate(layout);
        if (result.is_err()) {
            rusty::alloc::handle_alloc_error(layout);
        }
        auto raw = result.unwrap();
        // @unsafe { placement-new into freshly allocated raw bytes }
        T* p = ::new (static_cast<void*>(raw.as_ptr())) T(std::move(value));
        return Box(p, std::move(alloc_inst));
    }

    // Rust's `Box::try_new(value)` / `Box::try_new_in(value, alloc)`: new_in
    // that reports an allocation failure as `Err(AllocError)` instead of
    // calling handle_alloc_error. rc.rs's `Rc::try_new` and sync.rs's
    // `Arc::try_new` box their inner block through it.
    // @lifetime: owned
    static rusty::Result<Box, rusty::alloc::AllocError> try_new(T value)
        requires std::is_default_constructible_v<A>
    {
        return try_new_in(std::move(value), A{});
    }

    // @lifetime: owned
    static rusty::Result<Box, rusty::alloc::AllocError> try_new_in(T value, A alloc_inst) {
        constexpr auto layout = rusty::alloc::Layout::for_value<T>();
        auto result = alloc_inst.allocate(layout);
        if (result.is_err()) {
            return rusty::Result<Box, rusty::alloc::AllocError>::Err(rusty::alloc::AllocError{});
        }
        auto raw = result.unwrap();
        // @unsafe { placement-new into freshly allocated raw bytes }
        T* p = ::new (static_cast<void*>(raw.as_ptr())) T(std::move(value));
        return rusty::Result<Box, rusty::alloc::AllocError>::Ok(Box(p, std::move(alloc_inst)));
    }

    // In-place construct a T from forwarded args, without an intermediate
    // value-move. Used by `make_box(args...)`.
    template<typename... Args>
    static Box emplace(Args&&... args)
        requires std::is_default_constructible_v<A>
    {
        return emplace_in(A{}, std::forward<Args>(args)...);
    }

    template<typename... Args>
    static Box emplace_in(A alloc_inst, Args&&... args) {
        constexpr auto layout = rusty::alloc::Layout::for_value<T>();
        auto result = alloc_inst.allocate(layout);
        if (result.is_err()) {
            rusty::alloc::handle_alloc_error(layout);
        }
        auto raw = result.unwrap();
        // @unsafe { placement-new into freshly allocated raw bytes }
        T* p = ::new (static_cast<void*>(raw.as_ptr())) T(std::forward<Args>(args)...);
        return Box(p, std::move(alloc_inst));
    }

    // In-place construct a T from a factory's returned prvalue. C++17
    // guaranteed copy elision makes `T(factory())` initialize the heap
    // object DIRECTLY from the factory's return value — no move ctor is
    // involved, so this is the Box entry point for non-movable payloads
    // (deleted moves, e.g. PhantomPinned lowerings) whose construction goes
    // through a `fn new` FACTORY instead of a real C++ constructor that
    // `emplace(args...)` could forward to.
    template<typename F>
    static Box emplace_with(F&& factory)
        requires std::is_default_constructible_v<A>
    {
        return emplace_with_in(A{}, std::forward<F>(factory));
    }

    template<typename F>
    static Box emplace_with_in(A alloc_inst, F&& factory) {
        constexpr auto layout = rusty::alloc::Layout::for_value<T>();
        auto result = alloc_inst.allocate(layout);
        if (result.is_err()) {
            rusty::alloc::handle_alloc_error(layout);
        }
        auto raw = result.unwrap();
        // @unsafe { placement-new into freshly allocated raw bytes;
        // guaranteed elision constructs T from the factory prvalue in place }
        T* p = ::new (static_cast<void*>(raw.as_ptr())) T(std::forward<F>(factory)());
        return Box(p, std::move(alloc_inst));
    }

    // Alias for backward compatibility
    // @lifetime: owned
    static Box make(T value) requires std::is_default_constructible_v<A> {
        return new_(std::move(value));
    }

    // Rust `Box<[T]>::from(&[T])` — copies the slice into fresh owned
    // storage. C++ models a boxed slice as Box<std::span<T>>: the Box owns
    // the span OBJECT, so the copied element buffer cannot ride the Box's
    // destructor and is intentionally leaked (bounded by the number of
    // parsed events; value-parity is what the parity harness observes).
    // @lifetime: owned
    template<typename Src>
    static Box from(Src&& src)
        requires std::is_default_constructible_v<A>
            && rusty::detail::is_std_span_v<T>
            && requires { std::begin(src); std::end(src); }
    {
        using Elem = std::remove_const_t<typename rusty::detail::span_element<T>::type>;
        const auto len = static_cast<std::size_t>(
            std::distance(std::begin(src), std::end(src)));
        Elem* buf = len != 0 ? new Elem[len] : nullptr;
        std::size_t i = 0;
        for (auto&& v : src) {
            buf[i++] = static_cast<Elem>(v);
        }
        return new_(T(buf, len));
    }

    // No copy constructor - Box cannot be copied
    Box(const Box&) = delete;
    Box& operator=(const Box&) = delete;

    // Move constructor - transfers both the pointer and the allocator state.
    // @lifetime: owned
    Box(Box&& other) noexcept(std::is_nothrow_move_constructible_v<A>)
        : ptr(other.ptr), alloc_(std::move(other.alloc_)) {
        other.ptr = nullptr;
    }

    // Converting move constructor — Box<Derived, A> -> Box<Base, A>. Requires
    // matching allocator type so the destination's `alloc_` faithfully owns
    // the source's bytes. Caller is responsible for ensuring `~Base()` runs
    // the right destructor for the dynamic type (typical pattern: `Base` has
    // a virtual destructor).
    // @lifetime: owned
    template<typename U, typename UA, typename = typename std::enable_if<
        std::is_convertible<U*, T*>::value
        && std::is_same<UA, A>::value
        && !std::is_same<U, T>::value>::type>
    Box(Box<U, UA>&& other) noexcept(std::is_nothrow_move_constructible_v<A>)
        : ptr(other.ptr), alloc_(std::move(other.alloc_)) {
        other.ptr = nullptr;
    }

    // Unsize coercion `Box<U>` -> `Box<dyn Trait>` for an implementor the
    // trait's crate never saw (a dependency's trait implemented in a consumer
    // crate): a transpiled trait interface class names its generic owning
    // adapter `rusty_dyn_adapter<U>`, and the value moves into one. An
    // implementor the trait's crate does see is converted at the construction
    // site through its explicit `<Trait>Adapter<U>` specialization instead.
    // @lifetime: owned
    template<typename U, typename UA, typename = typename std::enable_if<
        !std::is_convertible<U*, T*>::value
        && std::is_same<UA, A>::value>::type,
        typename Adapter = typename detail::dyn_adapter_for<T, U>::type>
    Box(Box<U, UA>&& other) requires std::is_default_constructible_v<A>
        : Box(Box<Adapter, A>::new_(Adapter(std::move(*other.ptr)))) {}

    // Move assignment - transfers ownership of both ptr and allocator.
    // @lifetime: owned
    Box& operator=(Box&& other) noexcept {
        if (this != &other) {
            drop_in_place_and_deallocate();
            ptr = other.ptr;
            alloc_ = std::move(other.alloc_);
            other.ptr = nullptr;
        }
        return *this;
    }

    // Converting move assignment — same allocator-type requirement as the
    // converting move constructor.
    // @lifetime: owned
    template<typename U, typename UA, typename = typename std::enable_if<
        std::is_convertible<U*, T*>::value
        && std::is_same<UA, A>::value
        && !std::is_same<U, T>::value>::type>
    Box& operator=(Box<U, UA>&& other) noexcept {
        drop_in_place_and_deallocate();
        ptr = other.ptr;
        alloc_ = std::move(other.alloc_);
        other.ptr = nullptr;
        return *this;
    }

    // Clone by deep-copying the pointee, using a copy of the current
    // allocator for the new Box. Mirrors Rust's `impl<T: Clone, A: Allocator + Clone>
    // Clone for Box<T, A>`.
    // @lifetime: owned
    Box clone() const requires std::copyable<A> {
        if constexpr (requires(const T& value) { value.clone(); }) {
            return new_in(ptr->clone(), alloc_);
        } else if constexpr (std::is_copy_constructible<T>::value) {
            return new_in(*ptr, alloc_);
        } else {
            static_assert(
                std::is_copy_constructible<T>::value,
                "rusty::Box::clone requires a cloneable or copyable pointee type"
            );
        }
    }

    // Destructor - runs T's destructor in place and returns the storage to
    // the stored allocator. Equivalent to Rust's `impl<T, A: Allocator>
    // Drop for Box<T, A>` (drop_in_place + alloc.deallocate).
    ~Box() {
        drop_in_place_and_deallocate();
    }
    
    // Dereference - borrow the value
    // @lifetime: (&'a) -> &'a
    T& operator*() {
        // @unsafe
        {
            // Pointer dereference is unsafe, but Box guarantees ptr is valid
            return *ptr;
        }
    }

    // @lifetime: (&'a) -> &'a
    const T& operator*() const {
        // @unsafe
        {
            return *ptr;
        }
    }

    // Rust `Box<dyn Fn…>` calls through the box. Forwarding operator() makes a
    // boxed callable itself callable — and therefore convertible to
    // rusty::Function (whose constructor requires an invocable), so
    // `Box::new(closure)` flows into `Box<dyn Fn>`-typed parameters.
    template<typename... CallArgs>
        requires std::invocable<T&, CallArgs...>
    decltype(auto) operator()(CallArgs&&... args) {
        return (**this)(std::forward<CallArgs>(args)...);
    }

    template<typename... CallArgs>
        requires std::invocable<const T&, CallArgs...>
    decltype(auto) operator()(CallArgs&&... args) const {
        return (**this)(std::forward<CallArgs>(args)...);
    }

    // Rust Box::as_mut / Box::as_ref — borrow the boxed value.
    // @lifetime: (&'a mut) -> &'a mut
    T& as_mut() {
        return *ptr;
    }

    // @lifetime: (&'a) -> &'a
    const T& as_ref() const {
        return *ptr;
    }

    // Rust deref coercion for boxed slices: `Box<[T]>` coerces to `&[T]`
    // wherever a slice is expected (function args, returns, comparisons).
    // The C++ model is Box<std::span<T>>, so mirror the coercion as
    // implicit conversions viewing the owned span. Gated on T being a
    // std::span so plain Box<T> is unaffected.
    // @lifetime: (&'a) -> &'a
    template<typename U = T>
        requires rusty::detail::is_std_span_v<U>
    operator std::span<typename rusty::detail::span_element<U>::type>() {
        return *ptr;
    }

    // @lifetime: (&'a) -> &'a
    template<typename U = T>
        requires rusty::detail::is_std_span_v<U>
            && (!std::is_const_v<typename rusty::detail::span_element<U>::type>)
    operator std::span<const typename rusty::detail::span_element<U>::type>() const {
        return *ptr;
    }

    // Arrow operator - access members
    // @lifetime: (&'a) -> &'a
    T* operator->() {
        return ptr;
    }

    // @lifetime: (&'a) -> &'a
    const T* operator->() const {
        return ptr;
    }

    template<typename... Args>
    decltype(auto) insert(Args&&... args)
        requires requires(T& value, Args&&... forwarded) {
            value.insert(std::forward<Args>(forwarded)...);
        }
    {
        return ptr->insert(std::forward<Args>(args)...);
    }

    template<typename... Args>
    decltype(auto) insert(Args&&... args) const
        requires requires(const T& value, Args&&... forwarded) {
            value.insert(std::forward<Args>(forwarded)...);
        }
    {
        return ptr->insert(std::forward<Args>(args)...);
    }
    
    // Check if box contains a value
    bool is_valid() const {
        return ptr != nullptr;
    }
    
    // Explicit bool conversion
    explicit operator bool() const {
        return is_valid();
    }

    // String-like deref coercion for Box<str>/Box<String>-style call sites.
    template<typename U = T>
    requires (std::is_convertible_v<const U&, std::string_view>)
    operator std::string_view() const {
        if (!ptr) {
            return std::string_view();
        }
        return static_cast<std::string_view>(*ptr);
    }
    
    // Take ownership of the raw pointer (Rust: Box::into_raw)
    // After this, the Box is empty and caller is responsible for deletion
    // @unsafe
    // @lifetime: owned
    T* into_raw() {
        T* temp = ptr;
        ptr = nullptr;
        return temp;
    }

    // Rust's Box::into_non_null_with_allocator(self) — consume the Box,
    // return (NonNull<T>, A). Emitted by the transpiler as a UFCS-style
    // static call `Box<DT>::into_non_null_with_allocator(box)` where DT
    // is `decltype(box)`. Because DT may be `Box<U>` (the box itself),
    // we make this method generic over the argument type rather than
    // relying on the enclosing Box's T — the receiver Box<DT>'s T is
    // ignored. Returns std::tuple to match Rust's tuple-destructuring
    // emit.
    // @unsafe
    template<typename BoxT>
    static auto into_non_null_with_allocator(BoxT&& box) {
        using ValueT = std::remove_cv_t<std::remove_reference_t<decltype(*box)>>;
        ValueT* raw = std::forward<BoxT>(box).into_raw();
        return std::make_tuple(
            rusty::ptr::NonNull<ValueT>(raw),
            rusty::alloc::Global{}
        );
    }

    // C++-style alias for into_raw
    // @unsafe
    // @lifetime: owned
    T* release() {
        return into_raw();
    }

    // Take ownership of a raw pointer (Rust: Box::from_raw)
    // Caller must ensure pointer was allocated with compatible allocator.
    // @unsafe
    // @lifetime: owned
    static Box<T> from_raw(T* p) {
        return Box<T>(p);
    }

    // Consume the Box and return the raw pointer, leaking the allocation
    // (Rust: Box::leak). After this, the Box is empty and the value is never
    // deallocated by this owner; the returned pointer outlives any Box-based
    // ownership chain. Modeled as a member method (mirroring `into_raw`) so
    // the transpiler can lower `Box::leak(b)` to `(std::move(b)).leak()`.
    // @unsafe
    // @lifetime: owned
    T* leak() noexcept {
        T* p = ptr;
        ptr = nullptr;
        return p;
    }

    // Get raw pointer without transferring ownership
    // @unsafe - returns raw pointer, use operator* or operator-> instead
    // @lifetime: (&'a) -> &'a
    T* get() const {
        return ptr;
    }

    // Access the stored allocator. Mirrors Rust's `Box::allocator(&self) -> &A`.
    // @lifetime: (&'a) -> &'a
    const A& allocator() const noexcept {
        return alloc_;
    }

    // Note: No reset() method - Box is non-nullable like Rust's Box<T>
    // To replace the value, use assignment: box = Box::make(new_value)
    // To destroy, let it go out of scope or use std::move
};

// Factory function following C++ make_* convention. Routes through Box's
// allocator path (Box<T>::emplace) so destructor faithfully matches storage.
template<typename T, typename... Args>
// @lifetime: owned
Box<T> make_box(Args&&... args) {
    return Box<T>::emplace(std::forward<Args>(args)...);
}

template<typename T, typename A>
Box<T, A> make_box(Box<T, A>& value) {
    return value.clone();
}

template<typename T, typename A>
Box<T, A> make_box(const Box<T, A>& value) {
    return value.clone();
}

template<typename T, typename A>
Box<T, A> make_box(Box<T, A>&& value) {
    return std::move(value);
}

// Deduction-friendly overload for call sites that do not spell `<T>`.
template<typename T>
// @lifetime: owned
Box<std::remove_cvref_t<T>> make_box(T&& value) {
    using U = std::remove_cvref_t<T>;
    return Box<U>::new_(std::forward<T>(value));
}

template<typename L, typename LA, typename R, typename RA>
bool operator==(const Box<L, LA>& lhs, const Box<R, RA>& rhs) {
    auto slice_like_equal = [](const auto& left_slice, const auto& right_slice) {
        if (left_slice.size() != right_slice.size()) {
            return false;
        }
        return std::equal(
            left_slice.begin(),
            left_slice.end(),
            right_slice.begin(),
            [](const auto& l, const auto& r) {
                using LElem = std::remove_cv_t<std::remove_reference_t<decltype(l)>>;
                using RElem = std::remove_cv_t<std::remove_reference_t<decltype(r)>>;
                if constexpr (requires { l == r; }) {
                    return static_cast<bool>(l == r);
                } else if constexpr (requires { r == l; }) {
                    return static_cast<bool>(r == l);
                } else if constexpr (std::is_empty_v<LElem> && std::is_empty_v<RElem>) {
                    return true;
                } else {
                    return false;
                }
            });
    };

    if (!lhs.is_valid() || !rhs.is_valid()) {
        return lhs.get() == rhs.get();
    }
    if constexpr (requires(const L& left, const R& right) { left == right; }) {
        return *lhs == *rhs;
    } else if constexpr (requires(const L& left, const R& right) { right == left; }) {
        return *rhs == *lhs;
    } else if constexpr (requires(const L& left) { rusty::as_slice(left); } &&
                         requires(const R& right) { rusty::as_slice(right); }) {
        return slice_like_equal(rusty::as_slice(*lhs), rusty::as_slice(*rhs));
    } else {
        return static_cast<const void*>(lhs.get()) == static_cast<const void*>(rhs.get());
    }
}

template<typename L, typename LA, typename R, typename RA>
bool operator!=(const Box<L, LA>& lhs, const Box<R, RA>& rhs) {
    return !(lhs == rhs);
}

} // namespace rusty

#endif // RUSTY_BOX_HPP
