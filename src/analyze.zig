//! Análisis de un artefacto a partir de sus bytes, sin sistema de ficheros.
//!
//! Es el mismo trabajo que hace el CLI, pero la entrada es un slice en memoria:
//! así puede correr dentro de wasm (navegador) sin reimplementar nada en JS.
const std = @import("std");
const parser = @import("macho/parser.zig");
const types = @import("macho/types.zig");
const extras = @import("macho/extras.zig");
const zipmod = @import("zip.zig");
const verdict = @import("verdict.zig");

pub const Kind = enum { ipa, macho, unknown };

pub const Analysis = struct {
    kind: Kind,
    size: usize,
    sha256: [32]u8,
    zip_entries: usize,
    app_root: []const u8,
    exe_path: []const u8,

    arch: []const u8,
    filetype: []const u8,
    platform: []const u8,
    minos: [3]u32,
    has_encryption: bool,
    cryptid: u32,
    has_chained_fixups: bool,

    imports: usize,
    defined: usize,
    objc_classes: usize,
    swift_symbols: usize,
    dylibs: []const []const u8,

    verdict: verdict.Verdict,
};

fn looksLikeMachO(first: []const u8) bool {
    if (first.len < 4) return false;
    const m = std.mem.readInt(u32, first[0..4], .little);
    return m == types.MH_MAGIC_64 or m == types.MH_MAGIC or
        m == types.MH_CIGAM_64 or m == types.MH_CIGAM or
        m == types.FAT_MAGIC or m == types.FAT_CIGAM;
}

fn isZip(first: []const u8) bool {
    return first.len >= 4 and first[0] == 'P' and first[1] == 'K' and first[2] == 3 and first[3] == 4;
}

fn nlistAt(raw: []const u8, off: usize) types.Nlist64 {
    return .{
        .n_strx = std.mem.readInt(u32, raw[off..][0..4], .little),
        .n_type = raw[off + 4],
        .n_sect = raw[off + 5],
        .n_desc = std.mem.readInt(u16, raw[off + 6..][0..2], .little),
        .n_value = std.mem.readInt(u64, raw[off + 8..][0..8], .little),
    };
}

