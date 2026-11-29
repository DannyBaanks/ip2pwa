// IP2PWA-001 — Pure Arithmetic
//
// Contract: no external references at all. No libc, no Darwin, no ObjC.
// Everything the function needs must be computable from its arguments.
// This is the smallest artifact that can prove binary-derived execution
// without any shim layer: if it runs, the translation is real.
//
// Built for arm64-apple-ios with:
//   clang -target arm64-apple-ios17.0 -O2 -c f.c
//   ld64.lld -arch arm64 -platform_version ios 17.0 17.0 -e _entry -o f.macho f.o

typedef long long i64;
typedef unsigned long long u64;

// Deterministic pseudo-random mix: mul, add, shift, xor, branch, negate,
// unsigned compare, rotate, and a 64-bit unsigned modulo (udiv on ARM64).
__attribute__((noinline)) i64 ip2pwa_calc(i64 a, i64 b, i64 c) {
    i64 acc = a * 3 + b;
    for (int i = 0; i < 4; i++) {
        acc = (acc << 2) ^ (acc >> 3);
        acc += c * (i64)(i + 1);
    }
    if (acc < 0) acc = -acc;
    u64 u = (u64)acc;
    u = (u >> 7) | (u << 57);
    if (u > 0x123456789ULL) u ^= 0xdeadbeefULL;
    else u += 0x1000ULL;
    return (i64)(u % 1000003ULL);
}

// Fixed entry point for the linked executable. Not used by the translator;
// it exists so the artifact is a real MH_EXECUTE with LC_MAIN and platform IOS.
i64 entry(void) {
    return ip2pwa_calc(7, 11, 13);
}
