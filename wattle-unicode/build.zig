//! Independently selectable pure Zig Unicode boundary mechanism.
const std = @import("std");

/// Publish the exact standalone Unicode module and its owned proofs.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // zig-audit: acknowledge discard
    // reason: Publish the owned module; no local runtime owner is constructed.
    _ = b.addModule("wattle_unicode", .{
        .root_source_file = b.path("src/grapheme.zig"),
        .target = target,
        .optimize = optimize,
    });
    const proof = b.addTest(.{
        .name = "wattle-unicode-grapheme",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/grapheme_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = true,
        .use_lld = false,
    });
    const tests = b.step("test", "Run Unicode 17 grapheme conformance and boundary proofs");
    tests.dependOn(&b.addRunArtifact(proof).step);
    const audit = b.step("audit", "Audit owned Unicode Zig source");
    const command = b.addSystemCommand(&.{ "zig-audit", "check" });
    command.setCwd(b.path("."));
    audit.dependOn(&command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") }, .check = true });
    const check = b.step("check", "Check independent Unicode mechanism");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(tests);
    b.default_step = check;
}
