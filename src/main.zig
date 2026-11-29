const std = @import("std");
const inspect = @import("inspect.zig");
const a64 = @import("a64.zig");
const wasm = @import("wasm.zig");
const extract = @import("extract.zig");
const image_mod = @import("image.zig");
const parser = @import("macho/parser.zig");
const json = @import("json.zig");

const usage =
    \\ip2pwa — binary-to-web runtime compatibility
    \\
    \\  ip2pwa inspect <app.ipa|App.app> [--out <dir>]
    \\  ip2pwa decode  <macho> --sym <name>
    \\  ip2pwa interp  <macho> --sym <name> --args a,b,c
    \\  ip2pwa translate <macho> --sym <name> --args a,b,c [--out <dir>]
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

fn hasFlag(args: []const [:0]const u8, name: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

fn loadProgram(ctx: Ctx, macho_path: []const u8, sym: []const u8, args: []const [:0]const u8) !struct { program: a64.Program, loc: extract.Location, image: image_mod.Layout } {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(ctx.io, macho_path, ctx.alloc, .limited(512 * 1024 * 1024));
    const thin = parser.extractThinSlice(bytes) catch return error.NotAMachO;
    var parsed = try parser.parseInspect(ctx.alloc, thin);
    defer parsed.deinit();

    const loc = try extract.findFunction(ctx.alloc, &parsed, sym);
    // Relocate first: `adrp` is PC-relative, so the code must be decoded at its
    // new address for globals to resolve inside wasm memory.
    const img = try image_mod.load(ctx.alloc, &parsed, !hasFlag(args, "--no-relocate"));
    const new_addr = image_mod.new_base + (loc.vaddr - img.orig_base);
    const program = try a64.decodeFunction(ctx.alloc, loc.code, new_addr);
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
        var lp = try loadProgram(ctx, pair.path, pair.sym, args);
        defer lp.program.deinit();
        const m = try a64.run(&lp.program, lp.image.mem, vals, lp.image.stack_top, 10_000_000);
        var b: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&b, "interp result={d} steps={d}\n", .{ @as(i64, @bitCast(m.x[0])), m.steps });
        try ctx.stdout.writeStreamingAll(io, line);
        return;
    }

    if (std.mem.eql(u8, cmd, "image")) {
        if (args.len < 3) {
            try ctx.stdout.writeStreamingAll(io, usage);
            return;
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(512 * 1024 * 1024));
        const thin = parser.extractThinSlice(bytes) catch return error.NotAMachO;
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
        try o.kvInt("blocks", lp.program.block_starts.len);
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
        try o.kvInt("memory_pages", lp.image.pages());
        try o.raw(",\n");
        try o.kvInt("stack_top", lp.image.stack_top);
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
            pair.sym, lp.program.insns.len, lp.program.block_starts.len, mod.bytes.len, sha,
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
