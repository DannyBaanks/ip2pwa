//! GENERADO por tools/gen_isa_cases.py — no editar a mano.
//!
//! Tests por encoding del front end ARM64. Los words salen del ensamblador
//! de Zig; el x0 esperado está escrito a mano según la semántica ARMv8.
//! Es el tercer oráculo: el intérprete se contrasta aquí (`zig build test`)
//! y el emisor wasm con `zig build isa` + `node tools/run_isa.mjs`.
const std = @import("std");
const a64 = @import("a64.zig");
const image = @import("image.zig");

pub const stack_top: u64 = 0x30000;
pub const data_base: u64 = 0x2000;
pub const regfile_base: u64 = 0x20000;
pub const code_base: u64 = 0x1000;

pub const Case = struct { name: []const u8, asm_text: []const u8, words: []const u32, args: [3]u64, expect: u64 };
pub const Reject = struct { name: []const u8, asm_text: []const u8, word: u32 };

pub const cases = [_]Case{
    .{ .name = "add_ext_sxtw", .asm_text = "add x0, x1, w2, sxtw", .words = &.{ 0x8b22c020 }, .args = .{ 0x0, 0x64, 0xffffffff }, .expect = 0x63 },
    .{ .name = "add_ext_uxtw", .asm_text = "add x0, x1, w2, uxtw", .words = &.{ 0x8b224020 }, .args = .{ 0x0, 0x64, 0x1ffffffff }, .expect = 0x100000063 },
    .{ .name = "add_ext_uxtx", .asm_text = "add x0, x1, x2, uxtx", .words = &.{ 0x8b226020 }, .args = .{ 0x0, 0x1, 0x1ff }, .expect = 0x200 },
    .{ .name = "add_ext_sxtb", .asm_text = "add x0, x1, w2, sxtb", .words = &.{ 0x8b228020 }, .args = .{ 0x0, 0x64, 0x80 }, .expect = 0xffffffffffffffe4 },
    .{ .name = "add_ext_sxth_lsl2", .asm_text = "add x0, x1, w2, sxth #2", .words = &.{ 0x8b22a820 }, .args = .{ 0x0, 0x0, 0x8000 }, .expect = 0xfffffffffffe0000 },
    .{ .name = "add_ext_uxtb", .asm_text = "add x0, x1, w2, uxtb", .words = &.{ 0x8b220020 }, .args = .{ 0x0, 0x1, 0x1ff }, .expect = 0x100 },
    .{ .name = "add_ext_uxth", .asm_text = "add x0, x1, w2, uxth", .words = &.{ 0x8b222020 }, .args = .{ 0x0, 0x1, 0x1ffff }, .expect = 0x10000 },
    .{ .name = "add_ext_sxtx", .asm_text = "add x0, x1, x2, sxtx #1", .words = &.{ 0x8b22e420 }, .args = .{ 0x0, 0xa, 0xfffffffffffffffd }, .expect = 0x4 },
    .{ .name = "sub_ext_sxtw_lsl3", .asm_text = "sub x0, x1, w2, sxtw #3", .words = &.{ 0xcb22cc20 }, .args = .{ 0x0, 0x0, 0xffffffff }, .expect = 0x8 },
    .{ .name = "add_w_ext_sxtb", .asm_text = "add w0, w1, w2, sxtb", .words = &.{ 0x0b228020 }, .args = .{ 0x0, 0x1, 0xff }, .expect = 0x0 },
    .{ .name = "add_ext_sp_src", .asm_text = "add x0, sp, x1", .words = &.{ 0x8b2163e0 }, .args = .{ 0x0, 0x5, 0x0 }, .expect = 0x30005 },
    .{ .name = "sub_ext_sp_dst", .asm_text = "sub sp, sp, x2; mov x0, sp", .words = &.{ 0xcb2263ff, 0x910003e0 }, .args = .{ 0x0, 0x0, 0x10 }, .expect = 0x2fff0 },
    .{ .name = "add_ext_sp_uxtw4", .asm_text = "add x0, sp, w1, uxtw #4", .words = &.{ 0x8b2153e0 }, .args = .{ 0x0, 0x100000002, 0x0 }, .expect = 0x30020 },
    .{ .name = "cmp_ext_sp", .asm_text = "cmp sp, x1; cset x0, eq", .words = &.{ 0xeb2163ff, 0x9a9f17e0 }, .args = .{ 0x0, 0x30000, 0x0 }, .expect = 0x1 },
    .{ .name = "adds_ext_xzr_dst", .asm_text = "mov x0, #7; cmn x1, w2, sxtw", .words = &.{ 0xd28000e0, 0xab22c03f }, .args = .{ 0x0, 0x1, 0xffffffff }, .expect = 0x7 },
    .{ .name = "bic", .asm_text = "bic x0, x1, x2", .words = &.{ 0x8a220020 }, .args = .{ 0x0, 0xff, 0xf }, .expect = 0xf0 },
    .{ .name = "mvn", .asm_text = "mvn x0, x1", .words = &.{ 0xaa2103e0 }, .args = .{ 0x0, 0x0, 0x0 }, .expect = 0xffffffffffffffff },
    .{ .name = "mvn_w", .asm_text = "mvn w0, w1", .words = &.{ 0x2a2103e0 }, .args = .{ 0x0, 0x0, 0x0 }, .expect = 0xffffffff },
    .{ .name = "orn_w", .asm_text = "orn w0, w1, w2", .words = &.{ 0x2a220020 }, .args = .{ 0x0, 0xf, 0xffff0000 }, .expect = 0xffff },
    .{ .name = "eon", .asm_text = "eon x0, x1, x2", .words = &.{ 0xca220020 }, .args = .{ 0x0, 0xff, 0xf }, .expect = 0xffffffffffffff0f },
    .{ .name = "bic_lsl", .asm_text = "bic x0, x1, x2, lsl #4", .words = &.{ 0x8a221020 }, .args = .{ 0x0, 0xffff, 0xf }, .expect = 0xff0f },
    .{ .name = "bics_z", .asm_text = "bics x0, x1, x2; cset x0, eq", .words = &.{ 0xea220020, 0x9a9f17e0 }, .args = .{ 0x0, 0xf0, 0xf0 }, .expect = 0x1 },
    .{ .name = "bics_val", .asm_text = "bics x0, x1, x2", .words = &.{ 0xea220020 }, .args = .{ 0x0, 0xf3, 0xf0 }, .expect = 0x3 },
    .{ .name = "ldr_w_sxtw2", .asm_text = "ldr w0, [x1, w2, sxtw #2]", .words = &.{ 0xb862d820 }, .args = .{ 0x0, 0x2040, 0xffffffff }, .expect = 0x3f3e3d3c },
    .{ .name = "ldr_x_uxtw3", .asm_text = "ldr x0, [x1, w2, uxtw #3]", .words = &.{ 0xf8625820 }, .args = .{ 0x0, 0x2000, 0x100000002 }, .expect = 0x1716151413121110 },
    .{ .name = "ldr_x_sxtx", .asm_text = "ldr x0, [x1, x2, sxtx]", .words = &.{ 0xf862e820 }, .args = .{ 0x0, 0x2020, 0xfffffffffffffff8 }, .expect = 0x1f1e1d1c1b1a1918 },
    .{ .name = "ldr_x_lsl3", .asm_text = "ldr x0, [x1, x2, lsl #3]", .words = &.{ 0xf8627820 }, .args = .{ 0x0, 0x2000, 0x3 }, .expect = 0x1f1e1d1c1b1a1918 },
    .{ .name = "ldrb_sxtw", .asm_text = "ldrb w0, [x1, w2, sxtw]", .words = &.{ 0x3862c820 }, .args = .{ 0x0, 0x2010, 0xffffffff }, .expect = 0xf },
    .{ .name = "ldrsw_sxtw2", .asm_text = "ldrsw x0, [x1, w2, sxtw #2]", .words = &.{ 0xb8a2d820 }, .args = .{ 0x0, 0x2084, 0xffffffff }, .expect = 0xffffffff83828180 },
    .{ .name = "str_w_sxtw2", .asm_text = "str w2, [x1, w0, sxtw #2]; ldr x0, [x1, #-4]", .words = &.{ 0xb820d822, 0xf85fc020 }, .args = .{ 0xffffffff, 0x2044, 0xdeadbeef }, .expect = 0x47464544deadbeef },
    .{ .name = "ldxr_w", .asm_text = "ldxr w0, [x1]", .words = &.{ 0x885f7c20 }, .args = .{ 0x0, 0x2004, 0x0 }, .expect = 0x7060504 },
    .{ .name = "ldxr_x", .asm_text = "ldxr x0, [x1]", .words = &.{ 0xc85f7c20 }, .args = .{ 0x0, 0x2008, 0x0 }, .expect = 0xf0e0d0c0b0a0908 },
    .{ .name = "ldxrb", .asm_text = "ldxrb w0, [x1]", .words = &.{ 0x085f7c20 }, .args = .{ 0x0, 0x2080, 0x0 }, .expect = 0x80 },
    .{ .name = "ldaxrh", .asm_text = "ldaxrh w0, [x1]", .words = &.{ 0x485ffc20 }, .args = .{ 0x0, 0x2082, 0x0 }, .expect = 0x8382 },
    .{ .name = "ldaxr_x", .asm_text = "ldaxr x0, [x1]", .words = &.{ 0xc85ffc20 }, .args = .{ 0x0, 0x2008, 0x0 }, .expect = 0xf0e0d0c0b0a0908 },
    .{ .name = "ldar_w", .asm_text = "ldar w0, [x1]", .words = &.{ 0x88dffc20 }, .args = .{ 0x0, 0x2004, 0x0 }, .expect = 0x7060504 },
    .{ .name = "ldarb", .asm_text = "ldarb w0, [x1]", .words = &.{ 0x08dffc20 }, .args = .{ 0x0, 0x2081, 0x0 }, .expect = 0x81 },
    .{ .name = "ldarh", .asm_text = "ldarh w0, [x1]", .words = &.{ 0x48dffc20 }, .args = .{ 0x0, 0x2082, 0x0 }, .expect = 0x8382 },
    .{ .name = "stxrb", .asm_text = "stxrb w3, w2, [x1]; ldr x0, [x1]", .words = &.{ 0x08037c22, 0xf9400020 }, .args = .{ 0x0, 0x2090, 0x1ab }, .expect = 0x97969594939291ab },
    .{ .name = "stxr_w", .asm_text = "stxr w3, w2, [x1]; ldr x0, [x1]", .words = &.{ 0x88037c22, 0xf9400020 }, .args = .{ 0x0, 0x2090, 0x1deadbeef }, .expect = 0x97969594deadbeef },
    .{ .name = "stlxrh", .asm_text = "stlxrh w3, w2, [x1]; ldr x0, [x1]", .words = &.{ 0x4803fc22, 0xf9400020 }, .args = .{ 0x0, 0x2090, 0xbeef }, .expect = 0x979695949392beef },
    .{ .name = "stlrb", .asm_text = "stlrb w2, [x1]; ldr x0, [x1]", .words = &.{ 0x089ffc22, 0xf9400020 }, .args = .{ 0x0, 0x2090, 0xcd }, .expect = 0x97969594939291cd },
    .{ .name = "stlr_w", .asm_text = "stlr w2, [x1]; ldr x0, [x1]", .words = &.{ 0x889ffc22, 0xf9400020 }, .args = .{ 0x0, 0x2090, 0x1cafef00d }, .expect = 0x97969594cafef00d },
    .{ .name = "stxr_status", .asm_text = "stxr w0, x2, [x1]", .words = &.{ 0xc8007c22 }, .args = .{ 0x5, 0x2090, 0x1 }, .expect = 0x0 },
    .{ .name = "extr_rn_ne_rm", .asm_text = "extr x0, x1, x2, #63", .words = &.{ 0x93c2fc20 }, .args = .{ 0x0, 0x1, 0x8000000000000000 }, .expect = 0x3 },
    .{ .name = "extr_ror", .asm_text = "ror x0, x1, #8", .words = &.{ 0x93c12020 }, .args = .{ 0x0, 0x102030405060708, 0x0 }, .expect = 0x801020304050607 },
    .{ .name = "extr_w", .asm_text = "extr w0, w1, w2, #4", .words = &.{ 0x13821020 }, .args = .{ 0x0, 0x1, 0x80000000 }, .expect = 0x18000000 },
    .{ .name = "extr_lsb0", .asm_text = "extr x0, x1, x2, #0", .words = &.{ 0x93c20020 }, .args = .{ 0x0, 0x1, 0x2 }, .expect = 0x2 },
    .{ .name = "prfm_imm", .asm_text = "prfm pldl1keep, [x1]", .words = &.{ 0xf9800020 }, .args = .{ 0x2a, 0x2000, 0x0 }, .expect = 0x2a },
    .{ .name = "prfm_reg", .asm_text = "prfm pldl1keep, [x1, x2]", .words = &.{ 0xf8a26820 }, .args = .{ 0x2a, 0x2000, 0x8 }, .expect = 0x2a },
    .{ .name = "prfum", .asm_text = "prfum pldl1keep, [x1, #1]", .words = &.{ 0xf8801020 }, .args = .{ 0x2a, 0x2000, 0x0 }, .expect = 0x2a },
    .{ .name = "csneg_false", .asm_text = "cmp x0, #1; csneg x0, x1, x2, eq", .words = &.{ 0xf100041f, 0xda820420 }, .args = .{ 0x0, 0x5, 0x7 }, .expect = 0xfffffffffffffff9 },
    .{ .name = "csneg_true", .asm_text = "cmp x0, #1; csneg x0, x1, x2, eq", .words = &.{ 0xf100041f, 0xda820420 }, .args = .{ 0x1, 0x5, 0x7 }, .expect = 0x5 },
    .{ .name = "csneg_w_false", .asm_text = "cmp x0, #1; csneg w0, w1, w2, eq", .words = &.{ 0xf100041f, 0x5a820420 }, .args = .{ 0x0, 0x5, 0x7 }, .expect = 0xfffffff9 },
    .{ .name = "csinc_false", .asm_text = "cmp x0, #1; csinc x0, x1, x2, eq", .words = &.{ 0xf100041f, 0x9a820420 }, .args = .{ 0x0, 0x5, 0x7 }, .expect = 0x8 },
    .{ .name = "csinv_false", .asm_text = "cmp x0, #1; csinv x0, x1, x2, eq", .words = &.{ 0xf100041f, 0xda820020 }, .args = .{ 0x0, 0x5, 0x7 }, .expect = 0xfffffffffffffff8 },
    .{ .name = "cneg", .asm_text = "cmp x0, #0; cneg x0, x1, eq", .words = &.{ 0xf100001f, 0xda811420 }, .args = .{ 0x0, 0x9, 0x0 }, .expect = 0xfffffffffffffff7 },
    .{ .name = "udiv_w", .asm_text = "udiv w0, w1, w2", .words = &.{ 0x1ac20820 }, .args = .{ 0x0, 0x64, 0x7 }, .expect = 0xe },
    .{ .name = "sdiv_w", .asm_text = "sdiv w0, w1, w2", .words = &.{ 0x1ac20c20 }, .args = .{ 0x0, 0xffffff9c, 0x7 }, .expect = 0xfffffff2 },
    .{ .name = "sdiv_x_min_m1", .asm_text = "sdiv x0, x1, x2", .words = &.{ 0x9ac20c20 }, .args = .{ 0x0, 0x8000000000000000, 0xffffffffffffffff }, .expect = 0x8000000000000000 },
    .{ .name = "sdiv_w_min_m1", .asm_text = "sdiv w0, w1, w2", .words = &.{ 0x1ac20c20 }, .args = .{ 0x0, 0x80000000, 0xffffffff }, .expect = 0x80000000 },
    .{ .name = "udiv_x_zero", .asm_text = "udiv x0, x1, x2", .words = &.{ 0x9ac20820 }, .args = .{ 0x0, 0x7b, 0x0 }, .expect = 0x0 },
    .{ .name = "sdiv_w_zero", .asm_text = "sdiv w0, w1, w2", .words = &.{ 0x1ac20c20 }, .args = .{ 0x0, 0x7b, 0x0 }, .expect = 0x0 },
    .{ .name = "sdiv_x", .asm_text = "sdiv x0, x1, x2", .words = &.{ 0x9ac20c20 }, .args = .{ 0x0, 0xffffffffffffff9c, 0x7 }, .expect = 0xfffffffffffffff2 },
    .{ .name = "smulh_small_neg", .asm_text = "smulh x0, x1, x2", .words = &.{ 0x9b427c20 }, .args = .{ 0x0, 0xfffffffffffffffd, 0x5 }, .expect = 0xffffffffffffffff },
    .{ .name = "smulh_max", .asm_text = "smulh x0, x1, x2", .words = &.{ 0x9b427c20 }, .args = .{ 0x0, 0x7fffffffffffffff, 0x7fffffffffffffff }, .expect = 0x3fffffffffffffff },
    .{ .name = "smulh_min_min", .asm_text = "smulh x0, x1, x2", .words = &.{ 0x9b427c20 }, .args = .{ 0x0, 0x8000000000000000, 0x8000000000000000 }, .expect = 0x4000000000000000 },
    .{ .name = "smulh_min_m1", .asm_text = "smulh x0, x1, x2", .words = &.{ 0x9b427c20 }, .args = .{ 0x0, 0x8000000000000000, 0xffffffffffffffff }, .expect = 0x0 },
    .{ .name = "smulh_m1_m1", .asm_text = "smulh x0, x1, x2", .words = &.{ 0x9b427c20 }, .args = .{ 0x0, 0xffffffffffffffff, 0xffffffffffffffff }, .expect = 0x0 },
    .{ .name = "smulh_mixed", .asm_text = "smulh x0, x1, x2", .words = &.{ 0x9b427c20 }, .args = .{ 0x0, 0x123456789abcdef0, 0xf0123456789abcdf }, .expect = 0xfede05ff528828bd },
    .{ .name = "umulh_max", .asm_text = "umulh x0, x1, x2", .words = &.{ 0x9bc27c20 }, .args = .{ 0x0, 0xffffffffffffffff, 0xffffffffffffffff }, .expect = 0xfffffffffffffffe },
    .{ .name = "umulh_mixed", .asm_text = "umulh x0, x1, x2", .words = &.{ 0x9bc27c20 }, .args = .{ 0x0, 0x123456789abcdef0, 0xfedcba9876543210 }, .expect = 0x121fa00ad77d7422 },
    .{ .name = "and_imm_sp", .asm_text = "and sp, x1, #0xfffffffffffffff0; mov x0, sp", .words = &.{ 0x927cec3f, 0x910003e0 }, .args = .{ 0x0, 0x2ffff, 0x0 }, .expect = 0x2fff0 },
    .{ .name = "orr_imm_sp", .asm_text = "orr sp, x1, #0x10; mov x0, sp", .words = &.{ 0xb27c003f, 0x910003e0 }, .args = .{ 0x0, 0x2ffe0, 0x0 }, .expect = 0x2fff0 },
    .{ .name = "ubfm_identity64", .asm_text = "ubfm x0, x1, #0, #63", .words = &.{ 0xd340fc20 }, .args = .{ 0x0, 0x100000001, 0x0 }, .expect = 0x100000001 },
    .{ .name = "add_shift", .asm_text = "add x0, x1, x2, lsl #3", .words = &.{ 0x8b020c20 }, .args = .{ 0x0, 0x1, 0x2 }, .expect = 0x11 },
    .{ .name = "sub_w_wrap", .asm_text = "sub w0, w1, w2", .words = &.{ 0x4b020020 }, .args = .{ 0x0, 0x0, 0x1 }, .expect = 0xffffffff },
    .{ .name = "madd_w", .asm_text = "madd w0, w1, w2, w0", .words = &.{ 0x1b020020 }, .args = .{ 0x1, 0x10000, 0x10000 }, .expect = 0x1 },
    .{ .name = "msub", .asm_text = "msub x0, x1, x2, x0", .words = &.{ 0x9b028020 }, .args = .{ 0x64, 0x7, 0x9 }, .expect = 0x25 },
    .{ .name = "ubfx", .asm_text = "ubfx x0, x1, #8, #8", .words = &.{ 0xd3483c20 }, .args = .{ 0x0, 0xabcd, 0x0 }, .expect = 0xab },
    .{ .name = "sbfx", .asm_text = "sbfx x0, x1, #4, #4", .words = &.{ 0x93441c20 }, .args = .{ 0x0, 0x80, 0x0 }, .expect = 0xfffffffffffffff8 },
    .{ .name = "asr", .asm_text = "asr x0, x1, #4", .words = &.{ 0x9344fc20 }, .args = .{ 0x0, 0xffffffffffffff00, 0x0 }, .expect = 0xfffffffffffffff0 },
    .{ .name = "ldp_w_signed", .asm_text = "ldp w0, w3, [x1]; add x0, x0, x3", .words = &.{ 0x29400c20, 0x8b030000 }, .args = .{ 0x0, 0x2000, 0x0 }, .expect = 0xa080604 },
    .{ .name = "ldrsb_x", .asm_text = "ldrsb x0, [x1]", .words = &.{ 0x39800020 }, .args = .{ 0x0, 0x2090, 0x0 }, .expect = 0xffffffffffffff90 },
    .{ .name = "ldrsh_w", .asm_text = "ldrsh w0, [x1]", .words = &.{ 0x79c00020 }, .args = .{ 0x0, 0x2090, 0x0 }, .expect = 0xffff9190 },
    .{ .name = "stp_pre_ldp_post", .asm_text = "stp x1, x2, [sp, #-16]!; ldp x3, x4, [sp], #16; sub x0, x3, x4", .words = &.{ 0xa9bf0be1, 0xa8c113e3, 0xcb040060 }, .args = .{ 0x0, 0x32, 0x8 }, .expect = 0x2a },
    .{ .name = "adds_carry", .asm_text = "adds x3, x1, x2; cset x0, cs", .words = &.{ 0xab020023, 0x9a9f37e0 }, .args = .{ 0x0, 0xffffffffffffffff, 0x1 }, .expect = 0x1 },
    .{ .name = "subs_lt", .asm_text = "subs x3, x1, x2; cset x0, lt", .words = &.{ 0xeb020023, 0x9a9fa7e0 }, .args = .{ 0x0, 0xfffffffffffffffb, 0x3 }, .expect = 0x1 },
};

