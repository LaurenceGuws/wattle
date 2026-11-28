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
    module.addAnonymousImport("valid.bin", .{ .root_source_file = b.path("tests/valid.bin") });
    module.addAnonymousImport("invalid.bin", .{ .root_source_file = b.path("tests/invalid.bin") });
    module.addAnonymousImport("jpeg-valid.bin", .{ .root_source_file = b.path("tests/jpeg-valid.bin") });
    module.addAnonymousImport("jpeg-invalid.bin", .{ .root_source_file = b.path("tests/jpeg-invalid.bin") });
    module.addAnonymousImport("bmp-valid.bin", .{ .root_source_file = b.path("tests/bmp-valid.bin") });
    module.addAnonymousImport("bmp-invalid.bin", .{ .root_source_file = b.path("tests/bmp-invalid.bin") });
    module.addAnonymousImport("tga-valid.bin", .{ .root_source_file = b.path("tests/tga-valid.bin") });
    module.addAnonymousImport("tga-invalid.bin", .{ .root_source_file = b.path("tests/tga-invalid.bin") });
    module.addAnonymousImport("pnm-valid.bin", .{ .root_source_file = b.path("tests/pnm-valid.bin") });
    module.addAnonymousImport("pnm-invalid.bin", .{ .root_source_file = b.path("tests/pnm-invalid.bin") });
    module.addAnonymousImport("gif-valid.bin", .{ .root_source_file = b.path("tests/gif-valid.bin") });
    module.addAnonymousImport("gif-invalid.bin", .{ .root_source_file = b.path("tests/gif-invalid.bin") });
    const tests = b.addTest(.{ .root_module = module, .use_llvm = true, .use_lld = false });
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
