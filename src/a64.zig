//! ARM64 (AArch64) minimal front end: decoder, IR, program model and a
//! reference interpreter.
//!
//! Scope is deliberately the union of instructions that the IP2PWA corpus
//! actually executes. Anything else returns `error.Unsupported` — it is never
//! silently turned into a NOP and never given a fabricated result.
const std = @import("std");
const contracts_mod = @import("contracts.zig");

pub const DecodeError = error{ Unsupported, Unaligned };

pub const Op = enum {
    add_imm,
    adds_imm,
    sub_imm,
    subs_imm,
    add_reg, // shifted register
    adds_reg,
    sub_reg,
    subs_reg,
    and_reg,
    orr_reg,
    eor_reg,
    ands_reg,
    and_i,
    orr_i,
    eor_i,
    ands_i,
    ubfx,
    sbfx,
    lsl_imm,
    lsr_imm,
    asr_imm,
    extr, // EXTR Rd, Rn, Rm, #lsb  (ROR imm cuando Rn == Rm)
    adr,
    adrp,
    movz,
    movn,
    movk,
    sxtw,
    uxtw,
    mul,
    madd,
    udiv,
    sdiv,
    msub,
    umulh,
    smulh,
    csel,
    csinc,
    csinv,
    csneg,
    ldr,
    str,
    ldp,
    stp,
    ldxr,
    stxr,
    b,
    bl,
    br,
    blr,
    bcond,
    cbz,
    cbnz,
    tbz,
    tbnz,
    ret,
    nop,

    pub fn mnemonic(self: Op) []const u8 {
        return @tagName(self);
    }
};

pub const Insn = struct {
    addr: u64,
    raw: u32,
    op: Op,
    rd: u8 = 31,
    rn: u8 = 31,
    rm: u8 = 31,
    ra: u8 = 31,
    imm: i64 = 0,
    shift: u8 = 0, // 0 lsl, 1 lsr, 2 asr, 3 ror  (or bit index for tbz)
    cond: u8 = 0,
    size: u8 = 8,
    target: u64 = 0,
    reg_off: bool = false,
    /// LDR (literal): la direccion efectiva es `target` (PC-relativa, ya
    /// resuelta en decode), no rn+imm.
    lit: bool = false,
    opt: u8 = 3,
    ldopc: u2 = 0, // 0 store, 1 zero-extend load, 2 sign->64, 3 sign->32
    /// Lógicas con registro desplazado y N=1 (BIC/ORN/EON/BICS): el segundo
    /// operando se invierte después del desplazamiento.
    invert: bool = false,

    pub fn isTerminator(self: Insn) bool {
        return switch (self.op) {
            .b, .bl, .br, .blr, .bcond, .cbz, .cbnz, .tbz, .tbnz, .ret => true,
            else => false,
        };
    }

    pub fn isConditional(self: Insn) bool {
        return switch (self.op) {
            .bcond, .cbz, .cbnz, .tbz, .tbnz => true,
            else => false,
        };
    }
};

pub fn signExtend(v: u64, comptime bits: u6) i64 {
    const shift: u6 = @intCast(64 - @as(u32, bits));
    const x: i64 = @bitCast(v << shift);
    return x >> shift;
}

fn bit(w: u32, n: u5) u32 {
    return (w >> n) & 1;
}

fn mask(w: u32, m: u32, v: u32) bool {
    return (w & m) == v;
}

fn onesMask(n: u32) u64 {
    if (n == 0) return 0;
    if (n >= 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(n)) - 1;
}

fn rorWidth(v: u64, r: u32, es: u32) u64 {
    if (es >= 64) return std.math.rotr(u64, v, @as(u6, @intCast(r % 64)));
    const m: u64 = (@as(u64, 1) << @intCast(es)) - 1;
    const a = v & m;
    const rr: u32 = r % es;
    if (rr == 0) return a;
    return ((a >> @intCast(rr)) | (a << @intCast(es - rr))) & m;
}

/// ARM `DecodeBitMasks` for logical immediates: N:imms:immr -> 64-bit mask.
fn decodeBitMasks(sf: u1, n_bit: u1, imms: u6, immr: u6) ?u64 {
    const x: u32 = (@as(u32, n_bit) << 6) | (@as(u32, ~imms) & 0x3F);
    if (x == 0) return null;
    var len: u32 = 0;
    var i: u32 = 7;
    while (i > 0) {
        i -= 1;
        if (((x >> @intCast(i)) & 1) != 0) {
            len = i;
            break;
        }
    }
    const esize: u32 = @as(u32, 1) << @intCast(len);
    if (sf == 0 and esize > 32) return null;
    const levels: u32 = esize - 1;
    const S: u32 = @as(u32, imms) & levels;
    const R: u32 = @as(u32, immr) & levels;
    if (S == levels) return null;
    var welem: u64 = onesMask(S + 1);
    welem = rorWidth(welem, R, esize);
    var out: u64 = 0;
    var k: u32 = 0;
    while (k < 64) : (k += esize) out |= welem << @intCast(k);
    if (sf == 0) out &= 0xFFFF_FFFF;
    return out;
}

const LdSt = enum { store, load, prfm };

/// Clase de acceso de LDR/STR entero según size:opc (C6/C8). PRFM sólo existe
/// en las formas con offset (`allow_prfm`); el resto de combinaciones no
/// asignadas fallan alto.
fn ldstClass(size_bits: u3, opc: u2, allow_prfm: bool) DecodeError!LdSt {
    return switch (opc) {
        0 => .store,
        1 => .load,
        2 => if (size_bits == 3) (if (allow_prfm) .prfm else error.Unsupported) else .load,
        3 => if (size_bits >= 2) error.Unsupported else .load,
    };
}

