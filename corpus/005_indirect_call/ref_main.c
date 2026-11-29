#include <stdio.h>
#include <stdlib.h>
typedef long long i64;
extern i64 ip2pwa_indirect(i64 x, i64 sel);
int main(int argc, char **argv) {
    i64 x = argc > 1 ? atoll(argv[1]) : 7;
    i64 sel = argc > 2 ? atoll(argv[2]) : 1;
    printf("%lld\n", ip2pwa_indirect(x, sel));
    return 0;
}
