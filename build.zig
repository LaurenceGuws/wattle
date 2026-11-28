const std = @import("std");
const ui_build = @import("wattle_ui");

/// Export the native UI/render modules and preserved SDL migration reference.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const backends = b.option(ui_build.BackendSet, "backends", "Included renderer backends (default: all qualified, currently cpu)") orelse .all;
    const ui = b.dependency("wattle_ui", .{ .target = target, .optimize = optimize, .backends = backends });
    for ([_][]const u8{ "wattle_ui", "wattle_render", "wattle_icons" }) |name| {
        std.debug.assert(!b.modules.contains(name));
        // zig-audit: acknowledge panic
        // reason: Build configuration cannot recover from allocation failure.
        b.modules.put(b.allocator, name, ui.module(name)) catch @panic("OOM");
    }
    const image = b.dependency("wattle_image", .{ .target = target, .optimize = optimize });
    std.debug.assert(!b.modules.contains("wattle_image"));
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    b.modules.put(b.allocator, "wattle_image", image.module("wattle_image")) catch @panic("OOM");
    const legacy_reference = b.option(bool, "legacy-reference", "Include the preserved SDL reference module and comparison tests (default: true)") orelse true;
    const test_step = b.step("test", "Run selected UI, renderer and image tests");
    const audit = b.step("audit", "Audit owned Zig source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("legacy/sdl-ui"), b.path("bench"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    const check = b.step("check", "Check formatting, audit, and test");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    // Child-owned gates retain the exact module and proof identities.
    test_step.dependOn(&ui.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&ui.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&ui.builder.top_level_steps.get("check").?.step);
    test_step.dependOn(&image.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&image.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&image.builder.top_level_steps.get("check").?.step);
    b.default_step = test_step;
    if (!legacy_reference) return;
    // Only the reference graph can request the vendored SDL dependency.
    const sdl = b.dependencyLazy("sdl", .{
        .target = target,
        .optimize = optimize,
        .preferred_linkage = .static,
        // Wattle only needs SDL surfaces, image decoding and the software
        // rasterizer. No video subsystem or accelerated renderer is available.
        .build_config_h_overrides = @as([]const []const u8, &.{
            "-DSDL_VIDEO_DISABLED=1",
            "-DSDL_GPU_DISABLED=1",
            "-USDL_VIDEO_DRIVER_DUMMY",
            "-USDL_VIDEO_DRIVER_OFFSCREEN",
            "-USDL_VIDEO_DRIVER_WAYLAND",
            "-USDL_VIDEO_DRIVER_X11",
            "-USDL_VIDEO_DRIVER_KMSDRM",
            "-USDL_VIDEO_RENDER_GPU",
            "-USDL_VIDEO_RENDER_VULKAN",
            "-USDL_VIDEO_RENDER_OGL",
            "-USDL_VIDEO_RENDER_OGL_ES2",
            "-USDL_VIDEO_OPENGL",
            "-USDL_VIDEO_OPENGL_ES",
            "-USDL_VIDEO_OPENGL_ES2",
            "-USDL_VIDEO_OPENGL_GLX",
            "-USDL_VIDEO_OPENGL_EGL",
            "-USDL_VIDEO_VULKAN",
        }),
    }) catch return;
    const headers = b.addWriteFiles();
    const sdl_header = headers.add(
        "wattle-sdl.h",
        "#include <SDL3/SDL.h>\n",
    );
    const sdl_translate = b.addTranslateC(.{
        .root_source_file = sdl_header,
        .target = target,
        .optimize = optimize,
    });
    sdl_translate.addIncludePath(sdl.path("include"));
    const sdl_c = sdl_translate.createModule();

    const module = b.addModule("wattle", .{
        .root_source_file = b.path("legacy/sdl-ui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addAnonymousImport("NotoSans-Regular.ttf", .{
        .root_source_file = ui.namedLazyPath("default_font"),
    });
    module.addImport("sdl_c", sdl_c);
    module.addImport("howl_text", ui.module("howl_text"));
    module.linkLibrary(sdl.artifact("SDL3"));

    const tests = b.addTest(.{ .root_module = module, .use_llvm = true, .use_lld = false });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const comparison = b.createModule(.{ .root_source_file = b.path("bench/ui_reference_tests.zig"), .target = target, .optimize = optimize });
    comparison.addImport("wattle", module);
    comparison.addImport("wattle_ui", ui.module("wattle_ui"));
    comparison.addImport("wattle_render", ui.module("wattle_render"));
    const reference_tests = b.addTest(.{ .root_module = comparison, .use_llvm = true, .use_lld = false });
    test_step.dependOn(&b.addRunArtifact(reference_tests).step);
    // Host-side /proc measurement is deliberately opt-in, not a test gate.
    if (target.result.os.tag == .linux and b.graph.host.result.os.tag == .linux and
        target.result.cpu.arch == b.graph.host.result.cpu.arch)
    {
        addBenchmarks(b, target, optimize, ui.module("wattle_render"), ui.module("wattle_ui"), module, sdl.artifact("SDL3"));
    }
}

fn addBenchmarks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    native_module: *std.Build.Module,
    ui_module: *std.Build.Module,
    legacy_module: *std.Build.Module,
    sdl_archive: *std.Build.Step.Compile,
) void {
    const workloads = b.option(enum { all, synthetic, core, fractional, wallpaper, ui }, "bench-workloads", "Benchmark workload subset (default: synthetic)") orelse .synthetic;
    const compile = b.step("bench-build", "Compile both LLVM benchmark executables");
    const runner = b.addSystemCommand(&.{ "python3", "-B" });
    runner.addFileArg(b.path("bench/measure.py"));
    runner.setCwd(b.path("."));
    runner.has_side_effects = true;
    for ([_]bool{ true, false }) |native| {
        const options = b.addOptions();
        options.addOption(bool, "native", native);
        const root = b.createModule(.{
            .root_source_file = b.path(if (workloads == .ui) "bench/ui.zig" else "bench/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = true,
        });
        root.addOptions("bench_options", options);
        if (native) {
            root.addImport("wattle_render", native_module);
            if (workloads == .ui) root.addImport("wattle_ui", ui_module);
        } else {
            root.addImport("wattle", legacy_module);
        }
        const exe = b.addExecutable(.{
            .name = if (native) "native-bench" else "sdl-bench",
            .root_module = root,
            .use_llvm = true,
            .use_lld = false,
        });
        compile.dependOn(&exe.step);
        runner.addArtifactArg2(exe, .{});
    }
    runner.addArg("--sdl-archive");
    runner.addArtifactArg2(sdl_archive, .{});
    runner.addArgs(&.{ "--zig", b.graph.zig_exe, "--optimize", @tagName(optimize) });
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    const triple = target.query.zigTriple(b.allocator) catch @panic("OOM");
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    const cpu_query = target.query.serializeCpuAlloc(b.allocator) catch @panic("OOM");
    runner.addArgs(&.{ "--target", triple, "--cpu-query", cpu_query, "--cpu-model", target.result.cpu.model.name });
    if (b.option([]const u8, "bench-out", "Fresh evidence directory (default: unique zig-out/bench run)")) |out| {
        runner.addArgs(&.{ "--out", out });
    }

    runner.addArgs(&.{ "--workloads", @tagName(workloads) });
    const repeats = b.option(u32, "bench-repeats", "Timing repetitions per workload/backend (1..20, default 5)") orelse 5;
    runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{repeats}) });
    if (b.option(u32, "bench-cpu", "Logical CPU for benchmark processes")) |cpu| {
        runner.addArgs(&.{ "--cpu", b.fmt("{d}", .{cpu}) });
    }
    if (b.option(u32, "bench-controller-cpu", "Logical CPU for the measurement controller")) |cpu| {
        runner.addArgs(&.{ "--controller-cpu", b.fmt("{d}", .{cpu}) });
    }
    if (b.option([]const u8, "bench-baseline", "Frozen native benchmark executable for exact-pixel A/B")) |baseline| {
        runner.addArgs(&.{ "--baseline-native", baseline });
    }
    const bench = b.step("bench", "Measure CPU, full RAM accounting and pixels against pinned SDL");
    bench.dependOn(compile);
    bench.dependOn(&runner.step);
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
