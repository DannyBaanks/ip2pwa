//! Scanner léxico de referencias simbólicas dentro de nombres manglados.
//!
//! Fuente primaria: `docs/ABI/Mangling.rst` §"Symbolic references" (vendored en
//! `docs/sources/Mangling.rst`, sha256 31aaf…):
//!
//!   symbolic-reference ::= [\x01-\x17] .{4}   // relativa
//!                        | [\x18-\x1F] .{8}   // absoluta (64-bit)
//!
//!   {any-generic-type, protocol, …} ::= '\x01' .{4}  // directa a un descriptor
//!   {any-generic-type, protocol, …} ::= '\x02' .{4}  // indirecta
//!
//! Clave que invalidaba las hipótesis anteriores: **un byte nulo puede formar
//! parte del payload de una referencia**, así que no es terminador mientras se
//! esté dentro de ella.
//!
//! Responsabilidades separadas:
//!   1. `scan`   — léxico: delimita y clasifica. No resuelve direcciones.
//!   2. `resolve`— resolución: el llamador decide qué es un destino válido.
//!   3. semántica y metadata: NO viven aquí.
const std = @import("std");

pub const Kind = enum {
    relative_direct, // \x01
    relative_indirect, // \x02
    relative_other, // \x03-\x17 (no implementado por el runtime)
    absolute, // \x18-\x1F
};

pub const Ref = struct {
    kind: Kind,
    control: u8,
    /// Offset: relativo (i32) o absoluto (u64), según kind.
    offset: i64,
    /// Dirección del payload dentro del flujo (base + índice del primer byte
    /// del payload). El offset relativo se aplica desde aquí.
    payload_addr: u64,
    /// Dirección resuelta aritméticamente, sin validar todavía.
    target: u64,
};

pub const Truncation = struct {
    at: usize,
    control: u8,
    needed: usize,
    available: usize,
};

pub const Report = struct {
    refs: []Ref,
    terminators: usize,
    truncated: ?Truncation,
    /// Bytes que no forman parte de ninguna referencia (texto manglado).
    plain_bytes: usize,

    pub fn count(self: Report, kind: Kind) usize {
        var n: usize = 0;
        for (self.refs) |r| if (r.kind == kind) {
            n += 1;
        };
        return n;
    }
};

pub const ScanError = error{OutOfMemory};

fn payloadLen(control: u8, ptr_size: u8) usize {
    return if (control <= 0x17) 4 else ptr_size;
}

/// Léxico puro. `base_addr` es la dirección (en espacio de módulo) del byte 0 de
/// `bytes`, para poder expresar `payload_addr` y calcular `target`.
pub fn scan(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    base_addr: u64,
    ptr_size: u8,
) ScanError!Report {
    var refs: std.ArrayList(Ref) = .empty;
    errdefer refs.deinit(alloc);

    var i: usize = 0;
    var plain: usize = 0;
    var terms: usize = 0;
    var truncated: ?Truncation = null;

    while (i < bytes.len) {
        const c = bytes[i];
        if (c >= 0x01 and c <= 0x1F) {
            const need = payloadLen(c, ptr_size);
            if (i + 1 + need > bytes.len) {
                truncated = .{ .at = i, .control = c, .needed = need, .available = bytes.len - i - 1 };
                break;
            }
            const payload_addr = base_addr + i + 1;
            var off: i64 = 0;
            if (need == 4) {
                const raw = std.mem.readInt(i32, bytes[i + 1 ..][0..4], .little);
                off = raw;
            } else {
                const raw = std.mem.readInt(u64, bytes[i + 1 ..][0..8], .little);
                off = @bitCast(raw);
            }
            const kind: Kind = switch (c) {
                0x01 => .relative_direct,
                0x02 => .relative_indirect,
                0x03...0x17 => .relative_other,
                else => .absolute,
            };
            // Las relativas son un offset desde el payload; las absolutas ya
            // SON la dirección (la gramática no las suma a nada).
            const target: u64 = if (kind == .absolute)
                @bitCast(off)
            else
                @bitCast(@as(i64, @bitCast(payload_addr)) +% off);
            try refs.append(alloc, .{
                .kind = kind,
                .control = c,
                .offset = off,
                .payload_addr = payload_addr,
                .target = target,
            });
            i += 1 + need;
            continue;
        }
        if (c == 0) terms += 1;
        plain += 1;
        i += 1;
    }

    return .{
        .refs = try refs.toOwnedSlice(alloc),
        .terminators = terms,
        .truncated = truncated,
        .plain_bytes = plain,
    };
}

pub fn deinit(alloc: std.mem.Allocator, r: *Report) void {
    alloc.free(r.refs);
}

