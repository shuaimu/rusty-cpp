// Allocation accounting for the transpiled rc_port (rusty::rc::Rc / Weak /
// UniqueRc from library/alloc/src/rc.rs).
//
// Every Rc allocation is one RcInner<T> block. Rust frees it in
// `impl Drop for Weak` when the weak count reaches zero; Rc's last drop
// destroys the value and then drops the implicit "strong weak" (drop_slow's
// temporary Weak), so a Weak destructor that only decrements leaks every
// block. The vendored port did exactly that once the 1feb432b re-vendoring
// regenerated it from a patcher that replaced ~Weak with a decrement-only
// body. Nothing in the suite counted blocks, so it passed.
//
// Two ledgers, both independent of NDEBUG (CHECK, not assert):
//  * a stateful counting allocator for the allocator-generic paths
//    (new_in, clone_from_ref_in, UniqueRc::new_in, from_raw_in, from_box_in,
//    make_mut):
//    each instance points at a Ledger; a default-constructed instance has no
//    ledger, and any allocate/deallocate through one is a failure (a path
//    that drops the caller's allocator for `A{}`);
//  * the Global allocator, observed through over-aligned payloads: Global
//    takes `::operator new(size, align_val_t, nothrow)` for an alignment
//    above max_align_t (rusty/alloc.hpp), and this file replaces the aligned
//    operator new/delete with counting versions. That covers the Global-only
//    entry points (Rc::new_, make, make_with, Weak::new_, UniqueRc::new_).
//
// Each counting-allocator instance owns a share of its ledger, so a leaked or
// doubly destroyed allocator instance shows too, and a move-only allocator
// checks that dropping an Rc does not need `A: Clone`. Each scenario also
// requires every payload value to be destroyed exactly once. The same file is built under AddressSanitizer as
// rc_port_alloc_accounting_asan_test, where LeakSanitizer additionally sees
// the default-aligned (malloc) instantiations.
import rc_port;

#include <rusty/rusty.hpp>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <new>
#include <optional>

using rusty::rc::Rc;
using rusty::rc::UniqueRc;
using rusty::rc::Weak;

static int g_failures = 0;
#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, \
                         #cond);                                                 \
            ++g_failures;                                                        \
        }                                                                        \
    } while (0)

// ── Global, over-aligned: counting aligned operator new/delete ──────────────
static long g_aligned_live = 0;   // blocks currently allocated
static long g_aligned_total = 0;  // blocks ever allocated

static void* counted_aligned_alloc(std::size_t n, std::align_val_t al) noexcept {
    std::size_t a = static_cast<std::size_t>(al);
    std::size_t rounded = (n + a - 1) / a * a;
    void* p = std::aligned_alloc(a, rounded == 0 ? a : rounded);
    if (p != nullptr) {
        ++g_aligned_live;
        ++g_aligned_total;
    }
    return p;
}
static void counted_aligned_free(void* p) noexcept {
    if (p == nullptr) return;
    --g_aligned_live;
    std::free(p);
}

void* operator new(std::size_t n, std::align_val_t al) {
    void* p = counted_aligned_alloc(n, al);
    if (p == nullptr) throw std::bad_alloc();
    return p;
}
void* operator new(std::size_t n, std::align_val_t al, const std::nothrow_t&) noexcept {
    return counted_aligned_alloc(n, al);
}
void* operator new[](std::size_t n, std::align_val_t al) { return operator new(n, al); }
void operator delete(void* p, std::align_val_t) noexcept { counted_aligned_free(p); }
void operator delete(void* p, std::size_t, std::align_val_t) noexcept { counted_aligned_free(p); }
void operator delete(void* p, std::align_val_t, const std::nothrow_t&) noexcept { counted_aligned_free(p); }
void operator delete[](void* p, std::align_val_t) noexcept { counted_aligned_free(p); }
void operator delete[](void* p, std::size_t, std::align_val_t) noexcept { counted_aligned_free(p); }

