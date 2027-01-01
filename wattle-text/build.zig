const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_fonts = testFontModule(b, target);
    const foreign_linker = fontProofNeedsLlvm(target);
    // Foreign proof callers receive an asset through its owning package.
    b.addNamedLazyPath("wattle_text_test_font", b.path("testdata/primary.ttf"));
    const bundled = b.option(bool, "bundled", "Build pinned FreeType/HarfBuzz for this target") orelse false;
    const module = addModule(b, b.path("."), target, optimize, bundled);
    const contract = b.createModule(.{
        .root_source_file = b.path("src/font_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    contract.addImport("wattle_text", module);
    contract.addImport("test_fonts", test_fonts);
    contract.addAnonymousImport("embedded_primary_font", .{ .root_source_file = b.path("testdata/primary.ttf") });
    const contract_tests = b.addTest(.{
        .name = "wattle-text-contract",
        .root_module = contract,
        .use_llvm = foreign_linker,
        .use_lld = foreign_linker,
    });

    const font_contract = b.createModule(.{
        .root_source_file = b.path("src/font.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Both test roots borrow the same immutable font library link recipe. All build
    // allocations live in the Build arena; neither root mutates this list.
    font_contract.link_objects = module.link_objects;
    font_contract.link_libc = module.link_libc;
    font_contract.link_libcpp = module.link_libcpp;
    font_contract.addImport("font_abi", module.import_table.get("font_abi").?);
    font_contract.addImport("test_fonts", test_fonts);
    const font_tests = b.addTest(.{
        .name = "wattle-text-font",
        .root_module = font_contract,
        .use_llvm = foreign_linker,
        .use_lld = foreign_linker,
    });

    const generated_contract = b.createModule(.{
        .root_source_file = b.path("src/generated_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    generated_contract.addImport("wattle_text", module);
    const generated_tests = b.addTest(.{
        .name = "wattle-text-generated",
        .root_module = generated_contract,
        .use_llvm = false,
        .use_lld = false,
    });

    const check = b.step("check", "Check Text source and tests");
    const audit = b.step("audit", "Audit every owned Zig source file");
    const zig_audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    zig_audit.setCwd(b.path("."));
    audit.dependOn(&zig_audit.step);
    check.dependOn(audit);

    const test_step = b.step("test", "Run text shaping and rasterization proofs");
    if (target.result.os.tag == .windows) {
        const build_tests = b.step("test-build", "Build Windows Text test executables and fixtures");
        inline for (.{ contract_tests, font_tests, generated_tests }) |artifact|
            build_tests.dependOn(&b.addInstallArtifact(artifact, .{}).step);
        build_tests.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("testdata"), .install_dir = .bin, .install_subdir = "testdata" }).step);
    }
    test_step.dependOn(&b.addRunArtifact(contract_tests).step);
    test_step.dependOn(&b.addRunArtifact(font_tests).step);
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
    const foreign_linker = fontProofNeedsLlvm(target);
    const tests = b.addTest(.{ .name = "wattle-text-line", .root_module = proof, .use_llvm = foreign_linker, .use_lld = foreign_linker });
    if (target.result.os.tag == .windows) {
        if (b.top_level_steps.get("test-build")) |step| step.step.dependOn(&b.addInstallArtifact(tests, .{}).step);
    }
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
    const foreign_linker = fontProofNeedsLlvm(target);
    const tests = b.addTest(.{ .name = "wattle-text-visual", .root_module = proof, .use_llvm = foreign_linker, .use_lld = foreign_linker });
    if (target.result.os.tag == .windows) {
        if (b.top_level_steps.get("test-build")) |step| step.step.dependOn(&b.addInstallArtifact(tests, .{}).step);
    }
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

    const font_abi = fontAbiModule(b, target, optimize);
    const module = b.addModule("wattle_text", .{
        .root_source_file = package_root.path(b, "src/text.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("font_abi", font_abi);
    module.linkSystemLibrary("freetype", .{});
    module.linkSystemLibrary("harfbuzz", .{});
    return module;
}

/// Zig 0.17.0's native COFF linker rejects the MinGW CRT NAME_EXPORTAS
/// import records used by the font libraries. Native codegen cannot use LLD.
/// Keep the exception limited to proofs that link the actual font libraries.
pub fn fontProofNeedsLlvm(target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag == .windows and target.result.cpu.arch == .x86_64;
}

fn testFontModule(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    const fonts = b.addOptions();
    const cross_windows = target.result.os.tag == .windows and b.graph.host.result.os.tag != .windows;
    const paths = [_]struct { name: []const u8, relative: []const u8 }{
        .{ .name = "primary_font", .relative = "testdata/primary.ttf" },
        .{ .name = "symbol_font", .relative = "testdata/symbols.ttf" },
        .{ .name = "normal_ligature_font", .relative = "testdata/fira-code-medium.otf" },
        .{ .name = "colour_font", .relative = "testdata/colour.ttf" },
        .{ .name = "decomposed_colour_font", .relative = "testdata/colour-decomposed.ttf" },
        .{ .name = "mono_font", .relative = "testdata/mono.bdf" },
        .{ .name = "caret_font", .relative = "testdata/carets.ttf" },
        .{ .name = "kerned_caret_font", .relative = "testdata/carets-kerned.ttf" },
        .{ .name = "item_full_font", .relative = "testdata/item-full.ttf" },
        .{ .name = "item_beh_font", .relative = "testdata/item-beh.ttf" },
        .{ .name = "item_teh_font", .relative = "testdata/item-teh.ttf" },
    };
    for (paths) |fixture| {
        // zig-audit: acknowledge panic
        // reason: Build-owner allocation failure prevents construction of the exact fixture identity.
        const path = if (cross_windows) fixture.relative else b.root.joinString(b.allocator, fixture.relative) catch @panic("OOM");
        fonts.addOption([]const u8, fixture.name, path);
    }
    return b.addModule("wattle_text_test_fonts", .{
        .root_source_file = fonts.getOutput(),
    });
}

fn fontAbiModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const headers = b.addWriteFiles();
    const header = headers.add("wattle-text-font-abi.h",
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
