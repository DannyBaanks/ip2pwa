//! Entrada wasm del inspector.
//!
//! Protocolo con el navegador (sin allocadores compartidos ni convenciones
//! ocultas):
//!   1. p  = ip2pwa_alloc(len)        -> puntero a len bytes libres
//!   2.       (JS escribe el .ipa ahí)
//!   3. n  = ip2pwa_inspect(p, len, out, cap) -> bytes de JSON escritos en out
//!   4.       (JS lee out[0..n] y lo parsea)
//! n == 0 significa que no cabía el JSON; nunca se devuelve un resultado
//! truncado como si fuera válido.
const std = @import("std");
const analyze = @import("analyze.zig");

var list_buf: [8]u8 = undefined;

export fn ip2pwa_alloc(n: u32) ?[*]u8 {
    const a = std.heap.wasm_allocator;
    const buf = a.alloc(u8, n) catch return null;
    return buf.ptr;
}

fn addStr(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(a, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                const tmp = try std.fmt.allocPrint(a, "\\u{x:0>4}", .{c});
                try out.appendSlice(a, tmp);
            },
            else => try out.append(a, c),
        }
    }
    try out.append(a, '"');
}

fn addFmt(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(a, fmt, args);
    try out.appendSlice(a, s);
}

fn copyOut(out: [*]u8, cap: u32, body: []const u8) u32 {
    if (body.len == 0 or body.len > cap) return 0;
    @memcpy(out[0..body.len], body);
    return @intCast(body.len);
}

export fn ip2pwa_inspect(src: [*]const u8, len: u32, out: [*]u8, cap: u32) u32 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.wasm_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (len == 0 or len > 512 * 1024 * 1024) return 0;
    const data = src[0..len];

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);

    const rep = analyze.bytes(a, data) catch |e| {
        addFmt(a, &buf, "{{\"ok\":false,\"error\":\"{t}\"}}", .{e}) catch return 0;
        return copyOut(out, cap, buf.items);
    };

    var sha_buf: [64]u8 = undefined;
    const sha = std.fmt.bufPrint(&sha_buf, "{x}", .{rep.sha256}) catch "";

    addFmt(a, &buf, "{{\"ok\":true,\"schema\":\"ip2pwa.browser.v0\",", .{}) catch return 0;
    addFmt(a, &buf, "\"kind\":\"{s}\",\"size\":{d},", .{ @tagName(rep.kind), rep.size }) catch return 0;
    addFmt(a, &buf, "\"sha256\":\"{s}\",\"zip_entries\":{d},", .{ sha, rep.zip_entries }) catch return 0;
    addFmt(a, &buf, "\"app_root\":", .{}) catch return 0;
    addStr(a, &buf, rep.app_root) catch return 0;
    addFmt(a, &buf, ",\"exe\":", .{}) catch return 0;
    addStr(a, &buf, rep.exe_path) catch return 0;
    addFmt(a, &buf, ",\"arch\":\"{s}\",\"filetype\":\"{s}\",\"platform\":\"{s}\",", .{ rep.arch, rep.filetype, rep.platform }) catch return 0;
    addFmt(a, &buf, "\"minos\":\"{d}.{d}.{d}\",", .{ rep.minos[0], rep.minos[1], rep.minos[2] }) catch return 0;
    addFmt(a, &buf, "\"has_encryption\":{s},\"cryptid\":{d},\"chained_fixups\":{s},", .{
        if (rep.has_encryption) "true" else "false", rep.cryptid, if (rep.has_chained_fixups) "true" else "false",
    }) catch return 0;
    addFmt(a, &buf, "\"imports\":{d},\"defined\":{d},\"objc_classes\":{d},\"swift_symbols\":{d},", .{
        rep.imports, rep.defined, rep.objc_classes, rep.swift_symbols,
    }) catch return 0;
    addFmt(a, &buf, "\"verdict\":\"{s}\",\"verdict_human\":", .{rep.verdict.name()}) catch return 0;
    addStr(a, &buf, rep.verdict.human()) catch return 0;

    addFmt(a, &buf, ",\"dylibs\":[", .{}) catch return 0;
    for (rep.dylibs, 0..) |d, i| {
        if (i != 0) buf.append(a, ',') catch return 0;
        addStr(a, &buf, d) catch return 0;
    }
    addFmt(a, &buf, "]}}", .{}) catch return 0;

    return copyOut(out, cap, buf.items);
}

comptime {
    _ = list_buf;
}