// ── Payload: live count and per-value drop count ────────────────────────────
// A value's identity is its id; a copy (Clone) gets a fresh id, a move keeps
// it and marks the source moved-from. Only a non-moved-from object counts as
// dropping its value, so dropped[id] == 1 means "this value was destroyed
// exactly once", and live == 0 means every C++ object was destroyed.
static int g_live = 0;
static int g_dropped[4096];
static int g_next_id = 1;
static int fresh_id() { return g_next_id++; }

template <std::size_t Align>
struct alignas(Align) Payload {
    int id;
    bool moved = false;
    explicit Payload(int i) : id(i) { ++g_live; }
    Payload(const Payload&) : id(fresh_id()) { ++g_live; }
    Payload(Payload&& o) noexcept : id(o.id) {
        o.moved = true;
        ++g_live;
    }
    Payload& operator=(const Payload&) = delete;
    Payload& operator=(Payload&&) = delete;
    ~Payload() {
        --g_live;
        if (!moved) ++g_dropped[id];
    }
    Payload clone() const { return Payload(*this); }
};

using Big = Payload<64>;    // RcInner<Big> is over-aligned: Global -> aligned operator new
using Plain = Payload<8>;   // RcInner<Plain> is malloc'd: LeakSanitizer's to see

template <class P>
constexpr bool kCounted = alignof(P) > alignof(std::max_align_t);

// The Global ledger cannot see Plain's blocks; it only asserts for Big.
struct GlobalScope {
    long live0 = g_aligned_live;
    long total0 = g_aligned_total;
    int obj0 = g_live;
    long allocated() const { return g_aligned_total - total0; }
    long live() const { return g_aligned_live - live0; }
    int objects() const { return g_live - obj0; }
};

// ── Stateful counting allocator ─────────────────────────────────────────────
struct Ledger {
    long allocs = 0;
    long frees = 0;
    long bytes_live = 0;
    long instances = 0;  // allocator objects alive that own a share of this ledger
};
static int g_default_alloc_used = 0;
static int g_moved_alloc_used = 0;

// Each instance owns a share of its ledger (like a std::shared_ptr's state):
// a copy (Clone) takes a new share, a move hands the share on, and the
// destructor gives it back. `instances == 0` at the end means no allocator
// instance was leaked or destroyed twice. Using a moved-from instance is a
// failure.
struct CountingAlloc {
    Ledger* ledger = nullptr;
    bool owning = false;
    CountingAlloc() = default;
    explicit CountingAlloc(Ledger* l) : ledger(l), owning(l != nullptr) {
        if (owning) ++ledger->instances;
    }
    CountingAlloc(const CountingAlloc& o) : ledger(o.ledger), owning(o.ledger != nullptr) {
        if (owning) ++ledger->instances;
    }
    CountingAlloc(CountingAlloc&& o) noexcept : ledger(o.ledger), owning(o.owning) {
        o.owning = false;
    }
    CountingAlloc& operator=(const CountingAlloc& o) {
        if (this != &o) {
            CountingAlloc copy(o);
            *this = std::move(copy);
        }
        return *this;
    }
    CountingAlloc& operator=(CountingAlloc&& o) noexcept {
        if (this != &o) {
            if (owning) --ledger->instances;
            ledger = o.ledger;
            owning = o.owning;
            o.owning = false;
        }
        return *this;
    }
    ~CountingAlloc() {
        if (owning) --ledger->instances;
    }
    void note_use() const {
        if (ledger != nullptr && !owning) ++g_moved_alloc_used;
    }
    rusty::Result<rusty::NonNull<std::uint8_t>, rusty::alloc::AllocError>
    allocate(rusty::alloc::Layout layout) const {
        note_use();
        if (ledger == nullptr) {
            ++g_default_alloc_used;
        } else {
            ++ledger->allocs;
            ledger->bytes_live += static_cast<long>(layout.size);
        }
        return rusty::alloc::Global{}.allocate(layout);
    }
    void deallocate(rusty::NonNull<std::uint8_t> p, rusty::alloc::Layout layout) const noexcept {
        note_use();
        if (ledger == nullptr) {
            ++g_default_alloc_used;
        } else {
            ++ledger->frees;
            ledger->bytes_live -= static_cast<long>(layout.size);
        }
        rusty::alloc::Global{}.deallocate(p, layout);
    }
};
static_assert(rusty::alloc::Allocator<CountingAlloc>);

