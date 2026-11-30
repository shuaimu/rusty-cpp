// Allocation accounting for the transpiled arc_port (rusty::port::sync::Arc /
// Weak from library/alloc/src/sync.rs). The Arc counterpart of
// rc_port_alloc_accounting_test.cpp.
//
// Every Arc allocation is one ArcInner<T> block. sync.rs frees it in
// `impl Drop for Weak` when the weak count reaches zero; the last Arc drops
// the value and then the implicit "strong weak" (drop_slow's temporary Weak,
// a Weak<T, &A> borrowing the Arc's allocator). The 1db369a2 re-vendoring had
// left the port with:
//  * drop_slow / ~UniqueArc freeing the block through a default-constructed
//    `A{}`, and clone / downgrade / upgrade / Weak::clone handing out `A{}`;
//  * `is_dangling` stubbed to `false`, so dropping `Weak::new()` (or a
//    default Weak) ran `fetch_sub` at address usize::MAX + 8 and crashed;
//  * no acquire fence after the last `fetch_sub(Release)`;
//  * `Weak::upgrade` not compiling (`Atomic::try_update`);
//  * the mutable deref shims, the in-place `make` and `Weak()` gone;
//  * assignment that destroyed `*this` before reading the right side.
//
// Ledgers (CHECK, not assert, so NDEBUG does not matter):
//  * a stateful counting allocator whose instances own a share of their
//    ledger; using a default-constructed or moved-from instance is a failure,
//    and a leaked allocator instance shows as `instances != 0`;
//  * a move-only allocator: dropping an Arc must not need `A: Clone`;
//  * Global, observed through over-aligned payloads (aligned operator
//    new/delete, replaced here with counting versions).
// Each scenario also requires every payload value to be destroyed exactly
// once. CMake builds the same file under AddressSanitizer + LeakSanitizer as
// arc_port_alloc_accounting_asan_test; the assignment-aliasing scenarios are
// use-after-free only an ASan build reports.
import arc_port;

#include <rusty/rusty.hpp>
#include <rusty/thread.hpp>
#include <atomic>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <new>
#include <optional>
#include <vector>

using rusty::port::sync::Arc;
using rusty::port::sync::UniqueArc;
using rusty::port::sync::Weak;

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
static std::atomic<long> g_aligned_live{0};
static std::atomic<long> g_aligned_total{0};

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
static std::atomic<int> g_live{0};
static std::atomic<int> g_dropped[4096];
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

using Big = Payload<64>;   // ArcInner<Big> is over-aligned: Global -> aligned operator new
using Plain = Payload<8>;  // malloc'd: LeakSanitizer's to see

template <class P>
constexpr bool kCounted = alignof(P) > alignof(std::max_align_t);

struct GlobalScope {
    long live0 = g_aligned_live;
    long total0 = g_aligned_total;
    int obj0 = g_live;
    long allocated() const { return g_aligned_total - total0; }
    long live() const { return g_aligned_live - live0; }
    int objects() const { return g_live - obj0; }
};

// ── Stateful counting allocator (instances own a share of the ledger) ───────
struct Ledger {
    long allocs = 0;
    long frees = 0;
    long bytes_live = 0;
    long instances = 0;
};
static int g_default_alloc_used = 0;
static int g_moved_alloc_used = 0;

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
static void arc_create_and_drop() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto a = Arc<P>::new_(P(id));
        CHECK(Arc<P>::strong_count(a) == 1);
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
        auto b = a.clone();
        CHECK(Arc<P>::strong_count(a) == 2);
        Arc<P> c = b;  // copy constructor == clone
        CHECK(Arc<P>::strong_count(a) == 3);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 1);
        CHECK(s.live() == 0);
    }
}

// Arc dropped first: the value goes at once, the block stays for the Weak.
template <class P>
static void arc_then_weak() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto w = [&] {
            auto a = Arc<P>::new_(P(id));
            return Arc<P>::downgrade(a);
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

// Weak dropped first: the Arc's last drop frees the block.
template <class P>
static void weak_then_arc() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto a = Arc<P>::new_(P(id));
        {
            auto w = Arc<P>::downgrade(a);
            CHECK(Arc<P>::weak_count(a) == 1);
            auto up = w.upgrade();
            CHECK(up.is_some());
            CHECK(Arc<P>::strong_count(a) == 2);
        }
        CHECK(Arc<P>::weak_count(a) == 0);
        CHECK(Arc<P>::strong_count(a) == 1);
        CHECK(g_dropped[id] == 0);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
}

