const std = @import("std");

/// Build the real cross-package canary, without acquiring unselected packages.
pub fn addSteps(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, test_step: *std.Build.Step) void {
    const build_step = b.step("zoo-build", "Build Wattle Zoo");
    const bench = b.step("zoo-bench", "Measure the finite CPU sprite dose curve");
    const render = b.modules.get("wattle_render");
    const image = b.modules.get("wattle_image");
    const ui = b.modules.get("wattle_ui");
    const window = b.modules.get("wattle_window_native_cpu");
    if (render == null or image == null or ui == null or window == null or target.result.os.tag != .linux) {
        const refusal = b.addFail("Zoo requires Linux and render, image, UI and native Window");
        build_step.dependOn(&refusal.step);
        bench.dependOn(&refusal.step);
        return;
    }
    const root = b.createModule(.{
        .root_source_file = b.path("zoo/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("harness", b.createModule(.{ .root_source_file = b.path("utils/harness.zig"), .target = target, .optimize = optimize }));
    root.addImport("wattle_render", render.?);
    root.addImport("wattle_image", image.?);
    root.addImport("wattle_ui", ui.?);
    root.addImport("window", window.?);
    root.addImport("reactor", b.createModule(.{ .root_source_file = b.path("wattle-window/simulation/reactor.zig"), .target = target, .optimize = optimize }));
    root.addImport("private_fixture", b.createModule(.{ .root_source_file = b.path("wattle-window/simulation/private.zig"), .target = target, .optimize = optimize }));
    const selection = b.addOptions();
    selection.addOption(bool, "gpu", false);
    root.addOptions("selection", selection);
    const exe = b.addExecutable(.{ .name = "wattle-zoo", .root_module = root, .use_llvm = true, .use_lld = false });
    build_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    const runner = b.addSystemCommand(&.{ "python3", "-B" });
    runner.addFileArg(b.path("zoo/benchmark.py"));
    runner.addArg("--binary");
    runner.addArtifactArg2(exe, .{});
    runner.setCwd(b.path("."));
    runner.has_side_effects = true;
    const out = b.option([]const u8, "zoo-bench-out", "Fresh evidence directory");
    const frames = b.option(u32, "zoo-bench-frames", "Measured frames per workload (default 60)");
    const repeats = b.option(u32, "zoo-bench-repeats", "Timing repetitions (default 3)");
    if (out) |path| runner.addArgs(&.{ "--out", path });
    if (frames) |count| runner.addArgs(&.{ "--frames", b.fmt("{d}", .{count}) });
    if (repeats) |count| runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{count}) });
    bench.dependOn(&runner.step);
    if (b.modules.get("wattle_render_vulkan_frame")) |gpu| {
        const gpu_root = b.createModule(.{ .root_source_file = b.path("zoo/main.zig"), .target = target, .optimize = optimize });
        var imports = root.import_table.iterator();
        while (imports.next()) |entry| {
            if (!std.mem.eql(u8, entry.key_ptr.*, "selection")) gpu_root.addImport(entry.key_ptr.*, entry.value_ptr.*);
        }
        const gpu_selection = b.addOptions();
        gpu_selection.addOption(bool, "gpu", true);
        gpu_root.addOptions("selection", gpu_selection);
        gpu_root.addImport("wattle_render_vulkan_frame", gpu);
        const gpu_exe = b.addExecutable(.{ .name = "wattle-zoo-vulkan", .root_module = gpu_root, .use_llvm = true, .use_lld = false });
        build_step.dependOn(&b.addInstallArtifact(gpu_exe, .{}).step);
        const gpu_bench = b.step("zoo-vulkan-bench", "Measure matched actual CPU/Vulkan Zoo scenes");
        const gpu_runner = b.addSystemCommand(&.{ "python3", "-B" });
        gpu_runner.addFileArg(b.path("zoo/benchmark.py"));
        gpu_runner.addArg("--binary");
        gpu_runner.addArtifactArg2(exe, .{});
        gpu_runner.addArg("--reference");
        gpu_runner.addArtifactArg2(gpu_exe, .{});
        gpu_runner.setCwd(b.path("."));
        gpu_runner.has_side_effects = true;
        if (out) |path| gpu_runner.addArgs(&.{ "--out", path });
        if (frames) |count| gpu_runner.addArgs(&.{ "--frames", b.fmt("{d}", .{count}) });
        if (repeats) |count| gpu_runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{count}) });
        gpu_bench.dependOn(&gpu_runner.step);
        const gpu_tests = b.addTest(.{ .name = "zoo-vulkan-tests", .root_module = gpu_root, .use_llvm = true, .use_lld = false });
        const gpu_run = b.addRunArtifact(gpu_tests);
        gpu_run.has_side_effects = true;
        test_step.dependOn(&gpu_run.step);
    }
    const tests = b.addTest(.{ .root_module = root, .use_llvm = true, .use_lld = false });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
