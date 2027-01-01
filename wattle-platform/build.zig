const std = @import("std");

/// Export Platform mechanisms; integrated Window proofs belong to Zoo.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize: std.builtin.OptimizeMode = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode (default: ReleaseSafe)") orelse switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
    const win32 = target.result.os.tag == .windows and target.result.cpu.arch == .x86_64;
    if (target.result.os.tag != .linux and !win32) {
        std.log.err("Wattle Platform requires Linux or Windows x86_64", .{});
        std.process.exit(1);
    }
    const module = b.addModule(if (win32) "wattle_platform_win32" else "wattle_platform", .{ .root_source_file = b.path(if (win32) "src/win32_clipboard.zig" else "src/root.zig"), .target = target, .optimize = optimize });
    if (win32) {
        const translated = b.addTranslateC(.{ .root_source_file = b.path("src/win32.h"), .target = target, .optimize = optimize, .link_libc = true });
        // SDK translation supplies declarations only, without a runtime libc dependency.
        module.addImport("win32-abi", b.createModule(.{ .root_source_file = translated.getOutput(), .target = target, .optimize = optimize, .link_libc = false }));
        module.linkSystemLibrary("user32", .{});
        module.linkSystemLibrary("kernel32", .{});
    }
    const tests = b.addTest(.{ .name = if (win32) "wattle-platform-win32-tests" else "test", .root_module = module, .use_llvm = false, .use_lld = false });
    if (win32) b.step("test-build", "Build Win32 Platform test executable").dependOn(&b.addInstallArtifact(tests, .{}).step);
    const test_step = b.step("test", "Run bounded transfer ownership and real pipe proofs");
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    test_step.dependOn(&run.step);
    const audit = b.step("audit", "Audit owned Platform source");
    const command = b.addSystemCommand(&.{ "zig-audit", "check" });
    command.setCwd(b.path("."));
    command.has_side_effects = true;
    audit.dependOn(&command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") }, .check = true });
    const check = b.step("check", "Check Platform source and execute proofs");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
}
