//! Resolución de símbolos importados.
//!
//! Dos piezas:
//!   1. la tabla de imports de `LC_DYLD_CHAINED_FIXUPS` (ordinal -> nombre);
//!   2. los stubs de `__TEXT,__stubs`, que son `adrp/ldr/br` hacia un slot GOT.
//!
//! Con eso, un `bl` a un stub deja de ser "dirección desconocida" y pasa a tener
//! nombre. Todavía no se ejecuta nada: esto sólo identifica la dependencia.
const std = @import("std");
const parser = @import("macho/parser.zig");
const a64 = @import("a64.zig");
const image_mod = @import("image.zig");

pub const Error = error{ BadFixups, BadSymbols, UnsupportedSymbolFormat, UnsupportedImportFormat };

pub const Binds = struct {
    alloc: std.mem.Allocator,
    names: [][]const u8, // by ordinal
    got: std.AutoHashMap(u64, []const u8), // GOT slot address -> name
    stubs: std.AutoHashMap(u64, []const u8), // stub address -> name

    pub fn deinit(self: *Binds) void {
        self.got.deinit();
        self.stubs.deinit();
        self.alloc.free(self.names);
    }

    pub fn lookup(self: *const Binds, addr: u64) ?[]const u8 {
        if (self.stubs.get(addr)) |n| return n;
        if (self.got.get(addr)) |n| return n;
        return null;
    }
};

fn zstr(buf: []const u8) []const u8 {
    const e = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..e];
}

pub fn resolve(alloc: std.mem.Allocator, parsed: *const parser.ParsedMachO, img: *const image_mod.Layout) !Binds {
    var names: [][]const u8 = &.{};
    var got = std.AutoHashMap(u64, []const u8).init(alloc);
    errdefer got.deinit();
    var stubs = std.AutoHashMap(u64, []const u8).init(alloc);
    errdefer stubs.deinit();

    if (parsed.chained_fixups) |cf| {
        const off: usize = @intCast(cf.dataoff);
        const len: usize = @intCast(cf.datasize);
        if (off + len > parsed.raw.len) return Error.BadFixups;
        const blob = parsed.raw[off .. off + len];

        const imports_off: usize = @intCast(std.mem.readInt(u32, blob[8..][0..4], .little));
        const symbols_off: usize = @intCast(std.mem.readInt(u32, blob[12..][0..4], .little));
        const imports_count = std.mem.readInt(u32, blob[16..][0..4], .little);
        const imports_format = std.mem.readInt(u32, blob[20..][0..4], .little);
        const symbols_format = std.mem.readInt(u32, blob[24..][0..4], .little);
        if (symbols_format != 0) return Error.UnsupportedSymbolFormat;

        names = try alloc.alloc([]const u8, imports_count);
        var i: u32 = 0;
        while (i < imports_count) : (i += 1) {
            const e = imports_off + i * switch (imports_format) {
                1 => @as(usize, 4),
                2 => @as(usize, 8),
                3 => @as(usize, 16),
                else => return Error.UnsupportedImportFormat,
            };
            if (e + 4 > blob.len) return Error.BadFixups;
            const raw = std.mem.readInt(u32, blob[e..][0..4], .little);
            const name_off: usize = switch (imports_format) {
                1, 2 => raw >> 9,
                else => @intCast(std.mem.readInt(u32, blob[e + 4 ..][0..4], .little)),
            };
            const abs = symbols_off + name_off;
            if (abs >= blob.len) return Error.BadSymbols;
            names[i] = zstr(blob[abs..]);
        }

        for (img.bind_slots) |slot| {
            if (slot.ordinal < names.len) try got.put(slot.addr, names[slot.ordinal]);
        }
    } else {
        names = try alloc.alloc([]const u8, 0);
    }

    // __TEXT,__stubs: adrp x16, page; ldr x16, [x16, #off]; br x16
    for (parsed.segments) |seg| {
        for (seg.sections) |sec| {
            if (!std.mem.eql(u8, zstr(&sec.sectname), "__stubs")) continue;
            const base_new = image_mod.new_base + (sec.addr - img.orig_base);
            var k: usize = 0;
            while (k + 12 <= sec.size) : (k += 12) {
                const fo: usize = @intCast(sec.offset + k);
                if (fo + 12 > parsed.raw.len) break;
                const w0 = std.mem.readInt(u32, parsed.raw[fo..][0..4], .little);
                const w1 = std.mem.readInt(u32, parsed.raw[fo + 4 ..][0..4], .little);
                const a = a64.decode(w0, base_new + k) catch continue;
                const b = a64.decode(w1, base_new + k + 4) catch continue;
                if (a.op != .adrp) continue;
                const page = (a.addr & ~@as(u64, 0xFFF)) +% @as(u64, @bitCast(a.imm));
                var target = page;
                if (b.op == .ldr and !b.reg_off) target +%= @as(u64, @bitCast(b.imm));
                if (got.get(target)) |name| {
                    try stubs.put(base_new + k, name);
                }
            }
        }
    }

    return .{ .alloc = alloc, .names = names, .got = got, .stubs = stubs };
}