static void check_ledger_balanced(const Ledger& l, long expected_allocs) {
    CHECK(l.allocs == expected_allocs);
    CHECK(l.frees == l.allocs);
    CHECK(l.bytes_live == 0);
    CHECK(l.instances == 0);
}

// An allocator that is not Clone. Rust's `Drop for Rc<T, A>` needs only
// `A: Allocator`; only clone / downgrade / upgrade need `A: Clone`. A port
// whose drop path clones the allocator does not compile here.
struct MoveOnlyAlloc {
    Ledger* ledger = nullptr;
    MoveOnlyAlloc() = default;
    explicit MoveOnlyAlloc(Ledger* l) : ledger(l) {}
    MoveOnlyAlloc(const MoveOnlyAlloc&) = delete;
    MoveOnlyAlloc& operator=(const MoveOnlyAlloc&) = delete;
    MoveOnlyAlloc(MoveOnlyAlloc&& o) noexcept : ledger(o.ledger) { o.ledger = nullptr; }
    MoveOnlyAlloc& operator=(MoveOnlyAlloc&& o) noexcept {
        ledger = o.ledger;
        o.ledger = nullptr;
        return *this;
    }
    rusty::Result<rusty::NonNull<std::uint8_t>, rusty::alloc::AllocError>
    allocate(rusty::alloc::Layout layout) const {
        if (ledger == nullptr) {
            ++g_default_alloc_used;
        } else {
            ++ledger->allocs;
            ledger->bytes_live += static_cast<long>(layout.size);
        }
        return rusty::alloc::Global{}.allocate(layout);
    }
    void deallocate(rusty::NonNull<std::uint8_t> p, rusty::alloc::Layout layout) const noexcept {
        if (ledger == nullptr) {
            ++g_default_alloc_used;
        } else {
            ++ledger->frees;
            ledger->bytes_live -= static_cast<long>(layout.size);
        }
        rusty::alloc::Global{}.deallocate(p, layout);
    }
};
static_assert(rusty::alloc::Allocator<MoveOnlyAlloc>);
static_assert(!std::is_copy_constructible_v<MoveOnlyAlloc>);

// ── Global scenarios, run for both payload alignments ───────────────────────
template <class P>
static void rc_create_and_drop() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto rc = Rc<P>::new_(P(id));
        CHECK(Rc<P>::strong_count(rc) == 1);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
        auto rc2 = rc.clone();
        CHECK(Rc<P>::strong_count(rc) == 2);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 1);
        CHECK(s.live() == 0);
    }
}

// Rc dropped first: the value goes at once, the block stays for the Weak.
template <class P>
static void rc_then_weak() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto w = [&] {
            auto rc = Rc<P>::new_(P(id));
            return Rc<P>::downgrade(rc);
        }();
        CHECK(g_dropped[id] == 1);
        CHECK(w.upgrade().is_none());
        CHECK(w.strong_count() == 0);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
        auto w2 = w.clone();
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
}

// Weak dropped first: the Rc's last drop frees the block.
template <class P>
static void weak_then_rc() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto rc = Rc<P>::new_(P(id));
        {
            auto w = Rc<P>::downgrade(rc);
            CHECK(Rc<P>::weak_count(rc) == 1);
            auto up = w.upgrade();
            CHECK(up.is_some());
        }
        CHECK(Rc<P>::weak_count(rc) == 0);
        CHECK(g_dropped[id] == 0);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
}

