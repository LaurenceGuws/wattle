//! Independently selectable pure Zig Unicode mechanisms.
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
        .use_llvm = false,
        .use_lld = false,
    });
    const tests = b.step("test", "Run selected Unicode 17 conformance proofs");
    tests.dependOn(&b.addRunArtifact(proof).step);
    if (b.graph.host.result.os.tag == .linux) {
        const generator = b.addExecutable(.{ .name = "wattle-unicode-generate", .root_module = b.createModule(.{ .root_source_file = b.path("tools/generate.zig"), .target = b.graph.host, .optimize = .debug }), .use_llvm = false, .use_lld = false });
        b.step("generate-build", "Build the pinned UCD table generator").dependOn(&b.addInstallArtifact(generator, .{}).step);
        tests.dependOn(&generator.step);
        const generator_tests = b.addTest(.{ .root_module = generator.root_module, .use_llvm = false, .use_lld = false });
        tests.dependOn(&b.addRunArtifact(generator_tests).step);
    }
    const bidi = b.option(bool, "bidi", "Include one-paragraph bidirectional ordering") orelse true;
    if (bidi) {
        const module = addBidiModule(b, b.path("."), target, optimize, 512);
        // zig-audit: acknowledge panic
        // reason: Build module export cannot recover from allocation failure.
        b.modules.put(b.allocator, "wattle_unicode_bidi", module) catch @panic("OOM");
        tests.dependOn(addBidiProof(b, module));
    }
    const scripts = b.option(bool, "scripts", "Include exact Unicode script properties") orelse true;
    if (scripts) {
        const module = b.addModule("wattle_unicode_script", .{
            .root_source_file = b.path("src/script.zig"),
            .target = target,
            .optimize = optimize,
        });
        const script_proof = b.addTest(.{
            .name = "wattle-unicode-script",
            .root_module = module,
            .use_llvm = false,
            .use_lld = false,
        });
        tests.dependOn(&b.addRunArtifact(script_proof).step);
    }
    const audit = b.step("audit", "Audit owned Unicode Zig source");
    const command = b.addSystemCommand(&.{ "zig-audit", "check" });
    command.setCwd(b.path("."));
    audit.dependOn(&command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("tools") }, .check = true });
    const check = b.step("check", "Check independent Unicode mechanism");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(tests);
    b.default_step = check;
}

/// Construct one bounded bidi module over the exact Unicode owner source.
/// Capacity is a compile-time storage bound, not a different algorithm.
/// Default remains 512; advanced callers may choose up to 8192 scalars.
pub fn addBidiModule(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, capacity: u16) *std.Build.Module {
    if (capacity < 512 or capacity > 8192) {
        std.log.err("bidi capacity must be within 512..8192", .{});
        std.process.exit(1);
    }
    const module = b.createModule(.{ .root_source_file = package_root.path(b, "src/bidi.zig"), .target = target, .optimize = optimize });
    const options = b.addOptions();
    options.addOption(u16, "bidi_max_scalars", capacity);
    module.addOptions("bidi-capacity", options);
    return module;
}

/// Run the complete owned conformance suite on the selected capacity.
pub fn addBidiProof(b: *std.Build, module: *std.Build.Module) *std.Build.Step {
    const proof = b.addTest(.{ .name = "wattle-unicode-bidi", .root_module = module, .use_llvm = false, .use_lld = false });
    return &b.addRunArtifact(proof).step;
}
