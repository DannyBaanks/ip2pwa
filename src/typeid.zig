//! TYPE-ID-01 — grafo de descriptores de contexto.
//!
//! Contrato (Swift >= 4.2), fuente primaria `docs/CORR-02-REPORT.md`:
//! issue swiftlang/swift#46511, comentarios 2018-03-08 — "cada descriptor
//! almacena un nombre **sin mangling** y apunta al descriptor de contexto de su
//! ámbito padre, ... hasta el contexto de módulo".
//!
//! Layout (docs/sources/ABI_Metadata.h):
//!   ContextDescriptor      { u32 Flags; i32 Parent; }               // +0, +4
//!   TypeContextDescriptor  : ContextDescriptor { i32 Name; ... }    // +8
//!   ModuleContextDescriptor: ContextDescriptor { i32 Name; }        // +8
//!
//! Flags (`MetadataValues.h:1965`): kind = Value & 0x1F, isUnique = 0x40,
//! isGeneric = 0x80.
//!
//! Responsabilidad única: reconstruir la identidad **nominal** caminando el
//! grafo. No construye metadata, no resuelve tipos genéricos concretos y no
//! inventa nombres para contextos anónimos: los marca `<anonymous>`.
const std = @import("std");

pub const MAX_DEPTH: u8 = 32;
pub const MAX_NAME: usize = 512;

pub const Kind = enum(u5) {
    module = 0,
    extension_ctx = 1,
    anonymous = 2,
    protocol = 3,
    opaque_type = 4,
    class = 16,
    structure = 17,
    enumeration = 18,
    other = 31,

    pub fn fromFlags(flags: u32) Kind {
        const k: u5 = @intCast(flags & 0x1F);
        return switch (k) {
            0 => .module,
            1 => .extension_ctx,
            2 => .anonymous,
            3 => .protocol,
            4 => .opaque_type,
            16 => .class,
            17 => .structure,
            18 => .enumeration,
            else => .other,
        };
    }

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .module => "module",
            .extension_ctx => "extension",
            .anonymous => "anonymous",
            .protocol => "protocol",
            .opaque_type => "opaque",
            .class => "class",
            .structure => "struct",
            .enumeration => "enum",
            .other => "other",
        };
    }

    /// Solo estos kinds llevan `Name` en +8. `extension` lleva ahí el puntero
    /// al contexto extendido y `anonymous` su mangled name; leerlos como nombre
    /// produciría basura plausible, que es peor que un fallo.
    pub fn hasName(self: Kind) bool {
        return switch (self) {
            .module, .protocol, .class, .structure, .enumeration => true,
            else => false,
        };
    }
};

pub const Status = enum {
    ok,
    cycle,
    depth_exceeded,
    bad_parent,
    bad_name,
    root_not_module,
};

pub const Context = struct {
    addr: u64,
    kind: Kind,
    is_generic: bool,
    is_unique: bool,
    parent: ?u64,
    name: ?[]const u8,
};

pub const Identity = struct {
    /// "Module.Context.Name" con `<anonymous>` para contextos anónimos.
    text: []u8,
    status: Status,
    depth: u8,
    /// Descriptor raíz (módulo) cuando status == .ok.
    root: ?u64,
    /// Dirección del descriptor cuya identidad se pidió.
    addr: u64,
};

pub const ReadError = error{ Truncated, BadName };

fn readI32(mem: []const u8, at: u64) ?i32 {
    if (at + 4 > mem.len) return null;
    return std.mem.readInt(i32, mem[@intCast(at)..][0..4], .little);
}

/// Resuelve un puntero relativo con signo de 32 bits desde el propio campo.
fn relTarget(mem: []const u8, field: u64) ?u64 {
    const rel = readI32(mem, field) orelse return null;
    if (rel == 0) return null;
    return @bitCast(@as(i64, @bitCast(field)) +% @as(i64, rel));
}

fn readName(mem: []const u8, addr: u64) ?[]const u8 {
    const target = relTarget(mem, addr + 8) orelse return null;
    if (target >= mem.len) return null;
    const rest = mem[@intCast(target)..];
    const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, MAX_NAME)], 0) orelse return null;
    return rest[0..end];
}

pub fn readContext(mem: []const u8, addr: u64) ReadError!Context {
    if (addr + 8 > mem.len) return error.Truncated;
    const flags = std.mem.readInt(u32, mem[@intCast(addr)..][0..4], .little);
    const kind = Kind.fromFlags(flags);
    const parent = relTarget(mem, addr + 4);
    var name: ?[]const u8 = null;
    if (kind.hasName()) name = readName(mem, addr);
    return .{
        .addr = addr,
        .kind = kind,
        .is_generic = (flags & 0x80) != 0,
        .is_unique = (flags & 0x40) != 0,
        .parent = parent,
        .name = name,
    };
}

