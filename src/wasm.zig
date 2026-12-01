//! ARM64 -> wasm32 AOT, multi-function.
//!
//! Two structural decisions:
//!
//! 1. **Registers live in memory** (a 32-slot file between the image and the
//!    stack). Guest calls share state exactly like the real machine, so
//!    caller-saved/callee-saved behaviour falls out of the guest code instead of
//!    being re-implemented in the emitter. Cost: more loads/stores. Correctness
//!    first; caching registers per function is an optimisation, not a fix.
//!
//! 2. **Block dispatch per function**: every basic block is a guarded region
//!    selected by a `pc` local. `bl` becomes a wasm `call`; `ret` leaves the
//!    dispatch loop.
const std = @import("std");
const a64 = @import("a64.zig");
const image_layout = @import("image.zig");
const contracts_mod = @import("contracts.zig");

pub const WasmError = error{
    Unsupported,
    TooManyBlocks,
    OutOfTemps,
    NoFunctions,
};

// ---- guest locals (per wasm function) --------------------------------------
const L_PC: u32 = 0;
const L_N: u32 = 1;
const L_Z: u32 = 2;
const L_C: u32 = 3;
const L_V: u32 = 4;
const T0: u32 = 5;
const T1: u32 = 6;
const T2: u32 = 7;
const T3: u32 = 8;
const T4: u32 = 9;
const T5: u32 = 10;
const T6: u32 = 11;

const op_block: u8 = 0x02;
const op_loop: u8 = 0x03;
const op_if: u8 = 0x04;
const op_else: u8 = 0x05;
const op_end: u8 = 0x0B;
const op_br: u8 = 0x0C;
const op_return: u8 = 0x0F;
const op_unreachable: u8 = 0x00;
const op_call_indirect: u8 = 0x11;
const op_call: u8 = 0x10;
const op_drop: u8 = 0x1A;
const op_select: u8 = 0x1B;
const op_local_get: u8 = 0x20;
const op_local_set: u8 = 0x21;
const op_i32_const: u8 = 0x41;
const op_i64_const: u8 = 0x42;
const op_i32_eqz: u8 = 0x45;
const op_i32_eq: u8 = 0x46;
const op_i32_ne: u8 = 0x47;
const op_i32_lt_s: u8 = 0x48;
const op_i32_ge_u: u8 = 0x4F;
const op_i64_eqz: u8 = 0x50;
const op_i64_eq: u8 = 0x51;
const op_i64_ne: u8 = 0x52;
const op_i64_lt_s: u8 = 0x53;
const op_i64_lt_u: u8 = 0x54;
const op_i64_ge_u: u8 = 0x5A;
const op_i32_add: u8 = 0x6A;
const op_i32_and: u8 = 0x71;
const op_i32_or: u8 = 0x72;
const op_i32_xor: u8 = 0x73;
const op_i32_shl: u8 = 0x74;
const op_i32_shr_s: u8 = 0x75;
const op_i32_shr_u: u8 = 0x76;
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
const op_i64_rotr: u8 = 0x8A;
const op_i32_load: u8 = 0x28;
const op_i32_load8_s: u8 = 0x2C;
const op_i32_load16_s: u8 = 0x2E;
const op_i64_load: u8 = 0x29;
const op_i32_load8_u: u8 = 0x2D;
const op_i32_load16_u: u8 = 0x2F;
const op_i32_store: u8 = 0x36;
const op_i64_store: u8 = 0x37;
const op_i32_store8: u8 = 0x3A;
const op_i32_store16: u8 = 0x3B;
const op_i32_wrap_i64: u8 = 0xA7;
const op_i64_extend_i32_s: u8 = 0xAC;
const op_i64_extend_i32_u: u8 = 0xAD;
const op_i32_extend8_s: u8 = 0xC0;
const op_i32_extend16_s: u8 = 0xC1;