// Weak::new() is the dangling sentinel: no block, and dropping it (or its
// clone, or a default-constructed Weak) must not touch one.
template <class P>
static void weak_new_is_untouched() {
    GlobalScope s;
    {
        auto w = Weak<P>::new_();
        CHECK(w.upgrade().is_none());
        CHECK(w.strong_count() == 0);
        CHECK(w.weak_count() == 0);
        auto w2 = w.clone();
        Weak<P> w3;
        CHECK(w3.upgrade().is_none());
        CHECK(w3.ptr_eq(w));
    }
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.allocated() == 0);
}

// A moved-from Weak is forgotten (it must not decrement), and a Weak turned
// into a raw pointer keeps its share of the block until from_raw adopts it.
template <class P>
static void forgotten_weak_keeps_its_share() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto rc = Rc<P>::new_(P(id));
        auto w = Rc<P>::downgrade(rc);
        auto moved = std::move(w);
        CHECK(Rc<P>::weak_count(rc) == 1);
        auto raw = moved.into_raw();
        CHECK(Rc<P>::weak_count(rc) == 1);
        { auto gone = std::move(rc); }
        CHECK(g_dropped[id] == 1);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
        auto back = Weak<P>::from_raw(raw);
        CHECK(back.upgrade().is_none());
    }
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
}

template <class P>
static void make_and_make_with() {
    GlobalScope s;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto x = Rc<P>::make(a);
        auto y = Rc<P>::make_with([&] { return P(b); });
        auto wy = Rc<P>::downgrade(y);
        CHECK(x->id == a);
        CHECK(y->id == b);
        if constexpr (kCounted<P>) CHECK(s.live() == 2);
    }
    CHECK(g_dropped[a] == 1);
    CHECK(g_dropped[b] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 2);
        CHECK(s.live() == 0);
    }
}

// parent -> child is strong, child -> parent is weak: dropping both handles
// frees both blocks. (The child's back edge is set through the port's
// mutable deref shim.)
template <std::size_t Align>
struct alignas(Align) Child;
template <std::size_t Align>
struct alignas(Align) Parent {
    Rc<Child<Align>> child;
    int id;
    bool moved = false;
    Parent(Rc<Child<Align>> c, int i) : child(std::move(c)), id(i) {}
    Parent(Parent&& o) noexcept : child(std::move(o.child)), id(o.id) { o.moved = true; }
    ~Parent() { if (!moved) ++g_dropped[id]; }
};
template <std::size_t Align>
struct alignas(Align) Child {
    Weak<Parent<Align>> parent;
    int id;
    bool moved = false;
    Child(Weak<Parent<Align>> p, int i) : parent(std::move(p)), id(i) {}
    Child(Child&& o) noexcept : parent(std::move(o.parent)), id(o.id) { o.moved = true; }
    ~Child() { if (!moved) ++g_dropped[id]; }
};

template <std::size_t Align>
static void cycle_broken_by_weak() {
    constexpr bool counted = Align > alignof(std::max_align_t);
    GlobalScope s;
    int pid = fresh_id();
    int cid = fresh_id();
    {
        auto child = Rc<Child<Align>>::new_(Child<Align>(Weak<Parent<Align>>::new_(), cid));
        auto parent = Rc<Parent<Align>>::new_(Parent<Align>(child.clone(), pid));
        (*child).parent = Rc<Parent<Align>>::downgrade(parent);
        CHECK(child->parent.upgrade().is_some());
        CHECK(Rc<Child<Align>>::strong_count(child) == 2);
        if constexpr (counted) CHECK(s.live() == 2);
    }
    CHECK(g_dropped[pid] == 1);
    CHECK(g_dropped[cid] == 1);
    if constexpr (counted) {
        CHECK(s.allocated() == 2);
        CHECK(s.live() == 0);
    }
}

