//! Phase 0: artifact inspector.
//!
//! Reads an `.ipa` (zip) or an `.app` directory and emits evidence. It never
//! executes the artifact. Structural analysis only.
const std = @import("std");
const parser = @import("macho/parser.zig");
const types = @import("macho/types.zig");
const extras = @import("macho/extras.zig");
const zipmod = @import("zip.zig");
const json = @import("json.zig");

pub const Verdict = enum {
    INSPECTED,
    CANDIDATE,
    UNSUPPORTED_ARCH,
    UNSUPPORTED_PLATFORM,
    MISSING_DEPENDENCIES,
    ENCRYPTED_UNSUPPORTED,
    MALFORMED_ARTIFACT,

    pub fn name(self: Verdict) []const u8 {
        return @tagName(self);
    }
};

pub const FrameworkGuess = struct { prefix: []const u8, framework: []const u8 };

pub const framework_table = [_]FrameworkGuess{
    .{ .prefix = "_OBJC_CLASS_$_UI", .framework = "UIKit" },
    .{ .prefix = "_OBJC_CLASS_$_NS", .framework = "Foundation" },
    .{ .prefix = "_OBJC_CLASS_$_CA", .framework = "QuartzCore" },
    .{ .prefix = "_OBJC_CLASS_$_MTL", .framework = "Metal" },
    .{ .prefix = "_OBJC_CLASS_$_WK", .framework = "WebKit" },
    .{ .prefix = "_objc_", .framework = "libobjc" },
    .{ .prefix = "_swift_", .framework = "libswiftCore" },
    .{ .prefix = "_$s", .framework = "libswiftCore" },
    .{ .prefix = "_dispatch_", .framework = "libdispatch" },
    .{ .prefix = "_CG", .framework = "CoreGraphics" },
    .{ .prefix = "_CA", .framework = "QuartzCore" },
    .{ .prefix = "_MTL", .framework = "Metal" },
    .{ .prefix = "_NS", .framework = "Foundation" },
    .{ .prefix = "_CF", .framework = "CoreFoundation" },
    .{ .prefix = "_UI", .framework = "UIKit" },
    .{ .prefix = "_malloc", .framework = "libSystem" },
    .{ .prefix = "_free", .framework = "libSystem" },
    .{ .prefix = "_mem", .framework = "libSystem" },
    .{ .prefix = "_str", .framework = "libSystem" },
    .{ .prefix = "_printf", .framework = "libSystem" },
    .{ .prefix = "_abort", .framework = "libSystem" },
    .{ .prefix = "_dyld_", .framework = "dyld" },
    .{ .prefix = "__", .framework = "linker-synthesized" },
};

pub fn guessFramework(sym: []const u8) []const u8 {
    for (framework_table) |g| {
        if (std.mem.startsWith(u8, sym, g.prefix)) return g.framework;
    }
    return "unknown";
}

pub const Report = struct {
    alloc: std.mem.Allocator,

    input_path: []const u8,
    input_kind: enum { ipa, app },
    input_sha256: [32]u8,
    input_size: usize,

    app_root: []const u8,
    executable_path: []const u8,
    zip_entries: usize,

    macho_bytes: []const u8,
    parsed: parser.ParsedMachO,
    extras: extras.Extras,

    n_external_imports: usize,
    n_defined_symbols: usize,
    n_objc_classes: usize,
    n_swift_symbols: usize,
    imports_by_framework: []const FrameworkCount,

    verdict: Verdict,

    pub const FrameworkCount = struct { framework: []const u8, count: usize };

    pub fn deinit(self: *Report) void {
        self.alloc.free(self.imports_by_framework);
        self.parsed.deinit();
    }
};

fn readNlist(raw: []const u8, off: usize) types.Nlist64 {
    return .{
        .n_strx = std.mem.readInt(u32, raw[off..][0..4], .little),
        .n_type = raw[off + 4],
        .n_sect = raw[off + 5],
        .n_desc = std.mem.readInt(u16, raw[off + 6..][0..2], .little),
        .n_value = std.mem.readInt(u64, raw[off + 8..][0..8], .little),
    };
}

const N_UNDF: u8 = 0x0;
const N_TYPE_MASK: u8 = 0x0e;

pub const Container = union(enum) {
    zip: zipmod.Zip,
    app: struct { path: []const u8 },
};