const Emitter = struct {
    alloc: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    depth: u32 = 0,
    loop_depth: u32 = 0,
    exit_depth: u32 = 0,
    reg_base: u32 = 0,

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
    fn brTo(self: *Emitter, target_depth: u32) !void {
        try self.byte(op_br);
        try self.uleb(self.depth - target_depth);
    }

    // ---- register file -----------------------------------------------------
    fn slot(self: *Emitter, r: u8) !void {
        try self.i32c(@intCast(self.reg_base + @as(u32, r) * 8));
    }
    /// Load slot r (r == 31 is sp's slot; use getReg for xzr semantics).
    fn loadSlot(self: *Emitter, r: u8) !void {
        try self.slot(r);
        try self.byte(op_i64_load);
        try self.uleb(3);
        try self.uleb(0);
    }
    /// Store the i64 on top of the stack into slot r.
    fn storeSlot(self: *Emitter, r: u8) !void {
        try self.set(T3); // value out of the way: store wants [addr, value]
        try self.slot(r);
        try self.get(T3);
        try self.byte(op_i64_store);
        try self.uleb(3);
        try self.uleb(0);
    }
    fn getReg(self: *Emitter, r: u8) !void {
        if (r == 31) try self.i64c(0) else try self.loadSlot(r);
    }
    fn getRegSp(self: *Emitter, r: u8) !void {
        try self.loadSlot(r); // slot 31 is sp
    }
    fn getRegSized(self: *Emitter, r: u8, size: u8) !void {
        try self.getReg(r);
        if (size == 4) {
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i64_extend_i32_u);
        }
    }
    fn setReg(self: *Emitter, rd: u8, size: u8) !void {
        if (size == 4) {
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i64_extend_i32_u);
        }
        if (rd == 31) {
            try self.byte(op_drop);
        } else {
            try self.storeSlot(rd);
        }
    }
    /// SP <- T0 (ajustado a 32 bits si la operación es W).
    fn emitSetSp(self: *Emitter, size: u8) !void {
        try self.get(T0);
        if (size == 4) {
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i64_extend_i32_u);
        }
        try self.storeSlot(31);
    }
    fn finish(self: *Emitter, rd: u8) !void {
        if (rd == 31) try self.byte(op_drop) else try self.storeSlot(rd);
    }

    // ---- flags -------------------------------------------------------------
    fn emitCond(self: *Emitter, cond: u8) !void {
        switch (cond) {
            0x0 => try self.get(L_Z),
            0x1 => {
                try self.get(L_Z);
                try self.byte(op_i32_eqz);
            },
            0x2 => try self.get(L_C),
            0x3 => {
                try self.get(L_C);
                try self.byte(op_i32_eqz);
            },
            0x4 => try self.get(L_N),
            0x5 => {
                try self.get(L_N);
                try self.byte(op_i32_eqz);
            },
            0x6 => try self.get(L_V),
            0x7 => {
                try self.get(L_V);
                try self.byte(op_i32_eqz);
            },
            0x8 => {
                try self.get(L_C);
                try self.get(L_Z);
                try self.byte(op_i32_eqz);
                try self.byte(op_i32_and);
            },
            0x9 => {
                try self.get(L_C);
                try self.byte(op_i32_eqz);
                try self.get(L_Z);
                try self.byte(op_i32_or);
            },
            0xA => {
                try self.get(L_N);
                try self.get(L_V);
                try self.byte(op_i32_eq);
            },
            0xB => {
                try self.get(L_N);
                try self.get(L_V);
                try self.byte(op_i32_ne);
            },
            0xC => {
                try self.get(L_Z);
                try self.byte(op_i32_eqz);
                try self.get(L_N);
                try self.get(L_V);
                try self.byte(op_i32_eq);
                try self.byte(op_i32_and);
            },
            0xD => {
                try self.get(L_Z);
                try self.get(L_N);
                try self.get(L_V);
                try self.byte(op_i32_ne);
                try self.byte(op_i32_or);
            },
            else => try self.i32c(1),
        }
    }

    fn emitSubFlags(self: *Emitter, size: u8) !void {
        if (size == 8) {
            try self.get(T0);
            try self.i64c(0);
            try self.byte(op_i64_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.byte(op_i64_eqz);
            try self.set(L_Z);
            try self.get(T1);
            try self.get(T2);
            try self.byte(op_i64_ge_u);
            try self.set(L_C);
            try self.get(T1);
            try self.get(T2);
            try self.byte(op_i64_xor);
            try self.get(T1);
            try self.get(T0);
            try self.byte(op_i64_xor);
            try self.byte(op_i64_and);
            try self.i64c(0);
            try self.byte(op_i64_lt_s);
            try self.set(L_V);
        } else {
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.i32c(0);
            try self.byte(op_i32_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_eqz);
            try self.set(L_Z);
            try self.get(T1);
            try self.byte(op_i32_wrap_i64);
            try self.get(T2);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_ge_u);
            try self.set(L_C);
            try self.get(T1);
            try self.byte(op_i32_wrap_i64);
            try self.get(T2);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_xor);
            try self.get(T1);
            try self.byte(op_i32_wrap_i64);
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_xor);
            try self.byte(op_i32_and);
            try self.i32c(0);
            try self.byte(op_i32_lt_s);
            try self.set(L_V);
        }
    }

    fn emitAddFlags(self: *Emitter, size: u8) !void {
        if (size == 8) {
            try self.get(T0);
            try self.i64c(0);
            try self.byte(op_i64_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.byte(op_i64_eqz);
            try self.set(L_Z);
            try self.get(T0);
            try self.get(T1);
            try self.byte(op_i64_lt_u);
            try self.set(L_C);
            try self.get(T1);
            try self.get(T2);
            try self.byte(op_i64_xor);
            try self.i64c(-1);
            try self.byte(op_i64_xor);
            try self.get(T1);
            try self.get(T0);
            try self.byte(op_i64_xor);
            try self.byte(op_i64_and);
            try self.i64c(0);
            try self.byte(op_i64_lt_s);
            try self.set(L_V);
        } else {
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.i32c(0);
            try self.byte(op_i32_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_eqz);
            try self.set(L_Z);
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.get(T1);
            try self.byte(op_i32_wrap_i64);
            try self.byte(0x49); // i32.lt_u
            try self.set(L_C);
            try self.get(T1);
            try self.byte(op_i32_wrap_i64);
            try self.get(T2);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_xor);
            try self.i32c(-1);
            try self.byte(op_i32_xor);
            try self.get(T1);
            try self.byte(op_i32_wrap_i64);
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_xor);
            try self.byte(op_i32_and);
            try self.i32c(0);
            try self.byte(op_i32_lt_s);
            try self.set(L_V);
        }
    }

    fn emitLogicalFlags(self: *Emitter, size: u8) !void {
        if (size == 8) {
            try self.get(T0);
            try self.i64c(0);
            try self.byte(op_i64_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.byte(op_i64_eqz);
        } else {
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.i32c(0);
            try self.byte(op_i32_lt_s);
            try self.set(L_N);
            try self.get(T0);
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_eqz);
        }
        try self.set(L_Z);
        try self.i32c(0);
        try self.set(L_C);
        try self.i32c(0);
        try self.set(L_V);
    }

    // ---- operands ----------------------------------------------------------
    fn applyShiftToTop(self: *Emitter, kind: u8, amount: u8, size: u8) !void {
        if (size == 4) {
            try self.byte(op_i32_wrap_i64);
            try self.i32c(@intCast(amount % 32));
            switch (kind) {
                0 => try self.byte(op_i32_shl),
                1 => try self.byte(op_i32_shr_u),
                2 => try self.byte(op_i32_shr_s),
                else => try self.byte(op_i32_rotr),
            }
            try self.byte(op_i64_extend_i32_u);
        } else {
            try self.i64c(@intCast(amount % 64));
            switch (kind) {
                0 => try self.byte(op_i64_shl),
                1 => try self.byte(op_i64_shr_u),
                2 => try self.byte(op_i64_shr_s),
                else => try self.byte(op_i64_rotr),
            }
        }
    }

    fn emitShiftedReg(self: *Emitter, rm: u8, kind: u8, amount: u8, size: u8) !void {
        try self.getReg(rm);
        if (amount == 0 and kind == 0) {
            if (size == 4) {
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i64_extend_i32_u);
            }
            return;
        }
        try self.applyShiftToTop(kind, amount, size);
    }

    fn emitExtendedReg(self: *Emitter, insn: a64.Insn) !void {
        try self.getReg(insn.rm);
        switch (insn.opt) {
            0 => {
                try self.i64c(0xFF);
                try self.byte(op_i64_and);
            },
            1 => {
                try self.i64c(0xFFFF);
                try self.byte(op_i64_and);
            },
            2 => {
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i64_extend_i32_u);
            },
            4 => {
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i32_extend8_s);
                try self.byte(op_i64_extend_i32_s);
            },
            5 => {
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i32_extend16_s);
                try self.byte(op_i64_extend_i32_s);
            },
            6 => {
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i64_extend_i32_s);
            },
            else => {}, // 3 UXTX, 7 SXTX
        }
        if (insn.imm != 0) {
            try self.i64c(insn.imm);
            try self.byte(op_i64_shl);
        }
    }

    // ---- memory ------------------------------------------------------------
    fn emitAddrOf(self: *Emitter, insn: a64.Insn) !void {
        if (insn.lit) {
            // LDR (literal): direccion ya resuelta en decode (espacio guest).
            try self.i64c(@bitCast(insn.target));
            try self.byte(op_i32_wrap_i64);
            return;
        }
        if (!insn.reg_off) {
            try self.getRegSp(insn.rn);
            if (insn.imm != 0) {
                try self.i64c(insn.imm);
                try self.byte(op_i64_add);
            }
            try self.byte(op_i32_wrap_i64);
            return;
        }
        try self.getRegSp(insn.rn);
        try self.getReg(insn.rm);
        if (insn.opt == 2 or insn.opt == 6) { // UXTW / SXTW (C4)
            try self.byte(op_i32_wrap_i64);
            try self.byte(if (insn.opt == 6) op_i64_extend_i32_s else op_i64_extend_i32_u);
        }
        if (insn.imm != 0) {
            try self.i64c(insn.imm);
            try self.byte(op_i64_shl);
        }
        try self.byte(op_i64_add);
        try self.byte(op_i32_wrap_i64);
    }

    /// Address for a single load/store; performs rn writeback when the
    /// instruction is pre/post-indexed.
    fn emitAddrWB(self: *Emitter, insn: a64.Insn) !void {
        if (insn.reg_off or insn.cond == 0) return self.emitAddrOf(insn);
        try self.getRegSp(insn.rn);
        if (insn.cond == 3) {
            try self.i64c(insn.imm);
            try self.byte(op_i64_add);
        }
        try self.set(T4);
        try self.get(T4);
        if (insn.cond == 1) {
            try self.i64c(insn.imm);
            try self.byte(op_i64_add);
        }
        try self.storeSlot(insn.rn);
        try self.get(T4);
        try self.byte(op_i32_wrap_i64);
    }

    fn emitLoad(self: *Emitter, insn: a64.Insn) !void {
        try self.emitAddrWB(insn);
        if (insn.ldopc == 2 or insn.ldopc == 3) {
            switch (insn.size) {
                4 => {
                    try self.byte(op_i32_load);
                    try self.uleb(2);
                    try self.uleb(0);
                },
                2 => {
                    try self.byte(op_i32_load16_s);
                    try self.uleb(1);
                    try self.uleb(0);
                },
                else => {
                    try self.byte(op_i32_load8_s);
                    try self.uleb(0);
                    try self.uleb(0);
                },
            }
            try self.byte(if (insn.ldopc == 2) op_i64_extend_i32_s else op_i64_extend_i32_u);
            try self.finish(insn.rd);
            return;
        }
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
                try self.byte(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
            2 => {
                try self.byte(op_i32_load16_u);
                try self.uleb(1);
                try self.uleb(0);
                try self.byte(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
            else => {
                try self.byte(op_i32_load8_u);
                try self.uleb(0);
                try self.uleb(0);
                try self.byte(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
        }
    }

    fn emitStore(self: *Emitter, insn: a64.Insn) !void {
        // i64.store wants [addr, value]: keep the value in T3 across address math.
        try self.getReg(insn.rd);
        try self.set(T3);
        try self.emitAddrWB(insn);
        switch (insn.size) {
            8 => {
                try self.get(T3);
                try self.byte(op_i64_store);
                try self.uleb(3);
                try self.uleb(0);
            },
            4 => {
                try self.get(T3);
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i32_store);
                try self.uleb(2);
                try self.uleb(0);
            },
            2 => {
                try self.get(T3);
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i32_store16);
                try self.uleb(1);
                try self.uleb(0);
            },
            else => {
                try self.get(T3);
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i32_store8);
                try self.uleb(0);
                try self.uleb(0);
            },
        }
    }

    /// Exclusive load/store. Single-threaded: the reservation is implicit and
    /// the store always reports success, which is exactly what the guest's
    /// retry loop expects on its first pass.
    fn emitExclusive(self: *Emitter, insn: a64.Insn) !void {
        const addr_ok = blk: {
            try self.getRegSp(insn.rn);
            try self.byte(op_i32_wrap_i64);
            break :blk true;
        };
        _ = addr_ok;
        if (insn.op == .ldxr) {
            try self.emitLoadZx(insn.size);
            try self.finish(insn.rd);
            return;
        }
        // store exclusive: address is already on the stack, value next
        try self.getReg(insn.rd);
        try self.emitStoreSized(insn.size);
        // status = 0 (success)
        try self.i64c(0);
        if (insn.ra == 31) try self.byte(op_drop) else try self.storeSlot(insn.ra);
    }

    /// [addr:i32] -> [v:i64], carga de 1/2/4/8 bytes con extensión a cero.
    fn emitLoadZx(self: *Emitter, size: u8) !void {
        switch (size) {
            8 => {
                try self.byte(op_i64_load);
                try self.uleb(3);
            },
            4 => {
                try self.byte(op_i32_load);
                try self.uleb(2);
            },
            2 => {
                try self.byte(op_i32_load16_u);
                try self.uleb(1);
            },
            else => {
                try self.byte(op_i32_load8_u);
                try self.uleb(0);
            },
        }
        try self.uleb(0);
        if (size != 8) try self.byte(op_i64_extend_i32_u);
    }

    /// [addr:i32, v:i64] -> [], almacena los `size` bytes bajos.
    fn emitStoreSized(self: *Emitter, size: u8) !void {
        if (size == 8) {
            try self.byte(op_i64_store);
            try self.uleb(3);
            try self.uleb(0);
            return;
        }
        try self.byte(op_i32_wrap_i64);
        switch (size) {
            4 => {
                try self.byte(op_i32_store);
                try self.uleb(2);
            },
            2 => {
                try self.byte(op_i32_store16);
                try self.uleb(1);
            },
            else => {
                try self.byte(op_i32_store8);
                try self.uleb(0);
            },
        }
        try self.uleb(0);
    }

    fn emitPair(self: *Emitter, insn: a64.Insn) !void {
        const mode = insn.cond; // 0 offset, 1 post, 3 pre
        // address -> T4
        try self.getRegSp(insn.rn);
        if (mode != 1 and insn.imm != 0) {
            try self.i64c(insn.imm);
            try self.byte(op_i64_add);
        }
        try self.set(T4);
        if (mode == 1 or mode == 3) {
            // rn = rn + imm (post: from base; pre: already computed)
            if (mode == 1) {
                try self.get(T4);
                try self.i64c(insn.imm);
                try self.byte(op_i64_add);
            } else {
                try self.get(T4);
            }
            try self.storeSlot(insn.rn); // slot 31 is sp
        }

        const first_off: i64 = 0;
        const second_off: i64 = insn.size;
        if (insn.op == .stp) {
            try self.emitPairStore(insn, first_off, insn.rd);
            try self.emitPairStore(insn, second_off, insn.ra);
        } else {
            try self.emitPairLoad(insn, first_off, insn.rd);
            try self.emitPairLoad(insn, second_off, insn.ra);
        }
    }

    fn emitPairStore(self: *Emitter, insn: a64.Insn, off: i64, r: u8) !void {
        try self.get(T4);
        if (off != 0) {
            try self.i64c(off);
            try self.byte(op_i64_add);
        }
        try self.byte(op_i32_wrap_i64);
        try self.getReg(r);
        if (insn.size == 8) {
            try self.byte(op_i64_store);
            try self.uleb(3);
            try self.uleb(0);
        } else {
            try self.byte(op_i32_wrap_i64);
            try self.byte(op_i32_store);
            try self.uleb(2);
            try self.uleb(0);
        }
    }

    fn emitPairLoad(self: *Emitter, insn: a64.Insn, off: i64, r: u8) !void {
        try self.get(T4);
        if (off != 0) {
            try self.i64c(off);
            try self.byte(op_i64_add);
        }
        try self.byte(op_i32_wrap_i64);
        if (insn.size == 8) {
            try self.byte(op_i64_load);
            try self.uleb(3);
            try self.uleb(0);
        } else {
            try self.byte(op_i32_load);
            try self.uleb(2);
            try self.uleb(0);
            try self.byte(op_i64_extend_i32_u);
        }
        try self.finish(r);
    }

    /// High 64 bits of T1 * T2 (unsigned) -> T0. Clobbers T3, T4 only.
    fn emitMulhuCore(self: *Emitter) !void {
        const m: i64 = 0xFFFFFFFF;
        try self.get(T1);
        try self.i64c(m);
        try self.byte(op_i64_and);
        try self.get(T2);
        try self.i64c(m);
        try self.byte(op_i64_and);
        try self.byte(op_i64_mul);
        try self.set(T0); // p0
        try self.get(T1);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.get(T2);
        try self.i64c(m);
        try self.byte(op_i64_and);
        try self.byte(op_i64_mul);
        try self.set(T3); // p1
        try self.get(T1);
        try self.i64c(m);
        try self.byte(op_i64_and);
        try self.get(T2);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.byte(op_i64_mul);
        try self.set(T4); // p2
        // mid = (p0>>32) + (p1&m) + (p2&m)
        try self.get(T0);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.get(T3);
        try self.i64c(m);
        try self.byte(op_i64_and);
        try self.byte(op_i64_add);
        try self.get(T4);
        try self.i64c(m);
        try self.byte(op_i64_and);
        try self.byte(op_i64_add);
        try self.set(T0);
        // hi = p3 + (p1>>32) + (p2>>32) + (mid>>32)
        try self.get(T1);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.get(T2);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.byte(op_i64_mul);
        try self.get(T3);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.byte(op_i64_add);
        try self.get(T4);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.byte(op_i64_add);
        try self.get(T0);
        try self.i64c(32);
        try self.byte(op_i64_shr_u);
        try self.byte(op_i64_add);
        try self.set(T0);
    }

    /// (a*b) >> 64 con signo, a partir del producto sin signo de los operandos
    /// crudos: smulh = umulh(a,b) - (a<0 ? b : 0) - (b<0 ? a : 0)  (mod 2^64).
    /// La versión anterior aplicaba esta corrección sobre |a|,|b|, lo que daba
    /// p. ej. smulh(-3, 5) = 0x...fffb en vez de -1.
    fn emitSmulh(self: *Emitter, insn: a64.Insn) !void {
        try self.getReg(insn.rn);
        try self.set(T1);
        try self.getReg(insn.rm);
        try self.set(T2);
        // T5 = mask(a<0), T6 = mask(b<0)
        try self.get(T1);
        try self.i64c(63);
        try self.byte(op_i64_shr_s);
        try self.set(T5);
        try self.get(T2);
        try self.i64c(63);
        try self.byte(op_i64_shr_s);
        try self.set(T6);

        try self.emitMulhuCore(); // T0 = umulh(T1, T2); T1/T2 intactos

        try self.get(T0);
        try self.get(T5);
        try self.get(T2);
        try self.byte(op_i64_and);
        try self.byte(op_i64_sub);
        try self.get(T6);
        try self.get(T1);
        try self.byte(op_i64_and);
        try self.byte(op_i64_sub);
        try self.finish(insn.rd);
    }

    fn emitUmulh(self: *Emitter, insn: a64.Insn) !void {
        try self.getReg(insn.rn);
        try self.set(T1);
        try self.getReg(insn.rm);
        try self.set(T2);
        try self.emitMulhuCore();
        try self.get(T0);
        try self.finish(insn.rd);
    }

    /// UDIV/SDIV con la semántica ARM: divisor 0 da 0 y INT_MIN / -1 da
    /// INT_MIN. En wasm ambas cosas atrapan, así que se separan con `if`.
    /// Todos los brazos producen i64 (antes el caso de 32 bits declaraba un
    /// bloque i32 con valores i64: módulo inválido).
    fn emitDiv(self: *Emitter, insn: a64.Insn) !void {
        const w32 = insn.size == 4;
        try self.getRegSized(insn.rn, insn.size);
        try self.set(T1);
        try self.getRegSized(insn.rm, insn.size);
        try self.set(T2);
        // if (b == 0) 0
        try self.get(T2);
        try self.byte(op_i64_eqz);
        try self.byte(op_if);
        try self.byte(0x7E);
        self.depth += 1;
        try self.i64c(0);
        try self.byte(op_else);
        if (insn.op == .sdiv) {
            // else if (b == -1) -a   (envuelve: -INT_MIN == INT_MIN)
            try self.get(T2);
            try self.i64c(if (w32) 0xFFFFFFFF else -1);
            try self.byte(op_i64_eq);
            try self.byte(op_if);
            try self.byte(0x7E);
            self.depth += 1;
            try self.i64c(0);
            try self.get(T1);
            try self.byte(op_i64_sub);
            if (w32) {
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i64_extend_i32_u);
            }
            try self.byte(op_else);
        }
        if (!w32) {
            try self.get(T1);
            try self.get(T2);
            try self.byte(if (insn.op == .udiv) op_i64_div_u else op_i64_div_s);
        } else {
            try self.get(T1);
            try self.byte(op_i32_wrap_i64);
            try self.get(T2);
            try self.byte(op_i32_wrap_i64);
            try self.byte(if (insn.op == .udiv) 0x6E else 0x6D); // i32.div_u / div_s
            try self.byte(op_i64_extend_i32_u);
        }
        if (insn.op == .sdiv) {
            try self.byte(op_end);
            self.depth -= 1;
        }
        try self.byte(op_end);
        self.depth -= 1;
        try self.setReg(insn.rd, insn.size);
    }

    fn emitInsn(self: *Emitter, insn: a64.Insn) !void {
        switch (insn.op) {
            .nop => {},
            .adr => {
                try self.i64c(@bitCast(insn.addr +% @as(u64, @bitCast(insn.imm))));
                try self.finish(insn.rd);
            },
            .adrp => {
                const page = insn.addr & ~@as(u64, 0xFFF);
                try self.i64c(@bitCast(page +% @as(u64, @bitCast(insn.imm))));
                try self.finish(insn.rd);
            },
            .movz, .movn => {
                try self.i64c(insn.imm);
                try self.setReg(insn.rd, insn.size);
            },
            .movk => {
                const shift: u6 = @intCast(insn.shift);
                try self.loadSlot(insn.rd);
                try self.i64c(@bitCast(~(@as(u64, 0xFFFF) << shift)));
                try self.byte(op_i64_and);
                try self.i64c(@bitCast((@as(u64, @intCast(insn.imm)) & 0xFFFF) << shift));
                try self.byte(op_i64_or);
                try self.setReg(insn.rd, insn.size);
            },
            .sxtw => {
                try self.getReg(insn.rn);
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i64_extend_i32_s);
                try self.finish(insn.rd);
            },
            .uxtw => {
                try self.getReg(insn.rn);
                try self.byte(op_i32_wrap_i64);
                try self.byte(op_i64_extend_i32_u);
                try self.finish(insn.rd);
            },
            .ubfx, .sbfx => {
                const width: u8 = insn.shift;
                const fmask: i64 = if (width >= 64) -1 else (@as(i64, 1) << @intCast(width)) - 1;
                try self.getRegSized(insn.rn, insn.size);
                try self.i64c(insn.imm);
                try self.byte(op_i64_shr_u);
                if (insn.op == .ubfx) {
                    try self.i64c(fmask);
                    try self.byte(op_i64_and);
                } else {
                    const sh: i64 = 64 - @as(i64, width);
                    try self.i64c(sh);
                    try self.byte(op_i64_shl);
                    try self.i64c(sh);
                    try self.byte(op_i64_shr_s);
                }
                try self.setReg(insn.rd, insn.size);
            },
            .extr => {
                // Rd = (Rn:Rm) >> lsb  (C7). Con lsb = 0 el resultado es Rm.
                const width: i64 = @as(i64, insn.size) * 8;
                try self.getRegSized(insn.rm, insn.size);
                if (insn.imm != 0) {
                    try self.i64c(insn.imm);
                    try self.byte(op_i64_shr_u);
                    try self.getRegSized(insn.rn, insn.size);
                    try self.i64c(width - insn.imm);
                    try self.byte(op_i64_shl);
                    try self.byte(op_i64_or);
                }
                try self.setReg(insn.rd, insn.size);
            },
            .lsl_imm, .lsr_imm, .asr_imm => {
                const kind: u8 = switch (insn.op) {
                    .lsl_imm => 0,
                    .lsr_imm => 1,
                    else => 2,
                };
                try self.getRegSized(insn.rn, insn.size);
                try self.applyShiftToTop(kind, @intCast(insn.imm), insn.size);
                try self.setReg(insn.rd, insn.size);
            },
            .add_imm, .sub_imm, .adds_imm, .subs_imm => {
                try self.getRegSp(insn.rn);
                try self.set(T1);
                try self.i64c(insn.imm);
                try self.set(T2);
                try self.get(T1);
                try self.get(T2);
                if (insn.op == .add_imm or insn.op == .adds_imm) {
                    try self.byte(op_i64_add);
                } else {
                    try self.byte(op_i64_sub);
                }
                try self.set(T0);
                const is_flags = insn.op == .adds_imm or insn.op == .subs_imm;
                if (!is_flags) {
                    if (insn.rd == 31) {
                        try self.get(T0);
                        try self.storeSlot(31);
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
                // Forma extendida: Rn = 31 es SP; forma desplazada: XZR (C2).
                if (insn.reg_off) try self.getRegSp(insn.rn) else try self.getReg(insn.rn);
                if (insn.size == 4) {
                    try self.byte(op_i32_wrap_i64);
                    try self.byte(op_i64_extend_i32_u);
                }
                try self.set(T1);
                if (insn.reg_off) {
                    try self.emitExtendedReg(insn);
                } else {
                    try self.emitShiftedReg(insn.rm, insn.shift, @intCast(insn.imm), insn.size);
                }
                if (insn.invert) { // BIC/ORN/EON/BICS (C3)
                    try self.i64c(-1);
                    try self.byte(op_i64_xor);
                }
                try self.set(T2);
                try self.get(T1);
                try self.get(T2);
                const is_sub = insn.op == .sub_reg or insn.op == .subs_reg;
                const is_logic = insn.op == .and_reg or insn.op == .orr_reg or insn.op == .eor_reg or insn.op == .ands_reg;
                if (is_sub) {
                    try self.byte(op_i64_sub);
                } else if (is_logic) {
                    if (insn.op == .and_reg or insn.op == .ands_reg) {
                        try self.byte(op_i64_and);
                    } else if (insn.op == .orr_reg) {
                        try self.byte(op_i64_or);
                    } else {
                        try self.byte(op_i64_xor);
                    }
                } else {
                    try self.byte(op_i64_add);
                }
                try self.set(T0);
                const is_flags = insn.op == .adds_reg or insn.op == .subs_reg or insn.op == .ands_reg;
                if (is_flags) {
                    if (insn.op == .ands_reg) try self.emitLogicalFlags(insn.size) else if (insn.op == .adds_reg) try self.emitAddFlags(insn.size) else try self.emitSubFlags(insn.size);
                }
                if (insn.rd != 31) {
                    try self.get(T0);
                    try self.setReg(insn.rd, insn.size);
                } else if (insn.reg_off and !is_flags) {
                    try self.emitSetSp(insn.size);
                }
            },
            .and_i, .orr_i, .eor_i, .ands_i => {
                try self.getRegSized(insn.rn, insn.size);
                try self.set(T1);
                try self.i64c(insn.imm);
                try self.set(T2);
                try self.get(T1);
                try self.get(T2);
                switch (insn.op) {
                    .and_i, .ands_i => try self.byte(op_i64_and),
                    .orr_i => try self.byte(op_i64_or),
                    else => try self.byte(op_i64_xor),
                }
                try self.set(T0);
                if (insn.op == .ands_i) try self.emitLogicalFlags(insn.size);
                if (insn.rd != 31) {
                    try self.get(T0);
                    try self.setReg(insn.rd, insn.size);
                } else if (insn.op != .ands_i) {
                    try self.emitSetSp(insn.size); // AND/ORR/EOR inmediato con Rd = SP
                }
            },
            .mul => {
                try self.getRegSized(insn.rn, insn.size);
                try self.getRegSized(insn.rm, insn.size);
                try self.byte(op_i64_mul);
                try self.setReg(insn.rd, insn.size);
            },
            .madd => {
                try self.getRegSized(insn.rn, insn.size);
                try self.getRegSized(insn.rm, insn.size);
                try self.byte(op_i64_mul);
                try self.getRegSized(insn.ra, insn.size);
                try self.byte(op_i64_add);
                try self.setReg(insn.rd, insn.size);
            },
            .msub => {
                try self.getRegSized(insn.rn, insn.size);
                try self.getRegSized(insn.rm, insn.size);
                try self.byte(op_i64_mul);
                try self.set(T2);
                try self.getRegSized(insn.ra, insn.size);
                try self.set(T1);
                try self.get(T1);
                try self.get(T2);
                try self.byte(op_i64_sub);
                try self.setReg(insn.rd, insn.size);
            },
            .udiv, .sdiv => try self.emitDiv(insn),
            .umulh => try self.emitUmulh(insn),
            .smulh => try self.emitSmulh(insn),
            .csel, .csinc, .csinv, .csneg => {
                try self.getRegSized(insn.rn, insn.size);
                if (insn.op == .csneg) try self.i64c(0); // csneg: 0 - Rm
                try self.getRegSized(insn.rm, insn.size);
                switch (insn.op) {
                    .csel => {},
                    .csinc => {
                        try self.i64c(1);
                        try self.byte(op_i64_add);
                    },
                    .csinv => {
                        try self.i64c(-1);
                        try self.byte(op_i64_xor);
                    },
                    .csneg => try self.byte(op_i64_sub),
                    else => unreachable,
                }
                try self.emitCond(insn.cond);
                try self.byte(op_select);
                try self.setReg(insn.rd, insn.size);
            },
            .ldp, .stp => try self.emitPair(insn),
            .ldxr, .stxr => try self.emitExclusive(insn),
            .ldr => try self.emitLoad(insn),
            .str => try self.emitStore(insn),
            .b, .bl, .br, .blr, .bcond, .cbz, .cbnz, .tbz, .tbnz, .ret => return error.Unsupported,
        }
    }
};

