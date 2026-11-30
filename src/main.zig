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

fn loadProgram(ctx: Ctx, macho_path: []const u8, sym: []const u8, args: []const [:0]const u8) !struct { program: a64.Program, loc: extract.Location, image: image_mod.Layout } {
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
    const program = try program_builder.build(ctx.alloc, &parsed, loc.vaddr, img.orig_base, image_mod.new_base, roots, &bnd, meta, sites, img.mem);
    return .{ .program = program, .loc = loc, .image = img };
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
        var lp = try loadProgram(ctx, pair.path, pair.sym, args);
        defer lp.program.deinit();
        const m = try a64.run(&lp.program, lp.image.mem, vals, lp.image.stack_top, 10_000_000);
        var b: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&b, "interp result={d} steps={d}\n", .{ @as(i64, @bitCast(m.x[0])), m.steps });
        try ctx.stdout.writeStreamingAll(io, line);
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

        const verdict: []const u8 = if (others.items.len > 0 or foreign_types.count() > 0)
            "NOT_RUNNABLE: faltan dependencias"
        else
            "RUNNABLE con los shims identidad";
        try ctx.stdout.writeStreamingAll(io, try std.fmt.bufPrint(&b, "  identidad(shims)={d}\n  => {s}\n", .{ identity, verdict }));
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

            var prog = program_builder.build(ctx.alloc, &parsed, n_value, img.orig_base, image_mod.new_base, &.{}, &bnd, meta, &.{}, img.mem) catch |err| {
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

        const mod = try wasm.emitModule(arena, &lp.program, &lp.image, 3);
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
}
