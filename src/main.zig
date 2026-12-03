const std = @import("std");
const inspect = @import("inspect.zig");
const a64 = @import("a64.zig");
const wasm = @import("wasm.zig");
const extract = @import("extract.zig");
const image_mod = @import("image.zig");
const program_builder = @import("program_builder.zig");
const binds_mod = @import("binds.zig");
const swiftmeta = @import("swiftmeta.zig");
const swiftdep = @import("swiftdep.zig");
const contracts = @import("contracts.zig");
const typeref = @import("typeref.zig");
const typeid_mod = @import("typeid.zig");
const parser = @import("macho/parser.zig");
const types = @import("macho/types.zig");
const json = @import("json.zig");

const usage =
    \\ip2pwa — binary-to-web runtime compatibility
    \\
    \\  ip2pwa inspect <app.ipa|App.app> [--out <dir>]
    \\  ip2pwa decode  <macho> --sym <name>
    \\  ip2pwa interp  <macho> --sym <name> --args a,b,c
    \\  ip2pwa translate <macho> --sym <name> [--args a,b,c] [--out <dir>] [--roots]
    \\  ip2pwa needs   <macho> --sym <name>     ¿qué le falta a esta función?
    \\  ip2pwa closures <macho>                 clausuras traducibles de un binario
    \\  ip2pwa types  <macho>                   tipos Swift declarados
    \\  ip2pwa version
    \\
    \\Phase 0 inspects an artifact without executing it. Verdicts describe
    \\structural analyzability, never runnability.
    \\
;

const Ctx = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    stdout: std.Io.File,
};

fn parseArgs(raw: []const u8, alloc: std.mem.Allocator) ![]u64 {
    var list: std.ArrayList(u64) = .empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " ");
        if (t.len == 0) continue;
        const v = try std.fmt.parseInt(i64, t, 0);
        try list.append(alloc, @bitCast(v));
    }
    return list.toOwnedSlice(alloc);
}


fn zstr16(buf: *const [16]u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse 16;
    return buf[0..end];
}

/// Accept a bare Mach-O, an .app directory or an .ipa.
fn loadThinFromAny(ctx: Ctx, path: []const u8) ![]const u8 {
    if (std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.alloc, .limited(512 * 1024 * 1024))) |bytes| {
        if (parser.extractThinSlice(bytes)) |thin| {
            if (thin.len >= 4) {
                const m = std.mem.readInt(u32, thin[0..4], .little);
                if (m == types.MH_MAGIC_64 or m == types.MH_MAGIC or
                    m == types.MH_CIGAM_64 or m == types.MH_CIGAM) return thin;
            }
        } else |_| {}
    } else |_| {}
    const rep = inspect.inspect(ctx.io, ctx.alloc, path) catch return error.NotReadable;
    return parser.extractThinSlice(rep.macho_bytes) catch return error.NotReadable;
}

const LeafInfo = struct {
    name: []const u8,
    vaddr: u64,
    insns: usize,
    bytes: usize,
    calls: usize,
};
fn hasFlag(args: []const [:0]const u8, name: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}


/// META-02: empareja cada descriptor `$s…Mn` con su metadata `$s…Mf` ya
/// presente en la imagen, y localiza el address point (la palabra cuyo campo
/// siguiente ES el descriptor). Devuelve direcciones en espacio guest.
fn metaPairs(
    alloc: std.mem.Allocator,
    parsed: *const parser.ParsedMachO,
    img: *const image_mod.Layout,
) ![]a64.MetaPair {
    var desc = std.StringHashMap(u64).init(alloc);
    defer desc.deinit();
    var mf = std.StringHashMap(u64).init(alloc);
    defer mf.deinit();
    const st = parsed.symtab orelse return &[_]a64.MetaPair{};
    const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
    if (strtab_end > parsed.raw.len) return &[_]a64.MetaPair{};
    const strtab = parsed.raw[st.stroff..strtab_end];
    var i: usize = 0;
    while (i < st.nsyms) : (i += 1) {
        const off = @as(usize, st.symoff) + i * 16;
        if (off + 16 > parsed.raw.len) break;
        const strx = std.mem.readInt(u32, parsed.raw[off..][0..4], .little);
        if (strx >= strtab.len) continue;
        const nval = std.mem.readInt(u64, parsed.raw[off + 8 ..][0..8], .little);
        if (nval == 0) continue;
        const nz = strtab[strx..];
        const e = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
        const nm = nz[0..e];
        if (std.mem.endsWith(u8, nm, "Mn")) {
            try desc.put(nm[0 .. nm.len - 2], nval);
        } else if (std.mem.endsWith(u8, nm, "Mf")) {
            try mf.put(nm[0 .. nm.len - 2], nval);
        }
    }
    var out: std.ArrayList(a64.MetaPair) = .empty;
    errdefer out.deinit(alloc);
    var it = desc.iterator();
    while (it.next()) |e| {
        const m_vm = mf.get(e.key_ptr.*) orelse continue;
        const dnew = image_mod.new_base + (e.value_ptr.* - img.orig_base);
        const mnew = image_mod.new_base + (m_vm - img.orig_base);
        var ap: u64 = 0;
        const deltas = [_]u64{ 0, 8, 16, 24, 32 };
        for (deltas) |d| {
            const cand = mnew + d;
            if (cand + 16 > img.mem.len) continue;
            const w1 = std.mem.readInt(u64, img.mem[@intCast(cand + 8)..][0..8], .little);
            if (w1 == dnew) {
                ap = cand;
                break;
            }
        }
        if (ap == 0) continue;
        // VWT flags (u32 en +0x50): Incomplete = 0x00400000
        // (MetadataValues.h:167). Una metadata incompleta tiene size/stride
        // placeholder: devolverla como Complete seria inventar. Se omite y el
        // stub hara unreachable.
        const vwt = std.mem.readInt(u64, img.mem[@intCast(ap - 8)..][0..8], .little);
        if (vwt < img.mem.len and vwt + 0x54 <= img.mem.len) {
            const flags = std.mem.readInt(u32, img.mem[@intCast(vwt + 0x50)..][0..4], .little);
            if ((flags & 0x00400000) != 0) continue;
        }
        try out.append(alloc, .{ .desc = dnew, .meta = ap });
    }
    return out.toOwnedSlice(alloc);
}

fn loadProgram(ctx: Ctx, macho_path: []const u8, sym: []const u8, args: []const [:0]const u8) !struct { program: a64.Program, loc: extract.Location, image: image_mod.Layout, meta_pairs: []a64.MetaPair } {
    const thin = try loadThinFromAny(ctx, macho_path);
    var parsed = try parser.parseInspect(ctx.alloc, thin);
    defer parsed.deinit();

    var loc = try extract.findFunction(ctx.alloc, &parsed, sym);
    // Relocate first: `adrp` is PC-relative, so the code must be decoded at its
    // new address for globals to resolve inside wasm memory.
    const img = try image_mod.load(ctx.alloc, &parsed, !hasFlag(args, "--no-relocate"));

    // Follow tail-call thunks (`b target`) at the entry. The linker emits these
    // for @_cdecl shims, __stubs and __objc_stubs.
    var hops: usize = 0;
    while (hops < 4 and loc.code.len >= 4) : (hops += 1) {
        const w = std.mem.readInt(u32, loc.code[0..4], .little);
        const insn = a64.decode(w, loc.vaddr) catch break;
        if (insn.op != .b) break;
        if (insn.target < img.orig_base) break;
        const next = extract.findAddress(ctx.alloc, &parsed, insn.target) catch break;
        loc = next;
    }

    // Function pointers found in relocated data are opt-in: in a large app the
    // root set is unbounded, and pulling it in silently is how a translation
    // turns into "half the binary" without anyone noticing.
    const roots: []const u64 = if (hasFlag(args, "--roots")) img.text_roots else &.{};
    var bnd = try binds_mod.resolve(ctx.alloc, &parsed, &img);
    defer bnd.deinit();
    const meta = try swiftmeta.types(ctx.alloc, &parsed, &img);
    const sites = try swiftmeta.relativeNameSites(ctx.alloc, &parsed, &img, meta);
    // Experimental y opt-in: la identidad para el singleton está FALSADA por
    // ejecución (ver docs/PROPOSAL-FOREIGN-METADATA.md §10).
    const allow_singleton = hasFlag(args, "--singleton-identity") and !swiftmeta.hasTypeMetadataRecords(&parsed);
    const program = try program_builder.build(ctx.alloc, &parsed, loc.vaddr, img.orig_base, image_mod.new_base, roots, allow_singleton, &bnd, meta, sites, img.mem);
    // Control negativo: sin tabla, el accessor no puede producir metadata.
    const mp: []a64.MetaPair = if (hasFlag(args, "--no-meta")) &.{} else try metaPairs(ctx.alloc, &parsed, &img);
    return .{ .program = program, .loc = loc, .image = img, .meta_pairs = mp };
}

