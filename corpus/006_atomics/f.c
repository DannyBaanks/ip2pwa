// IP2PWA-006 — Atomics
//
// Builtins instead of <stdatomic.h>: the iOS cross-compile has no SDK headers
// in this setup, and the corpus must stay hermetic. Same lowering.
//
// Single-threaded execution: LL/SC always succeeds, so STXR reports success.
typedef long long i64;

static volatile i64 counter = 0;
static volatile int flag = 0;

__attribute__((noinline)) i64 ip2pwa_atomic(i64 a) {
    __atomic_fetch_add(&counter, a, __ATOMIC_SEQ_CST);
    i64 old = __atomic_exchange_n(&counter, a + 1, __ATOMIC_ACQ_REL);
    int expected = 0;
    __atomic_compare_exchange_n(&flag, &expected, 1, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    return __atomic_load_n(&counter, __ATOMIC_ACQUIRE) + old + expected;
}

long long entry(void) { return ip2pwa_atomic(5); }
