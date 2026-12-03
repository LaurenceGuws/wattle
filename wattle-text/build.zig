const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_fonts = testFontModule(b);
    // Foreign proof callers receive an asset through its owning package.
    b.addNamedLazyPath("wattle_text_test_font", b.path("testdata/primary.ttf"));
    const bundled = b.option(bool, "bundled", "Build pinned FreeType/HarfBuzz for this target") orelse false;
    const module = addModule(b, b.path("."), target, optimize, bundled);
    // Tests exercise the same module recipe exported to external consumers.
    module.addImport("test_fonts", test_fonts);
    const tested = module;

    const tests = b.addTest(.{
        .name = "wattle-text",
        .root_module = tested,
        .use_llvm = true,
        .use_lld = false,
    });

    const contract = b.createModule(.{
        .root_source_file = b.path("src/native_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    contract.addImport("wattle_text", tested);
    contract.addImport("test_fonts", test_fonts);
    const contract_tests = b.addTest(.{
        .name = "wattle-text-contract",
        .root_module = contract,
        .use_llvm = true,
        .use_lld = false,
    });

    const engine_contract = b.createModule(.{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Both test roots borrow the same immutable native link recipe. All build
    // allocations live in the Build arena; neither root mutates this list.
    engine_contract.link_objects = module.link_objects;
    engine_contract.link_libc = module.link_libc;
    engine_contract.link_libcpp = module.link_libcpp;
    engine_contract.addImport("native_c", module.import_table.get("native_c").?);
    engine_contract.addImport("test_fonts", test_fonts);
    const engine_tests = b.addTest(.{
        .name = "wattle-text-engine",
        .root_module = engine_contract,
        .use_llvm = true,
        .use_lld = false,
    });

    const generated_contract = b.createModule(.{
        .root_source_file = b.path("src/generated_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    generated_contract.addImport("wattle_text", tested);
    const generated_tests = b.addTest(.{
        .name = "wattle-text-generated",
        .root_module = generated_contract,
        .use_llvm = true,
        .use_lld = false,
    });

    const check = b.step("check", "Compile native text shaping and rasterization proofs");
    const audit = b.step("audit", "Audit every owned Zig source file");
    const zig_audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    zig_audit.setCwd(b.path("."));
    audit.dependOn(&zig_audit.step);
    check.dependOn(audit);
    check.dependOn(&tests.step);
    check.dependOn(&contract_tests.step);
    check.dependOn(&engine_tests.step);
    check.dependOn(&generated_tests.step);

    const test_step = b.step("test", "Run native text shaping and rasterization proofs");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(contract_tests).step);
    test_step.dependOn(&b.addRunArtifact(engine_tests).step);
    test_step.dependOn(&b.addRunArtifact(generated_tests).step);
    // Independent Text release uses the exact standalone Unicode release.
    // Distribution and advanced consumers can supply their already-owned
    // module identity through the same build factory.
    const line_layout = b.option(bool, "line-layout", "Include bounded horizontal segment layout") orelse true;
    const visual_layout = b.option(bool, "visual-layout", "Include bounded mixed-direction visual line layout") orelse false;
    if (visual_layout and !line_layout) {
        std.log.err("visual-layout requires line-layout", .{});
        std.process.exit(1);
    }
    if (line_layout) {
        const unicode = if (visual_layout)
            b.dependency("wattle_unicode_visual", .{ .target = target, .optimize = optimize, .bidi = true, .scripts = true })
        else
            b.dependency("wattle_unicode", .{ .target = target, .optimize = optimize });
        const line = addLineModule(b, b.path("."), target, optimize, module, unicode.module("wattle_unicode"));
        test_step.dependOn(addLineProof(b, b.path("."), target, optimize, line, module, test_fonts));
        if (visual_layout) {
            const visual = addVisualModule(b, b.path("."), target, optimize, line, unicode.module("wattle_unicode_bidi"), unicode.module("wattle_unicode_script"));
            test_step.dependOn(addVisualProof(b, b.path("."), target, optimize, visual, test_fonts));
            test_step.dependOn(&unicode.builder.top_level_steps.get("test").?.step);
        }
    }
    check.dependOn(test_step);
    b.default_step = check;
}

/// Compose one layout module over exact caller-selected Text and Unicode
/// identities, without importing it into the low-level glyph owner.
pub fn addLineModule(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, text: *std.Build.Module, unicode: *std.Build.Module) *std.Build.Module {
    const line = addLineModuleCapacity(b, package_root, target, optimize, text, unicode, 512);
    // zig-audit: acknowledge panic
    // reason: Build module export cannot recover from allocation failure.
    b.modules.put(b.allocator, "wattle_text_line", line) catch @panic("OOM");
    return line;
}

/// Advanced caller-selected compile-time line bound. The ordinary
/// factory retains its 512-scalar limit. No font owner is reconstructed.
pub fn addLineModuleCapacity(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, text: *std.Build.Module, unicode: *std.Build.Module, capacity: u16) *std.Build.Module {
    if (capacity < 512 or capacity > 8192) {
        std.log.err("line capacity must be within 512..8192", .{});
        std.process.exit(1);
    }
    const line = b.createModule(.{ .root_source_file = package_root.path(b, "src/line.zig"), .target = target, .optimize = optimize });
    line.addImport("wattle_text", text);
    line.addImport("wattle_unicode", unicode);
    const options = b.addOptions();
    options.addOption(u16, "line_max_scalars", capacity);
    line.addOptions("line-capacity", options);
    return line;
}

/// Qualify the exact line module object selected by the consumer graph.
pub fn addLineProof(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, line: *std.Build.Module, text: *std.Build.Module, fonts: *std.Build.Module) *std.Build.Step {
    const proof = b.createModule(.{ .root_source_file = package_root.path(b, "src/line_test.zig"), .target = target, .optimize = optimize });
    proof.addImport("wattle_text_line", line);
    proof.addImport("wattle_text", text);
    proof.addImport("test_fonts", fonts);
    const tests = b.addTest(.{ .name = "wattle-text-line", .root_module = proof, .use_llvm = true, .use_lld = false });
    return &b.addRunArtifact(tests).step;
}

/// Compose visual layout over the exact caller-selected segment,
/// grapheme, bidi and script modules, without another font owner.
pub fn addVisualModule(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, line: *std.Build.Module, bidi: *std.Build.Module, scripts: *std.Build.Module) *std.Build.Module {
    const visual = b.addModule("wattle_text_visual", .{ .root_source_file = package_root.path(b, "src/visual.zig"), .target = target, .optimize = optimize });
    visual.addImport("wattle_text_line", line);
    visual.addImport("wattle_text", line.import_table.get("wattle_text").?);
    visual.addImport("wattle_unicode", line.import_table.get("wattle_unicode").?);
    visual.addImport("wattle_unicode_bidi", bidi);
    visual.addImport("wattle_unicode_script", scripts);
    return visual;
}

/// Qualify the same visual module identity supplied to the consumer.
pub fn addVisualProof(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, visual: *std.Build.Module, fonts: *std.Build.Module) *std.Build.Step {
    const proof = b.createModule(.{ .root_source_file = package_root.path(b, "src/visual_test.zig"), .target = target, .optimize = optimize });
    proof.addImport("wattle_text_visual", visual);
    proof.addImport("wattle_text", visual.import_table.get("wattle_text").?);
    proof.addImport("test_fonts", fonts);
    const tests = b.addTest(.{ .name = "wattle-text-visual", .root_module = proof, .use_llvm = true, .use_lld = false });
    return &b.addRunArtifact(tests).step;
}

/// Exposes the maintained wattle-text module recipe to workspace consumers.
pub fn addModule(
    b: *std.Build,
    package_root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    bundled: bool,
) *std.Build.Module {
    if (bundled) {
        return @import("bundled.zig").addModule(
            b,
            package_root,
            target,
            optimize,
        );
    }

    const native_c = nativeCModule(b, target, optimize);
    const module = b.addModule("wattle_text", .{
        .root_source_file = package_root.path(b, "src/text.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("native_c", native_c);
    module.linkSystemLibrary("freetype", .{});
    module.linkSystemLibrary("harfbuzz", .{});
    return module;
}

fn testFontModule(b: *std.Build) *std.Build.Module {
    const fonts = b.addOptions();
    // zig-audit: acknowledge panic
    // reason: Build graph construction has no recoverable allocator/configuration path here; aborting preserves the build-owner contract.
    fonts.addOption([]const u8, "primary_font", b.root.joinString(b.allocator, "testdata/primary.ttf") catch @panic("OOM"));
    // zig-audit: acknowledge panic
    // reason: Build graph construction has no recoverable allocator/configuration path here; aborting preserves the build-owner contract.
    fonts.addOption([]const u8, "symbol_font", b.root.joinString(b.allocator, "testdata/symbols.ttf") catch @panic("OOM"));
    // zig-audit: acknowledge panic
    // reason: Build graph construction has no recoverable allocator/configuration path here; aborting preserves the build-owner contract.
    fonts.addOption([]const u8, "normal_ligature_font", b.root.joinString(b.allocator, "testdata/fira-code-medium.otf") catch @panic("OOM"));
    // zig-audit: acknowledge panic
    // reason: Build graph construction has no recoverable allocator/configuration path here; aborting preserves the build-owner contract.
    fonts.addOption([]const u8, "colour_font", b.root.joinString(b.allocator, "testdata/colour.ttf") catch @panic("OOM"));
    // zig-audit: acknowledge panic
    // reason: Build graph construction cannot proceed without the deterministic negative font fixture path.
    fonts.addOption([]const u8, "decomposed_colour_font", b.root.joinString(b.allocator, "testdata/colour-decomposed.ttf") catch @panic("OOM"));
    // zig-audit: acknowledge panic
    // reason: Build graph construction cannot proceed without its bounded test-font path; allocator exhaustion is fatal to this build process.
    fonts.addOption([]const u8, "mono_font", b.root.joinString(b.allocator, "testdata/mono.bdf") catch @panic("OOM"));
    // zig-audit: acknowledge panic
    // reason: The deterministic test-font path is required by the proof graph.
    fonts.addOption([]const u8, "caret_font", b.root.joinString(b.allocator, "testdata/carets.ttf") catch @panic("OOM"));
    // zig-audit: acknowledge panic
    // reason: This deterministic adjusted-ligature proof fixture must be present.
    fonts.addOption([]const u8, "kerned_caret_font", b.root.joinString(b.allocator, "testdata/carets-kerned.ttf") catch @panic("OOM"));
    for ([_][]const u8{ "full", "beh", "teh" }) |name| {
        // zig-audit: acknowledge panic
        // reason: Exact deterministic fixture path is required by the proof graph.
        fonts.addOption([]const u8, b.fmt("item_{s}_font", .{name}), b.root.joinString(b.allocator, b.fmt("testdata/item-{s}.ttf", .{name})) catch @panic("OOM"));
    }
    return b.addModule("wattle_text_test_fonts", .{
        .root_source_file = fonts.getOutput(),
    });
}

fn nativeCModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const headers = b.addWriteFiles();
    const header = headers.add("howl-text-native.h",
        \\#include <ft2build.h>
        \\#include <freetype/freetype.h>
        \\#include <freetype/ftsizes.h>
        \\#include <freetype/tttables.h>
        \\#include <harfbuzz/hb.h>
        \\#include <harfbuzz/hb-ft.h>
        \\#include <harfbuzz/hb-ot.h>
        \\
    );
    const translate = b.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = optimize,
    });
    translate.linkSystemLibrary("freetype", .{});
    translate.linkSystemLibrary("harfbuzz", .{});
    return translate.createModule();
}
