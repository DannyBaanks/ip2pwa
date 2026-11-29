//! ARM64 -> WebAssembly AOT translation (Camino A).
//!
//! Strategy: block-dispatch. Every basic block becomes a guarded region inside
//! a `loop`, selected by a `pc` local. This is deliberately the simplest
//! correct structuring: no CFG relooping, no attempt to be clever. It trades
//! speed for the property that any CFG the interpreter accepts, the translated
//! module also accepts.
const std = @import("std");
const a64 = @import("a64.zig");
const image_layout = @import("image.zig");

pub const WasmError = error{
    Unsupported,
    TooManyBlocks,
    OutOfTemps,
};

// ---- local layout -----------------------------------------------------------
//  0..2   params  (x0, x1, x2)
//  3..30  x3..x30
//  31     sp           (i64)
//  32     pc           (i32)
//  33..36 n, z, c, v   (i32)
//  37..42 t0..t5       (i64)
const L_SP: u32 = 31;
const L_PC: u32 = 32;
const L_N: u32 = 33;
const L_Z: u32 = 34;
const L_C: u32 = 35;
const L_V: u32 = 36;
const T0: u32 = 37;
const T1: u32 = 38;
const T2: u32 = 39;
const T3: u32 = 40;
const T4: u32 = 41;
const T5: u32 = 42;

// ---- opcodes ---------------------------------------------------------------
const op_block: u8 = 0x02;
const op_loop: u8 = 0x03;
const op_if: u8 = 0x04;
const op_else: u8 = 0x05;
const op_end: u8 = 0x0B;
const op_br: u8 = 0x0C;
const op_br_if: u8 = 0x0D;
const op_drop: u8 = 0x1A;
const op_select: u8 = 0x1B;
const op_local_get: u8 = 0x20;
const op_local_set: u8 = 0x21;
const op_local_tee: u8 = 0x22;
const op_i32_const: u8 = 0x41;
const op_i64_const: u8 = 0x42;
const op_i32_eqz: u8 = 0x45;
const op_i32_eq: u8 = 0x46;
const op_i32_ne: u8 = 0x47;
const op_i32_lt_s: u8 = 0x48;
const op_i32_lt_u: u8 = 0x49;
const op_i32_gt_s: u8 = 0x4A;
const op_i32_gt_u: u8 = 0x4B;
const op_i32_ge_s: u8 = 0x4E;
const op_i32_ge_u: u8 = 0x4F;
const op_i64_eqz: u8 = 0x50;
const op_i64_eq: u8 = 0x51;
const op_i64_ne: u8 = 0x52;
const op_i64_lt_s: u8 = 0x53;
const op_i64_lt_u: u8 = 0x54;
const op_i64_gt_s: u8 = 0x55;
const op_i64_ge_s: u8 = 0x59;
const op_i64_ge_u: u8 = 0x5A;
const op_i32_add: u8 = 0x6A;
const op_i32_sub: u8 = 0x6B;
const op_i32_and: u8 = 0x71;
const op_i32_or: u8 = 0x72;
const op_i32_xor: u8 = 0x73;
const op_i32_shl: u8 = 0x74;
const op_i32_shr_s: u8 = 0x75;
const op_i32_shr_u: u8 = 0x76;
const op_i32_rotl: u8 = 0x77;
const op_i32_rotr: u8 = 0x78;
const op_i64_add: u8 = 0x7C;
const op_i64_sub: u8 = 0x7D;
const op_i64_mul: u8 = 0x7E;
const op_i64_div_s: u8 = 0x7F;
const op_i64_div_u: u8 = 0x80;
const op_i64_and: u8 = 0x83;
const op_i64_or: u8 = 0x84;
const op_i64_xor: u8 = 0x85;
const op_i64_shl: u8 = 0x86;
const op_i64_shr_s: u8 = 0x87;
const op_i64_shr_u: u8 = 0x88;
const op_i64_rotl: u8 = 0x89;
const op_i64_rotr: u8 = 0x8A;
const op_i32_load: u8 = 0x28;
const op_i64_load: u8 = 0x29;
const op_i32_load8_u: u8 = 0x2D;
const op_i32_load16_u: u8 = 0x2F;
const op_i32_store: u8 = 0x36;
const op_i64_store: u8 = 0x37;
const op_i32_store8: u8 = 0x3A;
const op_i32_store16: u8 = 0x3B;
const op_i32_wrap_i64: u8 = 0xA7;
const op_i32_extend8_s: u8 = 0xC0;
const op_i32_extend16_s: u8 = 0xC1;
const op_i64_extend_i32_s: u8 = 0xAC;
const op_i64_extend_i32_u: u8 = 0xAD;

const EMITTER = struct {};

