const std = @import("std");
/// Renderer-owned diagnostic build composition.
pub const benchmark = @import("bench/build_steps.zig");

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
    // Standalone source archives carry utils/; a full distribution uses
    // the one sibling source directory. No runtime module imports it.
    const utils_dir = if (b.root.access(b.graph.io, "utils/harness.zig", .{})) |_| b.path("utils") else |err| switch (err) {
        error.FileNotFound => b.path("../utils"),
        else => std.debug.panic("utility source admission: {t}", .{err}),
    };
    benchmark.addSteps(b, target, optimize, b.path("bench"), utils_dir, null);
    const tests = b.addTest(.{ .root_module = module, .use_llvm = true, .use_lld = false });
    const test_step = b.step("test", "Execute native physical-pixel proofs");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    if (b.option(bool, "vulkan-tests", "Qualify the offscreen Vulkan foundation on an actual GPU") orelse false) {
        const headers = b.dependency("vulkan_headers", .{});
        const abi = b.addTranslateC(.{ .root_source_file = headers.path("include/vulkan/vulkan.h"), .target = target, .optimize = optimize });
        abi.addSystemIncludePath(headers.path("include"));
        const proof = b.createModule(.{
            .root_source_file = b.path("src/vulkan_tests.zig"),
            .target = target,
            .optimize = optimize,
        });
        proof.addImport("wattle_render", module);
        proof.addImport("vulkan_abi", abi.createModule());
        proof.linkSystemLibrary("vulkan", .{});
        const gpu_tests = b.addTest(.{ .root_module = proof, .use_llvm = true, .use_lld = false });
        const gpu_run = b.addRunArtifact(gpu_tests);
        gpu_run.has_side_effects = true;
        test_step.dependOn(&gpu_run.step);
    }

    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    const audit = b.step("audit", "Audit owned render source");
    audit.dependOn(&audit_command.step);

    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("bench") }, .check = true });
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
