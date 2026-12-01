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
            const bytes = parsed.raw[sec.off..][0..@intCast(sec.size)];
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

fn kindMatches(kind: u8, letter: u8) bool {
    return switch (kind) {
        16 => letter == 'C', // class
        17 => letter == 'V', // struct
        18 => letter == 'O', // enum
        else => letter == 'V' or letter == 'C' or letter == 'O',
    };
}

/// Walk a (possibly partial) mangled name starting at `off`, collecting
/// identifiers of the form `<len><text>`. Returns the end offset and, if some
/// identifier names a type we know, that entry.
const Walk = struct { end: usize, match: ?usize };

fn walkMangled(bytes: []const u8, off: usize, entries: []const Entry) ?Walk {
    var p = off;
    if (p + 2 <= bytes.len and bytes[p] == '$' and (bytes[p + 1] == 's' or bytes[p + 1] == 'S')) {
        p += 2;
    } else if (p + 2 <= bytes.len and bytes[p] == '_' and bytes[p + 1] == 'T') {
        p += 2;
    } else if (p < bytes.len and bytes[p] == '$') {
        p += 1;
    }

    var matched: ?usize = null;
    var seen_id = false;
    var iter: usize = 0;
    while (p < bytes.len and iter < 64) : (iter += 1) {
        const c = bytes[p];
        if (c == 0) break;
        if (c >= '0' and c <= '9') {
            var n: usize = 0;
            var digits: usize = 0;
            while (p < bytes.len and bytes[p] >= '0' and bytes[p] <= '9' and digits < 3) {
                n = n * 10 + (bytes[p] - '0');
                p += 1;
                digits += 1;
            }
            if (n == 0 or p + n > bytes.len) return null;
            const id = bytes[p .. p + n];
            if (p + n < bytes.len) {
                const kc = bytes[p + n];
                for (entries, 0..) |e, i| {
                    if (e.accessor != 0 and kindMatches(e.kind, kc) and std.mem.eql(u8, id, e.name)) matched = i;
                }
            }
            p += n;
            seen_id = true;
        } else if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z')) {
            p += 1;
        } else break;
    }
    if (!seen_id) return null;
    // Names are packed in __swift5_typeref without NUL terminators, so the walk
    // ends where it can no longer consume; the identifier match is the filter.
    return .{ .end = p, .match = matched };
}

