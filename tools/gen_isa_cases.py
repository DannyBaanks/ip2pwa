#!/usr/bin/env python3
"""Genera src/isa_cases.zig: tests por encoding del front end ARM64.

Cada caso es una secuencia corta de instrucciones ARM64 ensamblada con el
ensamblador de Zig (`zig cc -target aarch64-linux-none -c`), seguida de `ret`.
El valor esperado de x0 está escrito A MANO a partir de la semántica ARMv8: es
el oráculo independiente que el gate diferencial (intérprete == wasm) no tiene,
porque ambos comparten autor y pueden compartir un error.

Entorno fijo de los casos (debe coincidir con isa_cases.zig):
  - x0, x1, x2 = args; resto de registros a 0
  - sp = STACK_TOP = 0x30000
  - DATA = 0x2000: 256 bytes con mem[DATA + i] = i

Uso:  python3 tools/gen_isa_cases.py > src/isa_cases.zig   (necesita zig en PATH)
"""
import os
import struct
import subprocess
import sys
import tempfile

STACK_TOP = 0x30000
DATA = 0x2000
M64 = (1 << 64) - 1


def u64(v):
    return v & M64


def le(addr, n):
    """Little-endian value of n bytes of the DATA pattern at addr."""
    off = addr - DATA
    return sum(((off + k) & 0xFF) << (8 * k) for k in range(n))