// Weak::new() is the dangling sentinel: no block. Dropping it (or a clone,
// or a default-constructed Weak) must not touch one; upgrading gives None.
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

// Arc::make constructs T inside the block: T need not be movable.
template <std::size_t Align>
struct alignas(Align) Pinned {
    int id;
    int x;
    Pinned(int i, int v) : id(i), x(v) { ++g_live; }
    Pinned(const Pinned&) = delete;
    Pinned(Pinned&&) = delete;
    ~Pinned() {
        --g_live;
        ++g_dropped[id];
    }
};

template <std::size_t Align>
static void make_in_place() {
    constexpr bool counted = Align > alignof(std::max_align_t);
    GlobalScope s;
    int id = fresh_id();
    {
        auto a = Arc<Pinned<Align>>::make(id, 7);
        CHECK(a->x == 7);
        a->x = 8;  // the mutable deref shim
        CHECK((*a).x == 8);
        CHECK(a.get()->x == 8);
        auto w = Arc<Pinned<Align>>::downgrade(a);
        if constexpr (counted) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (counted) {
        CHECK(s.allocated() == 1);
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
        auto r = Arc<P>::try_unwrap(Arc<P>::new_(P(a)));
        CHECK(r.is_ok());
        if constexpr (kCounted<P>) CHECK(s.live() == 0);
        CHECK(g_dropped[a] == 0);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto arc = Arc<P>::new_(P(b));
        auto w = Arc<P>::downgrade(arc);
        auto o = Arc<P>::into_inner(std::move(arc));
        CHECK(o.is_some());
        CHECK(w.upgrade().is_none());
        if constexpr (kCounted<P>) CHECK(s.live() == 1);
    }
    CHECK(g_dropped[b] == 1);
    {
        auto arc = Arc<P>::new_(P(c));
        auto keep = arc.clone();
        auto r = Arc<P>::try_unwrap(std::move(arc));
        CHECK(r.is_err());
        CHECK(Arc<P>::strong_count(keep) == 2);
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
static void raw_strong_counts() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto a = Arc<P>::new_(P(id));
        auto raw = Arc<P>::into_raw(a.clone());
        CHECK(Arc<P>::strong_count(a) == 2);
        Arc<P>::increment_strong_count(raw);
        CHECK(Arc<P>::strong_count(a) == 3);
        Arc<P>::decrement_strong_count(raw);
        Arc<P>::decrement_strong_count(raw);
        CHECK(Arc<P>::strong_count(a) == 1);
        CHECK(g_dropped[id] == 0);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
}

template <class P>
static void make_mut_paths() {
    GlobalScope s;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto arc = Arc<P>::new_(P(a));
        auto other = arc.clone();
        P& m = Arc<P>::make_mut(arc);  // shared: clone-on-write
        CHECK(m.id != a);
        CHECK(other->id == a);
        CHECK(!Arc<P>::ptr_eq(arc, other));
        if constexpr (kCounted<P>) CHECK(s.live() == 2);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto arc = Arc<P>::new_(P(b));
        auto w = Arc<P>::downgrade(arc);
        P& m = Arc<P>::make_mut(arc);  // weakly shared: move into a fresh block
        CHECK(m.id == b);
        CHECK(w.upgrade().is_none());
        CHECK(Arc<P>::weak_count(arc) == 0);
        if constexpr (kCounted<P>) CHECK(s.live() == 2);
    }
    CHECK(g_dropped[b] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) {
        CHECK(s.allocated() == 4);
        CHECK(s.live() == 0);
    }
}

// Clones and drops race across threads; the last drop (on whichever thread)
// destroys the value once and frees the block once.
template <class P>
static void threads_share_and_drop() {
    GlobalScope s;
    int id = fresh_id();
    {
        auto a = Arc<P>::new_(P(id));
        auto w = Arc<P>::downgrade(a);
        std::vector<decltype(rusty::thread::spawn([] { return 0; }))> ts;
        for (int t = 0; t < 4; ++t) {
            ts.push_back(rusty::thread::spawn([c = a.clone(), w2 = w.clone()]() mutable {
                for (int i = 0; i < 2000; ++i) {
                    auto x = c.clone();
                    auto y = w2.upgrade();
                    (void)x;
                    (void)y;
                }
                return 0;
            }));
        }
        for (auto& t : ts) CHECK(std::move(t).join().is_ok());
        CHECK(Arc<P>::strong_count(a) == 1);
        CHECK(Arc<P>::weak_count(a) == 1);
    }
    CHECK(g_dropped[id] == 1);
    CHECK(s.objects() == 0);
    if constexpr (kCounted<P>) CHECK(s.live() == 0);
}

// Assignment takes the right side before it destroys the left: here the
// right side lives inside the node the left side is the last owner of.
// With destroy-then-construct these are heap-use-after-free (ASan build).
struct Node {
    int v;
    std::optional<Arc<Node>> next;
};
static void assignment_reads_the_right_side_first() {
    int obj0 = g_live;
    {
        Arc<Node> a = Arc<Node>::new_(Node{1, Arc<Node>::new_(Node{2, std::nullopt})});
        a = *a->next;  // copy assignment
        CHECK(a->v == 2);
        CHECK(Arc<Node>::strong_count(a) == 1);
    }
    {
        Arc<Node> a = Arc<Node>::new_(Node{1, Arc<Node>::new_(Node{2, std::nullopt})});
        a = std::move(*a->next);  // move assignment
        CHECK(a->v == 2);
        CHECK(Arc<Node>::strong_count(a) == 1);
    }
    {
        Arc<Node> cur = Arc<Node>::new_(Node{1, Arc<Node>::new_(Node{2, Arc<Node>::new_(Node{3, std::nullopt})})});
        int seen = 0;
        while (cur->next.has_value()) {
            cur = *cur->next;  // a list walk that releases each node behind it
            ++seen;
        }
        CHECK(seen == 2);
        CHECK(cur->v == 3);
    }
    {
        auto a = Arc<Node>::new_(Node{1, std::nullopt});
        auto w = Arc<Node>::downgrade(a);
        auto keep = a.clone();
        w = Arc<Node>::downgrade(keep);  // Weak assignment
        Arc<Node>& alias = a;
        a = alias;                       // self copy assignment
        CHECK(Arc<Node>::strong_count(a) == 2);
        CHECK(Arc<Node>::weak_count(a) == 1);
    }
    CHECK(g_live == obj0);
}

// ── Allocator-generic scenarios ─────────────────────────────────────────────
using CArc = Arc<Plain, CountingAlloc>;

static void counting_new_in_clone_downgrade_upgrade() {
    Ledger l;
    int a = fresh_id();
    {
        auto arc = CArc::new_in(Plain(a), CountingAlloc(&l));
        CHECK(l.allocs == 1);
        auto arc2 = arc.clone();
        auto w = CArc::downgrade(arc2);
        auto up = w.upgrade();
        CHECK(up.is_some());
        auto w2 = w.clone();
    }
    CHECK(g_dropped[a] == 1);
    check_ledger_balanced(l, 1);
}

static void counting_weak_outlives_arc() {
    Ledger l;
    int a = fresh_id();
    {
        auto w = [&] {
            auto arc = CArc::new_in(Plain(a), CountingAlloc(&l));
            return CArc::downgrade(arc);
        }();
        CHECK(g_dropped[a] == 1);
        CHECK(l.frees == 0);
        auto w2 = w.clone();
    }
    check_ledger_balanced(l, 1);
}

static void counting_try_unwrap_and_into_inner() {
    Ledger l;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto r = CArc::try_unwrap(CArc::new_in(Plain(a), CountingAlloc(&l)));
        CHECK(r.is_ok());
        CHECK(l.frees == 1);
        auto o = CArc::into_inner(CArc::new_in(Plain(b), CountingAlloc(&l)));
        CHECK(o.is_some());
        CHECK(l.frees == 2);
    }
    CHECK(g_dropped[a] == 1);
    CHECK(g_dropped[b] == 1);
    check_ledger_balanced(l, 2);
}

