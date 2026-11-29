const std = @import("std");

/// Build the real cross-package canary, without acquiring unselected packages.
pub fn addSteps(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, test_step: *std.Build.Step) void {
    const build_step = b.step("zoo-build", "Build Wattle Zoo");
    const render = b.modules.get("wattle_render");
    const image = b.modules.get("wattle_image");
    const ui = b.modules.get("wattle_ui");
    const window = b.modules.get("wattle_window_native_cpu");
    if (render == null or image == null or ui == null or window == null or target.result.os.tag != .linux) {
        build_step.dependOn(&b.addFail("Zoo requires Linux and render, image, UI and native Window").step);
        return;
    }
    const root = b.createModule(.{
        .root_source_file = b.path("zoo/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("wattle_render", render.?);
    root.addImport("wattle_image", image.?);
    root.addImport("wattle_ui", ui.?);
    root.addImport("window", window.?);
    root.addImport("reactor", b.createModule(.{ .root_source_file = b.path("wattle-window/simulation/reactor.zig"), .target = target, .optimize = optimize }));
    root.addImport("private_fixture", b.createModule(.{ .root_source_file = b.path("wattle-window/simulation/private.zig"), .target = target, .optimize = optimize }));
    const exe = b.addExecutable(.{ .name = "wattle-zoo", .root_module = root, .use_llvm = true, .use_lld = false });
    build_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    const tests = b.addTest(.{ .root_module = root, .use_llvm = true, .use_lld = false });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
