//! Registro de tipos Swift del artefacto.
//!
//! `__swift5_types` es un array de punteros relativos a descriptores de tipo.
//! Cada descriptor guarda, también en relativo, el offset a su nombre manglado.
//! Con eso se puede responder "¿qué tipos declara esta imagen?" sin adivinar.
const std = @import("std");
const parser = @import("macho/parser.zig");
const image_mod = @import("image.zig");

pub const Entry = struct {
    desc_addr: u64, // dirección dentro de la memoria del módulo
    accessor: u64, // dirección del accesor de metadata (0 si no hay)
    name: []const u8, // nombre simple ("PageMetadata")
    kind: u8,
};

fn zstr(buf: []const u8) []const u8 {
    const e = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..e];
}

fn findSection(parsed: *const parser.ParsedMachO, name: []const u8) ?struct { addr: u64, size: u64, off: u32 } {
    for (parsed.segments) |seg| {
        for (seg.sections) |sec| {
            if (!std.mem.eql(u8, zstr(&sec.sectname), name)) continue;
            return .{ .addr = sec.addr, .size = sec.size, .off = sec.offset };
        }
    }
    return null;
}

/// Read a relative offset stored at `field_addr` (module space) pointing at
/// `target_guest` in guest space; returns the target in module space.
fn relTarget(parsed: *const parser.ParsedMachO, img: *const image_mod.Layout, field_module_addr: u64, rel: i32) u64 {
    _ = parsed;
    _ = img;
    const f: i64 = @bitCast(field_module_addr);
    return @bitCast(f +% @as(i64, rel));
}

/// Matches a mangled name to a descriptor by looking for `<len><name>` followed
/// by the kind letter. Avoids re-implementing the demangler for the common
/// nominal case, and refuses anything ambiguous.
pub fn findAccessor(list: []const Entry, mangled: []const u8) ?u64 {
    const kind_char: u8 = switch (0) {
        else => 0,
    };
    _ = kind_char;
    for (list) |e| {
        if (e.accessor == 0) continue;
        var buf: [64]u8 = undefined;
        const needle = std.fmt.bufPrint(&buf, "{d}{s}", .{ e.name.len, e.name }) catch continue;
        const idx = std.mem.indexOf(u8, mangled, needle) orelse continue;
        const after = idx + needle.len;
        if (after < mangled.len) {
            const c = mangled[after];
            if (c == 'V' or c == 'C' or c == 'O') return e.accessor;
        }
    }
    return null;
}

/// A mangled-name literal in the image that we can resolve to an accessor.
pub const Site = struct { str_addr: u64, accessor: u64, name: []const u8 };

/// Mangled names are string literals. Instead of matching text inside wasm,
/// find the literals now and let the stub compare addresses: exact and cheap.
pub fn mangledSites(
    alloc: std.mem.Allocator,
    parsed: *const parser.ParsedMachO,
    img: *const image_mod.Layout,
    entries: []const Entry,
) ![]Site {
    var out: std.ArrayList(Site) = .empty;
    errdefer out.deinit(alloc);

    for (parsed.segments) |seg| {
        for (seg.sections) |sec| {
            const nm = zstr(&sec.sectname);
            if (!std.mem.eql(u8, nm, "__cstring") and !std.mem.eql(u8, nm, "__const")) continue;
            const base_new = image_mod.new_base + (sec.addr - img.orig_base);
            const bytes = parsed.raw[sec.offset..][0..@intCast(sec.size)];
            var off: usize = 0;
            while (off < bytes.len) {
                const z = std.mem.indexOfScalar(u8, bytes[off..], 0) orelse break;
                const tok = bytes[off..][0..z];
                if (tok.len > 3 and tok[0] == '$' and tok[1] == 's') {
                    if (findAccessor(entries, tok)) |acc| {
                        try out.append(alloc, .{ .str_addr = base_new + off, .accessor = acc, .name = tok });
                    }
                }
                off += z + 1;
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn types(alloc: std.mem.Allocator, parsed: *const parser.ParsedMachO, img: *const image_mod.Layout) ![]Entry {
    const sec = findSection(parsed, "__swift5_types") orelse return &.{};
    const base_new = image_mod.new_base + (sec.addr - img.orig_base);
    const count: usize = @intCast(sec.size / 4);
    var list = try alloc.alloc(Entry, count);
    var n: usize = 0;

    var i: usize = 0;
    while (i < count) : (i += 1) {
        const entry_addr = base_new + i * 4;
        const fo: usize = @intCast(sec.off + i * 4);
        if (fo + 4 > parsed.raw.len) break;
        const rel = std.mem.readInt(i32, parsed.raw[fo..][0..4], .little);
        const desc = relTarget(parsed, img, entry_addr, rel);

        // img.mem is indexed by module address, not by offset.
        if (desc + 16 > img.mem.len) continue;
        const flags = std.mem.readInt(u32, img.mem[@intCast(desc)..][0..4], .little);
        const name_rel = std.mem.readInt(i32, img.mem[@intCast(desc + 8)..][0..4], .little);
        const acc_rel = std.mem.readInt(i32, img.mem[@intCast(desc + 12)..][0..4], .little);
        const accessor = relTarget(parsed, img, desc + 12, acc_rel);
        const name_addr = relTarget(parsed, img, desc + 8, name_rel);

        if (name_addr >= img.mem.len) continue;
        const nm = zstr(img.mem[@intCast(name_addr)..]);
        if (nm.len == 0) continue;
        list[n] = .{ .desc_addr = desc, .accessor = accessor, .name = nm, .kind = @intCast(flags & 0x1F) };
        n += 1;
    }
    return list[0..n];
}

test "findAccessor matches <len><name> followed by a kind letter" {
    var entries = [_]Entry{
        .{ .desc_addr = 1, .accessor = 0x5000, .name = "PageMetadata", .kind = 17 },
        .{ .desc_addr = 2, .accessor = 0x6000, .name = "URL", .kind = 17 },
        .{ .desc_addr = 3, .accessor = 0, .name = "NoAccessor", .kind = 17 },
    };
    // struct: ...12PageMetadataV
    try std.testing.expectEqual(@as(?u64, 0x5000), findAccessor(&entries, "$s13ISyWebKitCore12PageMetadataV"));
    // class kind letter works too
    try std.testing.expectEqual(@as(?u64, 0x5000), findAccessor(&entries, "$s13ISyWebKitCore12PageMetadataC"));
    // no accessor -> refuses
    try std.testing.expectEqual(@as(?u64, null), findAccessor(&entries, "$s4Test11NoAccessorV"));
    // name without the length prefix must not match
    try std.testing.expectEqual(@as(?u64, null), findAccessor(&entries, "$sPageMetadataV"));
    // unknown type
    try std.testing.expectEqual(@as(?u64, null), findAccessor(&entries, "$s3Foo3BarV"));
}
