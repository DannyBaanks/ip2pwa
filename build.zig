const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "ip2pwa",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run ip2pwa");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_run = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&test_run.step);

    // ISA: el emisor wasm contra la referencia ARMv8 de src/isa_cases.zig.
    const isa_exe = b.addExecutable(.{
        .name = "ip2pwa-isa",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/isa_emit.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const isa_dir = b.pathJoin(&.{ b.install_path, "isa" });
    const isa_emit = b.addRunArtifact(isa_exe);
    isa_emit.addArg(isa_dir);
    const isa_node = b.addSystemCommand(&.{ "node", "tools/run_isa.mjs", isa_dir });
    isa_node.step.dependOn(&isa_emit.step);
    isa_node.has_side_effects = true;
    const isa_step = b.step("isa", "Translate every ISA case to wasm and check it in node");
    isa_step.dependOn(&isa_node.step);
}