fn blockStartsFor(alloc: std.mem.Allocator, program: *const a64.Program, f: a64.Func) ![]usize {
    var list: std.ArrayList(usize) = .empty;
    errdefer list.deinit(alloc);
    try list.append(alloc, f.start);
    const end = f.start + f.len;
    var i = f.start;
    while (i < end) : (i += 1) {
        const insn = program.insns[i];
        if (!insn.isTerminator() or insn.op == .ret) continue;
        if (program.insnIndexAt(insn.target)) |t| {
            if (t >= f.start and t < end) try list.append(alloc, t);
        }
        if (i + 1 < end) try list.append(alloc, i + 1);
    }
    std.mem.sort(usize, list.items, {}, std.sort.asc(usize));
    var w: usize = 0;
    for (list.items) |v| {
        if (w == 0 or list.items[w - 1] != v) {
            list.items[w] = v;
            w += 1;
        }
    }
    list.shrinkRetainingCapacity(w);
    return list.toOwnedSlice(alloc);
}

fn blockOrdinal(blocks: []const usize, insn_idx: usize) !u32 {
    for (blocks, 0..) |b, i| {
        if (b == insn_idx) return @intCast(i);
    }
    return error.Unsupported;
}

pub const TranslateStats = struct {
    functions: usize,
    instructions: usize,
    blocks: usize,
    wasm_bytes: usize,
};

