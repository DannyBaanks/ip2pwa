// Native reference for IP2PWA-001. Compiled and run on the host: this is the
// ground truth the translated WASM is compared against.
//
// Arguments: ref a b c   (defaults 7 11 13). Using argv keeps the gate able to
// sweep many inputs instead of hardcoding one "expected" number.
#include <stdio.h>
#include <stdlib.h>

typedef long long i64;

extern i64 ip2pwa_calc(i64 a, i64 b, i64 c);

int main(int argc, char **argv) {
    i64 a = argc > 1 ? atoll(argv[1]) : 7;
    i64 b = argc > 2 ? atoll(argv[2]) : 11;
    i64 c = argc > 3 ? atoll(argv[3]) : 13;
    printf("%lld\n", ip2pwa_calc(a, b, c));
    return 0;
}
