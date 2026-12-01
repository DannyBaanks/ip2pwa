// IP2PWA-007 — retorno de dos registros (AAPCS64: agregado de 16 bytes en x0/x1)
//
// Contrato: `ip2pwa_pair` NO se define aqui. El traductor debe satisfacerla con
// el contrato declarado en contracts.zig (x0 = x, x1 = 2*x + 1). Si no la
// declara, la ejecucion debe fallar: no se inventan valores.
//
// `local_pair` prueba el mismo retorno pero guest -> guest, sin stub externo.

typedef long long i64;
typedef struct { i64 a; i64 b; } pair;

extern pair ip2pwa_pair(i64 x);        // externo declarado

__attribute__((noinline)) pair local_pair(i64 x) { return (pair){ x + 1, x * 5 - 2 }; }

__attribute__((noinline)) i64 ip2pwa_pair_use(i64 x) {
    pair p = ip2pwa_pair(x);
    return p.a * 3 + p.b;
}

__attribute__((noinline)) pair ip2pwa_pair_pass(i64 x) {
    pair p = ip2pwa_pair(x);
    // Barrera: impide que el compilador lo convierta en un tail-call al stub,
    // que no tendria cuerpo propio que traducir. No ejecuta nada.
    __asm__ volatile("" : "+r"(p.a), "+r"(p.b));
    return p;                          // devuelve los DOS registros
}

__attribute__((noinline)) i64 ip2pwa_pair_local(i64 x) {
    pair p = local_pair(x);
    return p.a * 3 + p.b;
}

__attribute__((noinline)) pair ip2pwa_local_pass(i64 x) {
    pair p = local_pair(x);
    __asm__ volatile("" : "+r"(p.a), "+r"(p.b));
    return p;
}

extern pair ip2pwa_undeclared(i64 x);  // externo SIN contrato
__attribute__((noinline)) i64 ip2pwa_undeclared_use(i64 x) {
    pair p = ip2pwa_undeclared(x);
    return p.a + p.b;
}

i64 entry(void) { return ip2pwa_pair_use(7); }
