// IP2PWA-005 — Indirect calls (bl_r -> call_indirect)
//
// The three operations are reachable ONLY through a function pointer table:
// nothing calls them by name. Their addresses live in __DATA_CONST as chained
// fixups, so the translator has to take them as roots from the relocation
// data, not from any `bl`.
typedef long long i64;
typedef i64 (*op_fn)(i64, i64);

__attribute__((noinline)) static i64 op_add(i64 x, i64 y) { return x + y; }
__attribute__((noinline)) static i64 op_mul(i64 x, i64 y) { return x * y; }
__attribute__((noinline)) static i64 op_xor(i64 x, i64 y) { return x ^ y; }

static const op_fn ops[3] = {op_add, op_mul, op_xor};

__attribute__((noinline)) i64 ip2pwa_indirect(i64 x, i64 sel) {
    i64 k = sel % 3;
    if (k < 0) k += 3;
    return ops[k](x, 5) + ops[k](x, 3);
}

i64 entry(void) { return ip2pwa_indirect(7, 1); }
