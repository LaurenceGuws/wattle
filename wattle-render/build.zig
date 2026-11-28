const std = @import("std");

/// Compile-time subset of qualified rendering implementations.
pub const BackendSet = enum { all, cpu };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    // zig-audit: acknowledge discard
    // reason: Both admitted selections currently resolve to the same sole CPU graph; invalid choices fail build configuration.
    _ = b.option(BackendSet, "backends", "Included renderer backends (default: all qualified, currently cpu)");
    const module = b.addModule("wattle_render", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = module, .use_llvm = false, .use_lld = false });
    const test_step = b.step("test", "Execute native physical-pixel proofs");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    const audit = b.step("audit", "Audit owned render source");
    audit.dependOn(&audit_command.step);

    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") }, .check = true });
    const check = b.step("check", "Check render source and execute proofs");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
}

fn optimizeOption(b: *std.Build) std.builtin.OptimizeMode {
    if (b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size (default: ReleaseSafe)",
    )) |mode| return mode;

    return switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
}