template <class P>
static void try_unwrap_and_into_inner() {
    GlobalScope s;
    int a = fresh_id();
    int b = fresh_id();
    int c = fresh_id();
    {
        // Unique: Ok(value), and the block goes with the reconstructed Weak.
        auto r = Rc<P>::try_unwrap(Rc<P>::new_(P(a)));
        CHECK(r.is_ok());
        if constexpr (kCounted<P>) CHECK(s.live() == 0);
        CHECK(g_dropped[a] == 0);
    }
    CHECK(g_dropped[a] == 1);
    {
        // Unique but weakly referenced: the block outlives the unwrap.
        auto rc = Rc<P>::new_(P(b));
        auto w = Rc<P>::downgrade(rc);
        auto o = Rc<P>::into_inner(std::move(rc));
        CHECK(o.is_some());
        CHECK(w.upgrade().is_none());
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[b] == 1);
    {
        // Shared: Err hands the Rc back; nothing is dropped.
        auto rc = Rc<P>::new_(P(c));
        auto keep = rc.clone();
        auto r = Rc<P>::try_unwrap(std::move(rc));
        CHECK(r.is_err());
        CHECK(Rc<P>::strong_count(keep) == 2);
        CHECK(g_dropped[c] == 0);
    }
    CHECK(g_dropped[c] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 3);
        CHECK(s.live() == 0);
    }
}

template <class P>
static void unique_rc_paths() {
    GlobalScope s;
    int a = fresh_id();
    int b = fresh_id();
    int c = fresh_id();
    {
        auto u = UniqueRc<P>::new_(P(a));
        auto w = UniqueRc<P>::downgrade(u);
        CHECK(w.upgrade().is_none());
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[a] == 1);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
    {
        auto u = UniqueRc<P>::new_(P(b));
        auto w = UniqueRc<P>::downgrade(u);
        auto rc = UniqueRc<P>::into_rc(std::move(u));
        CHECK(Rc<P>::strong_count(rc) == 1);
        CHECK(w.upgrade().is_some());
    }
    CHECK(g_dropped[b] == 1);
    {
        P v = UniqueRc<P>::unwrap(UniqueRc<P>::new_(P(c)));
        CHECK(v.id == c);
        if constexpr (kCounted<P>) CHECK(s.live() == 0);
    }
    CHECK(g_dropped[c] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 3);
        CHECK(s.live() == 0);
    }
}

template <class P>
static void raw_round_trip() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto raw = Rc<P>::into_raw(Rc<P>::new_(P(id)));
        CHECK(raw->id == id);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
        auto back = Rc<P>::from_raw(raw);
        CHECK(Rc<P>::strong_count(back) == 1);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
}

// increment_strong_count / decrement_strong_count work on the raw pointer
// into_raw returned: each increment is one strong reference that a later
// decrement (or from_raw) gives back.
template <class P>
static void raw_strong_counts() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto rc = Rc<P>::new_(P(id));
        auto raw = Rc<P>::into_raw(rc.clone());
        CHECK(Rc<P>::strong_count(rc) == 2);
        Rc<P>::increment_strong_count(raw);
        CHECK(Rc<P>::strong_count(rc) == 3);
        Rc<P>::decrement_strong_count(raw);
        CHECK(Rc<P>::strong_count(rc) == 2);
        Rc<P>::decrement_strong_count(raw);
        CHECK(Rc<P>::strong_count(rc) == 1);
        CHECK(g_dropped[id] == 0);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 1);
        CHECK(s.live() == 0);
    }
}

// Rc::try_new boxes its RcInner through Box::try_new: one block, freed by the
// last drop like Rc::new_'s.
template <class P>
static void try_new_and_drop() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto r = Rc<P>::try_new(P(id));
        CHECK(r.is_ok());
        auto rc = std::move(r).unwrap();
        CHECK(rc->id == id);
        auto w = Rc<P>::downgrade(rc);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 1);
        CHECK(s.live() == 0);
    }
}

