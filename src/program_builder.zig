//! Construcción del programa: desde una función de entrada, sigue las llamadas
//! (`bl`) y decodifica la clausura completa.
//!
//! Dos decisiones que importan:
//!
//! 1. **Decodificación por CFG, no lineal.** Un decodificador lineal se come los
//!    literal pools que el compilador deja dentro del rango de la función. Aquí
//!    sólo se decodifica lo alcanzable desde la entrada (fallthrough, saltos y
//!    llamadas), así que los pools nunca se interpretan como código.
//!
//! 2. **Decodificar en la dirección nueva.** Las instrucciones se decodifican
//!    ya desplazadas, para que `adrp`/`adr` calculen direcciones dentro de la
//!    memoria de wasm sin ningún parámetro extra en los emisores.
const std = @import("std");
const a64 = @import("a64.zig");
const parser = @import("macho/parser.zig");
const extract = @import("extract.zig");
const binds_mod = @import("binds.zig");
const swiftmeta = @import("swiftmeta.zig");

pub const Error = error{
    NoTextSection,
    EntryNotInText,
    UnsupportedInstruction,
    BranchOutsideFunction,
    CallTargetOutsideImage,
    TooManyFunctions,
    EmptyFunction,
};

pub const max_functions = 768;
/// Instrumentation: how many runtime type lookups were replaced by a real
/// accessor in the image. Reported by `closures`.
pub var type_rewrites: usize = 0;
pub var indirect_rewrites: usize = 0;

pub const max_insns = 200_000;

pub const Stats = struct {
    functions: usize,
    instructions: usize,
    blocks: usize,
};

fn zstr(buf: []const u8) []const u8 {
    const e = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..e];
}

const Text = struct { addr: u64, size: u64 };

fn findText(parsed: *const parser.ParsedMachO) ?Text {
    for (parsed.segments) |seg| {
        for (seg.sections) |sec| {
            if (!std.mem.eql(u8, zstr(&sec.sectname), "__text")) continue;
            return .{ .addr = sec.addr, .size = sec.size };
        }
    }
    return null;
}

/// Decode the reachable instruction graph of one function.
fn decodeCfg(
    alloc: std.mem.Allocator,
    code: []const u8, // bytes from the function's first instruction to section end
    base: u64, // address of code[0] (already slid)
    window_end: u64, // exclusive; first address that belongs to another function
    calls: *std.ArrayList(u64),
) ![]a64.Insn {
    var seen = std.AutoHashMap(u64, void).init(alloc);
    defer seen.deinit();
    var work: std.ArrayList(u64) = .empty;
    defer work.deinit(alloc);
    var list: std.ArrayList(a64.Insn) = .empty;
    errdefer list.deinit(alloc);

    try work.append(alloc, base);
    while (work.pop()) |addr| {
        if (addr < base or addr >= window_end) {
            std.debug.print("ip2pwa: branch 0x{x} outside function [0x{x},0x{x})\n", .{ addr, base, window_end });
            return Error.BranchOutsideFunction;
        }
        if ((addr - base) % 4 != 0) return Error.UnsupportedInstruction;
        if (seen.contains(addr)) continue;
        try seen.put(addr, {});

        const off: usize = @intCast(addr - base);
        if (off + 4 > code.len) return Error.UnsupportedInstruction;
        const w = std.mem.readInt(u32, code[off..][0..4], .little);
        const insn = a64.decode(w, addr) catch |e| {
            std.debug.print("ip2pwa: unsupported at 0x{x} word=0x{x:0>8} ({t})\n", .{ addr, w, e });
            return Error.UnsupportedInstruction;
        };
        try list.append(alloc, insn);

        switch (insn.op) {
            .ret => {},
            .b => {
                // A branch out of the window is a tail call: the callee returns
                // straight to OUR caller, so it becomes a call edge and the
                // current frame is replaced (no push).
                if (insn.target >= base and insn.target < window_end) {
                    try work.append(alloc, insn.target);
                } else {
                    try calls.append(alloc, insn.target);
                }
            },
            .bcond, .cbz, .cbnz, .tbz, .tbnz => {
                try work.append(alloc, insn.target);
                try work.append(alloc, addr + 4);
            },
            .bl => {
                try calls.append(alloc, insn.target);
                try work.append(alloc, addr + 4);
            },
            else => try work.append(alloc, addr + 4),
        }
    }

    std.mem.sort(a64.Insn, list.items, {}, struct {
        fn lt(_: void, x: a64.Insn, y: a64.Insn) bool {
            return x.addr < y.addr;
        }
    }.lt);
    return list.toOwnedSlice(alloc);
}