fn flagValue(args: []const [:0]const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], name) and i + 1 < args.len) return args[i + 1];
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const ctx = Ctx{ .io = io, .alloc = arena, .stdout = std.Io.File.stdout() };

    if (args.len < 2) {
        try ctx.stdout.writeStreamingAll(io, usage);
        return;
    }

    const cmd = args[1];

    if (std.mem.eql(u8, cmd, "version")) {
        try ctx.stdout.writeStreamingAll(io, "ip2pwa 0.0.1 (phase 0)\n");
        return;
    }

    if (std.mem.eql(u8, cmd, "inspect")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const path = args[2];
        const out_dir = flagValue(args, "--out") orelse "evidence";
        var report = inspect.inspect(io, arena, path) catch |err| {
            var b: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&b, "ip2pwa inspect: failed on {s}: {t}\n", .{ path, err }) catch "ip2pwa inspect: failed\n";
            try std.Io.File.stderr().writeStreamingAll(io, msg);
            return err;
        };
        defer report.deinit();
        try inspect.writeEvidence(io, &report, out_dir);
        var b: [1024]u8 = undefined;
        const line = try std.fmt.bufPrint(&b, "verdict={s} platform={s} arch={s} imports={d} out={s}\n", .{
            report.verdict.name(),
            if (report.extras.build_version) |bv| switch (bv.platform) {
                2 => "IOS",
                else => "OTHER",
            } else "ABSENT",
            if (report.parsed.header.cputype == 0x0100000C) "ARM64" else "OTHER",
            report.n_external_imports,
            out_dir,
        });
        try ctx.stdout.writeStreamingAll(io, line);
        return;
    }

    if (std.mem.eql(u8, cmd, "decode")) {
        const pair = try requirePathAndSym(ctx, args);
        var lp = try loadProgram(ctx, pair.path, pair.sym, args);
        defer lp.program.deinit();
        for (lp.program.insns) |insn| {
            var b: [256]u8 = undefined;
            const line = try std.fmt.bufPrint(&b, "{x:0>8}  {x:0>8}  {s} rd={d} rn={d} rm={d} imm={d} shift={d} cond={d} size={d} target={x}\n", .{
                insn.addr, insn.raw, insn.op.mnemonic(), insn.rd, insn.rn, insn.rm, insn.imm, insn.shift, insn.cond, insn.size, insn.target,
            });
            try ctx.stdout.writeStreamingAll(io, line);
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "interp")) {
        const pair = try requirePathAndSym(ctx, args);
        const args_raw = flagValue(args, "--args") orelse "0,0,0";
        const vals = try parseArgs(args_raw, arena);
        a64.lenient = hasFlag(args, "--lenient");
        a64.dump_types = hasFlag(args, "--dump-types");
        var lp = try loadProgram(ctx, pair.path, pair.sym, args);
        defer lp.program.deinit();
        // Depuración: apuntar los argumentos a memoria cero válida para poder
        // llegar a instrucciones que de otro modo desreferencian nulos.
        if (hasFlag(args, "--args-scratch")) {
            const scratch: u64 = lp.image.mem.len - 0x2000;
            const n = @min(vals.len, 3);
            var kk: usize = 0;
            while (kk < n) : (kk += 1) vals[kk] = scratch;
        }
        const m = try a64.run(&lp.program, lp.image.mem, vals, lp.image.stack_top, 10_000_000);
        var b: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&b, "interp result={d} steps={d}\n", .{ @as(i64, @bitCast(m.x[0])), m.steps });
        try ctx.stdout.writeStreamingAll(io, line);
        if (hasFlag(args, "--regs")) {
            var b2: [256]u8 = undefined;
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b2, "regs x0={d} x1={d} x2={d} x3={d}\n", .{
                @as(i64, @bitCast(m.x[0])),
                @as(i64, @bitCast(m.x[1])),
                @as(i64, @bitCast(m.x[2])),
                @as(i64, @bitCast(m.x[3])),
            }));
        }
        return;
    }


    if (std.mem.eql(u8, cmd, "leaves")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        const st = parsed.symtab orelse {
            try ctx.stdout.writeStreamingAll(io, "no symbol table\n");
            return;
        };

        var text_addr: u64 = 0;
        var text_size: u64 = 0;
        var text_off: usize = 0;
        var found = false;
        for (parsed.segments) |seg| {
            for (seg.sections) |sec| {
                if (!std.mem.eql(u8, zstr16(&sec.sectname), "__text")) continue;
                text_addr = sec.addr;
                text_size = sec.size;
                text_off = sec.offset;
                found = true;
                break;
            }
            if (found) break;
        }
        if (!found) {
            try ctx.stdout.writeStreamingAll(io, "no __TEXT,__text\n");
            return;
        }

        const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
        if (strtab_end > thin.len) {
            try ctx.stdout.writeStreamingAll(io, "bad symtab\n");
            return;
        }
        const strtab = thin[st.stroff..strtab_end];

        var total: usize = 0;
        var cand: usize = 0;
        var printed: usize = 0;
        var best: ?LeafInfo = null;
        var best_calls: ?LeafInfo = null;

        var i: usize = 0;
        while (i < st.nsyms) : (i += 1) {
            const off = @as(usize, st.symoff) + i * 16;
            if (off + 16 > thin.len) break;
            const n_strx = std.mem.readInt(u32, thin[off..][0..4], .little);
            const n_type = thin[off + 4];
            const n_value = std.mem.readInt(u64, thin[off + 8..][0..8], .little);
            if ((n_type & 0x0e) != 0x0e) continue; // N_SECT only
            if (n_value < text_addr or n_value >= text_addr + text_size) continue;
            if (n_strx >= strtab.len) continue;
            const name_zz = strtab[n_strx..];
            const name_end = std.mem.indexOfScalar(u8, name_zz, 0) orelse name_zz.len;
            const name = name_zz[0..name_end];
            total += 1;

            const rel: usize = @intCast(n_value - text_addr);
            const base_off = text_off + rel;
            if (base_off + 4 > thin.len) continue;

            // pass 1: decode until the first ret
            var insns: [512]a64.Insn = undefined;
            var n: usize = 0;
            var ok = true;
            var calls: usize = 0;
            var pos = base_off;
            while (n < insns.len and pos + 4 <= thin.len) {
                const w = std.mem.readInt(u32, thin[pos..][0..4], .little);
                const insn = a64.decode(w, n_value + n * 4) catch {
                    ok = false;
                    break;
                };
                if (insn.op == .bl) calls += 1;
                insns[n] = insn;
                n += 1;
                pos += 4;
                if (insn.op == .ret) break;
                if (insn.op == .bl) {
                    // tail call: not a leaf
                    ok = false;
                    break;
                }
            }
            if (!ok or n == 0 or insns[n - 1].op != .ret) continue;

            // pass 2: every branch target must land inside the function
            const end_addr = n_value + n * 4;
            var internal = true;
            for (insns[0..n]) |insn| {
                if (!insn.isTerminator() or insn.op == .ret) continue;
                if (insn.target < n_value or insn.target >= end_addr) {
                    internal = false;
                    break;
                }
            }
            const info = LeafInfo{
                .name = name,
                .vaddr = n_value,
                .insns = n,
                .bytes = n * 4,
                .calls = calls,
            };
            if (internal and calls == 0) {
                cand += 1;
                if (best == null or info.bytes > best.?.bytes) best = info;
                if (printed < 40) {
                    printed += 1;
                    var b: [256]u8 = undefined;
                    try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  LEAF {s} @0x{x} insns={d}\n", .{ name, n_value, n }));
                }
            } else if (internal and calls > 0) {
                if (best_calls == null or info.bytes > best_calls.?.bytes) best_calls = info;
            }
        }

        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "symbols_in_text={d} leaves={d}\n", .{ total, cand }));
        if (best) |x| {
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "largest_leaf={s} @0x{x} insns={d}\n", .{ x.name, x.vaddr, x.insns }));
        }
        if (best_calls) |x| {
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "largest_internal_with_calls={s} @0x{x} insns={d} calls={d}\n", .{ x.name, x.vaddr, x.insns, x.calls }));
        }
        return;
    }



    if (std.mem.eql(u8, cmd, "types")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        const img = try image_mod.load(ctx.alloc, &parsed, true);
        const list = try swiftmeta.types(ctx.alloc, &parsed, &img);
        const sites = try swiftmeta.relativeNameSites(ctx.alloc, &parsed, &img, list);
        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "swift_types={d} mangled_sites={d}\n", .{ list.len, sites.len }));
        for (sites[0..@min(sites.len, 6)]) |st| {
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  site @0x{x} -> accessor 0x{x}  {s}\n", .{ st.str_addr, st.accessor, st.name }));
        }
        for (list[0..@min(list.len, 60)]) |t| {
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  kind={d} @0x{x}  {s}\n", .{ t.kind, t.desc_addr, t.name }));
        }
        return;
    }


    if (std.mem.eql(u8, cmd, "fields")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        var want: []const u8 = "";
        var ai: usize = 3;
        while (ai + 1 < args.len) : (ai += 1) {
            if (std.mem.eql(u8, args[ai], "--sym")) want = args[ai + 1];
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        const img = try image_mod.load(ctx.alloc, &parsed, true);
        const list = try swiftmeta.types(ctx.alloc, &parsed, &img);
        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
            "# tipo\tcampo\ttipo_manglado\tflags\n", .{}));
        var n_types: usize = 0;
        var n_fields: usize = 0;
        for (list) |t| {
            if (want.len > 0 and std.mem.indexOf(u8, t.name, want) == null) continue;
            const fd = (try swiftmeta.fields(ctx.alloc, &img, t.desc_addr, t.kind)) orelse continue;
            n_types += 1;
            for (fd.fields) |f| {
                n_fields += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
                    "{s}\t{s}\t{s}\t0x{x}\n", .{ t.name, f.name, f.type_name, f.flags }));
            }
        }
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
            "# tipos_con_field_descriptor={d} campos={d}\n# nota: el FieldRecord no contiene offsets; size/stride viven en la VWT (runtime).\n", .{ n_types, n_fields }));
        return;
    }

    if (std.mem.eql(u8, cmd, "needs")) {
        const pair = try requirePathAndSym(ctx, args);
        var lp = try loadProgram(ctx, pair.path, pair.sym, args);
        defer lp.program.deinit();
        const st = program_builder.stats(&lp.program);

        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "{s}\n  functions={d} instructions={d} externals={d}\n", .{
            pair.sym, st.functions, st.instructions, lp.program.externals.len,
        }));

        var identity: usize = 0;
        var foreign_types = std.StringHashMap(usize).init(arena);
        var others: std.ArrayList([]const u8) = .empty;
        for (lp.program.externals) |e| {
            if (e.isIdentityShader()) {
                identity += 1;
                continue;
            }
            const dep = swiftdep.classify(e.name);
            if (dep.kind == .type_accessor) {
                const key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ dep.module, dep.type_name });
                const gop = try foreign_types.getOrPut(key);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            } else {
                try others.append(arena, e.name);
            }
        }

        if (foreign_types.count() > 0) {
            try ctx.stdout.writeStreamingAll(io, "  necesita metadata de tipos extranjeros:\n");
            var it = foreign_types.iterator();
            while (it.next()) |kv| {
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "    {s}\n", .{kv.key_ptr.*}));
            }
        }
        for (others.items) |n| {
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  necesita simbolo: {s}\n", .{n}));
        }

        {
            const c = contracts.find(pair.sym);
            if (c) |cc| {
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  ABI: supported ({d} params) -> {s}\n", .{ cc.params.len, cc.ret }));
            } else {
                try ctx.stdout.writeStreamingAll(io, "  ABI: undetermined (sin contrato declarado)\n");
            }
        }
        const verdict: []const u8 = if (others.items.len > 0 or foreign_types.count() > 0)
            "NOT_RUNNABLE: faltan dependencias"
        else
            "RUNNABLE con los shims identidad";
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  identidad(shims)={d}\n  => {s}\n", .{ identity, verdict }));
        return;
    }


    if (std.mem.eql(u8, cmd, "catalog")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const path = args[2];
        const out_dir = flagValue(args, "--out") orelse "catalog";
        const thin = try loadThinFromAny(ctx, path);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();

        const img = try image_mod.load(ctx.alloc, &parsed, true);
        var bnd = try binds_mod.resolve(ctx.alloc, &parsed, &img);
        defer bnd.deinit();
        const meta = try swiftmeta.types(ctx.alloc, &parsed, &img);
        const sites = try swiftmeta.relativeNameSites(ctx.alloc, &parsed, &img, meta);

        // Identity: hash the artifact file when it is one, else the thin image.
        var artifact_sha: [32]u8 = undefined;
        if (std.Io.Dir.cwd().readFileAlloc(io, path, ctx.alloc, .limited(512 * 1024 * 1024))) |bytes| {
            std.crypto.hash.sha2.Sha256.hash(bytes, &artifact_sha, .{});
        } else |_| {
            std.crypto.hash.sha2.Sha256.hash(thin, &artifact_sha, .{});
        }
        var sha_buf: [64]u8 = undefined;
        const artifact_hex = std.fmt.bufPrint(&sha_buf, "{x}", .{artifact_sha}) catch "";

        const st = parsed.symtab orelse {
            try ctx.stdout.writeStreamingAll(io, "no symbol table\n");
            return;
        };
        const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
        if (strtab_end > thin.len) return;
        const strtab = thin[st.stroff..strtab_end];
        const mp_all = try metaPairs(ctx.alloc, &parsed, &img);

        try std.Io.Dir.cwd().createDirPath(io, out_dir);
        const wasm_dir = try std.fmt.allocPrint(ctx.alloc, "{s}/wasm", .{out_dir});
        try std.Io.Dir.cwd().createDirPath(io, wasm_dir);

        var entries_frag = json.Out.init(ctx.alloc);
        defer entries_frag.deinit();
        var first_entry = true;

        var n_discovered: usize = 0;
        var n_translated: usize = 0;
        var n_linkable: usize = 0;
        var n_runnable: usize = 0;
        var n_invocable: usize = 0;
        var n_verified: usize = 0;
        const allow_singleton = hasFlag(args, "--singleton-identity") and !swiftmeta.hasTypeMetadataRecords(&parsed);
        var modcount = std.StringHashMap(usize).init(ctx.alloc);
        var modtypes = std.StringHashMap(*std.ArrayList([]const u8)).init(ctx.alloc);

        var i: usize = 0;
        while (i < st.nsyms) : (i += 1) {
            const off = @as(usize, st.symoff) + i * 16;
            if (off + 16 > thin.len) break;
            const n_strx = std.mem.readInt(u32, thin[off..][0..4], .little);
            const n_type = thin[off + 4];
            const n_value = std.mem.readInt(u64, thin[off + 8..][0..8], .little);
            if ((n_type & 0x0e) != 0x0e) continue;
            if (n_strx >= strtab.len) continue;
            const nz = strtab[n_strx..];
            const name_end = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
            const symbol = nz[0..name_end];
            n_discovered += 1;

            var prog = program_builder.build(ctx.alloc, &parsed, n_value, img.orig_base, image_mod.new_base, &.{}, allow_singleton, &bnd, meta, sites, img.mem) catch continue;
            defer prog.deinit();
            n_translated += 1;

            const stats = program_builder.stats(&prog);

            // classify externals
            var shims: std.ArrayList([]const u8) = .empty;
            var foreign: std.ArrayList(swiftdep.Dep) = .empty;
            var others: std.ArrayList([]const u8) = .empty;
            for (prog.externals) |e| {
                if (e.isIdentityShader()) {
                    try shims.append(ctx.alloc, e.name);
                    continue;
                }
                const dep = swiftdep.classify(e.name);
                if (dep.kind == .type_accessor) {
                    try foreign.append(ctx.alloc, dep);
                } else {
                    try others.append(ctx.alloc, e.name);
                }
            }
            const linkable = foreign.items.len == 0 and others.items.len == 0;
            if (linkable) n_linkable += 1;

            const contract = contracts.find(symbol);
            const abi_status: []const u8 = if (contract != null) "supported" else "undetermined";
            const runnable = linkable and contract != null;
            if (runnable) n_runnable += 1;

            // stable id: symbol + artifact digest
            var id_hasher = std.crypto.hash.sha2.Sha256.init(.{});
            id_hasher.update(symbol);
            id_hasher.update(&[_]u8{0});
            id_hasher.update(artifact_hex);
            var id_full: [32]u8 = undefined;
            id_hasher.final(&id_full);
            var id_buf: [16]u8 = undefined;
            @memcpy(&id_buf, id_full[0..16]);
            const id = try std.fmt.allocPrint(ctx.alloc, "{x}", .{id_buf});

            var wasm_rel: ?[]const u8 = null;
            var wasm_hex: ?[]const u8 = null;
            if (runnable) {
                const mod = wasm.emitModule(ctx.alloc, &prog, &img, 3, mp_all) catch null;
                if (mod) |m| {
                    const fname = try std.fmt.allocPrint(ctx.alloc, "wasm/{s}.wasm", .{id});
                    const full = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ out_dir, fname });
                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = m.bytes });
                    wasm_rel = fname;
                    var wsha: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(m.bytes, &wsha, .{});
                    wasm_hex = try std.fmt.allocPrint(ctx.alloc, "{x}", .{wsha});
                    n_invocable += 1;
                    if (contract) |c| if (c.evidence.len > 0) {
                        n_verified += 1;
                    };
                }
            }

            const dep = swiftdep.classify(symbol);
            if (dep.module.len > 0) {
                const gop = try modcount.getOrPut(dep.module);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
            for (foreign.items) |f| {
                const gop = try modcount.getOrPut(f.module);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
                const tgop = try modtypes.getOrPut(f.module);
                if (!tgop.found_existing) {
                    const l = try ctx.alloc.create(std.ArrayList([]const u8));
                    l.* = .empty;
                    tgop.value_ptr.* = l;
                }
                var present = false;
                for (tgop.value_ptr.*.items) |t| if (std.mem.eql(u8, t, f.type_name)) {
                    present = true;
                };
                if (!present) try tgop.value_ptr.*.append(ctx.alloc, f.type_name);
            }

            if (!first_entry) try entries_frag.raw(",\n");
            first_entry = false;
            try entries_frag.raw("  {");
            try entries_frag.kvStr("id", id);
            try entries_frag.raw(", ");
            try entries_frag.kvStr("symbol", symbol);
            try entries_frag.raw(", ");
            try entries_frag.kvStr("module", dep.module);
            try entries_frag.raw(", ");
            try entries_frag.kvStr("name", if (dep.type_name.len > 0) dep.type_name else symbol);
            try entries_frag.raw(", ");
            try entries_frag.kvInt("functions", stats.functions);
            try entries_frag.raw(", ");
            try entries_frag.kvInt("instructions", stats.instructions);
            try entries_frag.raw(", ");
            try entries_frag.key("shims");
            try entries_frag.raw("[");
            for (shims.items, 0..) |sh, k| {
                if (k != 0) try entries_frag.raw(", ");
                try entries_frag.str(sh);
            }
            try entries_frag.raw("], ");
            try entries_frag.key("foreign_types");
            try entries_frag.raw("[");
            for (foreign.items, 0..) |f, k| {
                if (k != 0) try entries_frag.raw(", ");
                try entries_frag.raw("{\"module\": ");
                try entries_frag.str(f.module);
                try entries_frag.raw(", \"type\": ");
                try entries_frag.str(f.type_name);
                try entries_frag.raw("}");
            }
            try entries_frag.raw("], ");
            try entries_frag.key("external_symbols");
            try entries_frag.raw("[");
            for (others.items, 0..) |o2, k| {
                if (k != 0) try entries_frag.raw(", ");
                try entries_frag.str(o2);
            }
            try entries_frag.raw("], ");
            try entries_frag.key("states");
            try entries_frag.raw("{");
            try entries_frag.raw("\"discovered\": true, \"translated\": true, \"linkable\": ");
            try entries_frag.raw(if (linkable) "true" else "false");
            try entries_frag.raw(", \"runnable\": ");
            try entries_frag.raw(if (runnable) "true" else "false");
            try entries_frag.raw(", \"invocable\": ");
            try entries_frag.raw(if (wasm_rel != null) "true" else "false");
            try entries_frag.raw(", \"verified\": ");
            try entries_frag.raw(if (runnable and contract != null) "true" else "false");
            try entries_frag.raw("}, ");
            try entries_frag.key("abi");
            try entries_frag.raw("{\"status\": ");
            try entries_frag.str(abi_status);
            if (contract) |c| {
                try entries_frag.raw(", \"params\": [");
                for (c.params, 0..) |p, k| {
                    if (k != 0) try entries_frag.raw(", ");
                    try entries_frag.str(p);
                }
                try entries_frag.raw("], \"return\": ");
                try entries_frag.str(c.ret);
                try entries_frag.raw(", \"abi_version\": ");
                try entries_frag.print("{d}", .{contracts.abi_version});
                try entries_frag.raw(", \"evidence\": ");
                try entries_frag.str(c.evidence);
            } else {
                try entries_frag.raw(", \"reason\": \"no declared contract: a mangled name is not an ABI\"");
            }
            try entries_frag.raw("}, ");
            try entries_frag.key("wasm");
            if (wasm_rel) |w| try entries_frag.str(w) else try entries_frag.raw("null");
            try entries_frag.raw(", ");
            try entries_frag.key("wasm_sha256");
            if (wasm_hex) |hx| try entries_frag.str(hx) else try entries_frag.raw("null");
            try entries_frag.raw(", ");
            try entries_frag.key("blocker");
            if (linkable) {
                try entries_frag.raw("null");
            } else {
                var blk = std.ArrayList(u8).empty;
                for (foreign.items, 0..) |f, k| {
                    if (k != 0) try blk.appendSlice(ctx.alloc, "; ");
                    try blk.appendSlice(ctx.alloc, f.module);
                    try blk.appendSlice(ctx.alloc, ".");
                    try blk.appendSlice(ctx.alloc, f.type_name);
                }
                for (others.items, 0..) |o2, k| {
                    if (foreign.items.len + k != 0) try blk.appendSlice(ctx.alloc, "; ");
                    try blk.appendSlice(ctx.alloc, o2);
                }
                try entries_frag.str(blk.items);
            }
            try entries_frag.raw("}");
        }

        var out = json.Out.init(ctx.alloc);
        defer out.deinit();
        try out.raw("{\n");
        try out.kvStr("schema", "ip2pwa.catalog.v1");
        try out.raw(",\n");
        try out.kvInt("schema_version", 1);
        try out.raw(",\n");
        try out.kvInt("abi_version", contracts.abi_version);
        try out.raw(",\n");
        try out.kvStr("tool", "ip2pwa");
        try out.raw(",\n");
        try out.key("artifact");
        try out.raw("{\"path\": ");
        try out.str(path);
        try out.raw(", \"sha256\": ");
        try out.str(artifact_hex);
        try out.raw("}");
        try out.raw(",\n");
        try out.key("counts");
        try out.print("{{\"discovered\": {d}, \"translated\": {d}, \"linkable\": {d}, \"runnable\": {d}, \"invocable\": {d}, \"verified\": {d}}}", .{
            n_discovered, n_translated, n_linkable, n_runnable, n_invocable, n_verified,
        });
        try out.raw(",\n");
        try out.key("foreign_matrix");
        try out.raw("[");
        {
            const MEntry = struct { name: []const u8, n: usize };
            var mlist = std.ArrayList(MEntry).empty;
            var mit = modcount.iterator();
            while (mit.next()) |kv| try mlist.append(ctx.alloc, .{ .name = kv.key_ptr.*, .n = kv.value_ptr.* });
            std.mem.sort(MEntry, mlist.items, {}, struct {
                fn lt(_: void, x: MEntry, y: MEntry) bool {
                    if (x.n != y.n) return x.n > y.n;
                    return std.mem.lessThan(u8, x.name, y.name);
                }
            }.lt);
            for (mlist.items, 0..) |m, k| {
                if (k != 0) try out.raw(", ");
                try out.raw("{\"module\": ");
                try out.str(m.name);
                try out.print(", \"closures\": {d}, \"types\": [", .{m.n});
                if (modtypes.get(m.name)) |l| {
                    const ts = l.items;
                    std.mem.sort([]const u8, ts, {}, struct {
                        fn lt(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.lessThan(u8, a, b);
                        }
                    }.lt);
                    for (ts, 0..) |t, ti| {
                        if (ti != 0) try out.raw(", ");
                        try out.str(t);
                    }
                }
                try out.raw("]}");
            }
        }
        try out.raw("],\n");
        try out.raw("\"entries\": [\n");
        try out.raw(entries_frag.bytes());
        try out.raw("\n]\n}\n");

        const catalog_path = try std.fmt.allocPrint(ctx.alloc, "{s}/catalog.json", .{out_dir});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = catalog_path, .data = out.bytes() });

        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(out.bytes(), &hash, .{});
        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "catalog: {d} discovered, {d} translated, {d} linkable, {d} runnable, {d} invocable, {d} verified\n  -> {s}  sha256={x}\n", .{
            n_discovered, n_translated, n_linkable, n_runnable, n_invocable, n_verified, catalog_path, hash,
        }));
        return;
    }


    if (std.mem.eql(u8, cmd, "abi01")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        var img = try image_mod.load(ctx.alloc, &parsed, true);
        defer img.deinit();
        var bnd = try binds_mod.resolve(ctx.alloc, &parsed, &img);
        defer bnd.deinit();

        const mapped = struct {
            fn f(l: *const image_mod.Layout, vm: u64) bool {
                if (vm < l.orig_base) return false;
                const nw = image_mod.new_base + (vm - l.orig_base);
                for (l.segments) |sg| {
                    if (nw >= sg.new_addr and nw < sg.new_addr + sg.vmsize) return true;
                }
                return false;
            }
        }.f;

        var b: [640]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "abi01 sobre {s}\n", .{args[2]}));

        var stub_new: u64 = 0;
        var sit = bnd.stubs.iterator();
        while (sit.next()) |e| {
            if (std.mem.indexOf(u8, e.value_ptr.*, "swift_getSingletonMetadata") != null) {
                stub_new = e.key_ptr.*;
                break;
            }
        }
        if (stub_new == 0) {
            try ctx.stdout.writeStreamingAll(io, "FAIL [1]: no hay stub de _swift_getSingletonMetadata\n");
            return;
        }
        const stub_vm: u64 = img.orig_base + (stub_new - image_mod.new_base);
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  [1] stub 0x{x} (vm 0x{x})  PASS\n", .{ stub_new, stub_vm }));

        var text_vm: u64 = 0;
        var text_off: usize = 0;
        var text_len: usize = 0;
        for (parsed.segments) |seg| for (seg.sections) |sec| {
            if (std.mem.eql(u8, std.mem.sliceTo(&sec.sectname, 0), "__text")) {
                text_vm = sec.addr;
                text_off = sec.offset;
                text_len = @intCast(sec.size);
            }
        };
        if (text_len == 0) {
            try ctx.stdout.writeStreamingAll(io, "FAIL: sin __text\n");
            return;
        }
        const raw = parsed.raw[text_off..][0..text_len];
        const nwords = text_len / 4;
        const word = struct {
            fn get(r: []const u8, i: usize) u32 {
                return std.mem.readInt(u32, r[i * 4 ..][0..4], .little);
            }
        }.get;
        const blTarget = struct {
            fn f(r: []const u8, base: u64, i: usize) u64 {
                const w0 = std.mem.readInt(u32, r[i * 4 ..][0..4], .little);
                var so: i64 = @intCast(w0 & 0x03FFFFFF);
                if ((so & 0x02000000) != 0) so -= 0x04000000;
                so <<= 2;
                const pc = base + @as(u64, @intCast(i)) * 4;
                return @bitCast(@as(i64, @bitCast(pc)) + so);
            }
        }.f;

        const NOP: u32 = 0xD503201F;
        var calls: usize = 0;
        var ok_x0: usize = 0;
        var ok_x1: usize = 0;
        var ok_fast: usize = 0;
        var i: usize = 2;
        while (i < nwords) : (i += 1) {
            const w0 = word(raw, i);
            if ((w0 & 0xFC000000) != 0x94000000) continue;
            if (blTarget(raw, text_vm, i) != stub_vm) continue;
            calls += 1;
            const pc_vm = text_vm + @as(u64, @intCast(i)) * 4;

            var j: usize = i;
            var steps: usize = 0;
            var have_x0 = false;
            var have_x1 = false;
            var x0_from_reg = false;
            var x1_adr: u64 = 0;
            var x1_kind: u8 = 0;
            while (j > 0 and steps < 6) {
                j -= 1;
                steps += 1;
                const wv = word(raw, j);
                if (wv == NOP) continue;
                const mov_reg = (wv & 0xFFE0FFE0) == 0xAA0003E0 and (wv & 0x1F) == 0; // mov x0,xN
                const movz_x0 = (wv & 0xFF800000) == 0xD2800000 and (wv & 0x1F) == 0;
                const adr_x1 = (wv & 0x9F00001F) == 0x10000001;
                const mov_x1 = (wv & 0xFFE0FFE0) == 0xAA0003E0 and (wv & 0x1F) == 1;
                if (!have_x0 and (mov_reg or movz_x0)) {
                    have_x0 = true;
                    x0_from_reg = mov_reg;
                }
                if (!have_x1 and (adr_x1 or mov_x1)) {
                    have_x1 = true;
                    if (adr_x1) {
                        x1_kind = 1;
                        var imm: i64 = @intCast(((wv >> 5) & 0x7FFFF) << 2 | ((wv >> 29) & 0x3));
                        if ((imm & 0x100000) != 0) imm -= 0x200000;
                        const pcj = text_vm + @as(u64, @intCast(j)) * 4;
                        x1_adr = @bitCast(@as(i64, @bitCast(pcj)) + imm);
                    } else x1_kind = 2;
                }
                if (have_x0 and have_x1) break;
            }
            const x0_ok = have_x0 and x0_from_reg;
            const x1_ok = have_x1 and (x1_kind == 2 or (x1_kind == 1 and mapped(&img, x1_adr)));
            if (x0_ok) ok_x0 += 1;
            if (x1_ok) ok_x1 += 1;

            var fast = false;
            var k: usize = i;
            var back: usize = 0;
            while (k > 1 and back < 40) : (back += 1) {
                k -= 1;
                if ((word(raw, k) & 0xFFE0FFFF) == 0xD2800001 and word(raw, k + 1) == 0xD65F03C0) {
                    fast = true;
                    break;
                }
            }
            if (fast) ok_fast += 1;

            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
                "  [2] bl 0x{x}: x0<-reg [{s}] | x1={s} [{s}] | fastpath [{s}]\n",
                .{ pc_vm, if (x0_ok) "PASS" else "FAIL", if (x1_kind == 1) "adr" else if (x1_kind == 2) "reg" else "?", if (x1_ok) "PASS" else "FAIL", if (fast) "PASS" else "--" }));
        }
        // [4] VWT en metadata-1: primer uso del retorno x0 tras una llamada.
        var vwt: usize = 0;
        var vsample: [96]u8 = undefined;
        var vlen: usize = 0;
        i = 0;
        while (i + 1 < nwords) : (i += 1) {
            const w0 = word(raw, i);
            if ((w0 & 0xFC000000) != 0x94000000) continue;
            var k: usize = 1;
            while (k <= 3 and i + k < nwords) : (k += 1) {
                const wv = word(raw, i + k);
                if ((wv & 0xFFE00C00) == 0xF8400000 and ((wv >> 12) & 0x1FF) == 0x1F8 and ((wv >> 5) & 0x1F) == 0) {
                    vwt += 1;
                    if (vlen == 0) {
                        const pcv = text_vm + @as(u64, @intCast(i + k)) * 4;
                        const tgt = blTarget(raw, text_vm, i);
                        const s2 = std.fmt.bufPrint(&vsample, "0x{x}: ldur x{d},[x0,#-8] (VWT) tras bl 0x{x}", .{ pcv, wv & 0x1F, tgt }) catch "";
                        vlen = s2.len;
                    }
                    break;
                }
            }
        }
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
            "  [4] VWT=metadata-1 tras llamada: {d} sitios [{s}]  ej: {s}\n",
            .{ vwt, if (vwt > 0) "PASS" else "FAIL", vsample[0..vlen] }));
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
            "  resumen: calls={d} x0_from_reg={d} x1_descriptor={d} fastpath={d} vwt={d}\n",
            .{ calls, ok_x0, ok_x1, ok_fast, vwt }));
        const all_ok = calls > 0 and ok_x0 == calls and ok_x1 == calls and ok_fast > 0 and vwt > 0;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  -> {s}\n", .{if (all_ok) "ABI-01 PASS" else "ABI-01 FAIL"}));
        return;
    }

    if (std.mem.eql(u8, cmd, "metascan")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        var want: []const u8 = "";
        var ai: usize = 3;
        while (ai + 1 < args.len) : (ai += 1) {
            if (std.mem.eql(u8, args[ai], "--desc")) want = args[ai + 1];
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        var img = try image_mod.load(ctx.alloc, &parsed, true);
        defer img.deinit();

        // descriptor por nombre Mn, o por direccion guest (--desc 0x42f78)
        var d_vm: u64 = 0;
        if (std.mem.startsWith(u8, want, "0x")) {
            d_vm = std.fmt.parseInt(u64, want[2..], 16) catch return;
            d_vm = img.orig_base + (d_vm - image_mod.new_base);
        } else {
            if (parsed.symtab) |st| {
                const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
                if (strtab_end <= thin.len) {
                    const strtab = thin[st.stroff..strtab_end];
                    var si: usize = 0;
                    while (si < st.nsyms) : (si += 1) {
                        const off = @as(usize, st.symoff) + si * 16;
                        if (off + 16 > thin.len) break;
                        const strx = std.mem.readInt(u32, thin[off..][0..4], .little);
                        if (strx >= strtab.len) continue;
                        const nz = strtab[strx..];
                        const e = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
                        const nm = nz[0..e];
                        if (!std.mem.endsWith(u8, nm, "Mn")) continue;
                        if (std.mem.indexOf(u8, nm, want) == null) continue;
                        d_vm = std.mem.readInt(u64, thin[off + 8 ..][0..8], .little);
                        break;
                    }
                }
            }
        }
        if (d_vm == 0) {
            try ctx.stdout.writeStreamingAll(io, "descriptor no encontrado\n");
            return;
        }
        const dnew = image_mod.new_base + (d_vm - img.orig_base);
        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
            "# descriptor vm=0x{x} guest=0x{x}\n# ap\tkind\tdesc_ok\tvwt\tsize\tstride\tflags\tvwt_ptr_ok\tcode_ptrs\n", .{ d_vm, dnew }));

        var hits: usize = 0;
        var ok_hits: usize = 0;
        var i: usize = 8;
        while (i + 8 <= img.mem.len) : (i += 8) {
            const w = std.mem.readInt(u64, img.mem[i..][0..8], .little);
            if (w != dnew) continue;
            // candidato: la palabra anterior es el kind de un metadata
            const ap = i - 8;
            const kind_w = std.mem.readInt(u64, img.mem[ap..][0..8], .little);
            const kind: u64 = kind_w & 0x7FF;
            if (!(kind == 0 or kind == 0x200 or kind == 0x201 or kind == 0x202 or kind == 0x203)) continue;
            hits += 1;
            if (ap < 8) continue;
            const vwt = std.mem.readInt(u64, img.mem[ap - 8 ..][0..8], .little);
            if (vwt >= img.mem.len or vwt + 0x58 > img.mem.len) {
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "0x{x}\t0x{x}\t-\t0x{x}\t-\t-\t-\tNO\t-\n", .{ ap, kind, vwt }));
                continue;
            }
            // la VWT debe empezar con punteros a codigo (o 0): 8 testigos
            var code_ptrs: usize = 0;
            var k: usize = 0;
            while (k < 8) : (k += 1) {
                const p = std.mem.readInt(u64, img.mem[@intCast(vwt + k * 8)..][0..8], .little);
                if (p == 0 or p < img.mem.len) code_ptrs += 1;
            }
            const size = std.mem.readInt(u64, img.mem[@intCast(vwt + 0x40)..][0..8], .little);
            const stride = std.mem.readInt(u64, img.mem[@intCast(vwt + 0x48)..][0..8], .little);
            const flags = std.mem.readInt(u64, img.mem[@intCast(vwt + 0x50)..][0..8], .little);
            const plausible = code_ptrs == 8 and size <= stride and stride % 8 == 0;
            if (plausible) ok_hits += 1;
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
                "0x{x}\t0x{x}\tPASS\t0x{x}\t{d}\t{d}\t0x{x}\t{s}\t{d}/8\n", .{
                    ap, kind, vwt, size, stride, flags, if (plausible) "PASS" else "NO", code_ptrs,
                }));
        }
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
            "# candidatos={d} vwt_plausible={d}\n", .{ hits, ok_hits }));
        return;
    }

    if (std.mem.eql(u8, cmd, "meta")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        var want: []const u8 = "";
        var ai: usize = 3;
        while (ai + 1 < args.len) : (ai += 1) {
            if (std.mem.eql(u8, args[ai], "--sym")) want = args[ai + 1];
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        var img = try image_mod.load(ctx.alloc, &parsed, true);
        defer img.deinit();

        var desc_syms = std.StringHashMap(u64).init(ctx.alloc);
        defer desc_syms.deinit();
        var meta_syms = std.StringHashMap(u64).init(ctx.alloc);
        defer meta_syms.deinit();
        if (parsed.symtab) |st| {
            const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
            if (strtab_end <= thin.len) {
                const strtab = thin[st.stroff..strtab_end];
                var si: usize = 0;
                while (si < st.nsyms) : (si += 1) {
                    const off = @as(usize, st.symoff) + si * 16;
                    if (off + 16 > thin.len) break;
                    const strx = std.mem.readInt(u32, thin[off..][0..4], .little);
                    if (strx >= strtab.len) continue;
                    const nval = std.mem.readInt(u64, thin[off + 8 ..][0..8], .little);
                    const nz = strtab[strx..];
                    const e = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
                    const nm = nz[0..e];
                    if (std.mem.endsWith(u8, nm, "Mn")) {
                        try desc_syms.put(nm[0 .. nm.len - 2], nval);
                    } else if (std.mem.endsWith(u8, nm, "Mf")) {
                        try meta_syms.put(nm[0 .. nm.len - 2], nval);
                    }
                }
            }
        }

        var line: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "# descriptor\tmetadata_ap\tkind\tdesc_ptr[1]\tsize\tstride\tflags\tvwt\tincomplete\n", .{}));
        var n_pair: usize = 0;
        var n_ok: usize = 0;
        var it = desc_syms.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (want.len > 0 and std.mem.indexOf(u8, key, want) == null) continue;
            const mf = meta_syms.get(key) orelse continue;
            n_pair += 1;
            const dnew = image_mod.new_base + (e.value_ptr.* - img.orig_base);
            const mnew = image_mod.new_base + (mf - img.orig_base);
            if (mnew < 8 or mnew + 16 > img.mem.len) continue;
            // El simbolo Mf apunta al inicio de la asignacion; el address point
            // es la palabra cuyo siguiente campo ES el descriptor. Se busca,
            // no se asume.
            var ap: u64 = 0;
            var kind: u64 = 0;
            var dptr: u64 = 0;
            const deltas = [_]u64{ 0, 8, 16, 24, 32 };
            for (deltas) |delta| {
                const cand = mnew + delta;
                if (cand + 16 > img.mem.len) continue;
                const w0 = std.mem.readInt(u64, img.mem[@intCast(cand)..][0..8], .little);
                const w1 = std.mem.readInt(u64, img.mem[@intCast(cand + 8)..][0..8], .little);
                if (w1 == dnew) {
                    ap = cand;
                    kind = w0;
                    dptr = w1;
                    break;
                }
            }
            if (ap == 0) continue;
            const vwt = std.mem.readInt(u64, img.mem[@intCast(ap - 8)..][0..8], .little);
            var size: u64 = 0;
            var stride: u64 = 0;
            var flags: u64 = 0;
            const vwt_new: u64 = if (vwt >= img.orig_base) image_mod.new_base + (vwt - img.orig_base) else vwt;
            // ValueWitness.def: 8 testigos requeridos y DESPUES
            // size (+0x40), stride (+0x48), flags (+0x50), extraInhabitants (+0x58).
            if (vwt_new + 0x58 <= img.mem.len) {
                size = std.mem.readInt(u64, img.mem[@intCast(vwt_new + 0x40)..][0..8], .little);
                stride = std.mem.readInt(u64, img.mem[@intCast(vwt_new + 0x48)..][0..8], .little);
                // Los flags son u32: leer u64 mezcla extraInhabitantCount.
                flags = std.mem.readInt(u32, img.mem[@intCast(vwt_new + 0x50)..][0..4], .little);
            }
            if (dptr == e.value_ptr.*) n_ok += 1;
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line,
                "0x{x}\t0x{x}\t0x{x}\t0x{x}\t{d}\t{d}\t0x{x}\t0x{x}\t{s}\n", .{
                    e.value_ptr.*, ap, kind, dptr, size, stride, flags, vwt,
                    if ((flags & 0x00400000) != 0) "SI" else "no",
                }));
        }
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line,
            "# pares_descriptor_metadata={d} descriptor_ptr_coincide={d}\n", .{ n_pair, n_ok }));
        return;
    }

    if (std.mem.eql(u8, cmd, "extrefs")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        var img = try image_mod.load(ctx.alloc, &parsed, true);
        defer img.deinit();
        var bnd = try binds_mod.resolve(ctx.alloc, &parsed, &img);
        defer bnd.deinit();

        var sec_addr: u64 = 0;
        var sec_off: usize = 0;
        var sec_size: u64 = 0;
        var found = false;
        for (parsed.segments) |seg| for (seg.sections) |sec| {
            if (std.mem.eql(u8, std.mem.sliceTo(&sec.sectname, 0), "__swift5_typeref")) {
                sec_addr = sec.addr;
                sec_off = sec.offset;
                sec_size = sec.size;
                found = true;
            }
        };
        if (!found) {
            try ctx.stdout.writeStreamingAll(io, "sin __swift5_typeref\n");
            return;
        }
        const base = image_mod.new_base + (sec_addr - img.orig_base);
        const bytes = parsed.raw[sec_off..][0..@intCast(sec_size)];
        var rep = try typeref.scan(ctx.alloc, bytes, base, 8);
        defer typeref.deinit(ctx.alloc, &rep);

        var line: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line,
            "# fixups: ptr_format={d} chained={d} classic_rebases={d} bind_slots={d} got={d}\n", .{
                img.ptr_format, img.chained_fixups, img.classic_rebases, img.bind_slots.len, bnd.got.count(),
            }));
        try ctx.stdout.writeStreamingAll(io, "# slot\tstate\tsymbol\tcontent\ttarget\n");

        var n_bind: usize = 0;
        var n_bind_noname: usize = 0;
        var n_zero: usize = 0;
        var n_desc: usize = 0;
        var n_named: usize = 0;
        var n_bad: usize = 0;
        for (rep.refs) |r| {
            if (r.kind != .relative_indirect) continue;
            const slot = r.target;
            const sym: []const u8 = bnd.got.get(slot) orelse "-";
            if (sym.len > 1) {
                n_bind += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\tbind\t{s}\t-\t-\n", .{ slot, sym }));
                continue;
            }
            var is_bind_slot = false;
            for (img.bind_slots) |bs| {
                if (bs.addr == slot) {
                    is_bind_slot = true;
                    break;
                }
            }
            if (is_bind_slot) {
                n_bind_noname += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\tbind_sin_nombre\t-\t-\t-\n", .{slot}));
                continue;
            }
            if (slot + 4 > img.mem.len) {
                n_bad += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\tfuera_de_memoria\t-\t-\t-\n", .{slot}));
                continue;
            }
            const content = std.mem.readInt(i32, img.mem[@intCast(slot)..][0..4], .little);
            if (content == 0) {
                n_zero += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\tslot_cero\t-\t0\t-\n", .{slot}));
                continue;
            }
            const target: u64 = @bitCast(@as(i64, @bitCast(slot)) +% @as(i64, content));
            var mapped = false;
            for (img.segments) |sg| {
                if (target >= sg.new_addr and target < sg.new_addr + sg.vmsize) mapped = true;
            }
            var desc = false;
            if (mapped and target + 8 <= img.mem.len) {
                const flags = std.mem.readInt(u32, img.mem[@intCast(target)..][0..4], .little);
                desc = (flags & 0x1F) <= 18;
            }
            // Una referencia a un tipo de otra imagen puede guardar no un
            // descriptor sino el nombre manglado (el runtime resuelve por
            // nombre). Se clasifica, no se finge un descriptor.
            var named = false;
            if (!desc and target < img.mem.len) {
                const rest = img.mem[@intCast(target)..];
                const lim = @min(rest.len, 200);
                const z = std.mem.indexOfScalar(u8, rest[0..lim], 0) orelse lim;
                if (z >= 6) {
                    var printable: usize = 0;
                    for (rest[0..z]) |ch| {
                        if ((ch >= 0x20 and ch < 0x7F) or ch == 0x01 or ch == 0x02) printable += 1;
                    }
                    named = printable * 10 >= z * 9;
                }
            }
            if (desc) {
                n_desc += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\tdescriptor_interno\t-\t{d}\t0x{x}\n", .{ slot, content, target }));
            } else if (named) {
                n_named += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\tnombre_manglado\t-\t{d}\t0x{x}\n", .{ slot, content, target }));
            } else {
                n_bad += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\tsin_descriptor\t-\t{d}\t0x{x}\n", .{ slot, content, target }));
            }
        }
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line,
            "# indirectas: bind={d} bind_sin_nombre={d} slot_cero={d} descriptor_interno={d} nombre_manglado={d} no_resueltas={d}\n", .{
                n_bind, n_bind_noname, n_zero, n_desc, n_named, n_bad,
            }));
        return;
    }

    if (std.mem.eql(u8, cmd, "typeid")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        var img = try image_mod.load(ctx.alloc, &parsed, true);
        defer img.deinit();

        // Fuente B: simbolos. Se usan como comprobacion, no como fundamento.
        var syms = std.AutoHashMap(u64, []const u8).init(ctx.alloc);
        defer syms.deinit();
        if (parsed.symtab) |st| {
            const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
            if (strtab_end <= thin.len) {
                const strtab = thin[st.stroff..strtab_end];
                var si: usize = 0;
                while (si < st.nsyms) : (si += 1) {
                    const off = @as(usize, st.symoff) + si * 16;
                    if (off + 16 > thin.len) break;
                    const strx = std.mem.readInt(u32, thin[off..][0..4], .little);
                    if (strx >= strtab.len) continue;
                    const nval = std.mem.readInt(u64, thin[off + 8 ..][0..8], .little);
                    const nz = strtab[strx..];
                    const e = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
                    const nm = nz[0..e];
                    if (!std.mem.startsWith(u8, nm, "_$s")) continue;
                    if (!std.mem.endsWith(u8, nm, "Mn")) continue;
                    try syms.put(nval, nm);
                }
            }
        }

        var sec_addr: u64 = 0;
        var sec_off: usize = 0;
        var sec_size: u64 = 0;
        var found = false;
        for (parsed.segments) |seg| for (seg.sections) |sec| {
            if (std.mem.eql(u8, std.mem.sliceTo(&sec.sectname, 0), "__swift5_typeref")) {
                sec_addr = sec.addr;
                sec_off = sec.offset;
                sec_size = sec.size;
                found = true;
            }
        };
        if (!found) {
            try ctx.stdout.writeStreamingAll(io, "sin __swift5_typeref\n");
            return;
        }
        const base = image_mod.new_base + (sec_addr - img.orig_base);
        const bytes = parsed.raw[sec_off..][0..@intCast(sec_size)];
        var rep = try typeref.scan(ctx.alloc, bytes, base, 8);
        defer typeref.deinit(ctx.alloc, &rep);

        var line: [1024]u8 = undefined;
        var n_ok: usize = 0;
        var n_bad: usize = 0;
        var n_sym: usize = 0;
        try ctx.stdout.writeStreamingAll(io, "# addr\tkind\tstatus\tdepth\tsymbol\tidentity\n");
        for (rep.refs) |r| {
            if (r.kind != .relative_direct) continue;
            var id = typeid_mod.identity(ctx.alloc, img.mem, r.target) catch {
                n_bad += 1;
                continue;
            };
            defer typeid_mod.deinit(ctx.alloc, &id);
            const vm: u64 = img.orig_base + (r.target - image_mod.new_base);
            const sym: []const u8 = syms.get(vm) orelse "-";
            if (sym.len > 1) n_sym += 1;
            if (id.status == .ok) n_ok += 1 else n_bad += 1;
            const kctx: ?typeid_mod.Context = typeid_mod.readContext(img.mem, r.target) catch null;
            const kl: []const u8 = if (kctx) |c| c.kind.label() else "?";
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "0x{x}\t{s}\t{s}\t{d}\t{s}\t{s}\n", .{
                r.target, kl, @tagName(id.status), id.depth, sym, id.text,
            }));
        }
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "# total_ok={d} total_fail={d} con_simbolo={d}\n", .{ n_ok, n_bad, n_sym }));
        return;
    }

    if (std.mem.eql(u8, cmd, "typeref-names")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        var img = try image_mod.load(ctx.alloc, &parsed, true);
        defer img.deinit();

        var sec_addr: u64 = 0;
        var sec_off: usize = 0;
        var sec_size: u64 = 0;
        var found = false;
        for (parsed.segments) |seg| for (seg.sections) |sec| {
            if (std.mem.eql(u8, std.mem.sliceTo(&sec.sectname, 0), "__swift5_typeref")) {
                sec_addr = sec.addr;
                sec_off = sec.offset;
                sec_size = sec.size;
                found = true;
            }
        };
        if (!found) {
            try ctx.stdout.writeStreamingAll(io, "sin __swift5_typeref\n");
            return;
        }
        const base = image_mod.new_base + (sec_addr - img.orig_base);
        const bytes = parsed.raw[sec_off..][0..@intCast(sec_size)];
        var rep = try typeref.scan(ctx.alloc, bytes, base, 8);
        defer typeref.deinit(ctx.alloc, &rep);

        var line: [700]u8 = undefined;
        var ok_n: usize = 0;
        var symref_n: usize = 0;
        var bad_n: usize = 0;
        for (rep.refs) |r| {
            if (r.kind != .relative_direct) continue;
            const d = r.target;
            if (d + 12 > img.mem.len) {
                bad_n += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "BAD 0x{x}\n", .{d}));
                continue;
            }
            const rel = std.mem.readInt(i32, img.mem[@intCast(d + 8)..][0..4], .little);
            const na_v: u64 = @bitCast(@as(i64, @bitCast(d + 8)) +% @as(i64, rel));
            if (na_v >= img.mem.len) {
                bad_n += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "BAD 0x{x}\n", .{d}));
                continue;
            }
            var k: usize = @intCast(na_v);
            var nbuf: [200]u8 = undefined;
            var blen: usize = 0;
            var symref = false;
            while (k < img.mem.len and blen < 200) {
                const c = img.mem[k];
                if (c == 0) break;
                if (c >= 0x01 and c <= 0x1F) {
                    symref = true;
                    k += if (c <= 0x17) @as(usize, 5) else @as(usize, 9);
                    continue;
                }
                nbuf[blen] = c;
                blen += 1;
                k += 1;
            }
            if (symref) {
                symref_n += 1;
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "SYMREF 0x{x}\n", .{d}));
                continue;
            }
            ok_n += 1;
            var hx: [400]u8 = undefined;
            var hl: usize = 0;
            for (nbuf[0..blen]) |by| {
                const s2 = std.fmt.bufPrint(hx[hl..], "{x:0>2}", .{by}) catch break;
                hl += s2.len;
            }
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "OK 0x{x} {s}\n", .{ d, hx[0..hl] }));
        }
        try ctx.stdout.writeStreamingAll(io, "---\n");
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&line, "conteo: ok={d} symref={d} bad={d}\n", .{ ok_n, symref_n, bad_n }));
        return;
    }

    if (std.mem.eql(u8, cmd, "typeref-scan")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        const img = try image_mod.load(ctx.alloc, &parsed, true);

        // localizar __swift5_typeref
        var sec_addr: u64 = 0;
        var sec_off: usize = 0;
        var sec_size: u64 = 0;
        var found = false;
        for (parsed.segments) |seg| for (seg.sections) |sec| {
            if (std.mem.eql(u8, std.mem.sliceTo(&sec.sectname, 0), "__swift5_typeref")) {
                sec_addr = sec.addr; sec_off = sec.offset; sec_size = sec.size; found = true;
            }
        };
        if (!found) {
            try ctx.stdout.writeStreamingAll(io, "sin __swift5_typeref\n");
            return;
        }
        const base = image_mod.new_base + (sec_addr - img.orig_base);
        const bytes = parsed.raw[sec_off..][0..@intCast(sec_size)];
        var rep = try typeref.scan(ctx.alloc, bytes, base, 8);
        defer typeref.deinit(ctx.alloc, &rep);

        // resolución: criterio explícito, independiente del resultado
        var direct_ok: usize = 0;
        var direct_bad: usize = 0;
        var indirect_ok: usize = 0;
        var indirect_bad: usize = 0;
        var other: usize = 0;
        var abs_ok: usize = 0;
        for (rep.refs) |r| {
            const mapped = blk: {
                for (img.segments) |sg| {
                    if (r.target >= sg.new_addr and r.target < sg.new_addr + sg.vmsize) break :blk true;
                }
                break :blk false;
            };
            switch (r.kind) {
                .relative_direct => {
                    // un descriptor de contexto: dentro de __TEXT y con kind plausible
                    var descriptor = false;
                    if (mapped and r.target + 4 <= img.mem.len) {
                        const flags = std.mem.readInt(u32, img.mem[@intCast(r.target)..][0..4], .little);
                        const k = flags & 0x1F;
                        descriptor = k <= 0x12;
                    }
                    if (descriptor) direct_ok += 1 else direct_bad += 1;
                },
                .relative_indirect => {
                    // el destino contiene un puntero relativo de 4 bytes al descriptor
                    var ok2 = false;
                    if (mapped and r.target + 4 <= img.mem.len) {
                        const rel2 = std.mem.readInt(i32, img.mem[@intCast(r.target)..][0..4], .little);
                        const t2: u64 = @bitCast(@as(i64, @bitCast(r.target)) +% rel2);
                        for (img.segments) |sg| {
                            if (t2 >= sg.new_addr and t2 < sg.new_addr + sg.vmsize) ok2 = true;
                        }
                    }
                    if (ok2) indirect_ok += 1 else indirect_bad += 1;
                },
                .relative_other => other += 1,
                .absolute => {
                    if (mapped) abs_ok += 1 else other += 1;
                },
            }
        }

        var b: [1024]u8 = undefined;
        const total = rep.refs.len;
        const ok = direct_ok + indirect_ok + abs_ok;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b,
            \\__swift5_typeref: {d} bytes en 0x{x}
            \\  scanner: refs={d} (directas={d} indirectas={d} otras={d} absolutas={d}) terminadores={d} truncado={s} texto={d}B
            \\  resolucion: ok={d} (directas={d} indirectas={d} absolutas={d}) fallidas={d} otros_kinds={d}
            \\  -> {d}/{d} = {d}.{d}%
            \\
        , .{
            sec_size, base, total,
            rep.count(.relative_direct), rep.count(.relative_indirect), rep.count(.relative_other), rep.count(.absolute),
            rep.terminators,
            if (rep.truncated != null) "SI" else "no",
            rep.plain_bytes,
            ok, direct_ok, indirect_ok, abs_ok, direct_bad + indirect_bad,
            other,
            ok, total,
            if (total > 0) (ok * 100) / total else 0,
            if (total > 0) ((ok * 1000) / total) % 10 else 0,
        }));
        return;
    }

    if (std.mem.eql(u8, cmd, "typeref")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        const img = try image_mod.load(ctx.alloc, &parsed, true);
        const st = swiftmeta.checkTyperef(&parsed, &img);
        var b: [256]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "hipotesis 'array plano de punteros relativos' sobre __swift5_typeref:\n  entries={d} direct={d} indirect={d} resolubles={d} colgando={d} (text={d} data={d})\n  => FALSADA si 'colgando' es alto: la seccion no es un array plano\n", .{
            st.entries, st.direct, st.indirect, st.resolvable, st.dangling, st.in_text, st.in_data,
        }));
        return;
    }

    if (std.mem.eql(u8, cmd, "closures")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(ctx.alloc, thin);
        defer parsed.deinit();
        const img = try image_mod.load(ctx.alloc, &parsed, true);
        var bnd = try binds_mod.resolve(ctx.alloc, &parsed, &img);
        defer bnd.deinit();
        const meta = try swiftmeta.types(ctx.alloc, &parsed, &img);
        const allow_singleton = hasFlag(args, "--singleton-identity") and !swiftmeta.hasTypeMetadataRecords(&parsed);
        var symcount = std.StringHashMap(usize).init(ctx.alloc);
        var modcount = std.StringHashMap(usize).init(ctx.alloc);
        const st = parsed.symtab orelse {
            try ctx.stdout.writeStreamingAll(io, "no symbol table\n");
            return;
        };
        const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
        if (strtab_end > thin.len) return;

        var best: [8]struct { name: []const u8, fns: usize, insns: usize } = undefined;
        var nbest: usize = 0;
        var total: usize = 0;
        var ok: usize = 0;
        var runnable: usize = 0;
        var needs_type: usize = 0;
        var failed_outside: usize = 0;
        var failed_decode: usize = 0;

        var i: usize = 0;
        while (i < st.nsyms) : (i += 1) {
            const off = @as(usize, st.symoff) + i * 16;
            if (off + 16 > thin.len) break;
            const n_strx = std.mem.readInt(u32, thin[off..][0..4], .little);
            const n_type = thin[off + 4];
            const n_value = std.mem.readInt(u64, thin[off + 8..][0..8], .little);
            if ((n_type & 0x0e) != 0x0e) continue;
            if (n_strx >= thin[st.stroff..strtab_end].len) continue;
            const nz = thin[st.stroff..strtab_end][n_strx..];
            const e = std.mem.indexOfScalar(u8, nz, 0) orelse nz.len;
            const name = nz[0..e];
            total += 1;

            var prog = program_builder.build(ctx.alloc, &parsed, n_value, img.orig_base, image_mod.new_base, &.{}, allow_singleton, &bnd, meta, &.{}, img.mem) catch |err| {
                switch (err) {
                    error.CallTargetOutsideImage, error.BranchOutsideFunction => failed_outside += 1,
                    else => failed_decode += 1,
                }
                continue;
            };
            defer prog.deinit();
            ok += 1;
            var all_shimmed = true;
            for (prog.externals) |ext| {
                if (!ext.isIdentityShader()) all_shimmed = false;
                if (a64.isTypeLookupName(ext.name)) needs_type += 1;
            }
            if (all_shimmed) runnable += 1;
            for (prog.externals) |ext| {
                const gop = symcount.getOrPut(ext.name) catch continue;
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
                const dep = swiftdep.classify(ext.name);
                if (dep.module.len > 0) {
                    const mg = modcount.getOrPut(dep.module) catch continue;
                    if (!mg.found_existing) mg.value_ptr.* = 0;
                    mg.value_ptr.* += 1;
                }
            }
            const s2 = program_builder.stats(&prog);
            var slot: usize = nbest;
            if (nbest < best.len) nbest += 1 else {
                slot = 0;
                for (best[0..nbest], 0..) |b, bi| {
                    if (b.insns < best[slot].insns) slot = bi;
                }
                if (best[slot].insns >= s2.instructions) continue;
            }
            best[slot] = .{ .name = name, .fns = s2.functions, .insns = s2.instructions };
        }

        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "symbols={d} closures_ok={d} runnable={d} type_lookups={d} needs_external={d} undecodable={d} type_rewrites={d} indirect_rewrites={d}\n", .{
            total, ok, runnable, needs_type, failed_outside, failed_decode, program_builder.type_rewrites, program_builder.indirect_rewrites,
        }));
        // top symbols by number of closures that need them
        const Entry = struct { name: []const u8, n: usize };
        var list = std.ArrayList(Entry).empty;
        var it = symcount.iterator();
        while (it.next()) |kv| try list.append(ctx.alloc, .{ .name = kv.key_ptr.*, .n = kv.value_ptr.* });
        std.mem.sort(Entry, list.items, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                if (x.n != y.n) return x.n > y.n;
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        try ctx.stdout.writeStreamingAll(io, "foreign modules by closures needing them:\n");
        {
            const MEntry = struct { name: []const u8, n: usize };
            var mlist = std.ArrayList(MEntry).empty;
            var mit = modcount.iterator();
            while (mit.next()) |kv| try mlist.append(ctx.alloc, .{ .name = kv.key_ptr.*, .n = kv.value_ptr.* });
            std.mem.sort(MEntry, mlist.items, {}, struct {
                fn lt(_: void, x: MEntry, y: MEntry) bool {
                    if (x.n != y.n) return x.n > y.n;
                    return std.mem.lessThan(u8, x.name, y.name);
                }
            }.lt);
            for (mlist.items[0..@min(mlist.items.len, 10)]) |e| {
                try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  {d:>4} closures  {s}\n", .{ e.n, e.name }));
            }
        }
        try ctx.stdout.writeStreamingAll(io, "top symbols:\n");
        for (list.items[0..@min(list.items.len, 12)]) |e| {
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  {d:>4} closures  {s}\n", .{ e.n, e.name }));
        }
        try ctx.stdout.writeStreamingAll(io, "largest closures:\n");
        for (best[0..nbest]) |x| {
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  fns={d:>3} insns={d:>5}  {s}\n", .{ x.fns, x.insns, x.name }));
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "image")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const thin = try loadThinFromAny(ctx, args[2]);
        var parsed = try parser.parseInspect(arena, thin);
        defer parsed.deinit();
        const img = try image_mod.load(arena, &parsed, !hasFlag(args, "--no-relocate"));
        var b: [512]u8 = undefined;
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "orig_base=0x{x} new_base=0x{x} fixups={d} fmt={d} pages={d} stack_top=0x{x}\n", .{
            img.orig_base, image_mod.new_base, img.fixups(), img.ptr_format, img.pages(), img.stack_top,
        }));
        for (img.segments) |sg| {
            var c: [512]u8 = undefined;
            try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&c, "  {s:14} 0x{x:0>12} -> 0x{x:0>8}  vmsize=0x{x} filesize=0x{x}\n", .{
                sg.name, sg.orig_addr, sg.new_addr, sg.vmsize, sg.filesize,
            }));
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "translate")) {
        const pair = try requirePathAndSym(ctx, args);
        const out_dir = flagValue(args, "--out") orelse "dist";
        var lp = try loadProgram(ctx, pair.path, pair.sym, args);
        defer lp.program.deinit();

        const mod = try wasm.emitModule(arena, &lp.program, &lp.image, 3, lp.meta_pairs);
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(mod.bytes, &sha, .{});

        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, out_dir);
        const wasm_path = try std.fmt.allocPrint(arena, "{s}/program.wasm", .{out_dir});
        try cwd.writeFile(io, .{ .sub_path = wasm_path, .data = mod.bytes });

        // op histogram
        var hist = std.StringHashMap(usize).init(arena);
        for (lp.program.insns) |insn| {
            const gop = try hist.getOrPut(insn.op.mnemonic());
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }

        var o = json.Out.init(arena);
        defer o.deinit();
        try o.raw("{\n");
        try o.kvStr("schema", "ip2pwa.translate.v0");
        try o.raw(",\n");
        try o.kvStr("symbol", pair.sym);
        try o.raw(",\n");
        try o.kvStr("section", lp.loc.section);
        try o.raw(",\n");
        try o.kvStr("vaddr", try std.fmt.allocPrint(arena, "{x}", .{lp.loc.vaddr}));
        try o.raw(",\n");
        try o.kvInt("instructions", lp.program.insns.len);
        try o.raw(",\n");
        try o.kvInt("functions", lp.program.funcs.len);
        try o.raw(",\n");
        try o.kvInt("blocks", program_builder.stats(&lp.program).blocks);
        try o.raw(",\n");
        try o.kvInt("wasm_bytes", mod.bytes.len);
        try o.raw(",\n");
        try o.kvStr("wasm_sha256", try std.fmt.allocPrint(arena, "{x}", .{sha}));
        try o.raw(",\n");
        try o.kvInt("image_orig_base", lp.image.orig_base);
        try o.raw(",\n");
        try o.kvInt("image_new_base", image_mod.new_base);
        try o.raw(",\n");
        try o.kvInt("fixups_applied", lp.image.fixups());
        try o.raw(",\n");
        try o.kvInt("chained_fixups", lp.image.chained_fixups);
        try o.raw(",\n");
        try o.kvInt("classic_rebases", lp.image.classic_rebases);
        try o.raw(",\n");
        try o.kvInt("bounds_zeroed", lp.image.bounds_zeroed);
        try o.raw(",\n");
        try o.kvInt("memory_pages", lp.image.pages());
        try o.raw(",\n");
        try o.kvInt("stack_top", lp.image.stack_top);
        try o.raw(",\n");
        try o.key("foreign_modules");
        try o.raw("[");
        {
            var seen = std.StringHashMap(void).init(arena);
            var firstm = true;
            for (lp.program.externals) |e| {
                const d = swiftdep.classify(e.name);
                if (d.module.len == 0) continue;
                if (seen.contains(d.module)) continue;
                try seen.put(d.module, {});
                if (!firstm) try o.raw(", ");
                firstm = false;
                try o.str(d.module);
            }
        }
        try o.raw("]");
        try o.raw(",\n");
        try o.key("foreign_types");
        try o.raw("[");
        {
            var firstt = true;
            for (lp.program.externals) |e| {
                const d = swiftdep.classify(e.name);
                if (d.kind != .type_accessor) continue;
                if (!firstt) try o.raw(", ");
                firstt = false;
                try o.raw("{\"module\": ");
                try o.str(d.module);
                try o.raw(", \"type\": ");
                try o.str(d.type_name);
                try o.raw(", \"symbol\": ");
                try o.str(e.name);
                try o.raw("}");
            }
        }
        try o.raw("]");
        try o.raw(",\n");
        try o.key("externals");
        try o.raw("[");
        for (lp.program.externals, 0..) |e, i| {
            if (i != 0) try o.raw(", ");
            try o.str(e.name);
        }
        try o.raw("]");
        try o.raw(",\n");
        try o.key("op_histogram");
        try o.raw("{");
        var first = true;
        var it = hist.iterator();
        while (it.next()) |kv| {
            if (!first) try o.raw(", ");
            first = false;
            try o.str(kv.key_ptr.*);
            try o.print(": {d}", .{kv.value_ptr.*});
        }
        try o.raw("}\n}\n");
        const meta_path = try std.fmt.allocPrint(arena, "{s}/translate.json", .{out_dir});
        try cwd.writeFile(io, .{ .sub_path = meta_path, .data = o.bytes() });

        var b: [512]u8 = undefined;
        const line = try std.fmt.bufPrint(&b, "translated sym={s} insns={d} blocks={d} wasm={d}B sha={x}\n", .{
            pair.sym, lp.program.insns.len, program_builder.stats(&lp.program).blocks, mod.bytes.len, sha,
        });
        try ctx.stdout.writeStreamingAll(io, line);
        return;
    }

    try ctx.stdout.writeStreamingAll(io, usage);
}

fn requirePathAndSym(ctx: Ctx, args: []const [:0]const u8) !struct { path: []const u8, sym: []const u8 } {
    if (args.len < 3) {
        try ctx.stdout.writeStreamingAll(ctx.io, usage);
        return error.MissingArgument;
    }
    const sym = flagValue(args, "--sym") orelse {
        try ctx.stdout.writeStreamingAll(ctx.io, "missing --sym\n");
        return error.MissingArgument;
    };
    return .{ .path = args[2], .sym = sym };
}

test {
    _ = @import("json.zig");
    _ = @import("zip.zig");
    _ = @import("macho/extras.zig");
    _ = @import("a64.zig");
    _ = @import("wasm.zig");
    _ = @import("extract.zig");
    _ = @import("typeref.zig");
    _ = @import("typeid.zig");
    _ = @import("contracts.zig");
    _ = @import("swiftdep.zig");
    _ = @import("swiftmeta.zig");
    _ = @import("isa_cases.zig");
}
