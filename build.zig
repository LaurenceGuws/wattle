const std = @import("std");
const render_build = @import("wattle_render");

/// Export the native renderer and preserved SDL-backed UI modules.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const backends = b.option(render_build.BackendSet, "backends", "Included renderer backends (default: all qualified, currently cpu)") orelse .all;
    const render = b.dependency("wattle_render", .{ .target = target, .optimize = optimize, .backends = backends });
    std.debug.assert(!b.modules.contains("wattle_render"));
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    b.modules.put(b.allocator, "wattle_render", render.module("wattle_render")) catch @panic("OOM");
    const sdl = b.dependency("sdl", .{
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
    });
    const howl_text = b.dependency("howl_text", .{ .target = target, .optimize = optimize });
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
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addAnonymousImport("NotoSans-Regular.ttf", .{
        .root_source_file = b.path("assets/fonts/NotoSans-Regular.ttf"),
    });
    module.addImport("sdl_c", sdl_c);
    module.addImport("howl_text", howl_text.module("howl_text"));
    module.linkLibrary(sdl.artifact("SDL3"));

    const tests = b.addTest(.{ .root_module = module, .use_llvm = false, .use_lld = false });
    const test_step = b.step("test", "Run independent UI geometry and CPU pixel tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const audit = b.step("audit", "Audit owned Zig source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    const check = b.step("check", "Check formatting, audit, and test");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    // Child-owned gates retain the exact module and proof identities.
    test_step.dependOn(&render.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&render.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&render.builder.top_level_steps.get("check").?.step);
    b.default_step = test_step;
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