/// Decode one instruction word.
pub fn decode(w: u32, addr: u64) DecodeError!Insn {
    var i: Insn = .{ .addr = addr, .raw = w, .op = .nop };
    const sf: u8 = @intCast(bit(w, 31));

    // ---- LDR (literal): opc 011 0 00 imm19 Rt
    //      opc 00 -> LDR Wt (zero-extend), 01 -> LDR Xt, 10 -> LDRSW,
    //      11 -> PRFM (no soportado). La direccion se resuelve aqui una sola
    //      vez y se guarda en `target` (PC-relativa, 21 bits con signo).
    if ((w & 0x3B000000) == 0x18000000) {
        const opc: u2 = @intCast(w >> 30);
        if (opc == 3) return error.Unsupported; // PRFM
        const imm19 = signExtend((w >> 5) & 0x7FFFF, 19);
        const off: i64 = imm19 << 2;
        i.op = .ldr;
        i.rd = @intCast(w & 0x1F);
        i.lit = true;
        i.target = @bitCast(@as(i64, @bitCast(addr)) +% off);
        i.size = if (opc == 1) 8 else 4;
        i.ldopc = if (opc == 2) 2 else 1;
        return i;
    }


    // ---- NOP / RET / BR
    if (w == 0xD503201F) {
        i.op = .nop;
        return i;
    }
    if (mask(w, 0xFFFFFC1F, 0xD65F0000)) {
        i.op = .ret;
        i.rn = @intCast((w >> 5) & 0x1F);
        return i;
    }

    // ---- Unconditional branch immediate  B / BL
    if (mask(w, 0x7C000000, 0x14000000)) {
        const imm26: u32 = w & 0x03FFFFFF;
        i.op = if (bit(w, 31) == 1) .bl else .b;
        i.target = @bitCast(@as(i64, @bitCast(addr)) +% (signExtend(imm26, 26) * 4));
        return i;
    }

    // ---- BR / BLR (indirect)
    if (mask(w, 0xFFFFFC1F, 0xD61F0000)) {
        i.op = .br;
        i.rn = @intCast((w >> 5) & 0x1F);
        return i;
    }
    if (mask(w, 0xFFFFFC1F, 0xD63F0000)) {
        i.op = .blr;
        i.rn = @intCast((w >> 5) & 0x1F);
        return i;
    }

    // ---- B.cond
    if (mask(w, 0xFF000010, 0x54000000)) {
        const imm19: u32 = (w >> 5) & 0x7FFFF;
        i.op = .bcond;
        i.cond = @intCast(w & 0xF);
        i.target = @bitCast(@as(i64, @bitCast(addr)) +% (signExtend(imm19, 19) * 4));
        return i;
    }

    // ---- CBZ / CBNZ
    if (mask(w, 0x7E000000, 0x34000000)) {
        const imm19: u32 = (w >> 5) & 0x7FFFF;
        i.op = if (bit(w, 24) == 1) .cbnz else .cbz;
        i.size = if (sf == 1) 8 else 4;
        i.rd = @intCast(w & 0x1F);
        i.target = @bitCast(@as(i64, @bitCast(addr)) +% (signExtend(imm19, 19) * 4));
        return i;
    }

    // ---- TBZ / TBNZ
    if (mask(w, 0x7E000000, 0x36000000)) {
        const imm14: u32 = (w >> 5) & 0x3FFF;
        const b5: u8 = @intCast(bit(w, 31));
        i.op = if (bit(w, 24) == 1) .tbnz else .tbz;
        i.rd = @intCast(w & 0x1F);
        i.shift = (@as(u8, @intCast((w >> 19) & 0x1F))) | (b5 << 5);
        i.target = @bitCast(@as(i64, @bitCast(addr)) +% (signExtend(imm14, 14) * 4));
        return i;
    }

    // ---- ADD/SUB immediate   (rd/rn == 31 means SP)
    if (mask(w, 0x1F000000, 0x11000000)) {
        const is_sub = bit(w, 30) == 1;
        const set_flags = bit(w, 29) == 1;
        var imm12: u64 = (w >> 10) & 0xFFF;
        const sh: u5 = @intCast(bit(w, 22));
        if (sh == 1) imm12 <<= 12;
        i.op = if (is_sub)
            (if (set_flags) Op.subs_imm else Op.sub_imm)
        else
            (if (set_flags) Op.adds_imm else Op.add_imm);
        i.size = if (sf == 1) 8 else 4;
        i.rd = @intCast(w & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.imm = @intCast(imm12);
        return i;
    }

    // ---- ADD/SUB shifted register
    if (mask(w, 0x1F200000, 0x0B000000)) {
        const is_sub = bit(w, 30) == 1;
        const set_flags = bit(w, 29) == 1;
        i.op = if (is_sub)
            (if (set_flags) Op.subs_reg else Op.sub_reg)
        else
            (if (set_flags) Op.adds_reg else Op.add_reg);
        i.size = if (sf == 1) 8 else 4;
        i.shift = @intCast((w >> 22) & 3);
        i.rm = @intCast((w >> 16) & 0x1F);
        i.imm = @intCast((w >> 10) & 0x3F); // shift amount
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        if (i.shift == 3) return error.Unsupported; // ROR reservado en ADD/SUB
        if (sf == 0 and i.imm >= 32) return error.Unsupported;
        return i;
    }

    // ---- ADD/SUB extended register (bit21 = 1, opt(23:22) = 00)
    //   Rn y Rd (si no fija flags) son SP cuando valen 31 (C2).
    if (mask(w, 0x1FE00000, 0x0B200000)) {
        const is_sub = bit(w, 30) == 1;
        const set_flags = bit(w, 29) == 1;
        i.op = if (is_sub)
            (if (set_flags) Op.subs_reg else Op.sub_reg)
        else
            (if (set_flags) Op.adds_reg else Op.add_reg);
        i.size = if (sf == 1) 8 else 4;
        i.reg_off = true; // operand is extend(Rm) << imm3
        i.opt = @intCast((w >> 13) & 7); // ARM: 0 uxtb .. 3 uxtx, 4 sxtb .. 7 sxtx
        i.imm = @intCast((w >> 10) & 7);
        if (i.imm > 4) return error.Unsupported;
        i.rm = @intCast((w >> 16) & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        return i;
    }

    // ---- Logical immediate (AND/ORR/EOR/ANDS with bitmask)
    if (mask(w, 0x1F800000, 0x12000000)) {
        const opc: u2 = @intCast((w >> 29) & 3);
        const n_bit: u1 = @intCast(bit(w, 22));
        const immr: u6 = @intCast((w >> 16) & 0x3F);
        const imms: u6 = @intCast((w >> 10) & 0x3F);
        const v = decodeBitMasks(@intCast(sf), n_bit, imms, immr) orelse return error.Unsupported;
        i.op = switch (opc) {
            0 => Op.and_i,
            1 => Op.orr_i,
            2 => Op.eor_i,
            3 => Op.ands_i,
        };
        i.size = if (sf == 1) 8 else 4;
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        i.imm = @bitCast(v);
        return i;
    }

    // ---- Logical shifted register
    if (mask(w, 0x1F000000, 0x0A000000)) {
        const opc: u32 = (w >> 29) & 3;
        i.op = switch (opc) {
            0 => Op.and_reg,
            1 => Op.orr_reg,
            2 => Op.eor_reg,
            3 => Op.ands_reg,
            else => unreachable,
        };
        i.invert = bit(w, 21) == 1; // BIC/ORN/EON/BICS (C3)
        i.size = if (sf == 1) 8 else 4;
        i.shift = @intCast((w >> 22) & 3);
        i.rm = @intCast((w >> 16) & 0x1F);
        i.imm = @intCast((w >> 10) & 0x3F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        if (sf == 0 and i.imm >= 32) return error.Unsupported;
        return i;
    }

    // ---- ADR (PC-relative, non-page)
    if (sf == 0 and mask(w, 0x1F000000, 0x10000000)) {
        const immlo: u64 = (w >> 29) & 3;
        const immhi: u64 = (w >> 5) & 0x7FFFF;
        const imm21: u64 = (immhi << 2) | immlo;
        i.op = .adr;
        i.rd = @intCast(w & 0x1F);
        i.imm = signExtend(imm21, 21);
        return i;
    }

    // ---- CLREX (no-op single-threaded)
    if (w == 0xD5033F5F) {
        i.op = .nop;
        return i;
    }

    // ---- LDAR / STLR (acquire load / release store): plain access here
    // Tamaño = 1 << size(31:30): B/H/W/X (C5).
    if ((w & 0x3FFFFC00) == 0x08DFFC00) {
        i.op = .ldr;
        i.ldopc = 1;
        i.size = @as(u8, 1) << @intCast(w >> 30);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        i.imm = 0;
        return i;
    }
    if ((w & 0x3FFFFC00) == 0x089FFC00) {
        i.op = .str;
        i.size = @as(u8, 1) << @intCast(w >> 30);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        i.imm = 0;
        return i;
    }

    // ---- LDXR / LDAXR (load exclusive, acquire variants share semantics here)
    if ((w & 0x3FDF7C00) == 0x085F7C00) {
        i.op = .ldxr;
        i.size = @as(u8, 1) << @intCast(w >> 30);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        return i;
    }

    // ---- STXR / STLXR (store exclusive; reports success because one thread)
    if ((w & 0x3FC07C00) == 0x08007C00) {
        i.op = .stxr;
        i.size = @as(u8, 1) << @intCast(w >> 30);
        i.ra = @intCast((w >> 16) & 0x1F); // status output
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F); // value
        return i;
    }

    // ---- LDP/STP (integer pairs: prologue/epilogue)
    if ((w & 0x3E000000) == 0x28000000) {
        const opc: u2 = @intCast((w >> 30) & 3);
        if (opc == 1 or opc == 3) return error.Unsupported; // SIMD/FP pairs
        // bits 25:23: 0 no-allocate, 1 post-index, 2 signed offset, 3 pre-index
        const m3: u3 = @intCast((w >> 23) & 7);
        i.op = if (bit(w, 22) == 1) .ldp else .stp;
        i.size = if (opc == 2) 8 else 4;
        i.imm = signExtend((w >> 15) & 0x7F, 7) * @as(i64, if (opc == 2) 8 else 4);
        i.ra = @intCast((w >> 10) & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        i.cond = switch (m3) {
            1 => 1, // post-index
            3 => 3, // pre-index
            else => 0, // signed offset / no-allocate (same address math)
        };
        return i;
    }

    // ---- LDR/STR (register offset, scaled). V=0: las variantes SIMD/FP
    // (bit 26) no se modelan y caen a Unsupported (C6).
    if (mask(w, 0x3F200C00, 0x38200800)) {
        const size_bits: u3 = @intCast((w >> 30) & 3);
        const opc: u2 = @intCast((w >> 22) & 3);
        const opt: u32 = (w >> 13) & 7;
        const s_bit: u1 = @intCast(bit(w, 12));
        if (opt & 2 == 0) return error.Unsupported; // sólo uxtw/lsl/sxtw/sxtx
        const cls = try ldstClass(size_bits, opc, true);
        if (cls == .prfm) {
            i.op = .nop; // hint sin efecto arquitectónico (C8)
            return i;
        }
        i.size = @as(u8, 1) << size_bits;
        i.rd = @intCast(w & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rm = @intCast((w >> 16) & 0x1F);
        i.opt = @intCast(opt);
        i.reg_off = true;
        i.imm = if (s_bit == 1) @intCast(size_bits) else 0;
        i.ldopc = opc;
        i.op = if (cls == .store) .str else .ldr;
        return i;
    }

    // ---- ADRP (PC-relative page)
    if (sf == 1 and mask(w, 0x1F000000, 0x10000000)) {
        const immlo: u64 = (w >> 29) & 3;
        const immhi: u64 = (w >> 5) & 0x7FFFF;
        const imm21: u64 = (immhi << 2) | immlo;
        i.op = .adrp;
        i.rd = @intCast(w & 0x1F);
        i.imm = signExtend(imm21, 21) << 12;
        return i;
    }

    // ---- Move wide immediate
    if (mask(w, 0x1F800000, 0x12800000)) {
        const opc: u32 = (w >> 29) & 3;
        const hw: u8 = @intCast((w >> 21) & 3);
        const imm16: u64 = (w >> 5) & 0xFFFF;
        i.size = if (sf == 1) 8 else 4;
        i.rd = @intCast(w & 0x1F);
        i.shift = hw * 16;
        switch (opc) {
            0 => {
                i.op = .movn;
                i.imm = @bitCast(~(imm16 << @intCast(hw * 16)));
            },
            2 => {
                i.op = .movz;
                i.imm = @bitCast(imm16 << @intCast(hw * 16));
            },
            3 => {
                i.op = .movk;
                i.imm = @intCast(imm16);
            },
            else => return error.Unsupported,
        }
        return i;
    }

    // ---- EXTR: Rd = (Rn:Rm) >> lsb; es ROR sólo si Rn == Rm (C7)
    if (mask(w, 0x1F800000, 0x13800000)) {
        if (bit(w, 22) != sf or bit(w, 21) != 0) return error.Unsupported;
        if (sf == 0 and bit(w, 15) == 1) return error.Unsupported;
        i.op = .extr;
        i.size = if (sf == 1) 8 else 4;
        i.rm = @intCast((w >> 16) & 0x1F);
        i.imm = @intCast((w >> 10) & 0x3F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        return i;
    }

    // ---- Bitfield: only the aliases the corpus needs
    if (mask(w, 0x1F800000, 0x13000000)) {
        const opc: u32 = (w >> 29) & 3;
        const immr: u6 = @intCast((w >> 16) & 0x3F);
        const imms: u6 = @intCast((w >> 10) & 0x3F);
        const bits: u6 = if (sf == 1) 63 else 31;
        if (bit(w, 22) != sf) return error.Unsupported; // N debe valer sf
        if (sf == 0 and (immr > 31 or imms > 31)) return error.Unsupported;
        i.size = if (sf == 1) 8 else 4;
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rd = @intCast(w & 0x1F);
        switch (opc) {
            2 => { // UBFM
                if (imms >= immr and imms < bits) {
                    i.op = .ubfx;
                    i.imm = @intCast(immr);
                    i.shift = @intCast(imms - immr + 1); // width
                    return i;
                }
                if (imms == bits) { // LSR (immr == 0: copia del registro)
                    i.op = .lsr_imm;
                    i.imm = @intCast(immr);
                    return i;
                }
                if (imms +% 1 == immr or (imms +% 1) & 0x3F == immr) {
                    i.op = .lsl_imm;
                    i.imm = @intCast(63 - imms);
                    if (sf == 0) i.imm = @intCast(31 - imms);
                    return i;
                }
                return error.Unsupported;
            },
            0 => { // SBFM
                if (imms >= immr and imms < bits) {
                    i.op = .sbfx;
                    i.imm = @intCast(immr);
                    i.shift = @intCast(imms - immr + 1); // width
                    return i;
                }
                if (imms == bits) {
                    i.op = .asr_imm;
                    i.imm = @intCast(immr);
                    return i;
                }
                if (immr == 0 and imms == 31 and sf == 1) {
                    i.op = .sxtw;
                    return i;
                }
                return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }

    // ---- UDIV / SDIV (Data-processing 2-source)
    if (mask(w, 0x7FE0FC00, 0x1AC00800) or mask(w, 0x7FE0FC00, 0x1AC00C00)) {
        i.op = if (mask(w, 0x7FE0FC00, 0x1AC00C00)) Op.sdiv else Op.udiv;
        i.size = if (sf == 1) 8 else 4;
        i.rd = @intCast(w & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rm = @intCast((w >> 16) & 0x1F);
        return i;
    }

    // ---- MADD / MSUB / UMULH
    if (mask(w, 0x7F000000, 0x1B000000)) {
        const op21: u3 = @intCast((w >> 21) & 7);
        i.size = if (sf == 1) 8 else 4;
        i.rd = @intCast(w & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.ra = @intCast((w >> 10) & 0x1F);
        i.rm = @intCast((w >> 16) & 0x1F);
        switch (op21) {
            0 => {
                // bit15 (o0) separates MADD from MSUB; Ra == 31 makes it MUL.
                if (bit(w, 15) == 1) {
                    i.op = .msub;
                } else if (i.ra == 31) {
                    i.op = .mul;
                } else {
                    i.op = .madd;
                }
            },
            2 => i.op = .smulh,
            6 => i.op = .umulh,
            else => return error.Unsupported,
        }
        return i;
    }

    // ---- Conditional select family
    if (mask(w, 0x1FE00000, 0x1A800000)) {
        const op2: u2 = @intCast((w >> 10) & 3);
        const o2: u1 = @intCast(bit(w, 30));
        _ = o2;
        i.size = if (sf == 1) 8 else 4;
        i.rd = @intCast(w & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.rm = @intCast((w >> 16) & 0x1F);
        i.cond = @intCast((w >> 12) & 0xF);
        const inv = bit(w, 30) == 1;
        i.op = switch (op2) {
            0 => if (inv) Op.csinv else Op.csel,
            1 => if (inv) Op.csneg else Op.csinc,
            else => return error.Unsupported,
        };
        return i;
    }

    // ---- LDR/STR single: unscaled (LDUR/STUR), pre-index, post-index
    if ((w & 0x3B200000) == 0x38000000 and bit(w, 26) == 0) {
        const mode: u2 = @intCast((w >> 10) & 3);
        if (mode == 2) return error.Unsupported; // LDTR/STTR (no privilegiado)
        const size_bits: u3 = @intCast((w >> 30) & 3);
        const opc: u2 = @intCast((w >> 22) & 3);
        const cls = try ldstClass(size_bits, opc, mode == 0);
        if (cls == .prfm) {
            i.op = .nop; // PRFUM (C8)
            return i;
        }
        i.size = @as(u8, 1) << size_bits;
        i.rd = @intCast(w & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.imm = signExtend((w >> 12) & 0x1FF, 9);
        i.cond = mode; // 0 unscaled, 1 post, 3 pre
        i.ldopc = opc;
        i.op = if (cls == .store) .str else .ldr;
        return i;
    }

    // ---- Load / store, unsigned immediate and unscaled
    //   size 111 0 01 opc imm12 Rn Rt   (unsigned offset)
    //   size 111 0 00 opc 0 ii imm9 Rn Rt (unscaled, LDUR/STUR)
    if (mask(w, 0x3B000000, 0x39000000) and bit(w, 26) == 0) {
        const size_bits: u3 = @intCast((w >> 30) & 3);
        const opc: u2 = @intCast((w >> 22) & 3);
        const scaled: u1 = @intCast(bit(w, 24));
        const cls = try ldstClass(size_bits, opc, true);
        if (cls == .prfm) {
            i.op = .nop; // PRFM (C8)
            return i;
        }
        i.size = @as(u8, 1) << size_bits;
        i.rd = @intCast(w & 0x1F);
        i.rn = @intCast((w >> 5) & 0x1F);
        i.ldopc = opc;
        i.op = if (cls == .store) .str else .ldr;
        if (scaled == 1) {
            i.imm = @intCast(((w >> 10) & 0xFFF) << size_bits);
        } else {
            i.imm = signExtend((w >> 12) & 0x1FF, 9);
        }
        return i;
    }

    return error.Unsupported;
}

// ---------------------------------------------------------------------------
// Program: contiguous decoded range with address->index resolution.
// ---------------------------------------------------------------------------

pub const Func = struct {
    name: []const u8,
    addr: u64,
    start: usize,
    len: usize,
    end_addr: u64,
};

pub const AddrEntry = struct { addr: u64, idx: usize };

pub const TypeSite = struct { str_addr: u64, accessor: u64 };

/// Descriptor -> metadata ya presente en la imagen, en espacio guest (new).
pub const MetaPair = struct { desc: u64, meta: u64 };

pub const External = struct {
    name: []const u8,
    addr: u64,
    calls: usize,
    /// Decided at build time: this symbol is satisfied by an identity shim.
    identity: bool = false,

    /// Symbols whose behaviour, under a runtime that never frees, is "do
    /// nothing and leave x0 alone". Assumed, not proven.
    pub fn isIdentityShader(self: External) bool {
        return self.identity;
    }
};

/// A decoded program: one or more functions sharing one address space.
/// Instructions from every function live in a single flat array; `table`
/// maps guest address -> instruction index, so branches and calls resolve the
/// same way whether they stay inside a function or cross into another.
pub const Program = struct {
    alloc: std.mem.Allocator,
    insns: []Insn,
    funcs: []Func,
    table: []AddrEntry,
    /// Imported symbols the closure calls. Indexed after the guest functions
    /// by the wasm emitter, which gives each one a trap stub.
    externals: []External,
    /// Mangled-name literals that resolve to a metadata accessor in the image.
    type_sites: []TypeSite,

    pub fn deinit(self: *Program) void {
        self.alloc.free(self.insns);
        self.alloc.free(self.funcs);
        self.alloc.free(self.table);
        self.alloc.free(self.externals);
        self.alloc.free(self.type_sites);
    }

    /// Mirror of the wasm type stub: x0 holds the address of a mangled-name
    /// literal; return the accessor that should run instead, if any.
    pub fn typeAccessorFor(self: *const Program, name_addr: u64) ?u64 {
        for (self.type_sites) |s| {
            if (s.str_addr == name_addr) return s.accessor;
        }
        return null;
    }

    pub fn externalAt(self: *const Program, addr: u64) ?u32 {
        for (self.externals, 0..) |e, i| {
            if (e.addr == addr) return @intCast(i);
        }
        return null;
    }

    pub fn externalIndex(self: *const Program, name: []const u8) ?u32 {
        for (self.externals, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) return @intCast(i);
        }
        return null;
    }

    pub fn finalize(alloc: std.mem.Allocator, insns: []Insn, funcs: []Func, externals: []External, sites: []TypeSite) !Program {
        const t = try alloc.alloc(AddrEntry, insns.len);
        for (insns, 0..) |ins, i| t[i] = .{ .addr = ins.addr, .idx = i };
        std.mem.sort(AddrEntry, t, {}, struct {
            fn lt(_: void, a: AddrEntry, b: AddrEntry) bool {
                return a.addr < b.addr;
            }
        }.lt);
        return .{ .alloc = alloc, .insns = insns, .funcs = funcs, .table = t, .externals = externals, .type_sites = sites };
    }

    pub fn insnIndexAt(self: *const Program, addr: u64) ?usize {
        var lo: usize = 0;
        var hi: usize = self.table.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.table[mid].addr == addr) return self.table[mid].idx;
            if (self.table[mid].addr < addr) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    pub fn funcAt(self: *const Program, addr: u64) ?u32 {
        for (self.funcs, 0..) |f, i| {
            if (addr >= f.addr and addr < f.end_addr) return @intCast(i);
        }
        return null;
    }

    pub fn funcOfInsn(self: *const Program, insn_idx: usize) ?u32 {
        for (self.funcs, 0..) |f, i| {
            if (insn_idx >= f.start and insn_idx < f.start + f.len) return @intCast(i);
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Reference interpreter (Camino B). Oracle for the translator.
// ---------------------------------------------------------------------------

pub const Flags = struct {
    n: bool = false,
    z: bool = false,
    c: bool = false,
    v: bool = false,

    pub fn eval(self: Flags, cond: u8) bool {
        return switch (cond) {
            0x0 => self.z, // eq
            0x1 => !self.z, // ne
            0x2 => self.c, // cs
            0x3 => !self.c, // cc
            0x4 => self.n, // mi
            0x5 => !self.n, // pl
            0x6 => self.v, // vs
            0x7 => !self.v, // vc
            0x8 => self.c and !self.z, // hi
            0x9 => !self.c or self.z, // ls
            0xA => self.n == self.v, // ge
            0xB => self.n != self.v, // lt
            0xC => !self.z and (self.n == self.v), // gt
            0xD => self.z or (self.n != self.v), // le
            0xE => true, // al
            else => true,
        };
    }
};

pub const Machine = struct {
    x: [31]u64 = [_]u64{0} ** 31,
    sp: u64,
    flags: Flags = .{},
    mem: []u8,
    pc: usize = 0,
    steps: u64 = 0,
};

pub const RunError = error{
    OutOfBounds,
    CallStackOverflow,
    StepLimit,
    Unsupported,
    UnresolvedSymbol,
    NoReturn,
};

pub const default_sp: u64 = 64 * 1024;
pub const max_call_depth: usize = 256;
/// Debug only: treat unresolved symbols as no-ops so a trace can reach the
/// part of the function we are studying. Never enabled by default.
pub var lenient: bool = false;
/// Debug: volcar los bytes del nombre de tipo en cada lookup.
pub var dump_types: bool = false;

pub fn isTypeLookupName(name: []const u8) bool {
    return std.mem.eql(u8, name, "_swift_getTypeByMangledNameInContext") or
        std.mem.eql(u8, name, "___swift_instantiateConcreteTypeFromMangledName") or
        std.mem.eql(u8, name, "_swift_getTypeByMangledNameInContextInMetadataState");
} // top of a single 64 KiB page

fn loadN(m: *Machine, addr: u64, comptime n: usize) RunError![n]u8 {
    const a: usize = @intCast(addr);
    if (a + n > m.mem.len) return error.OutOfBounds;
    var out: [n]u8 = undefined;
    @memcpy(&out, m.mem[a .. a + n]);
    return out;
}

/// Carga de 1/2/4/8 bytes con extensión a cero.
fn loadZx(m: *Machine, addr: u64, size: u8) RunError!u64 {
    return switch (size) {
        8 => std.mem.readInt(u64, &(try loadN(m, addr, 8)), .little),
        4 => std.mem.readInt(u32, &(try loadN(m, addr, 4)), .little),
        2 => std.mem.readInt(u16, &(try loadN(m, addr, 2)), .little),
        else => (try loadN(m, addr, 1))[0],
    };
}

fn storeN(m: *Machine, addr: u64, bytes: []const u8) RunError!void {
    const a: usize = @intCast(addr);
    if (a + bytes.len > m.mem.len) return error.OutOfBounds;
    @memcpy(m.mem[a .. a + bytes.len], bytes);
    return;
}

fn shifter(value: u64, kind: u8, amount: u8, size: u8) u64 {
    if (size == 4) {
        const v: u32 = @truncate(value);
        const a5: u5 = @intCast(amount % 32);
        const r: u32 = switch (kind) {
            0 => v << a5,
            1 => v >> a5,
            2 => @bitCast(@as(i32, @bitCast(v)) >> a5),
            else => std.math.rotr(u32, v, a5),
        };
        return r;
    }
    const a6: u6 = @intCast(amount % 64);
    const r: u64 = switch (kind) {
        0 => value << a6,
        1 => value >> a6,
        2 => @bitCast(@as(i64, @bitCast(value)) >> a6),
        else => std.math.rotr(u64, value, a6),
    };
    return r;
}

fn setSubFlags(m: *Machine, a: u64, b: u64, res: u64, size: u8) void {
    const sign_mask: u64 = if (size == 8) 0x8000_0000_0000_0000 else 0x8000_0000;
    const trunc: u64 = if (size == 8) res else res & 0xFFFF_FFFF;
    m.flags.n = (trunc & sign_mask) != 0;
    m.flags.z = trunc == 0;
    const ua = if (size == 8) a else a & 0xFFFF_FFFF;
    const ub = if (size == 8) b else b & 0xFFFF_FFFF;
    m.flags.c = ua >= ub;
    const diff = (ua ^ ub) & (ua ^ trunc);
    m.flags.v = (diff & sign_mask) != 0;
}

fn setAddFlags(m: *Machine, a: u64, b: u64, res: u64, size: u8) void {
    const sign_mask: u64 = if (size == 8) 0x8000_0000_0000_0000 else 0x8000_0000;
    const trunc: u64 = if (size == 8) res else res & 0xFFFF_FFFF;
    m.flags.n = (trunc & sign_mask) != 0;
    m.flags.z = trunc == 0;
    const ua: u64 = if (size == 8) a else a & 0xFFFFFFFF;
    const ub: u64 = if (size == 8) b else b & 0xFFFFFFFF;
    // Carry = desbordamiento sin signo del ancho de la operación. Antes se
    // comparaba la suma ya envuelta con maxInt(u64): nunca era cierto en 64 bits.
    m.flags.c = if (size == 8) @addWithOverflow(ua, ub)[1] == 1 else ua + ub > 0xFFFFFFFF;
    const sum = (~(ua ^ ub)) & (ua ^ trunc);
    m.flags.v = (sum & sign_mask) != 0;
}

pub fn run(program: *const Program, mem: []u8, args: []const u64, stack_top: u64, step_limit: u64) RunError!Machine {
    var m = Machine{ .mem = mem, .sp = stack_top };
    for (args, 0..) |a, k| {
        if (k >= 31) break;
        m.x[k] = a;
    }
    if (program.funcs.len == 0) return error.NoReturn;

    var ret_stack: [max_call_depth]usize = undefined;
    var depth: usize = 0;
    m.pc = program.funcs[0].start;

    while (true) {
        if (m.pc >= program.insns.len) return error.NoReturn;
        m.steps += 1;
        if (m.steps > step_limit) return error.StepLimit;
        const insn = program.insns[m.pc];
        const pc_next = m.pc + 1;
        m.pc = pc_next;

        const rd = insn.rd;
        const rn = insn.rn;

        switch (insn.op) {
            .nop => {},
            .adr => {
                writeReg(&m, rd, insn.addr +% @as(u64, @bitCast(insn.imm)), 8);
            },
            .adrp => {
                const page = insn.addr & ~@as(u64, 0xFFF);
                writeReg(&m, rd, page +% @as(u64, @bitCast(insn.imm)), 8);
            },
            .movz => {
                const maskv: u64 = if (insn.size == 8) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFF_FFFF;
                writeReg(&m, rd, @as(u64, @bitCast(insn.imm)) & maskv, insn.size);
            },
            .movn => {
                const maskv: u64 = if (insn.size == 8) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFF_FFFF;
                writeReg(&m, rd, @as(u64, @bitCast(insn.imm)) & maskv, insn.size);
            },
            .movk => {
                const cur = readReg(&m, rd, insn.size);
                const shift: u6 = @intCast(insn.shift);
                const maskv: u64 = 0xFFFF;
                const v = (cur & ~(maskv << shift)) | ((@as(u64, @intCast(insn.imm)) & maskv) << shift);
                writeReg(&m, rd, v, insn.size);
            },
            .add_imm, .adds_imm, .sub_imm, .subs_imm => {
                const a = readRegSp(&m, rn, insn.size);
                const b: u64 = @intCast(insn.imm);
                const res = if (insn.op == .add_imm or insn.op == .adds_imm) a +% b else a -% b;
                const is_flags = insn.op == .adds_imm or insn.op == .subs_imm;
                if (is_flags) {
                    if (insn.op == .adds_imm) setAddFlags(&m, a, b, res, insn.size) else setSubFlags(&m, a, b, res, insn.size);
                }
                if (rd == 31 and !is_flags) {
                    m.sp = res;
                } else if (rd != 31) {
                    writeReg(&m, rd, res, insn.size);
                }
            },
            .add_reg, .adds_reg, .sub_reg, .subs_reg, .and_reg, .orr_reg, .eor_reg, .ands_reg => {
                // Forma extendida: Rn es SP si vale 31; forma desplazada: XZR (C2).
                const a = if (insn.reg_off) readRegSp(&m, rn, insn.size) else readReg(&m, rn, insn.size);
                const b0 = if (insn.reg_off)
                    extendedOperand(&m, insn)
                else
                    shifter(readReg(&m, insn.rm, insn.size), insn.shift, @intCast(insn.imm), insn.size);
                const b = if (insn.invert) ~b0 else b0;
                const res: u64 = switch (insn.op) {
                    .add_reg, .adds_reg => a +% b,
                    .sub_reg, .subs_reg => a -% b,
                    .and_reg, .ands_reg => a & b,
                    .orr_reg => a | b,
                    .eor_reg => a ^ b,
                    else => unreachable,
                };
                const is_flags = insn.op == .adds_reg or insn.op == .subs_reg or insn.op == .ands_reg;
                if (is_flags) {
                    if (insn.op == .ands_reg) {
                        const trunc = if (insn.size == 8) res else res & 0xFFFFFFFF;
                        const sm: u64 = if (insn.size == 8) 0x8000_0000_0000_0000 else 0x8000_0000;
                        m.flags.n = (trunc & sm) != 0;
                        m.flags.z = trunc == 0;
                        m.flags.c = false;
                        m.flags.v = false;
                    } else if (insn.op == .adds_reg) {
                        setAddFlags(&m, a, b, res, insn.size);
                    } else {
                        setSubFlags(&m, a, b, res, insn.size);
                    }
                }
                if (rd != 31) {
                    writeReg(&m, rd, res, insn.size);
                } else if (insn.reg_off and !is_flags) {
                    m.sp = if (insn.size == 8) res else res & 0xFFFFFFFF;
                }
            },
            .and_i, .orr_i, .eor_i, .ands_i => {
                const a = readReg(&m, rn, insn.size);
                const b: u64 = @bitCast(insn.imm);
                const res: u64 = switch (insn.op) {
                    .and_i, .ands_i => a & b,
                    .orr_i => a | b,
                    else => a ^ b,
                };
                if (insn.op == .ands_i) {
                    const trunc = if (insn.size == 8) res else res & 0xFFFFFFFF;
                    const sm: u64 = if (insn.size == 8) 0x8000_0000_0000_0000 else 0x8000_0000;
                    m.flags.n = (trunc & sm) != 0;
                    m.flags.z = trunc == 0;
                    m.flags.c = false;
                    m.flags.v = false;
                }
                if (rd != 31) {
                    writeReg(&m, rd, res, insn.size);
                } else if (insn.op != .ands_i) {
                    // AND/ORR/EOR inmediato escriben SP con Rd = 31.
                    m.sp = if (insn.size == 8) res else res & 0xFFFFFFFF;
                }
            },
            .ubfx, .sbfx => {
                const v = readReg(&m, rn, insn.size);
                const width: u8 = insn.shift;
                const fmask: u64 = if (width >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
                const field = (v >> @intCast(insn.imm)) & fmask;
                if (insn.op == .ubfx) {
                    writeReg(&m, rd, field, insn.size);
                } else {
                    const sh: u6 = @intCast(64 - width);
                    const se: i64 = @as(i64, @bitCast(field << sh)) >> sh;
                    writeReg(&m, rd, @bitCast(se), insn.size);
                }
            },
            .lsl_imm, .lsr_imm, .asr_imm => {
                const v = readReg(&m, rn, insn.size);
                const kind: u8 = switch (insn.op) {
                    .lsl_imm => 0,
                    .lsr_imm => 1,
                    else => 2,
                };
                writeReg(&m, rd, shifter(v, kind, @intCast(insn.imm), insn.size), insn.size);
            },
            .extr => {
                const hi = readReg(&m, rn, insn.size);
                const lo = readReg(&m, insn.rm, insn.size);
                const lsb: u32 = @intCast(insn.imm);
                const width: u32 = @as(u32, insn.size) * 8;
                const r: u64 = if (lsb == 0) lo else (lo >> @intCast(lsb)) | (hi << @intCast(width - lsb));
                writeReg(&m, rd, r, insn.size);
            },
            .sxtw => {
                const v: u32 = @truncate(readReg(&m, rn, 8));
                writeReg(&m, rd, @bitCast(@as(i64, @as(i32, @bitCast(v)))), 8);
            },
            .uxtw => {
                const v: u32 = @truncate(readReg(&m, rn, 8));
                writeReg(&m, rd, v, 8);
            },
            .mul => {
                const a = readReg(&m, rn, insn.size);
                const b = readReg(&m, insn.rm, insn.size);
                const r = if (insn.size == 8) a *% b else (a & 0xFFFFFFFF) *% (b & 0xFFFFFFFF);
                writeReg(&m, rd, r, insn.size);
            },
            .udiv, .sdiv => {
                const a = readReg(&m, rn, insn.size);
                const b = readReg(&m, insn.rm, insn.size);
                var r: u64 = 0;
                if (b != 0) {
                    if (insn.op == .udiv) {
                        r = a / b;
                    } else if (insn.size == 8) {
                        const sa: i64 = @bitCast(a);
                        const sb: i64 = @bitCast(b);
                        // INT64_MIN / -1 wraps on ARM; @divTrunc would trap.
                        r = if (sa == std.math.minInt(i64) and sb == -1) a else @bitCast(@divTrunc(sa, sb));
                    } else {
                        const sa: i32 = @bitCast(@as(u32, @truncate(a)));
                        const sb: i32 = @bitCast(@as(u32, @truncate(b)));
                        r = if (sa == std.math.minInt(i32) and sb == -1) @intCast(@as(u32, @bitCast(sa))) else @intCast(@as(u32, @bitCast(@divTrunc(sa, sb))));
                    }
                }
                writeReg(&m, rd, r, insn.size);
            },
            .madd => {
                const a = readReg(&m, rn, insn.size);
                const b = readReg(&m, insn.rm, insn.size);
                const acc = readReg(&m, insn.ra, insn.size);
                const prod = if (insn.size == 8) a *% b else (a & 0xFFFFFFFF) *% (b & 0xFFFFFFFF);
                writeReg(&m, rd, acc +% prod, insn.size);
            },
            .msub => {
                const a = readReg(&m, rn, insn.size);
                const b = readReg(&m, insn.rm, insn.size);
                const acc = readReg(&m, insn.ra, insn.size);
                const prod = if (insn.size == 8) a *% b else (a & 0xFFFFFFFF) *% (b & 0xFFFFFFFF);
                writeReg(&m, rd, acc -% prod, insn.size);
            },
            .smulh => {
                const sa: i64 = @bitCast(readReg(&m, rn, 8));
                const sb: i64 = @bitCast(readReg(&m, insn.rm, 8));
                const p: i128 = @as(i128, sa) * @as(i128, sb);
                writeReg(&m, rd, @truncate(@as(u128, @bitCast(p)) >> 64), 8);
            },
            .umulh => {
                const a = readReg(&m, rn, 8);
                const b = readReg(&m, insn.rm, 8);
                const p: u128 = @as(u128, a) * @as(u128, b);
                writeReg(&m, rd, @truncate(p >> 64), 8);
            },
            .csel, .csinc, .csinv, .csneg => {
                const taken = m.flags.eval(insn.cond);
                const a = readReg(&m, rn, insn.size);
                const b = readReg(&m, insn.rm, insn.size);
                const alt: u64 = switch (insn.op) {
                    .csel => b,
                    .csinc => b +% 1,
                    .csinv => ~b,
                    .csneg => 0 -% b,
                    else => unreachable,
                };
                writeReg(&m, rd, if (taken) a else alt, insn.size);
            },
            .ldxr => {
                const addr = readRegSp(&m, rn, 8);
                writeReg(&m, rd, try loadZx(&m, addr, insn.size), 8);
            },
            .stxr => {
                const addr = readRegSp(&m, rn, 8);
                const v = readReg(&m, insn.rd, insn.size);
                var buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &buf, v, .little);
                try storeN(&m, addr, buf[0..insn.size]);
                writeReg(&m, insn.ra, 0, 4); // success
            },
            .ldp, .stp => {
                const base = readRegSp(&m, rn, 8);
                var addr: u64 = undefined;
                var writeback: u64 = 0;
                if (insn.cond == 1) {
                    addr = base;
                    writeback = base +% @as(u64, @bitCast(insn.imm));
                } else {
                    addr = base +% @as(u64, @bitCast(insn.imm));
                    if (insn.cond == 3) writeback = addr;
                }
                if (insn.op == .stp) {
                    var buf: [8]u8 = undefined;
                    const v1 = readReg(&m, insn.rd, insn.size);
                    std.mem.writeInt(u64, &buf, v1, .little);
                    try storeN(&m, addr, buf[0..insn.size]);
                    const v2 = readReg(&m, insn.ra, insn.size);
                    std.mem.writeInt(u64, &buf, v2, .little);
                    try storeN(&m, addr + insn.size, buf[0..insn.size]);
                } else {
                    var v1: u64 = 0;
                    var v2: u64 = 0;
                    if (insn.size == 8) {
                        const a1 = try loadN(&m, addr, 8);
                        v1 = std.mem.readInt(u64, &a1, .little);
                        const a2 = try loadN(&m, addr + 8, 8);
                        v2 = std.mem.readInt(u64, &a2, .little);
                    } else {
                        const a1 = try loadN(&m, addr, 4);
                        v1 = std.mem.readInt(u32, &a1, .little);
                        const a2 = try loadN(&m, addr + 4, 4);
                        v2 = std.mem.readInt(u32, &a2, .little);
                    }
                    writeReg(&m, insn.rd, v1, 8);
                    writeReg(&m, insn.ra, v2, 8);
                }
                if (insn.cond == 1 or insn.cond == 3) {
                    if (insn.rn == 31) m.sp = writeback else m.x[insn.rn] = writeback;
                }
            },
            .ldr => {
                const addr = memAddr(&m, insn);
                const v = try loadZx(&m, addr, insn.size);
                var out = v;
                if (insn.ldopc == 2) {
                    const bits: u32 = insn.size * 8;
                    const shift: u6 = @intCast(64 - bits);
                    out = @bitCast((@as(i64, @bitCast(v << shift)) >> shift));
                } else if (insn.ldopc == 3) {
                    const bits: u32 = insn.size * 8;
                    const shift: u6 = @intCast(64 - bits);
                    const se: i64 = @as(i64, @bitCast(v << shift)) >> shift;
                    out = @as(u64, @bitCast(se)) & 0xFFFFFFFF;
                }
                writeReg(&m, rd, out, 8);
                memWriteback(&m, insn);
            },
            .str => {
                const addr = memAddr(&m, insn);
                const v = readReg(&m, rd, insn.size);
                var buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &buf, v, .little);
                try storeN(&m, addr, buf[0..insn.size]);
                memWriteback(&m, insn);
            },
            .b => {
                if (program.insnIndexAt(insn.target)) |t| {
                    m.pc = t;
                } else if (program.externalAt(insn.target)) |ei| {
                    if (!program.externals[ei].isIdentityShader()) return error.UnresolvedSymbol;
                    if (depth == 0) return m;
                    depth -= 1;
                    m.pc = ret_stack[depth];
                } else return error.OutOfBounds;
            },
            .br => {
                const t = readReg(&m, insn.rn, 8);
                m.pc = program.insnIndexAt(t) orelse return error.OutOfBounds;
            },
            .blr => {
                if (depth >= max_call_depth) return error.CallStackOverflow;
                ret_stack[depth] = pc_next;
                depth += 1;
                const t = readReg(&m, insn.rn, 8);
                m.pc = program.insnIndexAt(t) orelse return error.OutOfBounds;
            },
            .bl => {
                if (program.insnIndexAt(insn.target)) |t| {
                    if (depth >= max_call_depth) return error.CallStackOverflow;
                    ret_stack[depth] = pc_next;
                    depth += 1;
                    m.pc = t;
                } else if (program.externalAt(insn.target)) |ei| {
                    const ext = program.externals[ei];
                    if (ext.isIdentityShader()) {
                        // x0 already holds the argument
                    } else if (isTypeLookupName(ext.name)) {
                        if (dump_types) {
                            const a: usize = @intCast(m.x[0]);
                            if (a + 40 <= m.mem.len) {
                                var hx: [120]u8 = undefined;
                                var asc: [42]u8 = undefined;
                                var k: usize = 0;
                                while (k < 40) : (k += 1) {
                                    const b = m.mem[a + k];
                                    const w = std.fmt.bufPrint(hx[k * 3 ..], "{x:0>2} ", .{b}) catch break;
                                    _ = w;
                                    asc[k] = if (b >= 32 and b < 127) b else '.';
                                }
                                std.debug.print("TYPELOOKUP x0=0x{x}\n  hex {s}\n  asc {s}\n  len_x1={d} ctx={d}\n", .{
                                    m.x[0], hx[0 .. 40 * 3], asc[0..40], m.x[1], m.x[2],
                                });
                            } else {
                                std.debug.print("TYPELOOKUP x0=0x{x} (fuera de memoria)\n", .{m.x[0]});
                            }
                        }
                        const accessor = program.typeAccessorFor(m.x[0]) orelse {
                            const a: usize = @intCast(m.x[0]);
                            if (a < m.mem.len) {
                                const rest = m.mem[a..];
                                const z = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
                                std.debug.print("ip2pwa: unresolved type name @0x{x}: \"{s}\"\n", .{ m.x[0], rest[0..@min(z, 80)] });
                            } else {
                                std.debug.print("ip2pwa: unresolved type pointer 0x{x} (out of memory)\n", .{m.x[0]});
                            }
                            return error.UnresolvedSymbol;
                        };
                        const t = program.insnIndexAt(accessor) orelse return error.OutOfBounds;
                        if (depth >= max_call_depth) return error.CallStackOverflow;
                        ret_stack[depth] = pc_next;
                        depth += 1;
                        m.pc = t;
                    } else if (contracts_mod.find(ext.name)) |c| {
                        // Contratos de fixture: el interprete implementa lo mismo
                        // que declara contracts.zig, no una semantica inventada.
                        if (std.mem.eql(u8, c.symbol, "ip2pwa_pair")) {
                            m.x[1] = (m.x[0] *% 2) +% 1;
                        } else return error.UnresolvedSymbol;
                    } else if (lenient) {
                        std.debug.print("ip2pwa: [lenient] unresolved {s}\n", .{ext.name});
                    } else return error.UnresolvedSymbol;
                } else return error.OutOfBounds;
            },
            .bcond => {
                if (m.flags.eval(insn.cond)) {
                    m.pc = (program.insnIndexAt(insn.target)) orelse return error.OutOfBounds;
                }
            },
            .cbz, .cbnz => {
                const v = readReg(&m, insn.rd, insn.size);
                const is_zero = v == 0;
                const take = if (insn.op == .cbz) is_zero else !is_zero;
                if (take) {
                    m.pc = (program.insnIndexAt(insn.target)) orelse return error.OutOfBounds;
                }
            },
            .tbz, .tbnz => {
                const v = readReg(&m, insn.rd, 8);
                const bit_set = ((v >> @intCast(insn.shift)) & 1) == 1;
                const take = if (insn.op == .tbz) !bit_set else bit_set;
                if (take) {
                    m.pc = (program.insnIndexAt(insn.target)) orelse return error.OutOfBounds;
                }
            },
            .ret => {
                if (depth == 0) return m;
                depth -= 1;
                m.pc = ret_stack[depth];
            },
        }
    }
}

fn extendedOperand(m: *Machine, insn: Insn) u64 {
    const v = readReg(m, insn.rm, 8);
    const sh: u6 = @intCast(insn.imm);
    return extendValue(v, insn.opt) << sh;
}

/// ARM `ExtendReg`: option 0..3 = UXTB/UXTH/UXTW/UXTX, 4..7 = SXTB/SXTH/SXTW/SXTX (C1).
pub fn extendValue(v: u64, opt: u8) u64 {
    return switch (opt) {
        0 => v & 0xFF,
        1 => v & 0xFFFF,
        2 => v & 0xFFFF_FFFF,
        4 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(v)))))),
        5 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(v)))))),
        6 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v)))))),
        else => v, // 3 UXTX/LSL, 7 SXTX
    };
}