/// Functions whose address is taken (`adrp`+`add` pair) must enter the closure:
/// an indirect call can land on them without any `bl` pointing there.
fn addAddressTaken(
    alloc: std.mem.Allocator,
    insns: []const a64.Insn,
    text_lo: u64,
    text_hi: u64,
    new_base: u64,
    orig_base: u64,
    queue: *std.ArrayList(u64),
) !void {
    var i: usize = 0;
    while (i + 1 < insns.len) : (i += 1) {
        const a = insns[i];
        if (a.op != .adrp) continue;
        const page = (a.addr & ~@as(u64, 0xFFF)) +% @as(u64, @bitCast(a.imm));
        var j = i + 1;
        while (j < insns.len and j <= i + 4) : (j += 1) {
            const b = insns[j];
            if (b.op == .add_imm and b.rn == a.rd) {
                const target = page +% @as(u64, @bitCast(b.imm));
                if (target >= text_lo and target < text_hi) {
                    try queue.append(alloc, target - new_base + orig_base);
                }
                break;
            }
            if (b.isTerminator()) break;
        }
    }
}

/// Recover the mangled-name argument of `swift_getTypeByMangledNameInContext`
/// from the instructions that set x0 just before the call.
fn recoverNameArg(body: []a64.Insn, i: usize) ?u64 {
    var k = i;
    while (k > 0) {
        k -= 1;
        const prev = body[k];
        if (prev.op == .nop) continue;
        return nameArgFrom(body, k);
    }
    return null;
}

fn nameArgFrom(body: []a64.Insn, i: usize) ?u64 {
    if (i == 0) return null;
    const prev = body[i - 1];
    if (prev.op == .add_imm and prev.rd == 0) {
        if (i >= 2 and body[i - 2].op == .adrp and body[i - 2].rd == prev.rn) {
            const page = (body[i - 2].addr & ~@as(u64, 0xFFF)) +% @as(u64, @bitCast(body[i - 2].imm));
            return page +% @as(u64, @bitCast(prev.imm));
        }
        return null;
    }
    if (prev.op == .adrp and prev.rd == 0) {
        return (prev.addr & ~@as(u64, 0xFFF)) +% @as(u64, @bitCast(prev.imm));
    }
    if (prev.op == .adr and prev.rd == 0) {
        return prev.addr +% @as(u64, @bitCast(prev.imm));
    }
    return null;
}

fn isTypeLookup(name: []const u8) bool {
    return std.mem.eql(u8, name, "_swift_getTypeByMangledNameInContext") or
        std.mem.eql(u8, name, "___swift_instantiateConcreteTypeFromMangledName") or
        std.mem.eql(u8, name, "_swift_getTypeByMangledNameInContextInMetadataState");
}

fn tryTypeRewrite(
    body: []a64.Insn,
    i: usize,
    meta: []const swiftmeta.Entry,
    mem: []const u8,
) bool {
    const addr = recoverNameArg(body, i) orelse return false;
    if (addr >= mem.len) return false;
    const z = std.mem.indexOfScalar(u8, mem[@intCast(addr)..], 0) orelse return false;
    const mangled = mem[@intCast(addr)..][0..z];
    const accessor = swiftmeta.findAccessor(meta, mangled) orelse return false;
    body[i].op = .bl;
    body[i].target = accessor;
    type_rewrites += 1;
    return true;
}

/// Rewrite the two call shapes Swift actually emits:
///
///   1. `adrp Rd, got; ldr Rd, [Rd]; blr Rd` -> direct `bl <slot>`, so the
///      symbol-resolution path (and the stub) applies. Without this, every
///      external call goes through a GOT slot we zeroed, and traps.
///
///   2. `swift_getTypeByMangledNameInContext(name, len, ...)`: if the name is
///      recoverable and the type is declared in this image, call its metadata
///      accessor instead — a real function, not a stub.
/// Symbols satisfied by "do nothing, x0 already holds the answer".
/// `_swift_getSingletonMetadata` only qualifies when the image has no metadata
/// completion records: with records, completing them is real work.
pub fn identityFor(name: []const u8, allow_singleton: bool) bool {
    const always = [_][]const u8{
        "_swift_retain",              "_swift_release",
        "_swift_bridgeObjectRetain",  "_swift_bridgeObjectRelease",
        "_swift_deallocObject",       "_objc_retain",
        "_objc_release",              "_swift_tryPin",
        "_swift_unknownObjectRetain", "_swift_unknownObjectRelease",
    };
    for (always) |n| if (std.mem.eql(u8, name, n)) return true;
    if (allow_singleton and std.mem.eql(u8, name, "_swift_getSingletonMetadata")) return true;
    return false;
}

fn writesRd(op: a64.Op) bool {
    return switch (op) {
        .str, .stp, .b, .bl, .br, .blr, .bcond, .cbz, .cbnz, .tbz, .tbnz, .ret, .nop => false,
        else => true,
    };
}