// ---------------------------------------------------------------------------
// Fixtures: cada byte tiene interpretación conocida.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "referencia relativa directa (\x01) resuelve al descriptor esperado" {
    // En 0x2000 hay \x01 y su payload; el offset apunta a 0x3000.
    var buf: [5]u8 = undefined;
    buf[0] = 0x01;
    // payload en 0x2001; queremos target 0x3000 => offset 0xFFF
    std.mem.writeInt(i32, buf[1..5], 0xFFF, .little);
    var r = try scan(testing.allocator, &buf, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(@as(usize, 1), r.refs.len);
    try testing.expectEqual(Kind.relative_direct, r.refs[0].kind);
    try testing.expectEqual(@as(u64, 0x2001), r.refs[0].payload_addr);
    try testing.expectEqual(@as(u64, 0x3000), r.refs[0].target);
}

test "referencia relativa negativa" {
    var buf: [5]u8 = undefined;
    buf[0] = 0x01;
    // payload en 0x2001; target 0x1000 => offset = 0x1000 - 0x2001 = -0x1001
    std.mem.writeInt(i32, buf[1..5], -0x1001, .little);
    var r = try scan(testing.allocator, &buf, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(@as(u64, 0x1000), r.refs[0].target);
}

test "referencia indirecta (\x02) se clasifica distinto de la directa" {
    var buf: [5]u8 = undefined;
    buf[0] = 0x02;
    std.mem.writeInt(i32, buf[1..5], 0, .little);
    var r = try scan(testing.allocator, &buf, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(Kind.relative_indirect, r.refs[0].kind);
    try testing.expectEqual(@as(u64, 0x2001), r.refs[0].target);
}

test "kind no implementado (0x03) no se trata como valido, solo se clasifica" {
    var buf: [5]u8 = undefined;
    buf[0] = 0x03;
    std.mem.writeInt(i32, buf[1..5], 0, .little);
    var r = try scan(testing.allocator, &buf, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(Kind.relative_other, r.refs[0].kind);
}

test "referencia absoluta 64-bit (\x18) consume 9 bytes" {
    var buf: [9]u8 = undefined;
    buf[0] = 0x18;
    std.mem.writeInt(u64, buf[1..9], 0x1_0000_4000, .little);
    var r = try scan(testing.allocator, &buf, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(Kind.absolute, r.refs[0].kind);
    try testing.expectEqual(@as(u64, 0x1_0000_4000), r.refs[0].target);
    try testing.expectEqual(@as(usize, 0), r.plain_bytes);
}

test "un byte nulo dentro del payload NO termina la referencia" {
    var buf: [5]u8 = undefined;
    buf[0] = 0x01;
    std.mem.writeInt(i32, buf[1..5], 0x100, .little); // payload contiene 00 01 00 00
    try testing.expectEqual(@as(u8, 0x00), buf[1]);
    var r = try scan(testing.allocator, &buf, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(@as(usize, 1), r.refs.len);
    try testing.expectEqual(@as(usize, 0), r.terminators);
    try testing.expectEqual(@as(u64, 0x2101), r.refs[0].target);
}

test "referencia truncada se reporta y no se inventa el destino" {
    var buf: [3]u8 = undefined;
    buf[0] = 0x01;
    buf[1] = 0xAA;
    buf[2] = 0xBB;
    var r = try scan(testing.allocator, &buf, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(@as(usize, 0), r.refs.len);
    try testing.expect(r.truncated != null);
    try testing.expectEqual(@as(u8, 0x01), r.truncated.?.control);
    try testing.expectEqual(@as(usize, 4), r.truncated.?.needed);
    try testing.expectEqual(@as(usize, 2), r.truncated.?.available);
}

test "texto manglado con terminador: cero refs, un terminador" {
    const text = "$s13ISyWebKitCore\x00";
    var r = try scan(testing.allocator, text, 0x2000, 8);
    defer deinit(testing.allocator, &r);
    try testing.expectEqual(@as(usize, 0), r.refs.len);
    try testing.expectEqual(@as(usize, 1), r.terminators);
}

test "overflow aritmetico del offset no rompe el proceso" {
    var buf: [5]u8 = undefined;
    buf[0] = 0x01;
    std.mem.writeInt(i32, buf[1..5], std.math.maxInt(i32), .little);
    var r = try scan(testing.allocator, &buf, 0xFFFF_FFFF_FFFF_FF00, 8);
    defer deinit(testing.allocator, &r);
    // El target se calcula con envolvente; la validación es responsabilidad del
    // llamador, no del léxico.
    try testing.expectEqual(@as(usize, 1), r.refs.len);
}