/// Address used by a single load/store, honouring pre/post-index.
fn memAddr(m: *Machine, insn: Insn) u64 {
    if (insn.lit) return insn.target;
    const base = readRegSp(m, insn.rn, 8);
    if (insn.reg_off) return base +% effectiveOffset(m, insn);
    const off: u64 = @bitCast(insn.imm);
    if (insn.cond == 1) return base; // post-index: access at base
    return base +% off;
}

/// Write back rn for pre/post-index forms (both end at base + imm).
fn memWriteback(m: *Machine, insn: Insn) void {
    if (insn.reg_off or insn.cond == 0) return;
    const base = readRegSp(m, insn.rn, 8);
    const off: u64 = @bitCast(insn.imm);
    const v = base +% off;
    if (insn.rn == 31) m.sp = v else m.x[insn.rn] = v;
}

fn effectiveOffset(m: *Machine, insn: Insn) u64 {
    if (!insn.reg_off) return @as(u64, @bitCast(insn.imm));
    // opt: 2 UXTW, 3 LSL, 6 SXTW, 7 SXTX (C4)
    const idx = extendValue(readReg(m, insn.rm, 8), insn.opt);
    const sh: u6 = @intCast(insn.imm);
    return idx << sh;
}

fn readReg(m: *const Machine, r: u8, size: u8) u64 {
    if (r == 31) return 0;
    const v = m.x[r];
    return if (size == 8) v else v & 0xFFFFFFFF;
}

