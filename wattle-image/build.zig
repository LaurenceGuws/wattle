const std = @import("std");

/// Export the bounded raster decoder without renderer, font or window dependencies.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const module = b.addModule("wattle_image", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addCSourceFile(.{
        .file = b.path("src/stb.c"),
        .flags = &.{ "-std=c11", "-DNDEBUG", "-ffunction-sections", "-fdata-sections" },
    });
    module.addIncludePath(b.path("vendor/stb"));
    const proof = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Test root borrows the decoder's immutable C source and include recipe.
    proof.link_objects = module.link_objects;
    proof.include_dirs = module.include_dirs;
    for ([_][]const u8{
        "png-valid.bin", "png-invalid.bin", "jpeg-valid.bin", "jpeg-invalid.bin",
        "bmp-valid.bin", "bmp-invalid.bin", "tga-valid.bin",  "tga-invalid.bin",
        "pnm-valid.bin", "pnm-invalid.bin", "gif-valid.bin",  "gif-invalid.bin",
    }) |fixture| proof.addAnonymousImport(fixture, .{ .root_source_file = b.path(b.fmt("fixtures/{s}", .{fixture})) });
    const tests = b.addTest(.{ .root_module = proof, .use_llvm = false, .use_lld = false });
    const test_step = b.step("test", "Run bounded raster decoding proofs");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    const audit = b.step("audit", "Audit owned image source");
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") }, .check = true });
    const check = b.step("check", "Check image source and run proofs");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
}

fn optimizeOption(b: *std.Build) std.builtin.OptimizeMode {
    if (b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode (default: ReleaseSafe)")) |mode| return mode;
    return switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
}
