// IP2PWA-008 — imagen B: llama a un simbolo que vive en otra imagen.
typedef long long i64;
extern i64 fixture_callee(i64 x);
__attribute__((noinline)) i64 fixture_caller(i64 x) { return fixture_callee(x) + 1; }
