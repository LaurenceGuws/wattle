const std = @import("std");
const render_build = @import("wattle_render");

/// The exact renderer build-selection vocabulary, not a second selector.
pub const BackendSet = render_build.BackendSet;

/// Export native UI, the exact renderer module and the pinned text engine.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const selection = render_build.Selection.read(b, "backends");
    selection.validate(target, true);
    const bench_options = render_build.benchmark.Options.read(b);
    const render = b.dependency("wattle_render", .{ .target = target, .optimize = optimize, .backends = selection.backends, .@"vulkan-tests" = selection.vulkan_tests, .@"vulkan-wsi" = selection.wsi, .@"vulkan-dmabuf" = selection.dmabuf, .@"drawing-bench-workloads" = bench_options.workloads, .@"drawing-bench-out" = bench_options.out, .@"drawing-bench-repeats" = bench_options.repeats, .@"drawing-bench-cpu" = bench_options.cpu, .@"drawing-bench-controller-cpu" = bench_options.controller_cpu, .@"drawing-bench-baseline" = bench_options.baseline, .@"drawing-bench-reference" = bench_options.reference, .@"drawing-bench-cwd" = bench_options.cwd });
    for ([_][]const u8{ "drawing-bench-build", "drawing-bench" }) |name| {
        if (render.builder.top_level_steps.get(name)) |step|
            b.step(name, step.description).dependOn(&step.step);
    }
    if (selection.gpu()) {
        b.step("vulkan-bench-build", "Build renderer sampling benchmarks").dependOn(&render.builder.top_level_steps.get("vulkan-bench-build").?.step);
        b.step("vulkan-bench", "Measure matched CPU and Vulkan sampling").dependOn(&render.builder.top_level_steps.get("vulkan-bench").?.step);
    }
    const text = b.dependency("howl_text", .{ .target = target, .optimize = optimize });
    const font = b.path("assets/fonts/NotoSans-Regular.ttf");

    const module = b.addModule("wattle_ui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("wattle_render", render.module("wattle_render"));
    module.addImport("howl_text", text.module("howl_text"));
    module.addAnonymousImport("NotoSans-Regular.ttf", .{ .root_source_file = font });
    forward(b, "wattle_render", render.module("wattle_render"));
    if (selection.gpu()) forward(b, "wattle_render_vulkan_frame", render.module("wattle_render_vulkan_frame"));

    const icons = b.addModule("wattle_icons", .{
        .root_source_file = b.path("src/icons.zig"),
        .target = target,
        .optimize = optimize,
    });
    icons.addImport("wattle_render", render.module("wattle_render"));
    for ([_][]const u8{
        "lucide_search.bin",        "lucide_x.bin",                "lucide_plus.bin",
        "lucide_chevron_right.bin", "lucide_chevron_up.bin",       "lucide_chevron_down.bin",
        "lucide_ellipsis.bin",      "lucide_minus.bin",            "lucide_pencil.bin",
        "devicon_git_original.bin", "devicon_neovim_original.bin",
    }) |name| {
        icons.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("assets/icons/raster/{s}", .{name})) });
    }
    const icon_tests = b.addTest(.{ .root_module = icons, .use_llvm = true, .use_lld = false });
    const tests = b.addTest(.{ .root_module = module, .use_llvm = true, .use_lld = false });
    const test_step = b.step("test", "Run native UI and renderer proofs");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(icon_tests).step);
    test_step.dependOn(&render.builder.top_level_steps.get("test").?.step);

    const audit = b.step("audit", "Audit native UI and renderer owned source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    audit.dependOn(&render.builder.top_level_steps.get("audit").?.step);

    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") }, .check = true });
    const check = b.step("check", "Check native UI and renderer");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    check.dependOn(&render.builder.top_level_steps.get("check").?.step);
    b.default_step = check;
}

fn forward(b: *std.Build, name: []const u8, module: *std.Build.Module) void {
    std.debug.assert(!b.modules.contains(name));
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    b.modules.put(b.allocator, name, module) catch @panic("OOM");
}

fn optimizeOption(b: *std.Build) std.builtin.OptimizeMode {
    if (b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode (default: ReleaseSafe)")) |mode| return mode;
    return switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
}