def sext(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


IMIN = 1 << 63

# (nombre, [asm], (x0, x1, x2), x0 esperado)
CASES = [
    # --- C1: add/sub extended register: opt 0..7 = UXTB UXTH UXTW UXTX SXTB SXTH SXTW SXTX
    ("add_ext_sxtw", ["add x0, x1, w2, sxtw"], (0, 100, 0xFFFFFFFF), 99),
    ("add_ext_uxtw", ["add x0, x1, w2, uxtw"], (0, 100, 0x1FFFFFFFF), 100 + 0xFFFFFFFF),
    ("add_ext_uxtx", ["add x0, x1, x2, uxtx"], (0, 1, 0x1FF), 0x200),
    ("add_ext_sxtb", ["add x0, x1, w2, sxtb"], (0, 100, 0x80), u64(100 - 128)),
    ("add_ext_sxth_lsl2", ["add x0, x1, w2, sxth #2"], (0, 0, 0x8000), u64(-32768 * 4)),
    ("add_ext_uxtb", ["add x0, x1, w2, uxtb"], (0, 1, 0x1FF), 0x100),
    ("add_ext_uxth", ["add x0, x1, w2, uxth"], (0, 1, 0x1FFFF), 0x10000),
    ("add_ext_sxtx", ["add x0, x1, x2, sxtx #1"], (0, 10, u64(-3)), 4),
    ("sub_ext_sxtw_lsl3", ["sub x0, x1, w2, sxtw #3"], (0, 0, 0xFFFFFFFF), 8),
    ("add_w_ext_sxtb", ["add w0, w1, w2, sxtb"], (0, 1, 0xFF), 0),
    # --- C2: SP en la forma extendida
    ("add_ext_sp_src", ["add x0, sp, x1"], (0, 5, 0), STACK_TOP + 5),
    ("sub_ext_sp_dst", ["sub sp, sp, x2", "mov x0, sp"], (0, 0, 0x10), STACK_TOP - 0x10),
    ("add_ext_sp_uxtw4", ["add x0, sp, w1, uxtw #4"], (0, 0x100000002, 0), STACK_TOP + 0x20),
    ("cmp_ext_sp", ["cmp sp, x1", "cset x0, eq"], (0, STACK_TOP, 0), 1),
    ("adds_ext_xzr_dst", ["mov x0, #7", "cmn x1, w2, sxtw"], (0, 1, 0xFFFFFFFF), 7),
    # --- C3: bit N en lógica con registro desplazado
    ("bic", ["bic x0, x1, x2"], (0, 0xFF, 0x0F), 0xF0),
    ("mvn", ["mvn x0, x1"], (0, 0, 0), M64),
    ("mvn_w", ["mvn w0, w1"], (0, 0, 0), 0xFFFFFFFF),
    ("orn_w", ["orn w0, w1, w2"], (0, 0x0F, 0xFFFF0000), 0xFFFF),
    ("eon", ["eon x0, x1, x2"], (0, 0xFF, 0x0F), u64(~0xF0)),
    ("bic_lsl", ["bic x0, x1, x2, lsl #4"], (0, 0xFFFF, 0xF), 0xFF0F),
    ("bics_z", ["bics x0, x1, x2", "cset x0, eq"], (0, 0xF0, 0xF0), 1),
    ("bics_val", ["bics x0, x1, x2"], (0, 0xF3, 0xF0), 0x3),
    # --- C4: offset de registro con extend
    ("ldr_w_sxtw2", ["ldr w0, [x1, w2, sxtw #2]"], (0, DATA + 0x40, 0xFFFFFFFF), le(DATA + 0x3C, 4)),
    ("ldr_x_uxtw3", ["ldr x0, [x1, w2, uxtw #3]"], (0, DATA, 0x100000002), le(DATA + 0x10, 8)),
    ("ldr_x_sxtx", ["ldr x0, [x1, x2, sxtx]"], (0, DATA + 0x20, u64(-8)), le(DATA + 0x18, 8)),
    ("ldr_x_lsl3", ["ldr x0, [x1, x2, lsl #3]"], (0, DATA, 3), le(DATA + 0x18, 8)),
    ("ldrb_sxtw", ["ldrb w0, [x1, w2, sxtw]"], (0, DATA + 0x10, 0xFFFFFFFF), 0x0F),
    ("ldrsw_sxtw2", ["ldrsw x0, [x1, w2, sxtw #2]"], (0, DATA + 0x84, 0xFFFFFFFF), u64(sext(le(DATA + 0x80, 4), 32))),
    ("str_w_sxtw2", ["str w2, [x1, w0, sxtw #2]", "ldr x0, [x1, #-4]"], (0xFFFFFFFF, DATA + 0x44, 0xDEADBEEF),
     (le(DATA + 0x40, 8) & ~0xFFFFFFFF) | 0xDEADBEEF),
    # --- C5: tamaños de exclusivos y acquire/release
    ("ldxr_w", ["ldxr w0, [x1]"], (0, DATA + 4, 0), le(DATA + 4, 4)),
    ("ldxr_x", ["ldxr x0, [x1]"], (0, DATA + 8, 0), le(DATA + 8, 8)),
    ("ldxrb", ["ldxrb w0, [x1]"], (0, DATA + 0x80, 0), 0x80),
    ("ldaxrh", ["ldaxrh w0, [x1]"], (0, DATA + 0x82, 0), 0x8382),
    ("ldaxr_x", ["ldaxr x0, [x1]"], (0, DATA + 8, 0), le(DATA + 8, 8)),
    ("ldar_w", ["ldar w0, [x1]"], (0, DATA + 4, 0), le(DATA + 4, 4)),
    ("ldarb", ["ldarb w0, [x1]"], (0, DATA + 0x81, 0), 0x81),
    ("ldarh", ["ldarh w0, [x1]"], (0, DATA + 0x82, 0), 0x8382),
    ("stxrb", ["stxrb w3, w2, [x1]", "ldr x0, [x1]"], (0, DATA + 0x90, 0x1AB),
     (le(DATA + 0x90, 8) & ~0xFF) | 0xAB),
    ("stxr_w", ["stxr w3, w2, [x1]", "ldr x0, [x1]"], (0, DATA + 0x90, 0x1DEADBEEF),
     (le(DATA + 0x90, 8) & ~0xFFFFFFFF) | 0xDEADBEEF),
    ("stlxrh", ["stlxrh w3, w2, [x1]", "ldr x0, [x1]"], (0, DATA + 0x90, 0xBEEF),
     (le(DATA + 0x90, 8) & ~0xFFFF) | 0xBEEF),
    ("stlrb", ["stlrb w2, [x1]", "ldr x0, [x1]"], (0, DATA + 0x90, 0xCD),
     (le(DATA + 0x90, 8) & ~0xFF) | 0xCD),
    ("stlr_w", ["stlr w2, [x1]", "ldr x0, [x1]"], (0, DATA + 0x90, 0x1CAFEF00D),
     (le(DATA + 0x90, 8) & ~0xFFFFFFFF) | 0xCAFEF00D),
    ("stxr_status", ["stxr w0, x2, [x1]"], (5, DATA + 0x90, 1), 0),
    # --- C7: EXTR
    ("extr_rn_ne_rm", ["extr x0, x1, x2, #63"], (0, 1, 1 << 63), 3),
    ("extr_ror", ["ror x0, x1, #8"], (0, 0x0102030405060708, 0), 0x0801020304050607),
    ("extr_w", ["extr w0, w1, w2, #4"], (0, 0x1, 0x80000000), 0x18000000),
    ("extr_lsb0", ["extr x0, x1, x2, #0"], (0, 1, 2), 2),
    # --- C8: PRFM es un hint: no escribe registros
    ("prfm_imm", ["prfm pldl1keep, [x1]"], (42, DATA, 0), 42),
    ("prfm_reg", ["prfm pldl1keep, [x1, x2]"], (42, DATA, 8), 42),
    ("prfum", ["prfum pldl1keep, [x1, #1]"], (42, DATA, 0), 42),
    # --- selección condicional (csneg estaba mal en wasm)
    ("csneg_false", ["cmp x0, #1", "csneg x0, x1, x2, eq"], (0, 5, 7), u64(-7)),
    ("csneg_true", ["cmp x0, #1", "csneg x0, x1, x2, eq"], (1, 5, 7), 5),
    ("csneg_w_false", ["cmp x0, #1", "csneg w0, w1, w2, eq"], (0, 5, 7), 0xFFFFFFF9),
    ("csinc_false", ["cmp x0, #1", "csinc x0, x1, x2, eq"], (0, 5, 7), 8),
    ("csinv_false", ["cmp x0, #1", "csinv x0, x1, x2, eq"], (0, 5, 7), u64(~7)),
    ("cneg", ["cmp x0, #0", "cneg x0, x1, eq"], (0, 9, 0), u64(-9)),
    # --- división (32 bits, overflow, divisor 0)
    ("udiv_w", ["udiv w0, w1, w2"], (0, 100, 7), 14),
    ("sdiv_w", ["sdiv w0, w1, w2"], (0, 0xFFFFFF9C, 7), 0xFFFFFFF2),
    ("sdiv_x_min_m1", ["sdiv x0, x1, x2"], (0, IMIN, M64), IMIN),
    ("sdiv_w_min_m1", ["sdiv w0, w1, w2"], (0, 0x80000000, 0xFFFFFFFF), 0x80000000),
    ("udiv_x_zero", ["udiv x0, x1, x2"], (0, 123, 0), 0),
    ("sdiv_w_zero", ["sdiv w0, w1, w2"], (0, 123, 0), 0),
    ("sdiv_x", ["sdiv x0, x1, x2"], (0, u64(-100), 7), u64(-14)),
    # --- multiplicación alta
    ("smulh_small_neg", ["smulh x0, x1, x2"], (0, u64(-3), 5), u64(-1)),
    ("smulh_max", ["smulh x0, x1, x2"], (0, IMIN - 1, IMIN - 1), ((IMIN - 1) ** 2) >> 64),
    ("smulh_min_min", ["smulh x0, x1, x2"], (0, IMIN, IMIN), (IMIN * IMIN) >> 64),
    ("smulh_min_m1", ["smulh x0, x1, x2"], (0, IMIN, M64), u64((-(1 << 63) * -1) >> 64)),
    ("smulh_m1_m1", ["smulh x0, x1, x2"], (0, M64, M64), 0),
    ("smulh_mixed", ["smulh x0, x1, x2"], (0, 0x123456789ABCDEF0, u64(-0x0FEDCBA987654321)),
     u64((0x123456789ABCDEF0 * -0x0FEDCBA987654321) >> 64)),
    ("umulh_max", ["umulh x0, x1, x2"], (0, M64, M64), (M64 * M64) >> 64),
    ("umulh_mixed", ["umulh x0, x1, x2"], (0, 0x123456789ABCDEF0, 0xFEDCBA9876543210),
     (0x123456789ABCDEF0 * 0xFEDCBA9876543210) >> 64),
    # --- lógica inmediata con rd = SP
    ("and_imm_sp", ["and sp, x1, #0xfffffffffffffff0", "mov x0, sp"], (0, STACK_TOP - 1, 0), STACK_TOP - 16),
    ("orr_imm_sp", ["orr sp, x1, #0x10", "mov x0, sp"], (0, STACK_TOP - 0x20, 0), STACK_TOP - 0x10),
    # --- UBFM identidad de 64 bits
    ("ubfm_identity64", ["ubfm x0, x1, #0, #63"], (0, 0x100000001, 0), 0x100000001),
    # --- regresión de lo que ya funcionaba
    ("add_shift", ["add x0, x1, x2, lsl #3"], (0, 1, 2), 17),
    ("sub_w_wrap", ["sub w0, w1, w2"], (0, 0, 1), 0xFFFFFFFF),
    ("madd_w", ["madd w0, w1, w2, w0"], (1, 0x10000, 0x10000), 1),
    ("msub", ["msub x0, x1, x2, x0"], (100, 7, 9), 37),
    ("ubfx", ["ubfx x0, x1, #8, #8"], (0, 0xABCD, 0), 0xAB),
    ("sbfx", ["sbfx x0, x1, #4, #4"], (0, 0x80, 0), u64(-8)),
    ("asr", ["asr x0, x1, #4"], (0, u64(-256), 0), u64(-16)),
    ("ldp_w_signed", ["ldp w0, w3, [x1]", "add x0, x0, x3"], (0, DATA, 0), le(DATA, 4) + le(DATA + 4, 4)),
    ("ldrsb_x", ["ldrsb x0, [x1]"], (0, DATA + 0x90, 0), u64(sext(0x90, 8))),
    ("ldrsh_w", ["ldrsh w0, [x1]"], (0, DATA + 0x90, 0), sext(0x9190, 16) & 0xFFFFFFFF),
    ("stp_pre_ldp_post", ["stp x1, x2, [sp, #-16]!", "ldp x3, x4, [sp], #16", "sub x0, x3, x4"], (0, 50, 8), 42),
    ("adds_carry", ["adds x3, x1, x2", "cset x0, cs"], (0, M64, 1), 1),
    ("subs_lt", ["subs x3, x1, x2", "cset x0, lt"], (0, u64(-5), 3), 1),
]

# Encodings que DEBEN rechazarse con error.Unsupported (no decodificarse como
# otra cosa). (nombre, asm o None, word crudo o None)
REJECT = [
    ("ldr_d_regoff", "ldr d0, [x1, x2, lsl #3]", None),
    ("ldr_q_regoff", "ldr q0, [x1, x2]", None),
    ("str_s_regoff", "str s0, [x1, x2]", None),
    ("ldxp", "ldxp x0, x1, [x2]", None),
    ("stxp", "stxp w3, x0, x1, [x2]", None),
    ("ldaxp", "ldaxp x0, x1, [x2]", None),
    ("ldr_size2_opc3", None, 0xB9C00020),  # LDR unsigned imm, size=10 opc=11: unallocated
    ("ldr_size3_opc3", None, 0xF9C00020),  # size=11 opc=11: unallocated
    ("ldr_regoff_opt0", None, 0xF8620820),  # register offset with option=000: unallocated
    ("ldtr", "ldtr x0, [x1]", None),
    ("bfi", "bfi x0, x1, #4, #8", None),
    ("ccmp", "ccmp x0, x1, #0, eq", None),
    ("add_shift_ror", None, 0x8BC20420),     # add x0, x1, x2, ror #1: ROR reservado en ADD/SUB
    ("add_w_lsl32", None, 0x0B028020),       # add w0, w1, w2, lsl #32: imm6 >= 32 con sf=0
    ("orr_w_lsl32", None, 0x2A028020),       # orr w0, w1, w2, lsl #32: idem en lógicas
    ("add_ext_imm3_5", None, 0x8B225420),    # add x0, x1, w2, uxtw #5: imm3 > 4
    ("ubfm_x_n0", None, 0xD3042020),         # ubfm x0, x1, #4, #8 con N=0 (sf=1)
    ("extr_x_n0", None, 0x93821020),         # extr x0, x1, x2, #4 con N=0 (sf=1)
]


def assemble(lines):
    with tempfile.TemporaryDirectory() as d:
        s = os.path.join(d, "t.s")
        o = os.path.join(d, "t.o")
        b = os.path.join(d, "t.bin")
        with open(s, "w") as f:
            f.write(".text\n" + "\n".join(lines) + "\n")
        subprocess.run(["zig", "cc", "-target", "aarch64-linux-none", "-c", s, "-o", o], check=True)
        subprocess.run(["zig", "objcopy", "-O", "binary", "--only-section=.text", o, b], check=True)
        data = open(b, "rb").read()
        return list(struct.unpack("<%dI" % (len(data) // 4), data))


def zstr(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def main():
    out = []
    w = out.append
    w("//! GENERADO por tools/gen_isa_cases.py — no editar a mano.")
    w("//!")
    w("//! Tests por encoding del front end ARM64. Los words salen del ensamblador")
    w("//! de Zig; el x0 esperado está escrito a mano según la semántica ARMv8.")
    w("//! Es el tercer oráculo: el intérprete se contrasta aquí (`zig build test`)")
    w("//! y el emisor wasm con `zig build isa` + `node tools/run_isa.mjs`.")
    w("const std = @import(\"std\");")
    w("const a64 = @import(\"a64.zig\");")
    w("const image = @import(\"image.zig\");")
    w("")
    w("pub const stack_top: u64 = 0x%X;" % STACK_TOP)
    w("pub const data_base: u64 = 0x%X;" % DATA)
    w("pub const regfile_base: u64 = 0x20000;")
    w("pub const code_base: u64 = 0x1000;")
    w("")
    w("pub const Case = struct { name: []const u8, asm_text: []const u8, words: []const u32, args: [3]u64, expect: u64 };")
    w("pub const Reject = struct { name: []const u8, asm_text: []const u8, word: u32 };")
    w("")
    w("pub const cases = [_]Case{")
    for name, lines, args, exp in CASES:
        words = assemble(lines)
        ws = ", ".join("0x%08x" % x for x in words)
        w("    .{ .name = %s, .asm_text = %s, .words = &.{ %s }, .args = .{ 0x%x, 0x%x, 0x%x }, .expect = 0x%x },"
          % (zstr(name), zstr("; ".join(lines)), ws, u64(args[0]), u64(args[1]), u64(args[2]), u64(exp)))
    w("};")
    w("")
    w("pub const rejects = [_]Reject{")
    for name, text, raw in REJECT:
        word = raw if raw is not None else assemble([text])[0]
        w("    .{ .name = %s, .asm_text = %s, .word = 0x%08x }," % (zstr(name), zstr(text or "(raw)"), word))
    w("};")
    w("")
    w(open(os.path.join(os.path.dirname(__file__), "isa_cases_tail.zig.in")).read().rstrip())
    sys.stdout.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
