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
    const exe = b.addExecutable(.{ .name = "wattle-zoo", .root_module = root, .use_llvm = true, .use_lld = false });
    build_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    const runner = b.addSystemCommand(&.{ "python3", "-B" });
    runner.addFileArg(b.path("zoo/benchmark.py"));
    runner.addArg("--binary");
    runner.addArtifactArg2(exe, .{});
    runner.setCwd(b.path("."));
    runner.has_side_effects = true;
    if (b.option([]const u8, "zoo-bench-out", "Fresh evidence directory")) |out| runner.addArgs(&.{ "--out", out });
    if (b.option(u32, "zoo-bench-frames", "Measured frames per workload (default 60)")) |frames| runner.addArgs(&.{ "--frames", b.fmt("{d}", .{frames}) });
    if (b.option(u32, "zoo-bench-repeats", "Timing repetitions (default 3)")) |repeats| runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{repeats}) });
    bench.dependOn(&runner.step);
    const tests = b.addTest(.{ .root_module = root, .use_llvm = true, .use_lld = false });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