fn emitTerminator(
    e: *Emitter,
    program: *const a64.Program,
    blocks: []const usize,
    fn_index: u32,
    insn: a64.Insn,
    next_insn: usize,
) !void {
    switch (insn.op) {
        .ret => try e.brTo(e.exit_depth),
        .b => {
            if (program.funcAt(insn.target) == null) {
                const ei = program.externalAt(insn.target) orelse return error.Unsupported;
                try e.byte(op_call);
                try e.uleb(2 + @as(u32, @intCast(program.funcs.len)) + ei);
                try e.brTo(e.exit_depth);
                return;
            }
            const tgt_fn = program.funcAt(insn.target) orelse return error.Unsupported;
            if (tgt_fn != fn_index) {
                // tail call: call the callee and leave, so it returns to our caller
                try e.i64c(@bitCast(insn.addr + 4));
                try e.storeSlot(30);
                try e.byte(op_call);
                try e.uleb(2 + tgt_fn);
                try e.brTo(e.exit_depth);
                return;
            }
            const t = program.insnIndexAt(insn.target) orelse return error.Unsupported;
            const ord = try blockOrdinal(blocks, t);
            try e.i32c(@intCast(ord));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
        },
        .blr => {
            try e.i64c(@bitCast(insn.addr + 4));
            try e.storeSlot(30);
            try e.getReg(insn.rn);
            try e.byte(op_call);
            try e.uleb(1); // resolve(addr) -> table index
            try e.byte(op_call_indirect);
            try e.uleb(1); // type (void)->(void)
            try e.uleb(0); // table 0
            const ft = try blockOrdinal(blocks, next_insn);
            try e.i32c(@intCast(ft));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
        },
        .br => {
            try e.getReg(insn.rn);
            try e.byte(op_call);
            try e.uleb(1);
            try e.byte(op_call_indirect);
            try e.uleb(1);
            try e.uleb(0);
            try e.brTo(e.exit_depth);
        },
        .bl => {
            if (program.funcAt(insn.target) == null) {
                const ei = program.externalAt(insn.target) orelse return error.Unsupported;
                try e.byte(op_call);
                try e.uleb(2 + @as(u32, @intCast(program.funcs.len)) + ei);
                const ft2 = try blockOrdinal(blocks, next_insn);
                try e.i32c(@intCast(ft2));
                try e.set(L_PC);
                try e.brTo(e.loop_depth);
                return;
            }
            const callee = program.funcAt(insn.target) orelse return error.Unsupported;
            // x30 = return address, faithful to the architecture
            try e.i64c(@bitCast(insn.addr + 4));
            try e.storeSlot(30);
            try e.byte(op_call);
            try e.uleb(2 + callee);
            // a call ends the block: continue at the instruction after it
            const ft = try blockOrdinal(blocks, next_insn);
            try e.i32c(@intCast(ft));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
        },
        .bcond, .cbz, .cbnz, .tbz, .tbnz => {
            const t = program.insnIndexAt(insn.target) orelse return error.Unsupported;
            const ord = try blockOrdinal(blocks, t);
            switch (insn.op) {
                .bcond => try e.emitCond(insn.cond),
                .cbz, .cbnz => {
                    try e.getRegSized(insn.rd, insn.size);
                    try e.i64c(0);
                    try e.byte(if (insn.op == .cbz) op_i64_eq else op_i64_ne);
                },
                .tbz, .tbnz => {
                    try e.getReg(insn.rd);
                    try e.i64c(@intCast(insn.shift));
                    try e.byte(op_i64_shr_u);
                    try e.i64c(1);
                    try e.byte(op_i64_and);
                    try e.i64c(1);
                    try e.byte(if (insn.op == .tbz) op_i64_ne else op_i64_eq);
                },
                else => unreachable,
            }
            try e.byte(op_if);
            try e.byte(0x40);
            e.depth += 1;
            try e.i32c(@intCast(ord));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
            try e.byte(op_end);
            e.depth -= 1;
            const ft = try blockOrdinal(blocks, next_insn);
            try e.i32c(@intCast(ft));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
        },
        else => return error.Unsupported,
    }
}

