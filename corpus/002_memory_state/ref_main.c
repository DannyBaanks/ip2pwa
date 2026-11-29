#include <stdio.h>
#include <stdlib.h>

typedef long long i64;

extern i64 ip2pwa_state(i64 a);

int main(int argc, char **argv) {
    i64 a = argc > 1 ? atoll(argv[1]) : 2;
    printf("%lld\n", ip2pwa_state(a));
    return 0;
}
