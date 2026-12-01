// Referencia nativa (oraculo independiente): mismo contrato que el stub,
// compilada para el host. En x86_64 un agregado de 16 bytes vuelve en RAX:RDX,
// el mismo par de registros que x0:x1 en AArch64.
#include <stdio.h>
#include <stdlib.h>

typedef long long i64;
typedef struct { i64 a; i64 b; } pair;

pair ip2pwa_pair(i64 x) { pair p = { x, 2 * x + 1 }; return p; }
// Solo existe para que el enlace nativo cierre: la referencia NO llama a
// ip2pwa_undeclared_use. El fixture traducido si lo llama, y debe fallar.
pair ip2pwa_undeclared(i64 x) { pair p = { x, x }; return p; }

extern i64 ip2pwa_pair_use(i64 x);
extern i64 ip2pwa_pair_local(i64 x);
extern pair ip2pwa_pair_pass(i64 x);
extern pair ip2pwa_local_pass(i64 x);

int main(int argc, char **argv) {
    i64 x = argc > 1 ? atoll(argv[1]) : 7;
    pair e = ip2pwa_pair_pass(x);
    pair l = ip2pwa_local_pass(x);
    printf("%lld %lld %lld %lld %lld %lld\n",
           ip2pwa_pair_use(x), ip2pwa_pair_local(x),
           e.a, e.b, l.a, l.b);
    return 0;
}