/// Sites keyed by the address the runtime actually passes: the start of the
/// name, not the address of the type substring.
pub fn relativeNameSites(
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
            const interesting = std.mem.eql(u8, nm, "__swift5_typeref") or
                std.mem.eql(u8, nm, "__const") or
                std.mem.eql(u8, nm, "__cstring");
            if (!interesting) continue;
            const base_new = image_mod.new_base + (sec.addr - img.orig_base);
            const bytes = parsed.raw[sec.offset..][0..@intCast(sec.size)];

            // (a) packed mangled names, walked
            var o: usize = 0;
            while (o < bytes.len) : (o += 1) {
                const c = bytes[o];
                if (c != '$' and c != '_' and !(c >= '0' and c <= '9')) continue;
                const w = walkMangled(bytes, o, entries) orelse continue;
                const idx = w.match orelse continue;
                try out.append(alloc, .{
                    .str_addr = base_new + o,
                    .accessor = entries[idx].accessor,
                    .name = entries[idx].name,
                });
            }

            // (b) raw identifiers: the relative-name form stores
            // `<name><kind-letter>` with no length prefix.
            for (entries) |e| {
                if (e.accessor == 0) continue;
                var from: usize = 0;
                while (std.mem.indexOfPos(u8, bytes, from, e.name)) |k| {
                    from = k + 1;
                    const end = k + e.name.len;
                    if (end >= bytes.len) break;
                    if (!kindMatches(e.kind, bytes[end])) continue;
                    try out.append(alloc, .{
                        .str_addr = base_new + k,
                        .accessor = e.accessor,
                        .name = e.name,
                    });
                }
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Premisa del experimento de metadata: sin registros de completado, la
/// inicialización diferida no tiene nada que hacer.
pub fn hasTypeMetadataRecords(parsed: *const parser.ParsedMachO) bool {
    return findSection(parsed, "__swift5_type_metadata") != null and
        findSection(parsed, "__swift5_type_metadata").?.size > 0;
}

pub const RelStats = struct {
    entries: usize = 0,
    direct: usize = 0,
    indirect: usize = 0,
    resolvable: usize = 0,
    dangling: usize = 0,
    in_text: usize = 0,
    in_data: usize = 0,
};

/// Resolve a Swift relative pointer (swift::RelativeIndirectablePointer):
/// signed 32-bit offset from the field's own address, low bit = indirect.
fn resolveRel(img: *const image_mod.Layout, field_addr: u64, rel: i32) ?u64 {
    const base: i64 = @bitCast(field_addr);
    const direct: u64 = @bitCast(base +% @as(i64, rel));
    if ((rel & 1) != 0) {
        // indirect: the target holds an absolute pointer
        if (direct + 8 > img.mem.len) return null;
        return std.mem.readInt(u64, img.mem[@intCast(direct)..][0..8], .little);
    }
    return direct;
}

/// Walk `__swift5_typeref` and check that every relative pointer resolves into
/// mapped memory. If one does not, the decoding rule is wrong.
pub fn checkTyperef(parsed: *const parser.ParsedMachO, img: *const image_mod.Layout) RelStats {
    var st = RelStats{};
    const sec = findSection(parsed, "__swift5_typeref") orelse return st;
    const base_new = image_mod.new_base + (sec.addr - img.orig_base);
    const bytes = parsed.raw[sec.off..][0..@intCast(sec.size)];

    var text_lo: u64 = 0;
    var text_hi: u64 = 0;
    for (img.segments) |sg| {
        if (std.mem.eql(u8, sg.name, "__TEXT")) {
            text_lo = sg.new_addr;
            text_hi = sg.new_addr + sg.vmsize;
        }
    }

    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 4) {
        const rel = std.mem.readInt(i32, bytes[i..][0..4], .little);
        st.entries += 1;
        if ((rel & 1) != 0) st.indirect += 1 else st.direct += 1;
        const t = resolveRel(img, base_new + i, rel) orelse {
            st.dangling += 1;
            continue;
        };
        // Debe caer dentro de un segmento mapeado de verdad, no solo dentro
        // de la memoria del modulo (que incluye el stack).
        var mapped = false;
        for (img.segments) |sg| {
            if (t >= sg.new_addr and t < sg.new_addr + sg.vmsize) {
                mapped = true;
                break;
            }
        }
        if (!mapped) {
            st.dangling += 1;
            continue;
        }
        st.resolvable += 1;
        if (t >= text_lo and t < text_hi) st.in_text += 1 else st.in_data += 1;
    }
    return st;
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

/// Un campo de un tipo nominal, tal como lo declara el artefacto.
/// El FieldRecord NO trae offsets: sólo identidad de tipo y nombre.
pub const Field = struct {
    name: []const u8,
    type_name: []const u8,
    flags: u32,
};

/// Descriptor de campos de un tipo: sólo nombres e identidad de tipo.
/// ABI: {relName, relSuper, u16 Kind, u16 RecordSize, u32 NumFields}
/// FieldRecord: {Flags, relMangledTypeName, relFieldName}  (RecordSize = 12)
pub const FieldDescriptor = struct {
    addr: u64,
    num_fields: u32,
    record_size: u32,
    fields: []Field,
};

/// Lee el FieldDescriptor de un descriptor de tipo ya resuelto.
pub fn fields(
    alloc: std.mem.Allocator,
    img: *const image_mod.Layout,
    desc_addr: u64,
    kind: u8,
) !?FieldDescriptor {
    // Sólo los tipos nominales con cuerpo de campos (struct/enum/class).
    if (kind != 17 and kind != 18 and kind != 16) return null;
    if (desc_addr + 20 > img.mem.len) return null;
    const frel = std.mem.readInt(i32, img.mem[@intCast(desc_addr + 16)..][0..4], .little);
    if (frel == 0) return null;
    // El relativo se mide desde el PROPIO campo (desc+16), no desde el descriptor.
    const fd: u64 = @bitCast(@as(i64, @bitCast(desc_addr + 16)) +% @as(i64, frel));
    if (fd + 16 > img.mem.len) return null;

    const rec_size = std.mem.readInt(u16, img.mem[@intCast(fd + 10)..][0..2], .little);
    const num = std.mem.readInt(u32, img.mem[@intCast(fd + 12)..][0..4], .little);
    // Un RecordSize distinto de 12 significa una ABI que este lector no conoce:
    // mejor negarse que devolver basura.
    if (rec_size != 12) return null;
    if (num > 4096) return null;

    var out = try alloc.alloc(Field, num);
    var n: usize = 0;
    var i: u32 = 0;
    while (i < num) : (i += 1) {
        const rec: u64 = fd + 16 + @as(u64, i) * 12;
        if (rec + 12 > img.mem.len) break;
        const fl = std.mem.readInt(u32, img.mem[@intCast(rec)..][0..4], .little);
        const trel = std.mem.readInt(i32, img.mem[@intCast(rec + 4)..][0..4], .little);
        const nrel = std.mem.readInt(i32, img.mem[@intCast(rec + 8)..][0..4], .little);
        const taddr: u64 = @bitCast(@as(i64, @bitCast(rec + 4)) +% @as(i64, trel));
        const naddr: u64 = @bitCast(@as(i64, @bitCast(rec + 8)) +% @as(i64, nrel));
        if (taddr >= img.mem.len or naddr >= img.mem.len) continue;
        const tname = zstr(img.mem[@intCast(taddr)..]);
        const fname = zstr(img.mem[@intCast(naddr)..]);
        out[n] = .{ .name = fname, .type_name = tname, .flags = fl };
        n += 1;
    }
    return FieldDescriptor{
        .addr = fd,
        .num_fields = num,
        .record_size = rec_size,
        .fields = out[0..n],
    };
}