static void counting_make_mut() {
    Ledger l;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto arc = CArc::new_in(Plain(a), CountingAlloc(&l));
        auto other = arc.clone();
        CArc::make_mut(arc);
        CHECK(l.allocs == 2);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto arc = CArc::new_in(Plain(b), CountingAlloc(&l));
        auto w = CArc::downgrade(arc);
        CHECK(l.instances == 2);
        CArc::make_mut(arc);
        CHECK(w.upgrade().is_none());
        CHECK(l.allocs == 4);
        CHECK(l.instances == 2);  // the fresh Arc's and the Weak's
    }
    CHECK(g_dropped[b] == 1);
    check_ledger_balanced(l, 4);
}

// UniqueArc (strong 0, weak 1 while unique): dropping it frees the block
// through its own allocator unless a Weak still holds it; into_arc hands the
// block to an Arc.
static void counting_unique_arc() {
    using CUnique = UniqueArc<Plain, CountingAlloc>;
    Ledger l;
    int a = fresh_id();
    int b = fresh_id();
    int c = fresh_id();
    {
        auto u = CUnique::new_in(Plain(a), CountingAlloc(&l));
        CHECK(l.allocs == 1);
        CHECK(CUnique::weak_count(u) == 0);
    }
    CHECK(g_dropped[a] == 1);
    CHECK(l.frees == 1);
    {
        auto w = [&] {
            auto u = CUnique::new_in(Plain(b), CountingAlloc(&l));
            auto weak = CUnique::downgrade(u);
            CHECK(weak.upgrade().is_none());  // strong is 0 while unique
            return weak;
        }();
        CHECK(g_dropped[b] == 1);
        CHECK(l.frees == 1);                  // the Weak keeps the block
    }
    CHECK(l.frees == 2);
    {
        auto u = CUnique::new_in(Plain(c), CountingAlloc(&l));
        auto w = CUnique::downgrade(u);
        auto arc = CUnique::into_arc(std::move(u));
        CHECK(CArc::strong_count(arc) == 1);
        CHECK(w.upgrade().is_some());
    }
    CHECK(g_dropped[c] == 1);
    check_ledger_balanced(l, 3);
}