fn emitGuest(alloc: std.mem.Allocator, program: *const a64.Program, f: a64.Func, fn_index: u32, reg_base: u32) !struct { body: []u8, blocks: usize } {
    var e = Emitter{ .alloc = alloc, .reg_base = reg_base };
    defer e.deinit();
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

    const blocks = try blockStartsFor(alloc, program, f);
    defer alloc.free(blocks);
    const end = f.start + f.len;

    for (blocks, 0..) |start_idx, bi| {
        const block_end = if (bi + 1 < blocks.len) blocks[bi + 1] else end;
        try e.i32c(@intCast(bi));
        try e.get(L_PC);
        try e.byte(op_i32_eq);
        try e.byte(op_if);
        try e.byte(0x40);
        e.depth += 1;

        var k = start_idx;
        var terminated = false;
        while (k < block_end) : (k += 1) {
            const insn = program.insns[k];
            if (insn.isTerminator()) {
                try emitTerminator(&e, program, blocks, fn_index, insn, if (k + 1 < end) k + 1 else k);
                terminated = true;
                break;
            }
            try e.emitInsn(insn);
        }
        if (!terminated) {
            // Block ends because the next block starts here: plain fallthrough.
            const ft = try blockOrdinal(blocks, block_end);
            try e.i32c(@intCast(ft));
            try e.set(L_PC);
            try e.brTo(e.loop_depth);
        }
        try e.byte(op_end);
        e.depth -= 1;
    }

    try e.byte(op_end); // loop
    e.depth -= 1;
    try e.byte(op_end); // block
    e.depth -= 1;
    try e.byte(op_end); // function
    return .{ .body = try e.code.toOwnedSlice(alloc), .blocks = blocks.len };
}