fn readRegSp(m: *const Machine, r: u8, size: u8) u64 {
    if (r == 31) return m.sp;
    return readReg(m, r, size);
}

fn writeReg(m: *Machine, r: u8, v: u64, size: u8) void {
    if (r == 31) return;
    m.x[r] = if (size == 8) v else v & 0xFFFFFFFF;
}

test "flags: sub sets C on no-borrow" {
    var fl: Flags = .{};
    _ = &fl;
    // 5 - 3 = 2, no borrow -> C=1, Z=0, N=0
    const a: u64 = 5;
    const b: u64 = 3;
    var m = Machine{ .mem = &[_]u8{}, .sp = 0 };
    setSubFlags(&m, a, b, a -% b, 8);
    try std.testing.expect(m.flags.c);
    try std.testing.expect(!m.flags.z);
    try std.testing.expect(!m.flags.n);
}

test "hi condition is unsigned greater" {
    var m = Machine{ .mem = &[_]u8{}, .sp = 0 };
    setSubFlags(&m, 4, 3, 1, 8);
    try std.testing.expect(m.flags.eval(0x8)); // hi
    setSubFlags(&m, 3, 3, 0, 8);
    try std.testing.expect(!m.flags.eval(0x8));
}

const testing = std.testing;

test "LDR literal 64-bit: direccion PC-relativa resuelta en decode" {
    // 0x581DFFE0 == `ldr x0, #0x3bffc` en 0x15a94 (accessor real de AppModel).
    const insn = try decode(0x581DFFE0, 0x15a94);
    try testing.expectEqual(Op.ldr, insn.op);
    try testing.expect(insn.lit);
    try testing.expectEqual(@as(u8, 0), insn.rd);
    try testing.expectEqual(@as(u8, 8), insn.size);
    try testing.expectEqual(@as(u64, 0x15a94 + 0x3bffc), insn.target);
}