// make_mut clones on write when the Rc is shared, and moves the value into a
// fresh block when only Weaks share it (those Weaks are disassociated).
template <class P>
static void make_mut_paths() {
    GlobalScope s;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto rc = Rc<P>::new_(P(a));
        auto other = rc.clone();
        P& m = Rc<P>::make_mut(rc);  // shared: clone-on-write
        CHECK(m.id != a);
        CHECK(other->id == a);
        CHECK(!Rc<P>::ptr_eq(rc, other));
        if constexpr (kCounted<P>) CHECK(s.live() == 2);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto rc = Rc<P>::new_(P(b));
        auto w = Rc<P>::downgrade(rc);
        P& m = Rc<P>::make_mut(rc);  // weakly shared: move into a fresh block
        CHECK(m.id == b);
        CHECK(w.upgrade().is_none());
        CHECK(Rc<P>::weak_count(rc) == 0);
        if constexpr (kCounted<P>) CHECK(s.live() == 2);
    }
    CHECK(g_dropped[b] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 4);  // two blocks per make_mut: the original, the fresh one
        CHECK(s.live() == 0);
    }
}

// ── Allocator-generic scenarios ─────────────────────────────────────────────
using CRc = Rc<Plain, CountingAlloc>;
using CWeak = Weak<Plain, CountingAlloc>;
using CUnique = UniqueRc<Plain, CountingAlloc>;

static void counting_new_in_and_drop() {
    Ledger l;
    int a = fresh_id();
    {
        auto rc = CRc::new_in(Plain(a), CountingAlloc(&l));
        CHECK(l.allocs == 1);
        auto rc2 = rc.clone();
        auto w = CRc::downgrade(rc2);
        CHECK(w.upgrade().is_some());
    }
    CHECK(g_dropped[a] == 1);
    check_ledger_balanced(l, 1);
}

static void counting_weak_outlives_rc() {
    Ledger l;
    int a = fresh_id();
    {
        auto w = [&] {
            auto rc = CRc::new_in(Plain(a), CountingAlloc(&l));
            return CRc::downgrade(rc);
        }();
        CHECK(g_dropped[a] == 1);
        CHECK(l.frees == 0);
        auto w2 = w.clone();
    }
    check_ledger_balanced(l, 1);
}

static void counting_try_unwrap() {
    Ledger l;
    int a = fresh_id();
    {
        auto r = CRc::try_unwrap(CRc::new_in(Plain(a), CountingAlloc(&l)));
        CHECK(r.is_ok());
        CHECK(l.frees == 1);
    }
    CHECK(g_dropped[a] == 1);
    check_ledger_balanced(l, 1);
}

static void counting_clone_from_ref() {
    Ledger l;
    int a = fresh_id();
    {
        Plain src(a);
        auto x = CRc::clone_from_ref_in(src, CountingAlloc(&l));
        auto y = CRc::try_clone_from_ref_in(src, CountingAlloc(&l));
        CHECK(y.is_ok());
        CHECK(l.allocs == 2);
    }
    CHECK(g_dropped[a] == 1);
    check_ledger_balanced(l, 2);
}

static void counting_unique_rc() {
    Ledger l;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto u = CUnique::new_in(Plain(a), CountingAlloc(&l));
        auto w = CUnique::downgrade(u);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto u = CUnique::new_in(Plain(b), CountingAlloc(&l));
        auto rc = CUnique::into_rc(std::move(u));
        CHECK(CRc::strong_count(rc) == 1);
    }
    CHECK(g_dropped[b] == 1);
    check_ledger_balanced(l, 2);
}

static void counting_raw_round_trip() {
    Ledger l;
    int a = fresh_id();
    {
        auto [raw, alloc] = CRc::into_raw_with_allocator(CRc::new_in(Plain(a), CountingAlloc(&l)));
        CHECK(alloc.ledger == &l);
        auto back = CRc::from_raw_in(raw, alloc);
        CHECK(CRc::strong_count(back) == 1);
    }
    CHECK(g_dropped[a] == 1);
    check_ledger_balanced(l, 1);
}

