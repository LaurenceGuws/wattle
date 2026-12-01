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

    const vulkan_tests = b.option(bool, "vulkan-tests", "Qualify the offscreen Vulkan foundation on an actual GPU") orelse false;
    const compute_tests = b.option(bool, "vulkan-compute-tests", "Also qualify the private compute executor") orelse false;
    const wsi_enabled = b.option(bool, "vulkan-wsi", "Include private Wayland WSI presentation") orelse false;
    const dmabuf_enabled = b.option(bool, "vulkan-dmabuf", "Include private explicit DMA-BUF image export") orelse false;
    if (dmabuf_enabled and (!vulkan_tests or target.result.os.tag != .linux)) test_step.dependOn(&b.addFail("DMA-BUF requires Linux Vulkan").step);
    if (wsi_enabled and (!vulkan_tests or target.result.os.tag != .linux)) test_step.dependOn(&b.addFail("WSI requires Linux and -Dvulkan-tests=true").step);
    if (compute_tests and !vulkan_tests) {
        test_step.dependOn(&b.addFail("Compute tests require -Dvulkan-tests=true").step);
    }
    if (vulkan_tests) {
        const headers = b.dependency("vulkan_headers", .{});
        const abi = b.addTranslateC(.{ .root_source_file = headers.path("include/vulkan/vulkan.h"), .target = target, .optimize = optimize });
        abi.addSystemIncludePath(headers.path("include"));
        if (wsi_enabled) abi.defineCMacro("VK_USE_PLATFORM_WAYLAND_KHR", "1");
        const gpu = b.createModule(.{
            .root_source_file = b.path("src/vulkan.zig"),
            .target = target,
            .optimize = optimize,
        });
        const executor_selection = b.addOptions();
        executor_selection.addOption(bool, "compute_enabled", compute_tests);
        executor_selection.addOption(bool, "wsi_enabled", wsi_enabled);
        executor_selection.addOption(bool, "dmabuf_enabled", dmabuf_enabled);
        const executor_module = executor_selection.createModule();
        gpu.addImport("executor_selection", executor_module);
        gpu.addImport("wattle_render", module);
        gpu.addImport("vulkan_abi", abi.createModule());
        gpu.linkSystemLibrary("vulkan", .{});
        const bench = b.step("vulkan-bench-build", "Build matched CPU and Vulkan sampling benchmarks");
        for ([_][]const u8{ "sampled.vert", "opaque.frag", "composite.frag", "mapped-opaque.frag", "mapped-composite.frag" }) |name| {
            const compile = b.addSystemCommand(&.{ "glslangValidator", "-V", "--target-env", "vulkan1.1" });
            const composite = std.mem.endsWith(u8, name, "composite.frag");
            if (std.mem.startsWith(u8, name, "mapped-")) compile.addArg("-DWATTLE_MAPPED=1");
            if (composite) compile.addArg("-DWATTLE_COMPOSITE=1");
            compile.addFileArg(b.path(b.fmt("src/shaders/{s}", .{if (std.mem.eql(u8, name, "sampled.vert")) name else "sampled.frag"})));
            compile.addArg("-o");
            const spv = compile.addOutputFileArg(b.fmt("{s}.spv", .{name}));
            const validate = b.addSystemCommand(&.{ "spirv-val", "--target-env", "vulkan1.1" });
            validate.addFileArg(spv);
            gpu.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = spv });
            test_step.dependOn(&validate.step);
            bench.dependOn(&validate.step);
        }
        const tile_compile = b.addSystemCommand(&.{ "glslangValidator", "-V", "--target-env", "vulkan1.2" });
        tile_compile.addFileArg(b.path("src/shaders/tile.comp"));
        tile_compile.addArg("-o");
        const tile_spv = tile_compile.addOutputFileArg("tile.comp.spv");
        const tile_validate = b.addSystemCommand(&.{ "spirv-val", "--target-env", "vulkan1.2" });
        tile_validate.addFileArg(tile_spv);
        gpu.addAnonymousImport("tile.comp.spv", .{ .root_source_file = tile_spv });
        test_step.dependOn(&tile_validate.step);
        bench.dependOn(&tile_validate.step);
        const span_tests = b.addTest(.{ .name = "vulkan-texture-span-tests", .root_module = gpu, .use_llvm = true, .use_lld = false });
        test_step.dependOn(&b.addRunArtifact(span_tests).step);
        const frame = b.addModule("wattle_render_vulkan_frame", .{
            .root_source_file = b.path("src/vulkan_frame.zig"),
            .target = target,
            .optimize = optimize,
        });
        frame.addImport("executor_selection", executor_module);
        frame.addImport("wattle_render", module);
        frame.addImport("vulkan", gpu);
        const frame_tests = b.addTest(.{ .name = "vulkan-frame-tests", .root_module = frame, .use_llvm = true, .use_lld = false });
        const frame_run = b.addRunArtifact(frame_tests);
        frame_run.has_side_effects = true;
        test_step.dependOn(&frame_run.step);
        const run_bench = b.step("vulkan-bench", "Measure matched opaque and alpha-aware sampling and uploads");
        const runner = benchmark.measurementCommand(b, target, optimize, b.path("bench"));
        runner.addArgs(&.{ "--workloads", "sampled", "--repeats", "3", "--require-reference-match" });
        run_bench.dependOn(bench);
        run_bench.dependOn(&runner.step);
        for ([_]bool{ false, true }) |use_gpu| {
            const root = b.createModule(.{
                .root_source_file = b.path("bench/sampled.zig"),
                .target = target,
                .optimize = optimize,
            });
            const selection = b.addOptions();
            selection.addOption(bool, "gpu", use_gpu);
            root.addOptions("selection", selection);
            root.addImport("wattle_render", module);
            root.addImport("harness", b.createModule(.{ .root_source_file = utils_dir.path(b, "harness.zig"), .target = target, .optimize = optimize }));
            if (use_gpu) root.addImport("vulkan", gpu);
            const executable = b.addExecutable(.{
                .name = if (use_gpu) "wattle-sampled-vulkan" else "wattle-sampled-cpu",
                .root_module = root,
                .use_llvm = true,
                .use_lld = false,
            });
            bench.dependOn(&b.addInstallArtifact(executable, .{}).step);
            if (use_gpu) runner.addArg("--reference");
            runner.addArtifactArg2(executable, .{});
        }
        // Independent hardware suites have distinct process lifetimes.
        // Repeated instance creation in one NVIDIA process has a finite
        // observed limit; keep that evidence separate from shader proofs.
        for ([_]bool{ false, true }) |compute| {
            if (compute and !compute_tests) continue;
            const proof_selection = b.addOptions();
            proof_selection.addOption(bool, "compute", compute);
            const names: []const []const u8 = if (compute)
                &.{ "vulkan_tests", "vulkan_fractional_tests", "vulkan_upload_tests", "vulkan_compute_tests" }
            else
                &.{ "vulkan_tests", "vulkan_fractional_tests", "vulkan_upload_tests" };
            for (names) |name| {
                const proof = b.createModule(.{
                    .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
                    .target = target,
                    .optimize = optimize,
                });
                proof.addImport("wattle_render", module);
                proof.addImport("vulkan", gpu);
                proof.addOptions("proof_selection", proof_selection);
                const gpu_tests = b.addTest(.{
                    .name = b.fmt("{s}-{s}", .{ name, if (compute) "compute" else "raster" }),
                    .root_module = proof,
                    .use_llvm = true,
                    .use_lld = false,
                });
                const gpu_run = b.addRunArtifact(gpu_tests);
                gpu_run.has_side_effects = true;
                test_step.dependOn(&gpu_run.step);
            }
        }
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