pub const rejects = [_]Reject{
    .{ .name = "ldr_d_regoff", .asm_text = "ldr d0, [x1, x2, lsl #3]", .word = 0xfc627820 },
    .{ .name = "ldr_q_regoff", .asm_text = "ldr q0, [x1, x2]", .word = 0x3ce26820 },
    .{ .name = "str_s_regoff", .asm_text = "str s0, [x1, x2]", .word = 0xbc226820 },
    .{ .name = "ldxp", .asm_text = "ldxp x0, x1, [x2]", .word = 0xc87f0440 },
    .{ .name = "stxp", .asm_text = "stxp w3, x0, x1, [x2]", .word = 0xc8230440 },
    .{ .name = "ldaxp", .asm_text = "ldaxp x0, x1, [x2]", .word = 0xc87f8440 },
    .{ .name = "ldr_size2_opc3", .asm_text = "(raw)", .word = 0xb9c00020 },
    .{ .name = "ldr_size3_opc3", .asm_text = "(raw)", .word = 0xf9c00020 },
    .{ .name = "ldr_regoff_opt0", .asm_text = "(raw)", .word = 0xf8620820 },
    .{ .name = "ldtr", .asm_text = "ldtr x0, [x1]", .word = 0xf8400820 },
    .{ .name = "bfi", .asm_text = "bfi x0, x1, #4, #8", .word = 0xb37c1c20 },
    .{ .name = "ccmp", .asm_text = "ccmp x0, x1, #0, eq", .word = 0xfa410000 },
    .{ .name = "add_shift_ror", .asm_text = "(raw)", .word = 0x8bc20420 },
    .{ .name = "add_w_lsl32", .asm_text = "(raw)", .word = 0x0b028020 },
    .{ .name = "orr_w_lsl32", .asm_text = "(raw)", .word = 0x2a028020 },
    .{ .name = "add_ext_imm3_5", .asm_text = "(raw)", .word = 0x8b225420 },
    .{ .name = "ubfm_x_n0", .asm_text = "(raw)", .word = 0xd3042020 },
    .{ .name = "extr_x_n0", .asm_text = "(raw)", .word = 0x93821020 },
};