fn resolveIndirectCalls(
    body: []a64.Insn,
    binds: *const binds_mod.Binds,
    meta: []const swiftmeta.Entry,
    mem: []const u8,
) void {
    var tracked: [32]?u64 = [_]?u64{null} ** 32;

    for (body, 0..) |*insn, i| {
        switch (insn.op) {
            .adrp => {
                tracked[insn.rd] = (insn.addr & ~@as(u64, 0xFFF)) +% @as(u64, @bitCast(insn.imm));
            },
            .ldr => {
                if (!insn.reg_off) {
                    if (tracked[insn.rn]) |base| {
                        tracked[insn.rd] = base +% @as(u64, @bitCast(insn.imm));
                    } else tracked[insn.rd] = null;
                } else tracked[insn.rd] = null;
            },
            .blr => {
                const slot = tracked[insn.rn] orelse continue;
                const name = binds.got.get(slot) orelse continue;

                // (2) type metadata lookup -> real accessor in the image
                if (isTypeLookup(name) and tryTypeRewrite(body, i, meta, mem)) continue;

                // (1) any other indirect external call -> direct stub call
                insn.op = .bl;
                insn.target = slot;
                indirect_rewrites += 1;
            },
            .bl => {
                // Direct call to a type-lookup stub: same rewrite, name comes
                // from the adr/adrp that set x0.
                const name = binds.lookup(insn.target) orelse continue;
                if (isTypeLookup(name)) _ = tryTypeRewrite(body, i, meta, mem);
            },
            else => {
                // Only clear registers the instruction actually writes: for
                // stores `rd` is a source, and clearing on it killed the
                // adrp/ldr tracking (dbg_tracked stayed at 0).
                if (writesRd(insn.op) and insn.rd != 31) tracked[insn.rd] = null;
                if (insn.op == .ldp and insn.ra != 31) tracked[insn.ra] = null;
            },
        }
    }
}

