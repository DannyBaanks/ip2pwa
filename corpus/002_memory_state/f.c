// IP2PWA-002 — Memory and state (image relocation)
//
// Difference from 001: this function reaches outside itself. It reads a global
// table, dereferences a pointer initialised by the linker (which requires an
// absolute rebase), and mutates a global counter.
//
// If the image is not relocated, `label` still holds 0x10000xxxx and the
// dereference lands outside the wasm linear memory. That failure is the point:
// the gate must fail without relocation and pass with it.
//
// Built with:
//   clang -target arm64-apple-ios17.0 -O2 -c f.c
//   ld64.lld -arch arm64 -platform_version ios 17.0 17.0 -e _entry -o f.macho f.o

typedef long long i64;

static const char *const names[2] = {"ip2pwa", "macho"};
static const i64 table[4] = {11, 22, 33, 44};
static i64 counter = 0;

__attribute__((noinline)) i64 ip2pwa_state(i64 a) {
    counter += 1;
    i64 v = table[a & 3];
    // The index is runtime-dependent, so the pointer must be loaded from the
    // image. That load is what makes relocation observable.
    const char *p = names[a & 1];
    return v * counter + (unsigned char)p[0] + ((unsigned char)p[1] << 8);
}

i64 entry(void) {
    return ip2pwa_state(2);
}