const Emitter = struct {
    alloc: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    depth: u32 = 0,
    loop_depth: u32 = 0,
    exit_depth: u32 = 0,

    fn deinit(self: *Emitter) void {
        self.code.deinit(self.alloc);
    }

    fn byte(self: *Emitter, b: u8) !void {
        try self.code.append(self.alloc, b);
    }

    fn uleb(self: *Emitter, v_in: u32) !void {
        var v = v_in;
        while (true) {
            var b: u8 = @intCast(v & 0x7F);
            v >>= 7;
            if (v != 0) b |= 0x80;
            try self.byte(b);
            if (v == 0) break;
        }
    }

    fn sleb(self: *Emitter, v_in: i64) !void {
        var v = v_in;
        while (true) {
            const b: u8 = @intCast(v & 0x7F);
            v >>= 7;
            const sign = (b & 0x40) != 0;
            if ((v == 0 and !sign) or (v == -1 and sign)) {
                try self.byte(b);
                break;
            }
            try self.byte(b | 0x80);
        }
    }

    fn i64c(self: *Emitter, v: i64) !void {
        try self.byte(op_i64_const);
        try self.sleb(v);
    }

    fn i32c(self: *Emitter, v: i32) !void {
        try self.byte(op_i32_const);
        try self.sleb(v);
    }

    fn get(self: *Emitter, local: u32) !void {
        try self.byte(op_local_get);
        try self.uleb(local);
    }

    fn set(self: *Emitter, local: u32) !void {
        try self.byte(op_local_set);
        try self.uleb(local);
    }

    fn op(self: *Emitter, opcode: u8) !void {
        try self.byte(opcode);
    }

    fn brTo(self: *Emitter, target_depth: u32) !void {
        try self.byte(op_br);
        try self.uleb(self.depth - target_depth);
    }

    // ---- value access ------------------------------------------------------

    fn getReg(self: *Emitter, r: u8) !void {
        if (r == 31) {
            try self.i64c(0);
        } else {
            try self.get(r);
        }
    }

    fn getRegSp(self: *Emitter, r: u8) !void {
        if (r == 31) try self.get(L_SP) else try self.get(r);
    }

    /// Value of a register, zero-extended from `size`.
    fn getRegSized(self: *Emitter, r: u8, size: u8) !void {
        try self.getReg(r);
        if (size == 4) {
            try self.op(op_i32_wrap_i64);
            try self.op(op_i64_extend_i32_u);
        }
    }

    /// Write the i64 value on the stack into rd, truncating per `size`.
    fn setReg(self: *Emitter, rd: u8, size: u8) !void {
        if (size == 4) {
            try self.op(op_i32_wrap_i64);
            try self.op(op_i64_extend_i32_u);
        }
        if (rd == 31) try self.op(op_drop) else try self.set(rd);
    }

    /// Consume a produced value for rd, dropping it when rd is xzr/wzr.
    fn finish(self: *Emitter, rd: u8) !void {
        if (rd == 31) try self.op(op_drop) else try self.set(rd);
    }

    fn storeTemp(self: *Emitter, t: u32) !void {
        try self.set(t);
    }

    // ---- shifted operand ---------------------------------------------------

    fn emitShift(self: *Emitter, kind: u8, amount: u8, size: u8) !void {
        if (size == 4) {
            switch (kind) {
                0 => try self.op(op_i32_shl),
                1 => try self.op(op_i32_shr_u),
                2 => try self.op(op_i32_shr_s),
                else => try self.op(op_i32_rotr),
            }
        } else {
            switch (kind) {
                0 => try self.op(op_i64_shl),
                1 => try self.op(op_i64_shr_u),
                2 => try self.op(op_i64_shr_s),
                else => try self.op(op_i64_rotr),
            }
        }
        _ = amount;
    }

    /// Extend(Rm) << imm3 for the extended-register add/sub forms.
    fn emitExtendedReg(self: *Emitter, insn: a64.Insn) !void {
        try self.getReg(insn.rm);
        switch (insn.opt) {
            0 => {
                try self.i64c(0xFF);
                try self.op(op_i64_and);
            },
            1 => {
                try self.i64c(0xFFFF);
                try self.op(op_i64_and);
            },
            2 => {
                try self.op(op_i32_wrap_i64);
                try self.op(op_i64_extend_i32_u);
            },
            3 => {
                try self.op(op_i32_wrap_i64);
                try self.op(op_i32_extend8_s);
                try self.op(op_i64_extend_i32_s);
            },
            4 => {
                try self.op(op_i32_wrap_i64);
                try self.op(op_i32_extend16_s);
                try self.op(op_i64_extend_i32_s);
            },
            5 => {
                try self.op(op_i32_wrap_i64);
                try self.op(op_i64_extend_i32_s);
            },
            else => {}, // UXTX / SXTX
        }
        if (insn.imm != 0) {
            try self.i64c(insn.imm);
            try self.op(op_i64_shl);
        }
    }

    fn emitShiftedReg(self: *Emitter, rm: u8, kind: u8, amount: u8, size: u8) !void {
        try self.getReg(rm);
        if (amount == 0 and kind == 0) {
            if (size == 4) {
                try self.op(op_i32_wrap_i64);
                try self.op(op_i64_extend_i32_u);
            }
            return;
        }
        if (size == 4) {
            try self.op(op_i32_wrap_i64);
            try self.i32c(@intCast(amount % 32));
            try self.emitShift(kind, amount, 4);
            try self.op(op_i64_extend_i32_u);
        } else {
            try self.i64c(@intCast(amount % 64));
            try self.emitShift(kind, amount, 8);
        }
    }

    /// Same shift applied to the value already on the stack (i64).
    fn applyShiftToTop(self: *Emitter, kind: u8, amount: u8, size: u8) !void {
        if (size == 4) {
            try self.op(op_i32_wrap_i64);
            try self.i32c(@intCast(amount % 32));
            try self.emitShift(kind, amount, 4);
            try self.op(op_i64_extend_i32_u);
        } else {
            try self.i64c(@intCast(amount % 64));
            try self.emitShift(kind, amount, 8);
        }
    }

    // ---- flags -------------------------------------------------------------

    fn emitCond(self: *Emitter, cond: u8) !void {
        switch (cond) {
            0x0 => try self.get(L_Z),
            0x1 => {
                try self.get(L_Z);
                try self.op(op_i32_eqz);
            },
            0x2 => try self.get(L_C),
            0x3 => {
                try self.get(L_C);
                try self.op(op_i32_eqz);
            },
            0x4 => try self.get(L_N),
            0x5 => {
                try self.get(L_N);
                try self.op(op_i32_eqz);
            },
            0x6 => try self.get(L_V),
            0x7 => {
                try self.get(L_V);
                try self.op(op_i32_eqz);
            },
            0x8 => { // hi
                try self.get(L_C);
                try self.get(L_Z);
                try self.op(op_i32_eqz);
                try self.op(op_i32_and);
            },
            0x9 => { // ls
                try self.get(L_C);
                try self.op(op_i32_eqz);
                try self.get(L_Z);
                try self.op(op_i32_or);
            },
            0xA => { // ge
                try self.get(L_N);
                try self.get(L_V);
                try self.op(op_i32_eq);
            },
            0xB => { // lt
                try self.get(L_N);
                try self.get(L_V);
                try self.op(op_i32_ne);
            },
            0xC => { // gt
                try self.get(L_Z);
                try self.op(op_i32_eqz);
                try self.get(L_N);
                try self.get(L_V);
                try self.op(op_i32_eq);
                try self.op(op_i32_and);
            },
            0xD => { // le
                try self.get(L_Z);
                try self.get(L_N);
                try self.get(L_V);
                try self.op(op_i32_ne);
                try self.op(op_i32_or);
            },
            else => try self.i32c(1),
        }
    }

    /// Set NZCV from (a = t1, b = t2, res = t0).
    fn emitSubFlags(self: *Emitter, size: u8) !void {
        if (size == 8) {
            try self.get(T0);
            try self.i64c(0);
            try self.op(op_i64_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.op(op_i64_eqz);
            try self.set(L_Z);
            try self.get(T1);
            try self.get(T2);
            try self.op(op_i64_ge_u);
            try self.set(L_C);
            // V = ((a ^ b) & (a ^ res)) < 0
            try self.get(T1);
            try self.get(T2);
            try self.op(op_i64_xor);
            try self.get(T1);
            try self.get(T0);
            try self.op(op_i64_xor);
            try self.op(op_i64_and);
            try self.i64c(0);
            try self.op(op_i64_lt_s);
            try self.set(L_V);
        } else {
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.i32c(0);
            try self.op(op_i32_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_eqz);
            try self.set(L_Z);
            try self.get(T1);
            try self.op(op_i32_wrap_i64);
            try self.get(T2);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_ge_u);
            try self.set(L_C);
            try self.get(T1);
            try self.op(op_i32_wrap_i64);
            try self.get(T2);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_xor);
            try self.get(T1);
            try self.op(op_i32_wrap_i64);
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_xor);
            try self.op(op_i32_and);
            try self.i32c(0);
            try self.op(op_i32_lt_s);
            try self.set(L_V);
        }
    }

    fn emitAddFlags(self: *Emitter, size: u8) !void {
        if (size == 8) {
            try self.get(T0);
            try self.i64c(0);
            try self.op(op_i64_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.op(op_i64_eqz);
            try self.set(L_Z);
            // C = res < a  (unsigned carry)
            try self.get(T0);
            try self.get(T1);
            try self.op(op_i64_lt_u);
            try self.set(L_C);
            // V = ((~(a ^ b)) & (a ^ res)) < 0
            try self.get(T1);
            try self.get(T2);
            try self.op(op_i64_xor);
            try self.i64c(-1);
            try self.op(op_i64_xor);
            try self.get(T1);
            try self.get(T0);
            try self.op(op_i64_xor);
            try self.op(op_i64_and);
            try self.i64c(0);
            try self.op(op_i64_lt_s);
            try self.set(L_V);
        } else {
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.i32c(0);
            try self.op(op_i32_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_eqz);
            try self.set(L_Z);
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.get(T1);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_lt_u);
            try self.set(L_C);
            try self.get(T1);
            try self.op(op_i32_wrap_i64);
            try self.get(T2);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_xor);
            try self.i32c(-1);
            try self.op(op_i32_xor);
            try self.get(T1);
            try self.op(op_i32_wrap_i64);
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_xor);
            try self.op(op_i32_and);
            try self.i32c(0);
            try self.op(op_i32_lt_s);
            try self.set(L_V);
        }
    }

    fn emitLogicalFlags(self: *Emitter, size: u8) !void {
        if (size == 8) {
            try self.get(T0);
            try self.i64c(0);
            try self.op(op_i64_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.op(op_i64_eqz);
        } else {
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.i32c(0);
            try self.op(op_i32_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.op(op_i32_wrap_i64);
            try self.op(op_i32_eqz);
        }
        try self.set(L_Z);
        try self.i32c(0);
        try self.set(L_C);
        try self.i32c(0);
        try self.set(L_V);
    }

    // ---- memory ------------------------------------------------------------

    fn emitAddrOf(self: *Emitter, insn: a64.Insn) !void {
        if (!insn.reg_off) return self.emitAddr(insn.rn, insn.imm);
        try self.getRegSp(insn.rn);
        try self.getReg(insn.rm);
        if (insn.opt == 2) {
            try self.op(op_i32_wrap_i64);
            try self.op(op_i64_extend_i32_u);
        }
        if (insn.imm != 0) {
            try self.i64c(insn.imm);
            try self.op(op_i64_shl);
        }
        try self.op(op_i64_add);
        try self.op(op_i32_wrap_i64);
    }

    fn emitAddr(self: *Emitter, rn: u8, imm: i64) !void {
        try self.getRegSp(rn);
        if (imm != 0) {
            try self.i64c(imm);
            try self.op(op_i64_add);
        }
        try self.op(op_i32_wrap_i64);
    }

    fn emitLoad(self: *Emitter, insn: a64.Insn) !void {
        try self.emitAddrOf(insn);
        switch (insn.size) {
            8 => {
                try self.byte(op_i64_load);
                try self.uleb(3);
                try self.uleb(0);
                try self.finish(insn.rd);
            },
            4 => {
                try self.byte(op_i32_load);
                try self.uleb(2);
                try self.uleb(0);
                try self.op(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
            2 => {
                try self.byte(op_i32_load16_u);
                try self.uleb(1);
                try self.uleb(0);
                try self.op(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
            else => {
                try self.byte(op_i32_load8_u);
                try self.uleb(0);
                try self.uleb(0);
                try self.op(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
        }
    }

    fn emitStore(self: *Emitter, insn: a64.Insn) !void {
        try self.emitAddrOf(insn);
        try self.getReg(insn.rd);
        switch (insn.size) {
            8 => {
                try self.byte(op_i64_store);
                try self.uleb(3);
                try self.uleb(0);
            },
            4 => {
                try self.op(op_i32_wrap_i64);
                try self.byte(op_i32_store);
                try self.uleb(2);
                try self.uleb(0);
            },
            2 => {
                try self.op(op_i32_wrap_i64);
                try self.byte(op_i32_store16);
                try self.uleb(1);
                try self.uleb(0);
            },
            else => {
                try self.op(op_i32_wrap_i64);
                try self.byte(op_i32_store8);
                try self.uleb(0);
                try self.uleb(0);
            },
        }
    }

    // ---- division (ARM returns 0 on divide-by-zero; wasm traps) -------------
    fn emitDiv(self: *Emitter, insn: a64.Insn) !void {
        try self.getRegSized(insn.rn, insn.size);
        try self.set(T1);
        try self.getRegSized(insn.rm, insn.size);
        try self.set(T2);
        try self.get(T2);
        if (insn.size == 8) {
            try self.op(op_i64_eqz);
        } else {
            try self.op(op_i32_wrap_i64);
            try self.op(0x45); // i32.eqz
        }
        try self.byte(op_if);
        if (insn.size == 8) try self.byte(0x7E) else try self.byte(0x7F);
        self.depth += 1;
        try self.i64c(0);
        try self.byte(op_else);
        if (insn.size == 8) {
            try self.get(T1);
            try self.get(T2);
            try self.op(if (insn.op == .udiv) op_i64_div_u else op_i64_div_s);
        } else {
            try self.get(T1);
            try self.op(op_i32_wrap_i64);
            try self.get(T2);
            try self.op(op_i32_wrap_i64);
            try self.op(if (insn.op == .udiv) 0x6E else 0x6D);
            try self.op(op_i64_extend_i32_u);
        }
        try self.byte(op_end);
        self.depth -= 1;
        try self.setReg(insn.rd, if (insn.size == 8) 8 else 8);
    }

    // ---- umulh -------------------------------------------------------------
    // 64x64 -> high 64 via 32-bit split. Exact; verified against the interpreter.
    fn emitUmulh(self: *Emitter, insn: a64.Insn) !void {
        // t1 = a, t2 = b
        try self.getReg(insn.rn);
        try self.set(T1);
        try self.getReg(insn.rm);
        try self.set(T2);
        // p0 = (a & 0xffffffff) * (b & 0xffffffff)  -> t3
        try self.get(T1);
        try self.i64c(0xFFFFFFFF);
        try self.op(op_i64_and);
        try self.get(T2);
        try self.i64c(0xFFFFFFFF);
        try self.op(op_i64_and);
        try self.op(op_i64_mul);
        try self.set(T3);
        // p1 = (a >> 32) * (b & 0xffffffff) -> t4
        try self.get(T1);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.get(T2);
        try self.i64c(0xFFFFFFFF);
        try self.op(op_i64_and);
        try self.op(op_i64_mul);
        try self.set(T4);
        // p2 = (a & 0xffffffff) * (b >> 32) -> t5
        try self.get(T1);
        try self.i64c(0xFFFFFFFF);
        try self.op(op_i64_and);
        try self.get(T2);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.op(op_i64_mul);
        try self.set(T5);
        // p3 = (a >> 32) * (b >> 32) -> t1 (reuse, a no longer needed)
        try self.get(T1);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.get(T2);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.op(op_i64_mul);
        try self.set(T1);
        // mid = (p0 >> 32) + (p1 & m) + (p2 & m)   -> t2
        try self.get(T3);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.get(T4);
        try self.i64c(0xFFFFFFFF);
        try self.op(op_i64_and);
        try self.op(op_i64_add);
        try self.get(T5);
        try self.i64c(0xFFFFFFFF);
        try self.op(op_i64_and);
        try self.op(op_i64_add);
        try self.set(T2);
        // result = p3 + (p1 >> 32) + (p2 >> 32) + (mid >> 32)
        try self.get(T1);
        try self.get(T4);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.op(op_i64_add);
        try self.get(T5);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.op(op_i64_add);
        try self.get(T2);
        try self.i64c(32);
        try self.op(op_i64_shr_u);
        try self.op(op_i64_add);
        try self.finish(insn.rd);
    }

    // ---- one instruction ---------------------------------------------------

    fn emitInsn(self: *Emitter, insn: a64.Insn) !void {
        switch (insn.op) {
            .nop => {},
            .adr => {
                try self.i64c(@bitCast(insn.addr +% @as(u64, @bitCast(insn.imm))));
                try self.set(insn.rd);
            },
            .adrp => {
                const page = insn.addr & ~@as(u64, 0xFFF);
                try self.i64c(@bitCast(page +% @as(u64, @bitCast(insn.imm))));
                try self.set(insn.rd);
            },
            .movz, .movn => {
                try self.i64c(insn.imm);
                try self.setReg(insn.rd, insn.size);
            },
            .movk => {
                const shift: u6 = @intCast(insn.shift);
                try self.get(insn.rd);
                try self.i64c(@bitCast(~(@as(u64, 0xFFFF) << shift)));
                try self.op(op_i64_and);
                try self.i64c(@as(i64, @intCast((@as(u64, @intCast(insn.imm)) & 0xFFFF) << shift)));
                try self.op(op_i64_or);
                try self.setReg(insn.rd, insn.size);
            },
            .sxtw => {
                try self.getReg(insn.rn);
                try self.op(op_i32_wrap_i64);
                try self.op(op_i64_extend_i32_s);
                try self.finish(insn.rd);
            },
            .uxtw => {
                try self.getReg(insn.rn);
                try self.op(op_i32_wrap_i64);
                try self.op(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
            .and_i, .orr_i, .eor_i, .ands_i => {
                try self.getRegSized(insn.rn, insn.size);
                try self.set(T1);
                try self.i64c(insn.imm);
                try self.set(T2);
                try self.get(T1);
                try self.get(T2);
                switch (insn.op) {
                    .and_i, .ands_i => try self.op(op_i64_and),
                    .orr_i => try self.op(op_i64_or),
                    else => try self.op(op_i64_xor),
                }
                try self.set(T0);
                if (insn.op == .ands_i) try self.emitLogicalFlags(insn.size);
                if (insn.rd != 31) {
                    try self.get(T0);
                    try self.setReg(insn.rd, insn.size);
                }
            },
            .lsl_imm, .lsr_imm, .asr_imm, .ror_imm => {
                const kind: u8 = switch (insn.op) {
                    .lsl_imm => 0,
                    .lsr_imm => 1,
                    .asr_imm => 2,
                    else => 3,
                };
                try self.getReg(insn.rn);
                try self.applyShiftToTop(kind, @intCast(insn.imm), insn.size);
                try self.finish(insn.rd);
            },
            .add_imm, .sub_imm, .adds_imm, .subs_imm => {
                try self.getRegSp(insn.rn);
                try self.set(T1);
                try self.i64c(insn.imm);
                try self.set(T2);
                try self.get(T1);
                try self.get(T2);
                if (insn.op == .add_imm or insn.op == .adds_imm) {
                    try self.op(op_i64_add);
                } else {
                    try self.op(op_i64_sub);
                }
                try self.set(T0);
                const is_flags = insn.op == .adds_imm or insn.op == .subs_imm;
                if (!is_flags) {
                    if (insn.rd == 31) {
                        try self.get(T0);
                        try self.set(L_SP);
                    } else {
                        try self.get(T0);
                        try self.setReg(insn.rd, insn.size);
                    }
                } else {
                    if (insn.op == .adds_imm) try self.emitAddFlags(insn.size) else try self.emitSubFlags(insn.size);
                    if (insn.rd != 31) {
                        try self.get(T0);
                        try self.setReg(insn.rd, insn.size);
                    }
                }
            },
            .add_reg, .sub_reg, .adds_reg, .subs_reg, .and_reg, .orr_reg, .eor_reg, .ands_reg => {
                try self.getRegSized(insn.rn, insn.size);
                try self.set(T1);
                if (insn.reg_off) {
                    try self.emitExtendedReg(insn);
                } else {
                    try self.emitShiftedReg(insn.rm, insn.shift, @intCast(insn.imm), insn.size);
                }
                try self.set(T2);
                try self.get(T1);
                try self.get(T2);
                const is_sub = insn.op == .sub_reg or insn.op == .subs_reg;
                const is_logic = insn.op == .and_reg or insn.op == .orr_reg or insn.op == .eor_reg or insn.op == .ands_reg;
                if (is_sub) {
                    try self.op(op_i64_sub);
                } else if (is_logic) {
                    if (insn.op == .and_reg or insn.op == .ands_reg) {
                        try self.op(op_i64_and);
                    } else if (insn.op == .orr_reg) {
                        try self.op(op_i64_or);
                    } else {
                        try self.op(op_i64_xor);
                    }
                } else {
                    try self.op(op_i64_add);
                }
                try self.set(T0);
                const is_flags = insn.op == .adds_reg or insn.op == .subs_reg or insn.op == .ands_reg;
                if (is_flags) {
                    if (insn.op == .ands_reg) try self.emitLogicalFlags(insn.size) else if (insn.op == .adds_reg) try self.emitAddFlags(insn.size) else try self.emitSubFlags(insn.size);
                }
                if (insn.rd != 31) {
                    try self.get(T0);
                    try self.setReg(insn.rd, insn.size);
                }
            },
            .udiv, .sdiv => try self.emitDiv(insn),
            .mul => {
                try self.getRegSized(insn.rn, insn.size);
                try self.getRegSized(insn.rm, insn.size);
                try self.op(op_i64_mul);
                try self.setReg(insn.rd, insn.size);
            },
            .madd => {
                try self.getRegSized(insn.rn, insn.size);
                try self.getRegSized(insn.rm, insn.size);
                try self.op(op_i64_mul);
                try self.getRegSized(insn.ra, insn.size);
                try self.op(op_i64_add);
                try self.setReg(insn.rd, insn.size);
            },
            .msub => {
                try self.getRegSized(insn.rn, insn.size);
                try self.getRegSized(insn.rm, insn.size);
                try self.op(op_i64_mul);
                try self.getRegSized(insn.ra, insn.size);
                // stack: prod, acc -> want acc - prod
                try self.set(T1); // acc
                try self.set(T2); // prod
                try self.get(T1);
                try self.get(T2);
                try self.op(op_i64_sub);
                try self.setReg(insn.rd, insn.size);
            },
            .umulh => try self.emitUmulh(insn),
            .csel, .csinc, .csinv, .csneg => {
                try self.getRegSized(insn.rn, insn.size);
                try self.getRegSized(insn.rm, insn.size);
                switch (insn.op) {
                    .csel => {},
                    .csinc => {
                        try self.i64c(1);
                        try self.op(op_i64_add);
                    },
                    .csinv => {
                        try self.i64c(-1);
                        try self.op(op_i64_xor);
                    },
                    .csneg => {
                        try self.i64c(0);
                        try self.op(op_i64_sub);
                    },
                    else => unreachable,
                }
                try self.emitCond(insn.cond);
                try self.op(op_select);
                try self.setReg(insn.rd, insn.size);
            },
            .ldr => try self.emitLoad(insn),
            .str => try self.emitStore(insn),
            .ret => {
                if (insn.rn != 30 and insn.rn != 31) {
                    try self.getReg(insn.rn);
                    try self.set(0);
                }
                try self.brTo(self.exit_depth);
            },
            .b, .bl, .bcond, .cbz, .cbnz, .tbz, .tbnz => return error.Unsupported, // handled by block emitter
        }
    }
};

fn blockOf(program: *const a64.Program, insn_idx: usize) !u32 {
    for (program.block_starts, 0..) |s, i| {
        if (s == insn_idx) return @intCast(i);
    }
    return error.Unsupported;
}

fn emitTerminator(e: *Emitter, program: *const a64.Program, idx: usize, block_end: usize) !void {
    const insn = program.insns[idx];
    switch (insn.op) {
        .ret => try e.brTo(e.exit_depth),
        .bl => return error.Unsupported,
        .b => {
            const t_idx = program.indexOfAddr(insn.target) orelse return error.Unsupported;
            const t = try blockOf(program, t_idx);
            try e.i32c(@intCast(t));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
        },
        .bcond, .cbz, .cbnz, .tbz, .tbnz => {
            const t_idx = program.indexOfAddr(insn.target) orelse return error.Unsupported;
            const t = try blockOf(program, t_idx);
            switch (insn.op) {
                .bcond => try e.emitCond(insn.cond),
                .cbz, .cbnz => {
                    try e.getRegSized(insn.rd, insn.size);
                    try e.i64c(0);
                    try e.op(if (insn.op == .cbz) op_i64_eq else op_i64_ne);
                },
                .tbz, .tbnz => {
                    try e.getReg(insn.rd);
                    try e.i64c(@intCast(insn.shift));
                    try e.op(op_i64_shr_u);
                    try e.i64c(1);
                    try e.op(op_i64_and);
                    try e.i64c(1);
                    try e.op(if (insn.op == .tbz) op_i64_ne else op_i64_eq);
                },
                else => unreachable,
            }
            try e.byte(op_if);
            try e.byte(0x40);
            e.depth += 1;
            try e.i32c(@intCast(t));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
            try e.byte(op_end);
            e.depth -= 1;
            // fallthrough
            const ft = try blockOf(program, block_end);
            try e.i32c(@intCast(ft));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
        },
        else => return error.Unsupported,
    }
}

pub const TranslateStats = struct {
    insns: usize,
    blocks: usize,
};

/// Emit a complete wasm module that exports `run(a, b, c) -> i64` and `memory`.
pub fn emitModule(
    alloc: std.mem.Allocator,
    program: *const a64.Program,
    img: *const image_layout.Layout,
    nargs: usize,
) !struct { bytes: []u8, stats: TranslateStats } {
    _ = nargs; // param arity is fixed at 3 for phase 3

    var e = Emitter{ .alloc = alloc };
    defer e.deinit();

    // prologue
    try e.i64c(@intCast(img.stack_top));
    try e.set(L_SP);
    try e.i32c(0);
    try e.set(L_PC);

    try e.byte(op_block);
    try e.byte(0x40);
    e.depth = 1;
    e.exit_depth = 1;
    try e.byte(op_loop);
    try e.byte(0x40);
    e.depth = 2;
    e.loop_depth = 2;

    const starts = program.block_starts;
    for (starts, 0..) |start_idx, bi| {
        const end_idx = if (bi + 1 < starts.len) starts[bi + 1] else program.insns.len;
        try e.i32c(@intCast(bi));
        try e.get(L_PC);
        try e.op(op_i32_eq);
        try e.byte(op_if);
        try e.byte(0x40);
        e.depth += 1;

        var k = start_idx;
        while (k < end_idx) : (k += 1) {
            const insn = program.insns[k];
            if (insn.isTerminator()) {
                try emitTerminator(&e, program, k, if (k + 1 < program.insns.len) k + 1 else end_idx);
                break;
            }
            try e.emitInsn(insn);
        } else {
            // ran off the block without a terminator: impossible for a well
            // formed block partition, but fail loudly rather than fall through
            return error.Unsupported;
        }

        try e.byte(op_end);
        e.depth -= 1;
    }

    try e.byte(op_end); // loop
    e.depth -= 1;
    try e.byte(op_end); // block
    e.depth -= 1;

    // return x0
    try e.get(0);
    try e.byte(op_end);

    const body = e.code.items;

    var module: std.ArrayList(u8) = .empty;
    errdefer module.deinit(alloc);

    // magic + version
    try module.appendSlice(alloc, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // type section: (i64,i64,i64) -> i64
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 1); // count
        try sec.append(alloc, 0x60);
        try ulebList(&sec, alloc, 3);
        try sec.appendSlice(alloc, &[_]u8{ 0x7E, 0x7E, 0x7E });
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x7E);
        try appendSection(&module, alloc, 1, sec.items);
    }

    // function section
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 1);
        try ulebList(&sec, alloc, 0);
        try appendSection(&module, alloc, 3, sec.items);
    }

    // memory section: enough pages for image + stack
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x00);
        try ulebList(&sec, alloc, img.pages());
        try appendSection(&module, alloc, 5, sec.items);
    }

    // export section
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 2);
        try ulebList(&sec, alloc, 3);
        try sec.appendSlice(alloc, "run");
        try sec.append(alloc, 0x00);
        try ulebList(&sec, alloc, 0);
        try ulebList(&sec, alloc, 6);
        try sec.appendSlice(alloc, "memory");
        try sec.append(alloc, 0x02);
        try ulebList(&sec, alloc, 0);
        try appendSection(&module, alloc, 7, sec.items);
    }

    // code section
    {
        var body_full: std.ArrayList(u8) = .empty;
        defer body_full.deinit(alloc);
        // locals: 28 x i64 (x3..x30), 1 x i64 (sp), 5 x i32, 6 x i64 temps
        try ulebList(&body_full, alloc, 4);
        try ulebList(&body_full, alloc, 28);
        try body_full.append(alloc, 0x7E);
        try ulebList(&body_full, alloc, 1);
        try body_full.append(alloc, 0x7E);
        try ulebList(&body_full, alloc, 5);
        try body_full.append(alloc, 0x7F);
        try ulebList(&body_full, alloc, 6);
        try body_full.append(alloc, 0x7E);
        try body_full.appendSlice(alloc, body);

        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 1); // one body
        try ulebList(&sec, alloc, @intCast(body_full.items.len));
        try sec.appendSlice(alloc, body_full.items);
        try appendSection(&module, alloc, 10, sec.items);
    }

    // data section: the relocated image, one segment per file-backed segment
    {
        var count: u32 = 0;
        for (img.segments) |sg| {
            if (sg.filesize > 0) count += 1;
        }
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, count);
        for (img.segments) |sg| {
            if (sg.filesize == 0) continue;
            const start: usize = @intCast(sg.new_addr);
            const len: usize = @intCast(sg.filesize);
            try sec.append(alloc, 0x00); // active, memory 0
            try sec.append(alloc, 0x41); // i32.const
            var off = @as(i64, @intCast(sg.new_addr));
            // signed LEB128
            while (true) {
                const b: u8 = @intCast(off & 0x7F);
                off >>= 7;
                const sign = (b & 0x40) != 0;
                if ((off == 0 and !sign) or (off == -1 and sign)) {
                    try sec.append(alloc, b);
                    break;
                }
                try sec.append(alloc, b | 0x80);
            }
            try sec.append(alloc, 0x0B); // end
            try ulebList(&sec, alloc, @intCast(len));
            try sec.appendSlice(alloc, img.mem[start .. start + len]);
        }
        try appendSection(&module, alloc, 11, sec.items);
    }

    return .{
        .bytes = try module.toOwnedSlice(alloc),
        .stats = .{ .insns = program.insns.len, .blocks = program.block_starts.len },
    };
}

fn ulebList(list: *std.ArrayList(u8), alloc: std.mem.Allocator, v_in: u32) !void {
    var v = v_in;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try list.append(alloc, b);
        if (v == 0) break;
    }
}

fn appendSection(module: *std.ArrayList(u8), alloc: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try module.append(alloc, id);
    try ulebList(module, alloc, @intCast(payload.len));
    try module.appendSlice(alloc, payload);
}
