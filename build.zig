const std = @import("std");
const render_build = @import("wattle_render");
const window_build = @import("wattle_window");
const drawing_bench = render_build.benchmark;
const zoo = @import("zoo/build_steps.zig");

/// Select independent child roots; UI includes the exact renderer it uses.
const Package = enum { render, image, ui, window };

/// Forward selected child modules and their exact owned qualification graphs.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const selected: std.EnumSet(Package) = if (b.option([]const Package, "packages", "Selected packages (repeat -Dpackages=NAME; default all)")) |requested|
        .initMany(requested)
    else
        .full;
    const renderer_backends = b.option(render_build.BackendSet, "renderer-backends", "Included renderer backends") orelse .all;
    const vulkan_tests = b.option(bool, "vulkan-tests", "Run actual offscreen Vulkan renderer tests") orelse false;
    const compute_tests = b.option(bool, "vulkan-compute-tests", "Also qualify the private compute executor") orelse false;
    const wsi_enabled = b.option(bool, "vulkan-wsi", "Include the private Wayland WSI qualification lane") orelse false;
    const dmabuf_enabled = b.option(bool, "vulkan-dmabuf", "Include private explicit DMA-BUF image export") orelse false;
    const window_backends = b.option(window_build.BackendSet, "window-backends", "Included Wayland transports") orelse .all;
    const window_input = b.option(bool, "window-input", "Include window input/XKB modules and tests") orelse true;

    const test_step = b.step("test", "Run selected child tests");
    const audit = b.step("audit", "Audit root and selected child source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("utils"), b.path("zoo"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    const check = b.step("check", "Check root and selected child qualification");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
    if (dmabuf_enabled and !vulkan_tests) test_step.dependOn(&b.addFail("DMA-BUF requires -Dvulkan-tests=true").step);
    if (wsi_enabled and !vulkan_tests) test_step.dependOn(&b.addFail("WSI requires -Dvulkan-tests=true").step);
    if (compute_tests and !vulkan_tests) {
        test_step.dependOn(&b.addFail("Compute tests require -Dvulkan-tests=true").step);
    }
    if (vulkan_tests and !selected.contains(.render) and !selected.contains(.ui)) {
        const failure = b.addFail("Vulkan tests require the render or ui package selection");
        test_step.dependOn(&failure.step);
    }

    if (selected.contains(.ui)) {
        const ui = b.dependency("wattle_ui", .{ .target = target, .optimize = optimize, .backends = renderer_backends, .@"vulkan-tests" = vulkan_tests, .@"vulkan-compute-tests" = compute_tests, .@"vulkan-wsi" = wsi_enabled, .@"vulkan-dmabuf" = dmabuf_enabled });
        compose(b, ui, test_step, audit, check);
    } else if (selected.contains(.render)) {
        const render = b.dependency("wattle_render", .{ .target = target, .optimize = optimize, .backends = renderer_backends, .@"vulkan-tests" = vulkan_tests, .@"vulkan-compute-tests" = compute_tests, .@"vulkan-wsi" = wsi_enabled, .@"vulkan-dmabuf" = dmabuf_enabled });
        compose(b, render, test_step, audit, check);
    }
    if (selected.contains(.image)) {
        const image = b.dependency("wattle_image", .{ .target = target, .optimize = optimize });
        compose(b, image, test_step, audit, check);
    }
    if (selected.contains(.window)) {
        const window = b.dependency("wattle_window", .{ .target = target, .optimize = optimize, .backends = window_backends, .input = window_input, .dmabuf = dmabuf_enabled });
        compose(b, window, test_step, audit, check);
        b.step("window-sim-build", "Build selected window simulator").dependOn(&window.builder.top_level_steps.get("sim-build").?.step);
        b.step("window-bench-build", "Build selected window benchmark").dependOn(&window.builder.top_level_steps.get("bench-build").?.step);
    }
    drawing_bench.addSteps(b, target, optimize, b.path("wattle-render/bench"), b.path("utils"), b.path("zoo/ui_benchmark.zig"));
    zoo.addSteps(b, target, optimize, test_step, compute_tests, wsi_enabled, dmabuf_enabled);
    if (target.result.os.tag == .linux) {
        const utility_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("utils/harness.zig"),
            .target = target,
            .optimize = optimize,
        }), .use_llvm = true, .use_lld = false });
        test_step.dependOn(&b.addRunArtifact(utility_tests).step);
    }
}

fn compose(b: *std.Build, child: *std.Build.Dependency, test_step: *std.Build.Step, audit: *std.Build.Step, check: *std.Build.Step) void {
    // Child exports own module identity. A collision is a graph defect,
    // not permission to replace a module with an equivalent second copy.
    var modules = child.builder.modules.iterator();
    while (modules.next()) |entry| {
        std.debug.assert(!b.modules.contains(entry.key_ptr.*));
        // zig-audit: acknowledge panic
        // reason: Build configuration cannot recover from allocation failure.
        b.modules.put(b.allocator, entry.key_ptr.*, entry.value_ptr.*) catch @panic("OOM");
    }
    if (child.builder.top_level_steps.get("vulkan-bench-build")) |bench| {
        b.step("vulkan-bench-build", "Build matched CPU and Vulkan sampling benchmarks").dependOn(&bench.step);
        b.step("vulkan-bench", "Measure matched CPU and Vulkan sampling").dependOn(&child.builder.top_level_steps.get("vulkan-bench").?.step);
    }
    test_step.dependOn(&child.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&child.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&child.builder.top_level_steps.get("check").?.step);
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