/// Build the call closure rooted at `entry_guest`, decoding at `guest + slide`.
pub fn build(
    alloc: std.mem.Allocator,
    parsed: *const parser.ParsedMachO,
    entry_guest: u64,
    orig_base: u64,
    new_base: u64,
    extra_roots: []const u64,
    allow_singleton_identity: bool,
    binds: ?*const binds_mod.Binds,
    meta: []const swiftmeta.Entry,
    sites: []const swiftmeta.Site,
    mem: []const u8,
) !a64.Program {
    // guest address -> address inside wasm linear memory
    const slid = struct {
        fn f(g: u64, ob: u64, nb: u64) u64 {
            return nb + (g - ob);
        }
    }.f;
    const text = findText(parsed) orelse return Error.NoTextSection;
    const text_end = text.addr + text.size;
    if (entry_guest < text.addr or entry_guest >= text_end) return Error.EntryNotInText;

    // symbol addresses inside __text (function boundaries)
    var syms: std.ArrayList(u64) = .empty;
    defer syms.deinit(alloc);
    var names = std.AutoHashMap(u64, []const u8).init(alloc);
    defer names.deinit();

    if (parsed.symtab) |st| {
        const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
        if (strtab_end <= parsed.raw.len) {
            const strtab = parsed.raw[st.stroff..strtab_end];
            var i: usize = 0;
            while (i < st.nsyms) : (i += 1) {
                const off = @as(usize, st.symoff) + i * 16;
                if (off + 16 > parsed.raw.len) break;
                const n_strx = std.mem.readInt(u32, parsed.raw[off..][0..4], .little);
                const n_type = parsed.raw[off + 4];
                const n_value = std.mem.readInt(u64, parsed.raw[off + 8..][0..8], .little);
                if ((n_type & 0x0e) != 0x0e) continue; // N_SECT
                if (n_value < text.addr or n_value >= text_end) continue;
                try syms.append(alloc, n_value);
                if (n_strx < strtab.len) {
                    const nz = strtab[n_strx..];
                    const end = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
                    names.put(n_value, nz[0..end]) catch {};
                }
            }
        }
    }
    std.mem.sort(u64, syms.items, {}, std.sort.asc(u64));
    { // dedupe
        var w: usize = 0;
        for (syms.items) |v| {
            if (w == 0 or syms.items[w - 1] != v) {
                syms.items[w] = v;
                w += 1;
            }
        }
        syms.shrinkRetainingCapacity(w);
    }

    var insns: std.ArrayList(a64.Insn) = .empty;
    errdefer insns.deinit(alloc);
    var funcs: std.ArrayList(a64.Func) = .empty;
    errdefer funcs.deinit(alloc);

    var externals: std.ArrayList(a64.External) = .empty;
    errdefer externals.deinit(alloc);
    var done = std.AutoHashMap(u64, void).init(alloc);
    defer done.deinit();
    var queue: std.ArrayList(u64) = .empty;
    defer queue.deinit(alloc);
    var head: usize = 0;

    // FIFO, so the entry function is always funcs[0]: the wasm trampoline calls
    // it by index.
    try queue.append(alloc, entry_guest);
    // Function pointers found in relocated data: keep only real symbol starts,
    // so a string constant in __cstring is not mistaken for code.
    for (extra_roots) |r| {
        if (std.mem.indexOfScalar(u64, syms.items, r) != null) try queue.append(alloc, r);
    }
    // Accessors that the runtime type resolver may dispatch to.
    for (sites) |s| {
        if (std.mem.indexOfScalar(u64, syms.items, s.accessor) != null) try queue.append(alloc, s.accessor);
    }
    while (head < queue.items.len) {
        const guest_addr = queue.items[head];
        head += 1;
        if (done.contains(guest_addr)) continue;
        if (funcs.items.len >= max_functions) return Error.TooManyFunctions;
        if (insns.items.len >= max_insns) return Error.TooManyFunctions;
        try done.put(guest_addr, {});

        const loc = extract.findAddress(alloc, parsed, guest_addr) catch return Error.EntryNotInText;

        // function extent = up to the next symbol start (or end of __text)
        var window_guest: u64 = text_end;
        for (syms.items) |s| {
            if (s > guest_addr) {
                window_guest = s;
                break;
            }
        }

        var calls: std.ArrayList(u64) = .empty;
        defer calls.deinit(alloc);

        const body = try decodeCfg(alloc, loc.code, slid(guest_addr, orig_base, new_base), slid(window_guest, orig_base, new_base), &calls);
        // `body` se usa más abajo (addAddressTaken): se libera al final de la
        // iteración. Antes se liberaba justo tras copiarlo y addAddressTaken
        // leía memoria liberada (C9): en Debug el patrón 0xAA borraba los
        // ADR/ADRP y nunca se encontraban funciones con la dirección tomada.
        defer alloc.free(body);
        const blen = body.len;
        if (blen == 0) return Error.EmptyFunction;

        if (binds) |b| resolveIndirectCalls(body, b, meta, mem);

        const start = insns.items.len;
        try insns.appendSlice(alloc, body);
        try funcs.append(alloc, .{
            .name = names.get(guest_addr) orelse "",
            .addr = slid(guest_addr, orig_base, new_base),
            .start = start,
            .len = blen,
            .end_addr = slid(window_guest, orig_base, new_base),
        });

        try addAddressTaken(
            alloc,
            body,
            slid(text.addr, orig_base, new_base),
            slid(text_end, orig_base, new_base),
            new_base,
            orig_base,
            &queue,
        );

        for (calls.items) |target| {
            const lo = slid(text.addr, orig_base, new_base);
            const hi = slid(text_end, orig_base, new_base);
            if (target >= lo and target < hi) {
                try queue.append(alloc, target - new_base + orig_base);
                continue;
            }
            // Outside the image: either a named import (resolved through the
            // stub/GOT chain) or a genuine dead end.
            const name = if (binds) |b| b.lookup(target) else null;
            if (name) |n| {
                var found = false;
                for (externals.items) |*e| {
                    if (std.mem.eql(u8, e.name, n)) {
                        e.calls += 1;
                        found = true;
                        break;
                    }
                }
                if (!found) try externals.append(alloc, .{
                    .name = n,
                    .addr = target,
                    .calls = 1,
                    .identity = identityFor(n, allow_singleton_identity),
                });
                continue;
            }
            return Error.CallTargetOutsideImage;
        }
    }

    return a64.Program.finalize(
        alloc,
        try insns.toOwnedSlice(alloc),
        try funcs.toOwnedSlice(alloc),
        try externals.toOwnedSlice(alloc),
        try typeSites(alloc, sites, new_base, orig_base),
    );
}

/// Keep only the sites whose accessor actually made it into the closure.
fn typeSites(
    alloc: std.mem.Allocator,
    sites: []const swiftmeta.Site,
    new_base: u64,
    orig_base: u64,
) ![]a64.TypeSite {
    var out: std.ArrayList(a64.TypeSite) = .empty;
    errdefer out.deinit(alloc);
    for (sites) |s| {
        try out.append(alloc, .{
            .str_addr = s.str_addr,
            .accessor = new_base + (s.accessor - orig_base),
        });
    }
    return out.toOwnedSlice(alloc);
}

pub fn stats(program: *const a64.Program) Stats {
    var blocks: usize = 0;
    for (program.funcs) |f| {
        // count block starts: first insn + any branch target + fallthrough after a branch
        blocks += 1;
        const end = f.start + f.len;
        var i = f.start;
        while (i < end) : (i += 1) {
            const insn = program.insns[i];
            if (insn.isTerminator() and insn.op != .ret) blocks += 1;
        }
    }
    return .{ .functions = program.funcs.len, .instructions = program.insns.len, .blocks = blocks };
}
