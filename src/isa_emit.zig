//! `zig build isa`: emite un módulo wasm por caso de `isa_cases.zig` y un
//! `cases.json` con los argumentos y el x0 esperado. `tools/run_isa.mjs` los
//! ejecuta y compara. Así el emisor se contrasta contra la misma referencia
//! ARMv8 escrita a mano que el intérprete, no sólo contra el intérprete.
const std = @import("std");
const isa = @import("isa_cases.zig");
const wasm = @import("wasm.zig");
const json = @import("json.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const out_dir = if (args.len > 1) args[1] else "zig-out/isa";
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, out_dir);

    var o = json.Out.init(a);
    try o.raw("[\n");
    for (isa.cases, 0..) |c, i| {
        if (i != 0) try o.raw(",\n");
        try o.raw("  {");
        try o.kvStr("name", c.name);
        try o.raw(", ");
        try o.kvStr("asm", c.asm_text);
        try o.raw(", ");
        try o.key("args");
        try o.print("[\"{d}\", \"{d}\", \"{d}\"]", .{ c.args[0], c.args[1], c.args[2] });
        try o.raw(", ");
        try o.kvStr("expect", try std.fmt.allocPrint(a, "{d}", .{c.expect}));
        try o.raw(", ");

        const err: ?anyerror = blk: {
            const mem = isa.makeMem(a) catch |e| break :blk e;
            const p = isa.buildProgram(a, c) catch |e| break :blk e;
            const lay = isa.layout(a, mem) catch |e| break :blk e;
            const m = wasm.emitModule(a, &p, &lay, 3, &.{}) catch |e| break :blk e;
            const name = try std.fmt.allocPrint(a, "{d}.wasm", .{i});
            const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ out_dir, name });
            try cwd.writeFile(io, .{ .sub_path = full, .data = m.bytes });
            try o.kvStr("file", name);
            break :blk null;
        };
        if (err) |e| {
            try o.kvNullableStr("file", null);
            try o.raw(", ");
            try o.kvStr("error", @errorName(e));
        }
        try o.raw("}");
    }
    try o.raw("\n]\n");
    const path = try std.fmt.allocPrint(a, "{s}/cases.json", .{out_dir});
    try cwd.writeFile(io, .{ .sub_path = path, .data = o.bytes() });
}