fn isTypeLookupName(name: []const u8) bool {
    return std.mem.eql(u8, name, "_swift_getTypeByMangledNameInContext") or
        std.mem.eql(u8, name, "___swift_instantiateConcreteTypeFromMangledName") or
        std.mem.eql(u8, name, "_swift_getTypeByMangledNameInContextInMetadataState");
}

/// Compare the incoming name pointer against the literals we resolved at
/// translate time and call that type's metadata accessor. Anything else traps.
fn emitTypeStub(e: *Emitter, program: *const a64.Program) !void {
    for (program.type_sites) |site| {
        const ord = program.funcAt(site.accessor) orelse continue;
        try e.loadSlot(0);
        try e.i64c(@bitCast(site.str_addr));
        try e.byte(op_i64_eq);
        try e.byte(op_if);
        try e.byte(0x40);
        try e.byte(op_call_indirect);
        try e.uleb(1); // type ()->()
        try e.uleb(0); // table 0
        try e.byte(op_return);
        try e.byte(op_end);
        _ = ord;
    }
    try e.byte(op_unreachable);
}

pub fn emitModule(
    alloc: std.mem.Allocator,
    program: *const a64.Program,
    img: *const image_layout.Layout,
    nargs: usize,
    meta_pairs: []const a64.MetaPair,
) !struct { bytes: []u8, stats: TranslateStats } {
    _ = nargs;
    if (program.funcs.len == 0) return error.NoFunctions;
    const reg_base: u32 = @intCast(img.regfile_base);

    var bodies: std.ArrayList([]u8) = .empty;
    defer bodies.deinit(alloc);
    var total_blocks: usize = 0;
    for (program.funcs, 0..) |f, i| {
        const g = try emitGuest(alloc, program, f, @intCast(i), reg_base);
        try bodies.append(alloc, g.body);
        total_blocks += g.blocks;
    }
    defer for (bodies.items) |b| alloc.free(b);

    var module: std.ArrayList(u8) = .empty;
    errdefer module.deinit(alloc);
    try module.appendSlice(alloc, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // type 0: (i64,i64,i64)->i64 ; type 1: ()->()
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 4);
        try sec.append(alloc, 0x60);
        try ulebList(&sec, alloc, 3);
        try sec.appendSlice(alloc, &[_]u8{ 0x7E, 0x7E, 0x7E });
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x7E);
        try sec.append(alloc, 0x60);
        try ulebList(&sec, alloc, 0);
        try ulebList(&sec, alloc, 0);
        try sec.append(alloc, 0x60);
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x7E);
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x7F);
        // type 3: ()->i32, para regbase
        try sec.append(alloc, 0x60);
        try ulebList(&sec, alloc, 0);
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x7F);
        try appendSection(&module, alloc, 1, sec.items);
    }

    // functions: trampoline (type 0) + one per guest (type 1)
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, @intCast(program.funcs.len + 3 + program.externals.len));
        try ulebList(&sec, alloc, 0); // trampoline
        try ulebList(&sec, alloc, 2); // resolve
        var i: usize = 0;
        while (i < program.funcs.len) : (i += 1) try ulebList(&sec, alloc, 1);
        i = 0;
        while (i < program.externals.len) : (i += 1) try ulebList(&sec, alloc, 1);
        try ulebList(&sec, alloc, 3); // regbase ()->i32
        try appendSection(&module, alloc, 3, sec.items);
    }

    // table: one entry per guest function (indirect call targets)
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x70); // funcref
        try sec.append(alloc, 0x00);
        try ulebList(&sec, alloc, @intCast(program.funcs.len));
        try appendSection(&module, alloc, 4, sec.items);
    }

    // memory
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 1);
        try sec.append(alloc, 0x00);
        try ulebList(&sec, alloc, img.pages());
        try appendSection(&module, alloc, 5, sec.items);
    }

    // exports: run, memory
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 3);
        try ulebList(&sec, alloc, 3);
        try sec.appendSlice(alloc, "run");
        try sec.append(alloc, 0x00);
        try ulebList(&sec, alloc, 0);
        try ulebList(&sec, alloc, 6);
        try sec.appendSlice(alloc, "memory");
        try sec.append(alloc, 0x02);
        try ulebList(&sec, alloc, 0);
        try ulebList(&sec, alloc, 7);
        try sec.appendSlice(alloc, "regbase");
        try sec.append(alloc, 0x00);
        try ulebList(&sec, alloc, @intCast(2 + program.funcs.len + program.externals.len));
        try appendSection(&module, alloc, 7, sec.items);
    }

    // element segment: table[k] = wasm function 2 + k
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, 1);
        try ulebList(&sec, alloc, 0); // table 0
        try sec.append(alloc, 0x41);
        try slebList(&sec, alloc, 0);
        try sec.append(alloc, 0x0B);
        try ulebList(&sec, alloc, @intCast(program.funcs.len));
        var i: usize = 0;
        while (i < program.funcs.len) : (i += 1) try ulebList(&sec, alloc, @intCast(2 + i));
        try appendSection(&module, alloc, 9, sec.items);
    }

    // code
    {
        var sec: std.ArrayList(u8) = .empty;
        defer sec.deinit(alloc);
        try ulebList(&sec, alloc, @intCast(bodies.items.len + 3 + program.externals.len));

        // trampoline
        {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            try ulebList(&b, alloc, 0); // no locals
            // x0..x2 <- params
            var r: u8 = 0;
            while (r < 3) : (r += 1) {
                try b.append(alloc, op_i32_const);
                try ulebList(&b, alloc, reg_base + @as(u32, r) * 8);
                try b.append(alloc, op_local_get);
                try ulebList(&b, alloc, r);
                try b.append(alloc, op_i64_store);
                try ulebList(&b, alloc, 3);
                try ulebList(&b, alloc, 0);
            }
            // sp
            try b.append(alloc, op_i32_const);
            try ulebList(&b, alloc, reg_base + 31 * 8);
            try b.append(alloc, op_i64_const);
            try slebList(&b, alloc, @bitCast(img.stack_top));
            try b.append(alloc, op_i64_store);
            try ulebList(&b, alloc, 3);
            try ulebList(&b, alloc, 0);
            // call root
            try b.append(alloc, op_call);
            try ulebList(&b, alloc, 2);
            // return x0
            try b.append(alloc, op_i32_const);
            try ulebList(&b, alloc, reg_base);
            try b.append(alloc, op_i64_load);
            try ulebList(&b, alloc, 3);
            try ulebList(&b, alloc, 0);
            try b.append(alloc, op_end);
            try ulebList(&sec, alloc, @intCast(b.items.len));
            try sec.appendSlice(alloc, b.items);
        }

        // resolve: guest address -> table index, -1 when unknown (traps honestly)
        {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            try ulebList(&b, alloc, 0); // no locals
            for (program.funcs, 0..) |f, k| {
                try b.append(alloc, op_local_get);
                try ulebList(&b, alloc, 0);
                try b.append(alloc, op_i64_const);
                try slebList(&b, alloc, @bitCast(f.addr));
                try b.append(alloc, op_i64_eq);
                try b.append(alloc, op_if);
                try b.append(alloc, 0x40);
                try b.append(alloc, op_i32_const);
                try slebList(&b, alloc, @intCast(k));
                try b.append(alloc, op_return);
                try b.append(alloc, op_end);
            }
            try b.append(alloc, op_i32_const);
            try slebList(&b, alloc, -1);
            try b.append(alloc, op_end);
            try ulebList(&sec, alloc, @intCast(b.items.len));
            try sec.appendSlice(alloc, b.items);
        }

        for (bodies.items) |body| {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            // locals: 5 x i32 (pc,n,z,c,v) + 4 x i64 (T0..T3)
            try ulebList(&b, alloc, 2);
            try ulebList(&b, alloc, 5);
            try b.append(alloc, 0x7F);
            try ulebList(&b, alloc, 7);
            try b.append(alloc, 0x7E);
            try b.appendSlice(alloc, body);
            try ulebList(&sec, alloc, @intCast(b.items.len));
            try sec.appendSlice(alloc, b.items);
        }
        for (program.externals) |ext| {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            const two_reg = if (contracts_mod.find(ext.name)) |c| c.rets.len >= 2 else false;
            // un temporal i64 solo cuando hace falta el stub de dos registros
            try ulebList(&b, alloc, if (two_reg) 1 else 0);
            if (two_reg) {
                try ulebList(&b, alloc, 1); // un local en el grupo
                try b.append(alloc, 0x7E); // i64
            }
            if (ext.isIdentityShader()) {
                // nothing to do: the argument is already in x0
            } else if (isTypeLookupName(ext.name)) {
                // runtime resolver: x0 is the address of a mangled-name literal
                var e = Emitter{ .alloc = alloc, .reg_base = reg_base };
                defer e.deinit();
                try emitTypeStub(&e, program);
                try b.appendSlice(alloc, e.code.items);
            } else if (std.mem.indexOf(u8, ext.name, "swift_getSingletonMetadata") != null and meta_pairs.len > 0) {
                // META-02: la metadata ya existe en la imagen. Se devuelve la
                // pareja (descriptor -> address point) con State = 0 (Complete),
                // solo para descriptores verificados. Cualquier otro: trap.
                for (meta_pairs) |mp| {
                    try b.append(alloc, op_i32_const);
                    try ulebList(&b, alloc, reg_base + 8);
                    try b.append(alloc, op_i64_load);
                    try ulebList(&b, alloc, 3);
                    try ulebList(&b, alloc, 0);
                    try b.append(alloc, op_i64_const);
                    try slebList(&b, alloc, @bitCast(mp.desc));
                    try b.append(alloc, op_i64_eq);
                    try b.append(alloc, op_if);
                    try b.append(alloc, 0x40);
                    // x0 = metadata
                    try b.append(alloc, op_i32_const);
                    try ulebList(&b, alloc, reg_base);
                    try b.append(alloc, op_i64_const);
                    try slebList(&b, alloc, @bitCast(mp.meta));
                    try b.append(alloc, op_i64_store);
                    try ulebList(&b, alloc, 3);
                    try ulebList(&b, alloc, 0);
                    // x1 = State Complete (0)
                    try b.append(alloc, op_i32_const);
                    try ulebList(&b, alloc, reg_base + 8);
                    try b.append(alloc, op_i64_const);
                    try slebList(&b, alloc, 0);
                    try b.append(alloc, op_i64_store);
                    try ulebList(&b, alloc, 3);
                    try ulebList(&b, alloc, 0);
                    try b.append(alloc, op_return);
                    try b.append(alloc, op_end);
                }
                try b.append(alloc, op_unreachable);
            } else if (two_reg) {
                // Contrato declarado (contracts.zig): x0 = arg ; x1 = 2*arg + 1
                try b.append(alloc, op_i32_const);
                try ulebList(&b, alloc, reg_base);
                try b.append(alloc, op_i64_load);
                try ulebList(&b, alloc, 3);
                try ulebList(&b, alloc, 0);
                try b.append(alloc, op_local_set);
                try ulebList(&b, alloc, 0);
                // x0 = t0, escrito explicitamente
                try b.append(alloc, op_i32_const);
                try ulebList(&b, alloc, reg_base);
                try b.append(alloc, op_local_get);
                try ulebList(&b, alloc, 0);
                try b.append(alloc, op_i64_store);
                try ulebList(&b, alloc, 3);
                try ulebList(&b, alloc, 0);
                // x1 = t0*2 + 1
                try b.append(alloc, op_i32_const);
                try ulebList(&b, alloc, reg_base + 8);
                try b.append(alloc, op_local_get);
                try ulebList(&b, alloc, 0);
                try b.append(alloc, op_i64_const);
                try slebList(&b, alloc, 2);
                try b.append(alloc, op_i64_mul);
                try b.append(alloc, op_i64_const);
                try slebList(&b, alloc, 1);
                try b.append(alloc, op_i64_add);
                try b.append(alloc, op_i64_store);
                try ulebList(&b, alloc, 3);
                try ulebList(&b, alloc, 0);
            } else {
                try b.append(alloc, op_unreachable);
            }
            try b.append(alloc, op_end);
            try ulebList(&sec, alloc, @intCast(b.items.len));
            try sec.appendSlice(alloc, b.items);
        }

        {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            try ulebList(&b, alloc, 0);
            try b.append(alloc, op_i32_const);
            try ulebList(&b, alloc, reg_base);
            try b.append(alloc, op_end);
            try ulebList(&sec, alloc, @intCast(b.items.len));
            try sec.appendSlice(alloc, b.items);
        }
        try appendSection(&module, alloc, 10, sec.items);
    }

    // data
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
            try sec.append(alloc, 0x00);
            try sec.append(alloc, 0x41);
            try slebList(&sec, alloc, @bitCast(sg.new_addr));
            try sec.append(alloc, 0x0B);
            try ulebList(&sec, alloc, @intCast(len));
            try sec.appendSlice(alloc, img.mem[start .. start + len]);
        }
        try appendSection(&module, alloc, 11, sec.items);
    }

    const bytes = try module.toOwnedSlice(alloc);
    return .{
        .bytes = bytes,
        .stats = .{
            .functions = program.funcs.len,
            .instructions = program.insns.len,
            .blocks = total_blocks,
            .wasm_bytes = bytes.len,
        },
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

fn slebList(list: *std.ArrayList(u8), alloc: std.mem.Allocator, v_in: i64) !void {
    var v = v_in;
    while (true) {
        const b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        const sign = (b & 0x40) != 0;
        if ((v == 0 and !sign) or (v == -1 and sign)) {
            try list.append(alloc, b);
            break;
        }
        try list.append(alloc, b | 0x80);
    }
}

fn appendSection(module: *std.ArrayList(u8), alloc: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try module.append(alloc, id);
    try ulebList(module, alloc, @intCast(payload.len));
    try module.appendSlice(alloc, payload);
}
