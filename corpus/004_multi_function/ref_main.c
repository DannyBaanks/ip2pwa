#include <stdio.h>
#include <stdlib.h>

typedef long long i64;

extern i64 ip2pwa_chain(i64 a, i64 b);

int main(int argc, char **argv) {
    i64 a = argc > 1 ? atoll(argv[1]) : 7;
    i64 b = argc > 2 ? atoll(argv[2]) : 11;
    (void)argv;
    printf("%lld\n", ip2pwa_chain(a, b));
    return 0;
}