// ---------------------------------------------------------------------------
// Entorno común a intérprete y emisor (parte fija de tools/isa_cases_tail.zig.in)
// ---------------------------------------------------------------------------

pub const data_len: usize = 256;

/// Memoria lineal del caso: DATA con el patrón i, el resto a cero.
pub fn makeMem(alloc: std.mem.Allocator) ![]u8 {
    const mem = try alloc.alloc(u8, @intCast(stack_top));
    @memset(mem, 0);
    for (0..data_len) |i| mem[@as(usize, @intCast(data_base)) + i] = @intCast(i);
    return mem;
}

/// Programa de una función: las instrucciones del caso seguidas de `ret`.
pub fn buildProgram(alloc: std.mem.Allocator, c: Case) !a64.Program {
    const n = c.words.len + 1;
    const insns = try alloc.alloc(a64.Insn, n);
    errdefer alloc.free(insns);
    for (c.words, 0..) |w, k| insns[k] = try a64.decode(w, code_base + 4 * k);
    insns[n - 1] = try a64.decode(0xD65F03C0, code_base + 4 * (n - 1));
    const funcs = try alloc.alloc(a64.Func, 1);
    errdefer alloc.free(funcs);
    funcs[0] = .{ .name = c.name, .addr = code_base, .start = 0, .len = n, .end_addr = code_base + 4 * n };
    return a64.Program.finalize(alloc, insns, funcs, try alloc.alloc(a64.External, 0), try alloc.alloc(a64.TypeSite, 0));
}