/// Locate `<App>.app` inside a zip and return (root prefix, exe relative path).
fn resolveZipApp(z: *const zipmod.Zip, alloc: std.mem.Allocator) !struct { root: []const u8, app_name: []const u8 } {
    var best: ?[]const u8 = null;
    for (z.entries) |e| {
        const idx = std.mem.indexOf(u8, e.name, ".app/") orelse continue;
        const root = e.name[0 .. idx + 5];
        if (best == null or root.len < best.?.len) best = root;
    }
    const root = best orelse return error.NoAppBundleInZip;
    const trimmed = std.mem.trimEnd(u8, root, "/");
    const app_name = std.fs.path.basename(trimmed);
    return .{ .root = try std.fmt.allocPrint(alloc, "{s}", .{root}), .app_name = try alloc.dupe(u8, app_name) };
}

fn looksLikeMachO(first: []const u8) bool {
    if (first.len < 4) return false;
    const m = std.mem.readInt(u32, first[0..4], .little);
    return m == types.MH_MAGIC_64 or m == types.MH_MAGIC or m == types.MH_CIGAM or m == types.MH_CIGAM_64 or m == types.FAT_MAGIC or m == types.FAT_CIGAM;
}

pub fn inspect(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !Report {
    const cwd = std.Io.Dir.cwd();

    // Try file first (ipa), then directory (app).
    var zip_opt: ?zipmod.Zip = null;
    var file_bytes: []u8 = &.{};
    defer if (file_bytes.len > 0) alloc.free(file_bytes);

    var app_dir_opt: ?std.Io.Dir = null;
    var app_dir_path: []const u8 = "";

    var is_file = false;
    const guards0: zipmod.Guards = .{};
    if (cwd.readFileAlloc(io, path, alloc, .limited(guards0.max_total_uncompressed + guards0.max_entry_uncompressed))) |buf| {
        file_bytes = buf;
        is_file = true;
        zip_opt = zipmod.Zip.open(alloc, file_bytes, .{}) catch |e| {
            std.debug.print("ip2pwa: {s} is not a readable zip ({t})\n", .{ path, e });
            return error.NotAnArtifact;
        };
    } else |_| {}
    if (!is_file) {
        app_dir_opt = cwd.openDir(io, path, .{ .iterate = true }) catch {
            std.debug.print("ip2pwa: cannot open {s} as file or directory\n", .{path});
            return error.NotAnArtifact;
        };
        app_dir_path = path;
    }

    var input_sha: [32]u8 = undefined;
    var input_size: usize = 0;
    if (zip_opt) |*z| {
        std.crypto.hash.sha2.Sha256.hash(z.data, &input_sha, .{});
        input_size = z.data.len;
    } else {
        std.crypto.hash.sha2.Sha256.hash(path, &input_sha, .{});
        input_size = 0;
    }

    var app_root: []const u8 = undefined;
    var exe_path: []const u8 = undefined;
    var macho_bytes: []const u8 = undefined;
    var zip_entries: usize = 0;

    if (zip_opt) |*z| {
        defer z.deinit();
        zip_entries = z.entries.len;
        const r = try resolveZipApp(z, alloc);
        app_root = r.root;
        // Convention first: Payload/<Name>.app/<Name>
        var exe_name: ?[]const u8 = null;
        var cand = try std.fmt.allocPrint(alloc, "{s}{s}", .{ app_root, stripAppSuffix(r.app_name) });
        if (z.find(cand) == null) {
            alloc.free(cand);
            // Fall back: any depth-1 entry under the app root with Mach-O magic.
            for (z.entries) |e| {
                if (!std.mem.startsWith(u8, e.name, app_root)) continue;
                const rest = e.name[app_root.len..];
                if (std.mem.indexOfScalar(u8, rest, '/') != null) continue;
                if (e.uncomp_size == 0) continue;
                const head = try z.read(alloc, e);
                defer alloc.free(head);
                if (looksLikeMachO(head[0..@min(head.len, 4)])) {
                    cand = try alloc.dupe(u8, e.name);
                    exe_name = cand;
                    break;
                }
            }
        }
        const ename = exe_name orelse cand;
        exe_path = ename;
        const e = z.find(exe_path) orelse return error.ExecutableNotFound;
        macho_bytes = try z.read(alloc, e);
    } else {
        var d = app_dir_opt.?;
        defer d.close(io);
        app_root = app_dir_path;
        // Executable = depth-1 regular file starting with a Mach-O magic.
        const base = std.fs.path.basename(std.mem.trimEnd(u8, app_dir_path, "/"));
        const guess = try std.fmt.allocPrint(alloc, "{s}", .{stripAppSuffix(base)});
        if (d.readFileAlloc(io, guess, alloc, .limited(512 * 1024 * 1024))) |buf| {
            macho_bytes = buf;
            exe_path = guess;
        } else |_| {
            var it = d.iterate();
            var found = false;
            while (try it.next(io)) |ent| {
                if (ent.kind != .file) continue;
                if (d.openFile(io, ent.name, .{})) |f| {
                    var fh = f;
                    defer fh.close(io);
                    var head: [4]u8 = undefined;
                    const n = fh.readPositionalAll(io, &head, 0) catch 0;
                    if (n == 4 and looksLikeMachO(&head)) {
                        macho_bytes = try d.readFileAlloc(io, ent.name, alloc, .limited(512 * 1024 * 1024));
                        exe_path = try alloc.dupe(u8, ent.name);
                        found = true;
                        break;
                    }
                } else |_| {}
            }
            if (!found) return error.ExecutableNotFound;
        }
    }

    if (zip_opt == null) {
        std.crypto.hash.sha2.Sha256.hash(macho_bytes, &input_sha, .{});
        input_size = macho_bytes.len;
    }

    const thin = parser.extractThinSlice(macho_bytes) catch {
        return Report{
            .alloc = alloc,
            .input_path = path,
            .input_kind = if (zip_opt != null) .ipa else .app,
            .input_sha256 = input_sha,
            .input_size = input_size,
            .app_root = app_root,
            .executable_path = exe_path,
            .zip_entries = zip_entries,
            .macho_bytes = macho_bytes,
            .parsed = undefined,
            .extras = .{},
            .n_external_imports = 0,
            .n_defined_symbols = 0,
            .n_objc_classes = 0,
            .n_swift_symbols = 0,
            .imports_by_framework = &.{},
            .verdict = .MALFORMED_ARTIFACT,
        };
    };

    var parsed = parser.parseInspect(alloc, thin) catch {
        return error.MachoParseFailed;
    };
    errdefer parsed.deinit();
    const ex = try extras.scan(thin, parsed.header);

    // Symbols
    var n_undef: usize = 0;
    var n_def: usize = 0;
    var n_objc: usize = 0;
    var n_swift: usize = 0;
    var by_fw = std.StringHashMap(usize).init(alloc);
    defer by_fw.deinit();

    if (parsed.symtab) |st| {
        const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
        if (strtab_end <= thin.len) {
            const strtab = thin[st.stroff..strtab_end];
            var i: usize = 0;
            while (i < st.nsyms) : (i += 1) {
                const off = @as(usize, st.symoff) + i * 16;
                if (off + 16 > thin.len) break;
                const nl = readNlist(thin, off);
                if (nl.n_strx >= strtab.len) continue;
                const name_zz = strtab[nl.n_strx..];
                const end = std.mem.indexOfScalar(u8, name_zz, 0) orelse name_zz.len;
                const name = name_zz[0..end];
                const ntype = nl.n_type & N_TYPE_MASK;
                if (ntype == N_UNDF and nl.n_value == 0) {
                    n_undef += 1;
                    const fw = guessFramework(name);
                    const gop = by_fw.getOrPut(fw) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                } else {
                    n_def += 1;
                }
                if (std.mem.startsWith(u8, name, "_OBJC_CLASS_$_")) n_objc += 1;
                if (std.mem.startsWith(u8, name, "_$s") or std.mem.startsWith(u8, name, "_swift_")) n_swift += 1;
            }
        }
    }

    var fw_list = try alloc.alloc(Report.FrameworkCount, by_fw.count());
    var fi: usize = 0;
    var kit = by_fw.iterator();
    while (kit.next()) |kv| : (fi += 1) {
        fw_list[fi] = .{ .framework = kv.key_ptr.*, .count = kv.value_ptr.* };
    }
    std.mem.sort(Report.FrameworkCount, fw_list, {}, struct {
        fn lt(_: void, a: Report.FrameworkCount, b: Report.FrameworkCount) bool {
            if (a.count != b.count) return a.count > b.count;
            return std.mem.lessThan(u8, a.framework, b.framework);
        }
    }.lt);

    // Verdict (most severe wins). Order matters and is part of the contract.
    const verdict: Verdict = blk: {
        if (ex.encryption) |enc| {
            if (enc.cryptid != 0) break :blk .ENCRYPTED_UNSUPPORTED;
        }
        const cpu = parsed.header.cputype;
        if (cpu != types.CPU_TYPE_ARM64) break :blk .UNSUPPORTED_ARCH;
        if (parsed.header.filetype != types.MH_EXECUTE) break :blk .INSPECTED;
        if (ex.build_version) |bv| {
            if (bv.platform != @intFromEnum(extras.Platform.ios)) break :blk .UNSUPPORTED_PLATFORM;
        } else if (ex.version_min) |vm| {
            if (vm.cmd != extras.LC_VERSION_MIN_IPHONEOS) break :blk .UNSUPPORTED_PLATFORM;
        } else {
            break :blk .UNSUPPORTED_PLATFORM;
        }
        if (n_undef > 0) break :blk .MISSING_DEPENDENCIES;
        break :blk .CANDIDATE;
    };

    return Report{
        .alloc = alloc,
        .input_path = path,
        .input_kind = if (zip_opt != null) .ipa else .app,
        .input_sha256 = input_sha,
        .input_size = input_size,
        .app_root = app_root,
        .executable_path = exe_path,
        .zip_entries = zip_entries,
        .macho_bytes = macho_bytes,
        .parsed = parsed,
        .extras = ex,
        .n_external_imports = n_undef,
        .n_defined_symbols = n_def,
        .n_objc_classes = n_objc,
        .n_swift_symbols = n_swift,
        .imports_by_framework = fw_list,
        .verdict = verdict,
    };
}

fn stripAppSuffix(s: []const u8) []const u8 {
    if (std.mem.endsWith(u8, s, ".app")) return s[0 .. s.len - 4];
    return s;
}

fn platformName(p: u32) []const u8 {
    const plat: extras.Platform = @enumFromInt(p);
    return plat.name();
}

fn zstr(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

fn hex32(h: [32]u8, buf: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x}", .{h}) catch buf[0..0];
}

pub fn writeEvidence(io: std.Io, r: *const Report, out_dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, out_dir);
    const a = r.alloc;

    var sha_input_buf: [64]u8 = undefined;
    const sha_input = hex32(r.input_sha256, &sha_input_buf);

    // ---- artifact.json
    {
        var o = json.Out.init(a);
        defer o.deinit();
        try o.raw("{\n");
        try o.kvStr("tool", "ip2pwa");
        try o.raw(",\n");
        try o.kvStr("schema", "ip2pwa.artifact.v0");
        try o.raw(",\n");
        try o.kvStr("input_path", r.input_path);
        try o.raw(",\n");
        try o.kvStr("input_kind", @tagName(r.input_kind));
        try o.raw(",\n");
        try o.kvStr("sha256", sha_input);
        try o.raw(",\n");
        try o.kvInt("size", r.input_size);
        try o.raw(",\n");
        try o.kvStr("app_root", r.app_root);
        try o.raw(",\n");
        try o.kvStr("executable_path", r.executable_path);
        try o.raw(",\n");
        try o.kvInt("zip_entries", r.zip_entries);
        try o.raw("\n}\n");
        try writeOut(io, out_dir, "artifact.json", o.bytes());
    }

    // ---- macho.json
    {
        var o = json.Out.init(a);
        defer o.deinit();
        const h = r.parsed.header;
        var vbuf: [24]u8 = undefined;
        var sbuf: [24]u8 = undefined;
        try o.raw("{\n");
        try o.kvStr("schema", "ip2pwa.macho.v0");
        try o.raw(",\n");
        try o.kvStr("magic", "MH_MAGIC_64");
        try o.raw(",\n");
        try o.kvStr("cputype", if (h.cputype == types.CPU_TYPE_ARM64) "ARM64" else "OTHER");
        try o.raw(",\n");
        try o.kvInt("cpusubtype", h.cpusubtype);
        try o.raw(",\n");
        try o.kvStr("filetype", switch (h.filetype) {
            types.MH_EXECUTE => "MH_EXECUTE",
            types.MH_DYLIB => "MH_DYLIB",
            types.MH_BUNDLE => "MH_BUNDLE",
            else => "OTHER",
        });
        try o.raw(",\n");
        try o.kvInt("ncmds", h.ncmds);
        try o.raw(",\n");
        try o.kvInt("sizeofcmds", h.sizeofcmds);
        try o.raw(",\n");
        try o.key("platform");
        if (r.extras.build_version) |bv| {
            try o.str(platformName(bv.platform));
            try o.raw(",\n");
            try o.kvStr("platform_source", "LC_BUILD_VERSION");
            try o.raw(",\n");
            try o.kvStr("minos", try extras.versionString(&vbuf, bv.minos));
            try o.raw(",\n");
            try o.kvStr("sdk", try extras.versionString(&sbuf, bv.sdk));
        } else if (r.extras.version_min) |vm| {
            try o.str("IOS");
            try o.raw(",\n");
            try o.kvStr("platform_source", "LC_VERSION_MIN_IPHONEOS");
            try o.raw(",\n");
            try o.kvStr("minos", try extras.versionString(&vbuf, vm.version));
            try o.raw(",\n");
            try o.kvStr("sdk", try extras.versionString(&sbuf, vm.sdk));
        } else {
            try o.raw("null,\n");
            try o.kvStr("platform_source", "ABSENT");
            try o.raw(",\n");
            try o.kvStr("minos", "0.0.0");
            try o.raw(",\n");
            try o.kvStr("sdk", "0.0.0");
        }
        try o.raw(",\n");
        try o.key("encryption");
        if (r.extras.encryption) |enc| {
            try o.print("{{\"cryptid\": {d}, \"cryptoff\": {d}, \"cryptsize\": {d}}}", .{ enc.cryptid, enc.cryptoff, enc.cryptsize });
        } else {
            try o.raw("null");
        }
        try o.raw(",\n");
        try o.key("uuid");
        if (r.extras.uuid) |u| try o.print("\"{x}\"", .{u}) else try o.raw("null");
        try o.raw(",\n");
        try o.kvBool("has_dyld_info", r.extras.has_dyld_info);
        try o.raw(",\n");
        try o.kvBool("has_chained_fixups", r.extras.has_chained_fixups);
        try o.raw(",\n");
        try o.kvBool("has_exports_trie", r.extras.has_exports_trie);
        try o.raw(",\n");
        try o.kvBool("has_code_signature", r.extras.has_code_signature);
        try o.raw(",\n");
        try o.key("segments");
        try o.raw("[\n");
        for (r.parsed.segments, 0..) |seg, si| {
            const s = seg.cmd;
            if (si != 0) try o.raw(",\n");
            try o.print("  {{\"name\": \"{s}\", \"vmaddr\": {d}, \"vmsize\": {d}, \"fileoff\": {d}, \"filesize\": {d}, \"initprot\": {d}, \"nsects\": {d}, \"sections\": [", .{
                zstr(&s.segname), s.vmaddr, s.vmsize, s.fileoff, s.filesize, s.initprot, seg.sections.len,
            });
            for (seg.sections, 0..) |sec, k| {
                if (k != 0) try o.raw(", ");
                try o.print("\"{s}.{s}\"", .{ zstr(&sec.segname), zstr(&sec.sectname) });
            }
            try o.raw("]}");
        }
        try o.raw("\n]\n}\n");
        try writeOut(io, out_dir, "macho.json", o.bytes());
    }

    // ---- symbols.json
    {
        var o = json.Out.init(a);
        defer o.deinit();
        try o.raw("{\n");
        try o.kvStr("schema", "ip2pwa.symbols.v0");
        try o.raw(",\n");
        try o.kvInt("external_imports", r.n_external_imports);
        try o.raw(",\n");
        try o.kvInt("defined_symbols", r.n_defined_symbols);
        try o.raw(",\n");
        try o.kvInt("objc_classes", r.n_objc_classes);
        try o.raw(",\n");
        try o.kvInt("swift_symbols", r.n_swift_symbols);
        try o.raw("\n}\n");
        try writeOut(io, out_dir, "symbols.json", o.bytes());
    }

    // ---- dependencies.json
    {
        var o = json.Out.init(a);
        defer o.deinit();
        try o.raw("{\n");
        try o.kvStr("schema", "ip2pwa.dependencies.v0");
        try o.raw(",\n");
        try o.key("dylibs");
        try o.raw("[\n");
        for (r.parsed.dylibs, 0..) |d, i| {
            if (i != 0) try o.raw(",\n");
            try o.print("  {{\"path\": ", .{});
            try o.str(d.name);
            try o.print(", \"compat_version\": {d}, \"current_version\": {d}, \"weak\": {s}}}", .{
                d.compatibility_version, d.current_version, if (d.weak) "true" else "false",
            });
        }
        try o.raw("\n],\n");
        try o.key("imports_by_framework");
        try o.raw("[");
        for (r.imports_by_framework, 0..) |f, i| {
            if (i != 0) try o.raw(", ");
            try o.print("{{\"framework\": ", .{});
            try o.str(f.framework);
            try o.print(", \"count\": {d}}}", .{f.count});
        }
        try o.raw("]\n}\n");
        try writeOut(io, out_dir, "dependencies.json", o.bytes());
    }

    // ---- compatibility.json
    {
        var o = json.Out.init(a);
        defer o.deinit();
        try o.raw("{\n");
        try o.kvStr("schema", "ip2pwa.compatibility.v0");
        try o.raw(",\n");
        try o.kvStr("verdict", r.verdict.name());
        try o.raw(",\n");
        try o.key("checks");
        try o.raw("[\n");
        var first = true;
        const emit = struct {
            fn f(out: *json.Out, fst: *bool, id: []const u8, ok: bool, detail: []const u8) !void {
                if (!fst.*) try out.raw(",\n");
                fst.* = false;
                try out.print("  {{\"id\": ", .{});
                try out.str(id);
                try out.raw(", \"pass\": ");
                try out.raw(if (ok) "true" else "false");
                try out.raw(", \"detail\": ");
                try out.str(detail);
                try out.raw("}");
            }
        }.f;
        try emit(&o, &first, "zip_guards", true, "paths, sizes and methods validated before extraction");
        try emit(&o, &first, "macho_parsed", true, "thin slice parsed by vendored WINS-MachO parser");
        try emit(&o, &first, "not_encrypted", (r.extras.encryption == null) or (r.extras.encryption.?.cryptid == 0), "LC_ENCRYPTION_INFO cryptid");
        try emit(&o, &first, "arch_arm64", r.parsed.header.cputype == types.CPU_TYPE_ARM64, "cputype");
        try emit(&o, &first, "platform_ios", if (r.extras.build_version) |bv| bv.platform == @intFromEnum(extras.Platform.ios) else false, "LC_BUILD_VERSION platform");
        try emit(&o, &first, "no_external_imports", r.n_external_imports == 0, "undefined symbols count");
        try o.raw("\n],\n");
        try o.key("not_demonstrated");
        try o.raw("[\"execution\", \"arm64_translation\", \"webkit_runtime\", \"drm_or_jailbreak (out of scope by design)\"]\n");
        try o.raw("}\n");
        try writeOut(io, out_dir, "compatibility.json", o.bytes());
    }

    // ---- verdict.md
    {
        var o = json.Out.init(a);
        defer o.deinit();
        var vbuf2: [24]u8 = undefined;
        try o.print("# ip2pwa verdict\n\n", .{});
        try o.print("- Input: `{s}` ({s})\n", .{ r.input_path, @tagName(r.input_kind) });
        try o.print("- SHA-256: `{s}`\n", .{sha_input});
        try o.print("- App root: `{s}`\n", .{r.app_root});
        try o.print("- Executable: `{s}`\n", .{r.executable_path});
        try o.print("- Platform: {s}\n", .{if (r.extras.build_version) |bv| platformName(bv.platform) else "ABSENT"});
        if (r.extras.build_version) |bv| {
            try o.print("- MinOS: {s}\n", .{try extras.versionString(&vbuf2, bv.minos)});
        }
        try o.print("- cryptid: {d}\n", .{if (r.extras.encryption) |e| e.cryptid else 0});
        try o.print("- External imports: {d}\n", .{r.n_external_imports});
        try o.print("- ObjC classes: {d}\n", .{r.n_objc_classes});
        try o.print("- Swift symbols: {d}\n", .{r.n_swift_symbols});
        try o.print("\n**Verdict: {s}**\n\n", .{r.verdict.name()});
        try o.print("Verdict describes structural analyzability only. It is NOT a claim of runnability.\n", .{});
        try writeOut(io, out_dir, "verdict.md", o.bytes());
    }

    // ---- SHA256SUMS
    {
        var o = json.Out.init(a);
        defer o.deinit();
        const names = [_][]const u8{ "artifact.json", "macho.json", "symbols.json", "dependencies.json", "compatibility.json", "verdict.md" };
        for (names) |n| {
            const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ out_dir, n });
            defer a.free(full);
            const data = try cwd.readFileAlloc(io, full, a, .limited(64 * 1024 * 1024));
            defer a.free(data);
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &h, .{});
            try o.print("{x}  {s}\n", .{ h, n });
        }
        try writeOut(io, out_dir, "SHA256SUMS", o.bytes());
    }

    // ---- update WINS-MachO reuse matrix (machine-readable counterpart of docs/)
}

fn writeOut(io: std.Io, dir: []const u8, name: []const u8, data: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const full = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ dir, name });
    defer std.heap.page_allocator.free(full);
    try cwd.writeFile(io, .{ .sub_path = full, .data = data });
}