/// Camina de `addr` a la raíz y compone la identidad. Ciclos y profundidad
/// excesiva se reportan; nunca se cuelga.
pub fn identity(alloc: std.mem.Allocator, mem: []const u8, addr: u64) !Identity {
    var chain: [MAX_DEPTH]Context = undefined;
    var n: u8 = 0;
    var seen: [MAX_DEPTH]u64 = undefined;
    var status: Status = .ok;

    var cur: ?u64 = addr;
    while (cur) |a| {
        if (n >= MAX_DEPTH) {
            status = .depth_exceeded;
            break;
        }
        for (seen[0..n]) |s| {
            if (s == a) {
                status = .cycle;
                break;
            }
        }
        if (status != .ok) break;
        seen[n] = a;
        const ctx = readContext(mem, a) catch {
            status = .bad_parent;
            break;
        };
        chain[n] = ctx;
        n += 1;
        if (ctx.kind == .module) break;
        if (ctx.parent == null) {
            // No hay padre y no es módulo: cadena incompleta, no inventar raíz.
            status = .root_not_module;
            break;
        }
        cur = ctx.parent;
    }

    if (status == .ok and (n == 0 or chain[n - 1].kind != .module)) status = .root_not_module;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const c = chain[i];
        if (buf.items.len != 0) try buf.append(alloc, '.');
        if (c.name) |nm| {
            if (nm.len == 0) {
                try buf.appendSlice(alloc, "<unnamed>");
            } else {
                try buf.appendSlice(alloc, nm);
            }
        } else {
            try buf.appendSlice(alloc, switch (c.kind) {
                .anonymous => "<anonymous>",
                .extension_ctx => "<extension>",
                else => "<unnamed>",
            });
        }
    }

    return .{
        .text = try buf.toOwnedSlice(alloc),
        .status = status,
        .depth = n,
        .root = if (n > 0) chain[n - 1].addr else null,
        .addr = addr,
    };
}

pub fn deinit(alloc: std.mem.Allocator, id: *Identity) void {
    alloc.free(id.text);
}

// ---------------------------------------------------------------------------
// Fixtures: descriptores sintéticos, cada byte con interpretación conocida.
// ---------------------------------------------------------------------------

const testing = std.testing;

const Layout = struct {
    mem: []u8,
    /// Arena de cadenas, separada de los descriptores: si comparten espacio,
    /// un descriptor posterior sobrescribe el nombre de otro.
    str_at: u64,

    fn init(alloc: std.mem.Allocator, size: usize) !Layout {
        return .{ .mem = try alloc.alloc(u8, size), .str_at = @intCast(size / 2) };
    }

    fn allocStr(self: *Layout, nm: []const u8) u64 {
        const a = self.str_at;
        @memcpy(self.mem[@intCast(a)..][0..nm.len], nm);
        self.mem[@intCast(a + nm.len)] = 0;
        self.str_at = a + nm.len + 1;
        return a;
    }
    fn deinit(self: *Layout, alloc: std.mem.Allocator) void {
        alloc.free(self.mem);
        self.* = undefined;
    }
    fn desc(self: *Layout, addr: u64, kind: Kind, generic: bool, unique: bool, parent: ?u64, name: ?[]const u8) void {
        var flags: u32 = @intFromEnum(kind);
        if (generic) flags |= 0x80;
        if (unique) flags |= 0x40;
        std.mem.writeInt(u32, self.mem[@intCast(addr)..][0..4], flags, .little);
        const prel: i32 = if (parent) |p| @intCast(@as(i64, @intCast(p)) - @as(i64, @intCast(addr + 4))) else 0;
        std.mem.writeInt(i32, self.mem[@intCast(addr + 4)..][0..4], prel, .little);
        if (name) |nm| {
            const saddr: u64 = self.allocStr(nm);
            const nrel: i32 = @intCast(@as(i64, @intCast(saddr)) - @as(i64, @intCast(addr + 8)));
            std.mem.writeInt(i32, self.mem[@intCast(addr + 8)..][0..4], nrel, .little);
        } else {
            std.mem.writeInt(i32, self.mem[@intCast(addr + 8)..][0..4], 0, .little);
        }
    }
};

test "struct simple cuelga del modulo" {
    var l = try Layout.init(testing.allocator, 0x2000);
    defer l.deinit(testing.allocator);
    l.desc(0x100, .module, false, true, null, "MyModule");
    l.desc(0x200, .structure, false, true, 0x100, "Foo");

    var id = try identity(testing.allocator, l.mem, 0x200);
    defer deinit(testing.allocator, &id);
    try testing.expectEqual(Status.ok, id.status);
    try testing.expectEqualStrings("MyModule.Foo", id.text);
    try testing.expectEqual(@as(u8, 2), id.depth);
    try testing.expectEqual(@as(u64, 0x100), id.root.?);
}