static void move_only_allocator() {
    using MArc = Arc<Plain, MoveOnlyAlloc>;
    Ledger l;
    int a = fresh_id();
    int b = fresh_id();
    {
        auto arc = MArc::new_in(Plain(a), MoveOnlyAlloc(&l));
        CHECK(MArc::strong_count(arc) == 1);
        CHECK(l.allocs == 1);
    }
    CHECK(g_dropped[a] == 1);
    {
        auto r = MArc::try_unwrap(MArc::new_in(Plain(b), MoveOnlyAlloc(&l)));
        CHECK(r.is_ok());
    }
    CHECK(g_dropped[b] == 1);
    CHECK(l.allocs == 2);
    CHECK(l.frees == 2);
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
    run("Arc create + clone + drop", arc_create_and_drop<P>);
    run("Arc dropped before its Weak", arc_then_weak<P>);
    run("Weak dropped before its Arc (upgrade)", weak_then_arc<P>);
    run("Weak::new / default Weak touch no block", weak_new_is_untouched<P>);
    run("try_unwrap / into_inner", try_unwrap_and_into_inner<P>);
    run("increment_strong_count / decrement_strong_count", raw_strong_counts<P>);
    run("make_mut: shared and weakly shared", make_mut_paths<P>);
    run("threads clone, upgrade and drop", threads_share_and_drop<P>);
}

int main() {
    std::printf("arc_port allocation accounting:\n");
    run_global<Big>("over-aligned (counted)");
    run_global<Plain>("default-aligned (LeakSanitizer)");
    run("Arc::make in place (over-aligned)", make_in_place<64>);
    run("Arc::make in place (default-aligned)", make_in_place<8>);
    run("assignment reads the right side first", assignment_reads_the_right_side_first);
    std::printf(" counting allocator:\n");
    run("new_in + clone + downgrade + upgrade", counting_new_in_clone_downgrade_upgrade);
    run("Weak outlives Arc", counting_weak_outlives_arc);
    run("try_unwrap / into_inner", counting_try_unwrap_and_into_inner);
    run("make_mut", counting_make_mut);
    run("UniqueArc::new_in, downgrade, into_arc", counting_unique_arc);
    run("move-only allocator: new_in, drop, try_unwrap", move_only_allocator);
    CHECK(g_default_alloc_used == 0);
    CHECK(g_moved_alloc_used == 0);
    CHECK(g_live == 0);
    if (g_failures != 0) {
        std::printf("arc_port allocation accounting: %d check(s) FAILED\n", g_failures);
        return 1;
    }
    std::printf("arc_port allocation accounting: all checks passed\n");
    return 0;
}