pub fn layout(alloc: std.mem.Allocator, mem: []u8) !image.Layout {
    const segs = try alloc.alloc(image.Seg, 1);
    segs[0] = .{ .name = "__DATA", .orig_addr = data_base, .new_addr = data_base, .vmsize = data_len, .filesize = data_len, .fileoff = 0, .bss_only = false };
    return .{
        .alloc = alloc,
        .mem = mem,
        .orig_base = code_base,
        .stack_top = stack_top,
        .regfile_base = regfile_base,
        .segments = segs,
        .chained_fixups = 0,
        .classic_rebases = 0,
        .bounds_zeroed = 0,
        .bind_slots = &.{},
        .text_roots = &.{},
        .ptr_format = 0,
        .addr_overflow = false,
    };
}

test "isa: el intérprete coincide con la referencia ARMv8" {
    const alloc = std.testing.allocator;
    var failures: usize = 0;
    for (cases) |c| {
        const mem = try makeMem(alloc);
        defer alloc.free(mem);
        var p = buildProgram(alloc, c) catch |e| {
            std.debug.print("ISA FAIL {s} [{s}]: decode {t}\n", .{ c.name, c.asm_text, e });
            failures += 1;
            continue;
        };
        defer p.deinit();
        const m = a64.run(&p, mem, &c.args, stack_top, 1000) catch |e| {
            std.debug.print("ISA FAIL {s} [{s}]: run {t}\n", .{ c.name, c.asm_text, e });
            failures += 1;
            continue;
        };
        if (m.x[0] != c.expect) {
            std.debug.print("ISA FAIL {s} [{s}]: x0=0x{x} esperado 0x{x}\n", .{ c.name, c.asm_text, m.x[0], c.expect });
            failures += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "isa: encodings no soportados o no asignados fallan alto" {
    var failures: usize = 0;
    for (rejects) |r| {
        if (a64.decode(r.word, code_base)) |insn| {
            std.debug.print("ISA FAIL reject {s} [{s}] 0x{x:0>8}: decodificado como {s}\n", .{ r.name, r.asm_text, r.word, insn.op.mnemonic() });
            failures += 1;
        } else |_| {}
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}