pub fn bytes(alloc: std.mem.Allocator, data: []const u8) !Analysis {
    if (data.len < 8) return error.TooSmall;

    var kind: Kind = .unknown;
    var macho: []const u8 = undefined;
    var app_root: []const u8 = "";
    var exe_path: []const u8 = "";
    var zip_entries: usize = 0;

    if (isZip(data)) {
        kind = .ipa;
        var z = try zipmod.Zip.open(alloc, data, .{});
        defer z.deinit();
        zip_entries = z.entries.len;

        // app root: shortest "….app/" prefix
        var best: ?[]const u8 = null;
        for (z.entries) |e| {
            const idx = std.mem.indexOf(u8, e.name, ".app/") orelse continue;
            const root = e.name[0 .. idx + 5];
            if (best == null or root.len < best.?.len) best = root;
        }
        const root = best orelse return error.NoAppBundleInZip;
        app_root = root;

        // executable: Payload/X.app/X first, then any depth-1 Mach-O
        var found: ?[]const u8 = null;
        const trimmed = std.mem.trimEnd(u8, root, "/");
        const base = stripAppSuffix(std.fs.path.basename(trimmed));
        const conventional = try std.fmt.allocPrint(alloc, "{s}{s}", .{ root, base });
        if (z.find(conventional)) |e| {
            found = conventional;
            macho = try z.read(alloc, e);
        } else {
            for (z.entries) |e| {
                if (!std.mem.startsWith(u8, e.name, root)) continue;
                const rest = e.name[root.len..];
                if (std.mem.indexOfScalar(u8, rest, '/') != null) continue;
                if (e.uncomp_size == 0) continue;
                const head = try z.read(alloc, e);
                defer alloc.free(head);
                if (looksLikeMachO(head[0..@min(head.len, 4)])) {
                    found = e.name;
                    macho = try z.read(alloc, e);
                    break;
                }
            }
        }
        exe_path = found orelse return error.ExecutableNotFound;
    } else if (looksLikeMachO(data)) {
        kind = .macho;
        macho = data;
        app_root = ".";
        exe_path = "(file)";
    } else {
        return error.UnknownContainer;
    }

    const thin = try parser.extractThinSlice(macho);
    var parsed = try parser.parseInspect(alloc, thin);
    defer parsed.deinit();
    const ex = try extras.scan(thin, parsed.header);

    // symbols
    var imports: usize = 0;
    var defined: usize = 0;
    var objc: usize = 0;
    var swift: usize = 0;
    if (parsed.symtab) |st| {
        const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
        if (strtab_end <= thin.len) {
            const strtab = thin[st.stroff..strtab_end];
            var i: usize = 0;
            while (i < st.nsyms) : (i += 1) {
                const off = @as(usize, st.symoff) + i * 16;
                if (off + 16 > thin.len) break;
                const nl = nlistAt(thin, off);
                if (nl.n_strx >= strtab.len) continue;
                const nz = strtab[nl.n_strx..];
                const end = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
                const name = nz[0..end];
                if ((nl.n_type & 0x0e) == 0x0 and nl.n_value == 0) {
                    imports += 1;
                } else {
                    defined += 1;
                }
                if (std.mem.startsWith(u8, name, "_OBJC_CLASS_$_")) objc += 1;
                if (std.mem.startsWith(u8, name, "_$s") or std.mem.startsWith(u8, name, "_swift_")) swift += 1;
            }
        }
    }

    // dylibs, capped: the page does not need hundreds of paths
    const cap = @min(parsed.dylibs.len, 24);
    var dylibs = try alloc.alloc([]const u8, cap);
    for (parsed.dylibs[0..cap], 0..) |d, i| dylibs[i] = d.name;

    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(macho, &sha, .{});

    const plt: []const u8 = if (ex.build_version) |bv| platformName(bv.platform) else if (ex.version_min != null) "IOS" else "ABSENT";
    const minos: [3]u32 = if (ex.build_version) |bv| extras.unpackVersion(bv.minos) else if (ex.version_min) |vm| extras.unpackVersion(vm.version) else .{ 0, 0, 0 };

    return .{
        .kind = kind,
        .size = data.len,
        .sha256 = sha,
        .zip_entries = zip_entries,
        .app_root = app_root,
        .exe_path = exe_path,
        .arch = if (parsed.header.cputype == types.CPU_TYPE_ARM64) "arm64" else "other",
        .filetype = switch (parsed.header.filetype) {
            types.MH_EXECUTE => "MH_EXECUTE",
            types.MH_DYLIB => "MH_DYLIB",
            types.MH_BUNDLE => "MH_BUNDLE",
            else => "OTHER",
        },
        .platform = plt,
        .minos = minos,
        .has_encryption = ex.encryption != null,
        .cryptid = if (ex.encryption) |e| e.cryptid else 0,
        .has_chained_fixups = ex.has_chained_fixups,
        .imports = imports,
        .defined = defined,
        .objc_classes = objc,
        .swift_symbols = swift,
        .dylibs = dylibs,
        .verdict = verdict.classify(.{
            .filetype = parsed.header.filetype,
            .cputype = parsed.header.cputype,
            .encryption = ex.encryption,
            .build_version = ex.build_version,
            .version_min = ex.version_min,
            .external_imports = imports,
        }),
    };
}

pub fn platformName(p: u32) []const u8 {
    const plat: extras.Platform = @enumFromInt(p);
    return plat.name();
}

fn stripAppSuffix(s: []const u8) []const u8 {
    if (std.mem.endsWith(u8, s, ".app")) return s[0 .. s.len - 4];
    return s;
}
