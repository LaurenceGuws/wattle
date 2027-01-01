const std = @import("std");
/// Renderer-owned diagnostic build composition.
pub const benchmark = @import("bench/build_steps.zig");

/// Explicit inclusion of private GPU implementations alongside the CPU
/// module. No claim of a unified public runtime renderer.
pub const BackendSet = enum { cpu, vulkan_raster, all, gles, d3d12 };

/// Implementation inclusion and hardware test selection are independent.
pub const Selection = struct {
    backends: BackendSet,
    vulkan_tests: bool,
    gles_tests: bool,
    d3d12_tests: bool,
    wsi: bool,
    dmabuf: bool,

    /// Read the one renderer-owned option vocabulary at either composition root.
    pub fn read(b: *std.Build, comptime backend_option: []const u8) Selection {
        return .{
            .backends = b.option(BackendSet, backend_option, "Renderer modules: CPU, CPU + private raster, or CPU + both Vulkan executors, or CPU + GLES, or CPU + D3D12") orelse .cpu,
            .vulkan_tests = b.option(bool, "vulkan-tests", "Execute hardware proofs for included Vulkan executors") orelse false,
            .gles_tests = b.option(bool, "gles-tests", "Execute actual GLES hardware proofs with explicit device admission") orelse false,
            .d3d12_tests = b.option(bool, "d3d12-tests", "Execute D3D12 hardware and hidden HWND proofs in a logged-in Windows session") orelse false,
            .wsi = b.option(bool, "vulkan-wsi", "Include private Wayland WSI presentation") orelse false,
            .dmabuf = b.option(bool, "vulkan-dmabuf", "Include private explicit DMA-BUF image export") orelse false,
        };
    }

    /// Whether this graph includes the private Vulkan module.
    pub fn vulkan(self: Selection) bool {
        return self.backends == .vulkan_raster or self.backends == .all;
    }

    /// Whether this graph includes the explicit Linux GLES renderer.
    pub fn gles(self: Selection) bool {
        return self.backends == .gles;
    }

    /// Whether this graph includes the Windows D3D12 raster module.
    pub fn d3d12(self: Selection) bool {
        return self.backends == .d3d12;
    }

    /// Whether the included Vulkan module admits the compute executor.
    pub fn compute(self: Selection) bool {
        return self.backends == .all;
    }

    /// Reject impossible selections during configuration, before exposing modules.
    pub fn validate(self: Selection, target: std.Build.ResolvedTarget, selected: bool) void {
        if (!selected and (self.vulkan() or self.gles() or self.d3d12() or self.vulkan_tests or self.gles_tests or self.d3d12_tests or self.wsi or self.dmabuf))
            refuse("Renderer selection requires the render or ui package");
        if (!self.vulkan() and (self.vulkan_tests or self.wsi or self.dmabuf))
            refuse("Vulkan features and tests require vulkan_raster or all renderer backends");
        if (!self.gles() and self.gles_tests) refuse("GLES hardware proofs require the GLES backend");
        if (!self.d3d12() and self.d3d12_tests) refuse("D3D12 hardware proofs require the D3D12 backend");
        if (self.d3d12() and (target.result.os.tag != .windows or target.result.cpu.arch != .x86_64)) refuse("D3D12 requires Windows x86_64");
        if (self.gles() and target.result.os.tag != .linux) refuse("GLES DMA-BUF requires Linux");
        if ((self.wsi or self.dmabuf) and target.result.os.tag != .linux)
            refuse("Wayland WSI and DMA-BUF require Linux");
    }

    /// Refuse during configuration, including dependency consumers that
    /// never execute the package test graph.
    pub fn refuse(message: []const u8) noreturn {
        std.log.err("Wattle selection: {s}", .{message});
        std.process.exit(1);
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const selection = Selection.read(b, "backends");
    selection.validate(target, true);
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
    const measurement = benchmark.Options.read(b);
    benchmark.addSteps(b, target, optimize, b.path("bench"), utils_dir, null, measurement);
    const tests = b.addTest(.{ .root_module = module, .use_llvm = false, .use_lld = false });
    const test_step = b.step("test", "Execute physical-pixel proofs");
    if (target.result.os.tag == .linux) {
        const debug_dep = b.dependency("debug_mod", .{ .target = target, .optimize = optimize });
        test_step.dependOn(&debug_dep.builder.top_level_steps.get("test").?.step);
    }
    test_step.dependOn(&b.addRunArtifact(tests).step);
    if (b.graph.host.result.os.tag == .linux and target.result.os.tag == .linux) {
        if (benchmark.measurementModule(b, b.path("bench"), utils_dir)) |runner_module| {
            const executable = b.addExecutable(.{ .name = "wattle-measure", .root_module = runner_module, .use_llvm = false, .use_lld = false });
            test_step.dependOn(&executable.step);
            const runner_tests = b.addTest(.{ .root_module = runner_module, .use_llvm = false, .use_lld = false });
            test_step.dependOn(&b.addRunArtifact(runner_tests).step);
            const utility_tests = b.addTest(.{ .root_module = runner_module.import_table.get("measurement").?, .use_llvm = false, .use_lld = false });
            test_step.dependOn(&b.addRunArtifact(utility_tests).step);
        }
    }

    if (selection.d3d12()) {
        const abi = b.addTranslateC(.{ .root_source_file = b.path("src/d3d12/abi.h"), .target = target, .optimize = optimize, .link_libc = true });
        const raster = b.addModule("wattle_render_d3d12", .{ .root_source_file = b.path("src/d3d12/renderer.zig"), .target = target, .optimize = optimize });
        raster.addImport("wattle_render", module);
        const abi_module = b.createModule(.{ .root_source_file = abi.getOutput(), .target = target, .optimize = optimize, .link_libc = false });
        raster.addImport("d3d12_abi", abi_module);
        for ([_][]const u8{ "d3d12", "dxgi", "kernel32" }) |name| raster.linkSystemLibrary(name, .{});
        const proof_selection = b.addOptions();
        proof_selection.addOption(bool, "hardware_tests", selection.d3d12_tests);
        const proof_module = b.createModule(.{ .root_source_file = b.path("src/d3d12/tests.zig"), .target = target, .optimize = optimize });
        proof_module.addImport("wattle_render_d3d12", raster);
        proof_module.addImport("wattle_render", module);
        proof_module.addImport("d3d12_abi", abi_module);
        proof_module.addOptions("d3d12_selection", proof_selection);
        proof_module.linkSystemLibrary("user32", .{});
        const proof = b.addTest(.{ .name = "wattle-render-d3d12-tests", .root_module = proof_module, .use_llvm = false, .use_lld = false });
        const run = b.addRunArtifact(proof);
        run.has_side_effects = selection.d3d12_tests;
        test_step.dependOn(&run.step);
        b.step("d3d12-test-build", "Build native D3D12 renderer proofs").dependOn(&b.addInstallArtifact(proof, .{}).step);
    }

    if (selection.gles()) {
        const abi = b.addTranslateC(.{ .root_source_file = b.path("src/gles/abi.h"), .target = target, .optimize = optimize, .link_libc = true });
        const gles = b.addModule("wattle_render_gles", .{ .root_source_file = b.path("src/gles/renderer.zig"), .target = target, .optimize = optimize });
        for ([_][]const u8{ "EGL", "GLESv2", "gbm" }) |name| {
            abi.linkSystemLibrary(name, .{});
            gles.linkSystemLibrary(name, .{});
        }
        gles.addImport("wattle_render", module);
        gles.addImport("gles_abi", abi.createModule());
        gles.addAnonymousImport("composite.glsl", .{ .root_source_file = b.path("src/shaders/composite.glsl") });
        gles.addAnonymousImport("rounded.glsl", .{ .root_source_file = b.path("src/shaders/rounded.glsl") });
        const proof_selection = b.addOptions();
        proof_selection.addOption(bool, "hardware_tests", selection.gles_tests);
        gles.addOptions("gles_selection", proof_selection);
        const gles_tests = b.addTest(.{ .name = "wattle-gles-tests", .root_module = gles, .use_llvm = false, .use_lld = false });
        const run = b.addRunArtifact(gles_tests);
        run.has_side_effects = selection.gles_tests;
        test_step.dependOn(&run.step);
        if (selection.gles_tests and target.result.cpu.arch == .aarch64 and optimize == .safe) {
            // Explicit diagnostic for the native AArch64 test compiler issue.
            // The ordinary test graph always uses native Zig codegen.
            const arm_proof = b.addTest(.{
                .name = "wattle-gles-arm-llvm-proof",
                .root_module = gles,
                .use_llvm = true,
                .use_lld = false,
            });
            b.step("gles-arm-llvm-proof-build", "Build the explicit AArch64 ReleaseSafe LLVM GLES proof").dependOn(&b.addInstallArtifact(arm_proof, .{}).step);
            const arm_run = b.addRunArtifact(arm_proof);
            arm_run.has_side_effects = true;
            b.step("gles-arm-llvm-proof", "Run the explicit AArch64 ReleaseSafe LLVM GLES proof").dependOn(&arm_run.step);
        }
    }

    if (selection.vulkan()) {
        const headers = b.dependency("vulkan_headers", .{});
        // Keep libc startup for the tested Linux Vulkan loader and driver.
        const abi = b.addTranslateC(.{ .root_source_file = headers.path("include/vulkan/vulkan.h"), .target = target, .optimize = optimize, .link_libc = true });
        abi.addSystemIncludePath(headers.path("include"));
        if (selection.wsi) abi.defineCMacro("VK_USE_PLATFORM_WAYLAND_KHR", "1");
        const gpu = b.createModule(.{
            .root_source_file = b.path("src/vulkan/offscreen.zig"),
            .target = target,
            .optimize = optimize,
        });
        const executor_selection = b.addOptions();
        executor_selection.addOption(bool, "compute_enabled", selection.compute());
        executor_selection.addOption(bool, "wsi_enabled", selection.wsi);
        executor_selection.addOption(bool, "dmabuf_enabled", selection.dmabuf);
        executor_selection.addOption(bool, "hardware_tests", selection.vulkan_tests);
        const executor_module = executor_selection.createModule();
        gpu.addImport("executor_selection", executor_module);
        gpu.addImport("wattle_render", module);
        gpu.addImport("vulkan_abi", abi.createModule());
        gpu.linkSystemLibrary("vulkan", .{});
        const bench = b.step("vulkan-bench-build", "Build matched CPU and Vulkan sampling benchmarks");
        const shaders = [_][]const u8{ "sampled.vert", "opaque.frag", "composite.frag", "mapped-opaque.frag", "mapped-composite.frag", "rounded.frag", "unorm-opaque.frag", "unorm-composite.frag", "unorm-mapped-opaque.frag", "unorm-mapped-composite.frag" };
        for (shaders) |name| {
            const unorm = std.mem.startsWith(u8, name, "unorm-");
            if (unorm and !selection.dmabuf) continue;
            const variant = if (unorm) name["unorm-".len..] else name;
            const compile = b.addSystemCommand(&.{ "glslangValidator", "-V", "--target-env", "vulkan1.1" });
            const composite = std.mem.endsWith(u8, variant, "composite.frag");
            if (unorm) compile.addArg("-DWATTLE_SOURCE_UNORM=1");
            if (std.mem.startsWith(u8, variant, "mapped-")) compile.addArg("-DWATTLE_MAPPED=1");
            if (composite) {
                compile.addArg("-DWATTLE_COMPOSITE=1");
                compile.addFileInput(b.path("src/shaders/composite.glsl"));
                compile.addFileInput(b.path("src/shaders/rounded.glsl"));
            }
            compile.addFileArg(b.path(b.fmt("src/vulkan/shaders/{s}", .{if (std.mem.eql(u8, name, "sampled.vert") or std.mem.eql(u8, name, "rounded.frag")) name else "sampled.frag"})));
            if (std.mem.eql(u8, name, "rounded.frag"))
                compile.addFileInput(b.path("src/shaders/rounded.glsl"))
            else if (!std.mem.eql(u8, name, "sampled.vert"))
                compile.addFileInput(b.path("src/vulkan/shaders/orthogonal.glsl"));
            compile.addArg("-o");
            const spv = compile.addOutputFileArg(b.fmt("{s}.spv", .{name}));
            const validate = b.addSystemCommand(&.{ "spirv-val", "--target-env", "vulkan1.1" });
            validate.addFileArg(spv);
            const admitted = b.addWriteFiles();
            admitted.step.dependOn(&validate.step);
            gpu.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = admitted.addCopyFile(spv, b.fmt("{s}.spv", .{name})) });
        }
        if (selection.compute()) {
            const kernels = [_][]const u8{ "tile.comp", "tile-rounded.comp", "tile-export.comp" };
            for (kernels) |name| {
                const external = std.mem.eql(u8, name, "tile-export.comp");
                if (external and !selection.dmabuf) continue;
                const tile_compile = b.addSystemCommand(&.{ "glslangValidator", "-V", "--target-env", "vulkan1.2" });
                if (external) tile_compile.addArg("-DWATTLE_EXPORT=1");
                if (external or std.mem.eql(u8, name, "tile-rounded.comp")) {
                    tile_compile.addArg("-DWATTLE_ROUNDED=1");
                    tile_compile.addFileInput(b.path("src/shaders/rounded.glsl"));
                }
                tile_compile.addFileInput(b.path("src/vulkan/shaders/orthogonal.glsl"));
                tile_compile.addFileArg(b.path("src/vulkan/shaders/tile.comp"));
                tile_compile.addArg("-o");
                const spv = tile_compile.addOutputFileArg(b.fmt("{s}.spv", .{name}));
                const validate = b.addSystemCommand(&.{ "spirv-val", "--target-env", "vulkan1.2" });
                validate.addFileArg(spv);
                const admitted = b.addWriteFiles();
                admitted.step.dependOn(&validate.step);
                gpu.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = admitted.addCopyFile(spv, b.fmt("{s}.spv", .{name})) });
            }
        }
        const span_tests = b.addTest(.{ .name = "vulkan-texture-span-tests", .root_module = gpu, .use_llvm = false, .use_lld = false });
        const span_run = b.addRunArtifact(span_tests);
        span_run.has_side_effects = selection.vulkan_tests and selection.dmabuf;
        test_step.dependOn(&span_run.step);
        const frame = b.addModule("wattle_render_vulkan_frame", .{
            .root_source_file = b.path("src/vulkan/frame.zig"),
            .target = target,
            .optimize = optimize,
        });
        frame.addImport("executor_selection", executor_module);
        frame.addImport("wattle_render", module);
        frame.addImport("vulkan", gpu);
        if (selection.vulkan_tests) {
            const frame_tests = b.addTest(.{ .name = "vulkan-frame-tests", .root_module = frame, .use_llvm = false, .use_lld = false });
            const frame_run = b.addRunArtifact(frame_tests);
            frame_run.has_side_effects = true;
            test_step.dependOn(&frame_run.step);
        }
        const run_bench = b.step("vulkan-bench", "Measure matched opaque and alpha-aware sampling and uploads");
        const runner = benchmark.measurementCommand(b, target, optimize, b.path("bench"), utils_dir) orelse return;
        bench.dependOn(&runner.producer.?.step);
        runner.setCwd(measurement.cwd);
        runner.addArgs(&.{ "--workloads", "sampled", "--repeats", "3", "--require-reference-match" });
        if (measurement.out) |out| runner.addArgs(&.{ "--out", out });
        if (measurement.cpu) |cpu| runner.addArgs(&.{ "--cpu", b.fmt("{d}", .{cpu}) });
        if (measurement.controller_cpu) |cpu| runner.addArgs(&.{ "--controller-cpu", b.fmt("{d}", .{cpu}) });
        run_bench.dependOn(bench);
        run_bench.dependOn(&runner.step);
        for ([_]enum { cpu, raster, compute }{ .cpu, .raster, .compute }) |backend| {
            if (backend == .compute and !selection.compute()) continue;
            const use_gpu = backend != .cpu;
            const root = b.createModule(.{
                .root_source_file = b.path("bench/sampled.zig"),
                .target = target,
                .optimize = optimize,
            });
            const bench_selection = b.addOptions();
            bench_selection.addOption(bool, "gpu", use_gpu);
            bench_selection.addOption(bool, "compute", backend == .compute);
            root.addOptions("selection", bench_selection);
            root.addImport("wattle_render", module);
            root.addImport("harness", b.createModule(.{ .root_source_file = utils_dir.path(b, "harness.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "debug", .module = b.dependency("debug_mod", .{ .target = target, .optimize = optimize }).module("debug") }} }));
            if (use_gpu) root.addImport("vulkan", gpu);
            const executable = b.addExecutable(.{
                .name = switch (backend) {
                    .cpu => "wattle-sampled-cpu",
                    .raster => "wattle-sampled-vulkan",
                    .compute => "wattle-sampled-vulkan-compute",
                },
                .root_module = root,
                .use_llvm = optimize != .debug,
                .use_lld = false,
            });
            bench.dependOn(&b.addInstallArtifact(executable, .{}).step);
            switch (backend) {
                .cpu => {},
                .raster => runner.addArg(if (selection.compute()) "--baseline-native" else "--reference"),
                .compute => runner.addArg("--reference"),
            }
            runner.addArtifactArg2(executable, .{});
        }
        // Independent hardware suites have distinct process lifetimes.
        // Repeated instance creation in one NVIDIA process has a finite
        // observed limit; keep that evidence separate from shader proofs.
        if (selection.vulkan_tests) for ([_]bool{ false, true }) |compute| {
            if (compute and !selection.compute()) continue;
            const proof_selection = b.addOptions();
            proof_selection.addOption(bool, "compute", compute);
            const names: []const []const u8 = if (compute)
                &.{ "tests", "fractional_tests", "upload_tests", "compute_tests", "capacity_tests", "retained_tests", "physical_tests", "rounded_tests" }
            else
                &.{ "tests", "fractional_tests", "upload_tests", "capacity_tests", "retained_tests", "physical_tests", "rounded_tests" };
            for (names) |name| {
                const proof = b.createModule(.{
                    .root_source_file = b.path(b.fmt("src/vulkan/{s}.zig", .{name})),
                    .target = target,
                    .optimize = optimize,
                });
                proof.addImport("wattle_render", module);
                proof.addImport("vulkan", gpu);
                if (std.mem.eql(u8, name, "retained_tests") or std.mem.eql(u8, name, "physical_tests") or std.mem.eql(u8, name, "rounded_tests")) proof.addImport("frame", frame);
                proof.addOptions("proof_selection", proof_selection);
                const gpu_tests = b.addTest(.{
                    .name = b.fmt("vulkan_{s}-{s}", .{ name, if (compute) "compute" else "raster" }),
                    .root_module = proof,
                    .use_llvm = false,
                    .use_lld = false,
                });
                const gpu_run = b.addRunArtifact(gpu_tests);
                gpu_run.has_side_effects = true;
                test_step.dependOn(&gpu_run.step);
            }
        };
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
