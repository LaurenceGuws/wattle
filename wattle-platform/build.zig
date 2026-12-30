const std = @import("std");

/// Export Platform mechanisms; integrated Window proofs belong to Zoo.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize: std.builtin.OptimizeMode = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode (default: ReleaseSafe)") orelse switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
    if (target.result.os.tag != .linux) {
        std.log.err("Wattle Platform currently requires Linux", .{});
        std.process.exit(1);
    }
    const module = b.addModule("wattle_platform", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const tests = b.addTest(.{ .root_module = module, .use_llvm = false, .use_lld = false });
    const test_step = b.step("test", "Run bounded transfer ownership and real pipe proofs");
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    test_step.dependOn(&run.step);
    const audit = b.step("audit", "Audit owned Platform source");
    const command = b.addSystemCommand(&.{ "zig-audit", "check" });
    command.setCwd(b.path("."));
    command.has_side_effects = true;
    audit.dependOn(&command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") }, .check = true });
    const check = b.step("check", "Check Platform source and execute proofs");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
}
