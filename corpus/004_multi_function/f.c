// IP2PWA-004 — Multi-function (call closure)
//
// Differences from 001/002: this module is not one function. `ip2pwa_chain`
// calls `fold`, `fold` calls `mix` and itself. If the translator only handled
// leaves, this file would be unreachable — which is the point.
//
// `fold` is deliberately NOT tail-recursive: the result of the recursive call
// is used by `mix` afterwards, so the compiler cannot turn it into a loop and
// the ARM64 really contains a `bl` back into itself.
typedef long long i64;

__attribute__((noinline)) static i64 mix(i64 x, i64 k) {
    return (x * 3) ^ (x >> 5) ^ k;
}

__attribute__((noinline)) static i64 fold(i64 acc, i64 n) {
    if (n <= 0) return acc;
    return mix(fold(acc, n - 1), n);
}

__attribute__((noinline)) i64 ip2pwa_chain(i64 a, i64 b) {
    i64 depth = a & 7;
    return fold(a + b, depth) + mix(b, 11);
}

i64 entry(void) {
    return ip2pwa_chain(5, 9);
}