test "tipo anidado conserva el contexto intermedio" {
    var l = try Layout.init(testing.allocator, 0x3000);
    defer l.deinit(testing.allocator);
    l.desc(0x100, .module, false, true, null, "M");
    l.desc(0x200, .structure, false, true, 0x100, "Outer");
    l.desc(0x300, .enumeration, false, true, 0x200, "Inner");

    var id = try identity(testing.allocator, l.mem, 0x300);
    defer deinit(testing.allocator, &id);
    try testing.expectEqualStrings("M.Outer.Inner", id.text);
    try testing.expectEqual(@as(u8, 3), id.depth);
}

test "mismo nombre en modulos distintos no es el mismo tipo" {
    var l = try Layout.init(testing.allocator, 0x3000);
    defer l.deinit(testing.allocator);
    l.desc(0x100, .module, false, true, null, "A");
    l.desc(0x800, .module, false, true, null, "B");
    l.desc(0x200, .structure, false, true, 0x100, "Foo");
    l.desc(0x900, .structure, false, true, 0x800, "Foo");

    var a_id = try identity(testing.allocator, l.mem, 0x200);
    defer deinit(testing.allocator, &a_id);
    var b_id = try identity(testing.allocator, l.mem, 0x900);
    defer deinit(testing.allocator, &b_id);
    try testing.expectEqualStrings("A.Foo", a_id.text);
    try testing.expectEqualStrings("B.Foo", b_id.text);
    try testing.expect(!std.mem.eql(u8, a_id.text, b_id.text));
}

test "contexto anonimo se marca, no se inventa" {
    var l = try Layout.init(testing.allocator, 0x4000);
    defer l.deinit(testing.allocator);
    l.desc(0x100, .module, false, true, null, "M");
    l.desc(0x200, .anonymous, false, false, 0x100, null);
    l.desc(0x300, .structure, false, false, 0x200, "Hidden");

    var id = try identity(testing.allocator, l.mem, 0x300);
    defer deinit(testing.allocator, &id);
    try testing.expectEqual(Status.ok, id.status);
    try testing.expectEqualStrings("M.<anonymous>.Hidden", id.text);
}

test "ciclo de padre se detecta y no cuelga" {
    var l = try Layout.init(testing.allocator, 0x2000);
    defer l.deinit(testing.allocator);
    l.desc(0x200, .structure, false, true, 0x300, "A");
    l.desc(0x300, .structure, false, true, 0x200, "B");

    var id = try identity(testing.allocator, l.mem, 0x200);
    defer deinit(testing.allocator, &id);
    try testing.expectEqual(Status.cycle, id.status);
}

test "padre fuera de rango se reporta como bad_parent" {
    var l = try Layout.init(testing.allocator, 0x2000);
    defer l.deinit(testing.allocator);
    l.desc(0x200, .structure, false, true, 0x9000, "A");

    var id = try identity(testing.allocator, l.mem, 0x200);
    defer deinit(testing.allocator, &id);
    try testing.expectEqual(Status.bad_parent, id.status);
}

test "cadena demasiado profunda no se acepta" {
    var l = try Layout.init(testing.allocator, 0x8000);
    defer l.deinit(testing.allocator);
    // 40 contextos encadenados, sin modulo: supera MAX_DEPTH.
    var i: u32 = 0;
    while (i < 40) : (i += 1) {
        const addr: u64 = 0x100 + @as(u64, i) * 0x40;
        l.desc(addr, .structure, false, false, if (i == 0) null else addr - 0x40, "T");
    }
    var id = try identity(testing.allocator, l.mem, 0x100 + 39 * 0x40);
    defer deinit(testing.allocator, &id);
    try testing.expectEqual(Status.depth_exceeded, id.status);
}

test "descriptor sin modulo en la raiz no se declara identidad valida" {
    var l = try Layout.init(testing.allocator, 0x2000);
    defer l.deinit(testing.allocator);
    l.desc(0x200, .structure, false, true, null, "Orphan");

    var id = try identity(testing.allocator, l.mem, 0x200);
    defer deinit(testing.allocator, &id);
    try testing.expectEqual(Status.root_not_module, id.status);
}

test "generic y unique se leen de los bits 7 y 6" {
    var l = try Layout.init(testing.allocator, 0x2000);
    defer l.deinit(testing.allocator);
    l.desc(0x100, .module, false, true, null, "M");
    l.desc(0x200, .structure, true, true, 0x100, "G");
    const c = try readContext(l.mem, 0x200);
    try testing.expect(c.is_generic);
    try testing.expect(c.is_unique);
    try testing.expectEqual(Kind.structure, c.kind);
}