test "LDR literal 32-bit zero-extiende y LDRSW firma" {
    const w32: u32 = (0b00 << 30) | (0b011 << 27) | (4 << 5) | 3; // ldr w3, #16
    const i32i = try decode(w32, 0x1000);
    try testing.expectEqual(@as(u8, 4), i32i.size);
    try testing.expectEqual(@as(u2, 1), i32i.ldopc);
    try testing.expectEqual(@as(u64, 0x1010), i32i.target);

    const wsw: u32 = (0b10 << 30) | (0b011 << 27) | (4 << 5) | 3; // ldrsw x3, #16
    const isw = try decode(wsw, 0x2000);
    try testing.expectEqual(@as(u8, 4), isw.size);
    try testing.expectEqual(@as(u2, 2), isw.ldopc);
    try testing.expectEqual(@as(u64, 0x2010), isw.target);
}

test "LDR literal negativo apunta hacia atras; PRFM se rechaza" {
    const wneg: u32 = (0b01 << 30) | (0b011 << 27) | @as(u32, @bitCast(@as(i32, -4) & 0x7FFFF)) << 5 | 1;
    const ineg = try decode(wneg, 0x3000);
    try testing.expectEqual(@as(u64, 0x2ff0), ineg.target);

    const prfm: u32 = (0b11 << 30) | (0b011 << 27) | (4 << 5) | 0;
    try testing.expectError(error.Unsupported, decode(prfm, 0x4000));
}