// from_box_in moves the boxed value into an Rc allocated from (a clone of)
// the Box's allocator; the Box then frees its own block through it.
static void counting_from_box_in() {
    Ledger l;
    int a = fresh_id();
    {
        auto boxed = rusty::Box<Plain, CountingAlloc>::new_in(Plain(a), CountingAlloc(&l));
        CHECK(l.allocs == 1);
        auto rc = CRc::from_box_in(std::move(boxed));
        CHECK(rc->id == a);
        CHECK(l.allocs == 2);
        CHECK(l.frees == 1);
        CHECK(CRc::allocator(rc).ledger == &l);
    }
    CHECK(g_dropped[a] == 1);
    check_ledger_balanced(l, 2);
}

static void counting_make_mut() {
    Ledger l;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto rc = CRc::new_in(Plain(a), CountingAlloc(&l));
        auto other = rc.clone();
        CRc::make_mut(rc);
        CHECK(l.allocs == 2);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto rc = CRc::new_in(Plain(b), CountingAlloc(&l));
        auto w = CRc::downgrade(rc);
        CHECK(l.instances == 2);
        CRc::make_mut(rc);
        CHECK(w.upgrade().is_none());
        CHECK(l.allocs == 4);
        // rc.rs's `ptr::write(this, ..)` never drops the old Rc's allocator;
        // the port destroys it: the fresh Rc and the Weak hold one each.
        CHECK(l.instances == 2);
    }
    CHECK(g_dropped[b] == 1);
    check_ledger_balanced(l, 4);
}

// Assignment takes the right side before it destroys the left. Here the
// right side lives inside the node the left side is the last owner of
// (`a = *a->next`): Rust (`a = a.next.clone().unwrap()`) and std::shared_ptr
// read it first. The generated operators used to run `this->~Rc()` first,
// which freed the node, and then cloned / moved out of it: a
// heap-use-after-free that the ASan build reports (the plain build may not
// notice).
struct Node {
    int v;
    std::optional<Rc<Node>> next;
};
static void assignment_reads_the_right_side_first() {
    int obj0 = g_live;
    {
        Rc<Node> a = Rc<Node>::new_(Node{1, Rc<Node>::new_(Node{2, std::nullopt})});
        a = *a->next;  // copy assignment
        CHECK(a->v == 2);
        CHECK(Rc<Node>::strong_count(a) == 1);
    }
    {
        Rc<Node> a = Rc<Node>::new_(Node{1, Rc<Node>::new_(Node{2, std::nullopt})});
        a = std::move(*a->next);  // move assignment
        CHECK(a->v == 2);
        CHECK(Rc<Node>::strong_count(a) == 1);
    }
    {
        Rc<Node> cur = Rc<Node>::new_(Node{1, Rc<Node>::new_(Node{2, Rc<Node>::new_(Node{3, std::nullopt})})});
        int seen = 0;
        while (cur->next.has_value()) {
            cur = *cur->next;  // a list walk that releases each node behind it
            ++seen;
        }
        CHECK(seen == 2);
        CHECK(cur->v == 3);
    }
    {
        auto a = Rc<Node>::new_(Node{1, std::nullopt});
        auto w = Rc<Node>::downgrade(a);
        auto keep = a.clone();
        w = Rc<Node>::downgrade(keep);  // Weak move assignment
        Weak<Node> w2 = w;
        w2 = w;                         // Weak copy assignment
        Rc<Node>& alias = a;
        a = alias;                      // self copy assignment
        CHECK(Rc<Node>::strong_count(a) == 2);
        CHECK(Rc<Node>::weak_count(a) == 2);
    }
    CHECK(g_live == obj0);
}

// Rc over a move-only allocator: new_in, drop (the last strong reference
// frees the block through the Rc's own allocator), try_unwrap, into_inner.
static void move_only_allocator() {
    using MRc = Rc<Plain, MoveOnlyAlloc>;
    Ledger l;
    int a = fresh_id();
    int b = fresh_id();
    int c = fresh_id();
    {
        auto rc = MRc::new_in(Plain(a), MoveOnlyAlloc(&l));
        CHECK(MRc::strong_count(rc) == 1);
        CHECK(l.allocs == 1);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto r = MRc::try_unwrap(MRc::new_in(Plain(b), MoveOnlyAlloc(&l)));
        CHECK(r.is_ok());
        CHECK(l.frees == 2);
    }
    CHECK(g_dropped[b] == 1);
    {
        auto o = MRc::into_inner(MRc::new_in(Plain(c), MoveOnlyAlloc(&l)));
        CHECK(o.is_some());
    }
    CHECK(g_dropped[c] == 1);
    CHECK(l.allocs == 3);
    CHECK(l.frees == 3);
    CHECK(l.bytes_live == 0);
}

// ── driver ──────────────────────────────────────────────────────────────────
static void run(const char* name, void (*fn)()) {
    int before = g_failures;
    std::printf("  %s ... ", name);
    std::fflush(stdout);
    fn();
    std::printf(g_failures == before ? "ok\n" : "FAILED\n");
}

template <class P>
static void run_global(const char* label) {
    std::printf(" Global allocator, %s payload:\n", label);
    run("Rc create + clone + drop", rc_create_and_drop<P>);
    run("Rc dropped before its Weak", rc_then_weak<P>);
    run("Weak dropped before its Rc", weak_then_rc<P>);
    run("Weak::new / default Weak touch no block", weak_new_is_untouched<P>);
    run("moved-from and into_raw Weak keep their share", forgotten_weak_keeps_its_share<P>);
    run("Rc::make / Rc::make_with", make_and_make_with<P>);
    run("try_unwrap / into_inner", try_unwrap_and_into_inner<P>);
    run("UniqueRc: drop, into_rc, unwrap", unique_rc_paths<P>);
    run("into_raw / from_raw", raw_round_trip<P>);
    run("increment_strong_count / decrement_strong_count", raw_strong_counts<P>);
    run("try_new", try_new_and_drop<P>);
    run("make_mut: shared and weakly shared", make_mut_paths<P>);
}

int main() {
    std::printf("rc_port allocation accounting:\n");
    run_global<Big>("over-aligned (counted)");
    run_global<Plain>("default-aligned (LeakSanitizer)");
    run("cycle broken by Weak (over-aligned)", cycle_broken_by_weak<64>);
    run("cycle broken by Weak (default-aligned)", cycle_broken_by_weak<8>);
    run("assignment reads the right side first", assignment_reads_the_right_side_first);
    std::printf(" counting allocator:\n");
    run("new_in + clone + downgrade", counting_new_in_and_drop);
    run("Weak outlives Rc", counting_weak_outlives_rc);
    run("try_unwrap", counting_try_unwrap);
    run("clone_from_ref_in / try_clone_from_ref_in", counting_clone_from_ref);
    run("UniqueRc::new_in, downgrade, into_rc", counting_unique_rc);
    run("into_raw_with_allocator / from_raw_in", counting_raw_round_trip);
    run("from_box_in", counting_from_box_in);
    run("make_mut", counting_make_mut);
    run("move-only allocator: new_in, drop, try_unwrap, into_inner", move_only_allocator);
    CHECK(g_default_alloc_used == 0);
    CHECK(g_moved_alloc_used == 0);
    CHECK(g_live == 0);
    if (g_failures != 0) {
        std::printf("rc_port allocation accounting: %d check(s) FAILED\n", g_failures);
        return 1;
    }
    std::printf("rc_port allocation accounting: all checks passed\n");
    return 0;
}
