const std = @import("std");
const render_build = @import("wattle_render");
const text_build = @import("wattle_text");

/// The exact renderer build-selection vocabulary, not a second selector.
pub const BackendSet = render_build.BackendSet;

/// Export UI, the exact renderer module and the exact Text module.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const font_linker = text_build.fontProofNeedsLlvm(target);
    // The editing mechanism has no renderer, font or platform imports.
    const editor_only = b.option(bool, "editor-only", "Select only the dependency-free UI editor") orelse false;
    const editor = b.addModule("wattle_ui_editor", .{
        .root_source_file = b.path("src/editor.zig"),
        .target = target,
        .optimize = optimize,
    });
    const editor_tests = b.addTest(.{ .name = "wattle-ui-editor", .root_module = editor, .use_llvm = false, .use_lld = false });
    const test_step = b.step("test", "Run selected UI proofs");
    test_step.dependOn(&b.addRunArtifact(editor_tests).step);
    const audit = b.step("audit", "Audit owned UI source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") }, .check = true });
    const check = b.step("check", "Check selected UI mechanisms");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
    const grapheme_editor = b.option(bool, "grapheme-editor", "Include pure grapheme editing and composition") orelse false;
    if (editor_only) {
        const bidi = b.option(bool, "unicode-bidi", "Include independent bidi properties") orelse false;
        const scripts = b.option(bool, "unicode-scripts", "Include independent script properties") orelse false;
        if ((bidi or scripts) and !grapheme_editor) render_build.Selection.refuse("editor Unicode properties require grapheme-editor");
        if (grapheme_editor) {
            const unicode = b.dependency("wattle_unicode", .{ .target = target, .optimize = optimize, .bidi = bidi, .scripts = scripts });
            forward(b, "wattle_unicode", unicode.module("wattle_unicode"));
            if (bidi) forward(b, "wattle_unicode_bidi", unicode.module("wattle_unicode_bidi"));
            if (scripts) forward(b, "wattle_unicode_script", unicode.module("wattle_unicode_script"));
            const editing = addGraphemeEditing(b, b.path("."), target, optimize, editor, unicode.module("wattle_unicode"), test_step);
            forward(b, "wattle_ui_grapheme_editor", editing.grapheme);
            forward(b, "wattle_ui_composition", editing.composition);
            test_step.dependOn(&unicode.builder.top_level_steps.get("test").?.step);
            audit.dependOn(&unicode.builder.top_level_steps.get("audit").?.step);
            check.dependOn(&unicode.builder.top_level_steps.get("check").?.step);
        }
        return;
    }
    const selection = render_build.Selection.read(b, "backends");
    selection.validate(target, true);
    const bench_options = render_build.benchmark.Options.read(b);
    const render = b.dependency("wattle_render", .{ .target = target, .optimize = optimize, .backends = selection.backends, .@"vulkan-tests" = selection.vulkan_tests, .@"gles-tests" = selection.gles_tests, .@"d3d12-tests" = selection.d3d12_tests, .@"vulkan-wsi" = selection.wsi, .@"vulkan-dmabuf" = selection.dmabuf, .@"drawing-bench-workloads" = bench_options.workloads, .@"drawing-bench-out" = bench_options.out, .@"drawing-bench-repeats" = bench_options.repeats, .@"drawing-bench-hardware-counters" = bench_options.hardware_counters, .@"drawing-bench-frame-trace" = bench_options.frame_trace, .@"drawing-bench-cpu" = bench_options.cpu, .@"drawing-bench-controller-cpu" = bench_options.controller_cpu, .@"drawing-bench-baseline" = bench_options.baseline, .@"drawing-bench-reference" = bench_options.reference, .@"drawing-bench-cwd" = bench_options.cwd });
    for ([_][]const u8{ "drawing-bench-build", "drawing-bench" }) |name| {
        if (render.builder.top_level_steps.get(name)) |step|
            b.step(name, step.description).dependOn(&step.step);
    }
    if (selection.d3d12()) {
        const proof = render.builder.top_level_steps.get("d3d12-test-build").?;
        b.step("d3d12-test-build", proof.description).dependOn(&proof.step);
    }
    if (selection.vulkan()) {
        b.step("vulkan-bench-build", "Build renderer sampling benchmarks").dependOn(&render.builder.top_level_steps.get("vulkan-bench-build").?.step);
        b.step("vulkan-bench", "Measure matched CPU and Vulkan sampling").dependOn(&render.builder.top_level_steps.get("vulkan-bench").?.step);
    }
    const bundled = b.option(bool, "text-bundled", "Build pinned Text dependencies") orelse false;
    const text = b.dependency("wattle_text", .{ .target = target, .optimize = optimize, .bundled = bundled, .@"line-layout" = false });
    const line_layout = b.option(bool, "text-line-layout", "Include bounded horizontal text layout") orelse true;
    const visual_layout = b.option(bool, "text-visual-layout", "Include bounded mixed-direction visual line layout") orelse false;
    const unicode_bidi = b.option(bool, "unicode-bidi", "Include the independent bidi ordering module") orelse visual_layout;
    if (unicode_bidi and !line_layout) render_build.Selection.refuse("unicode-bidi requires text layout");
    const unicode_scripts = b.option(bool, "unicode-scripts", "Include the independent script property module") orelse visual_layout;
    if (unicode_scripts and !line_layout) render_build.Selection.refuse("unicode-scripts requires text layout");
    if (grapheme_editor and !line_layout) render_build.Selection.refuse("grapheme-editor requires line-layout or editor-only");
    if (visual_layout and (!line_layout or !unicode_bidi or !unicode_scripts)) render_build.Selection.refuse("text-visual-layout requires segment layout, bidi and scripts");

    if (line_layout) {
        const unicode = b.dependency("wattle_unicode", .{ .target = target, .optimize = optimize, .bidi = unicode_bidi, .scripts = unicode_scripts });
        const shared = unicode.module("wattle_unicode");
        forward(b, "wattle_unicode", shared);
        if (grapheme_editor or visual_layout) {
            const editing = addGraphemeEditing(b, b.path("."), target, optimize, editor, shared, test_step);
            forward(b, "wattle_ui_grapheme_editor", editing.grapheme);
            forward(b, "wattle_ui_composition", editing.composition);
        }
        if (unicode_bidi) forward(b, "wattle_unicode_bidi", unicode.module("wattle_unicode_bidi"));
        if (unicode_scripts) forward(b, "wattle_unicode_script", unicode.module("wattle_unicode_script"));
        const line = text_build.addLineModule(b, text.path("."), target, optimize, text.module("wattle_text"), shared);
        test_step.dependOn(text_build.addLineProof(b, text.path("."), target, optimize, line, text.module("wattle_text"), text.module("wattle_text_test_fonts")));
        if (visual_layout) {
            const visual = text_build.addVisualModule(b, text.path("."), target, optimize, line, unicode.module("wattle_unicode_bidi"), unicode.module("wattle_unicode_script"));
            test_step.dependOn(text_build.addVisualProof(b, text.path("."), target, optimize, visual, text.module("wattle_text_test_fonts")));
        }
        test_step.dependOn(&unicode.builder.top_level_steps.get("test").?.step);
        audit.dependOn(&unicode.builder.top_level_steps.get("audit").?.step);
        check.dependOn(&unicode.builder.top_level_steps.get("check").?.step);
    }
    const module = addPresentationModule(b, b.path("."), target, optimize, render.module("wattle_render"), editor, text.module("wattle_text"), if (visual_layout) b.modules.get("wattle_text_visual").? else null);
    forward(b, "wattle_ui", module);
    if (visual_layout) {
        forward(b, "wattle_ui_display", module.import_table.get("wattle_ui_display").?);
        const field_proof = b.createModule(.{ .root_source_file = b.path("src/visual_field_test.zig"), .target = target, .optimize = optimize });
        field_proof.addImport("wattle_ui", module);
        field_proof.addImport("wattle_render", render.module("wattle_render"));
        field_proof.addImport("wattle_text", text.module("wattle_text"));
        field_proof.addImport("wattle_text_visual", b.modules.get("wattle_text_visual").?);
        field_proof.addImport("wattle_ui_composition", b.modules.get("wattle_ui_composition").?);
        field_proof.addImport("test_fonts", text.module("wattle_text_test_fonts"));
        field_proof.addAnonymousImport("caret.ttf", .{ .root_source_file = text.path("testdata/carets.ttf") });
        field_proof.addAnonymousImport("colour.ttf", .{ .root_source_file = text.path("testdata/colour.ttf") });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "wattle-ui-visual-field", .root_module = field_proof, .use_llvm = font_linker, .use_lld = font_linker })).step);
    }
    forward(b, "wattle_text", text.module("wattle_text"));
    forward(b, "wattle_text_test_fonts", text.module("wattle_text_test_fonts"));
    b.addNamedLazyPath("wattle_text_test_font", text.namedLazyPath("wattle_text_test_font"));
    forward(b, "wattle_render", render.module("wattle_render"));
    if (selection.vulkan()) forward(b, "wattle_render_vulkan_frame", render.module("wattle_render_vulkan_frame"));
    if (selection.gles()) forward(b, "wattle_render_gles", render.module("wattle_render_gles"));
    if (selection.d3d12()) forward(b, "wattle_render_d3d12", render.module("wattle_render_d3d12"));

    const icons = b.addModule("wattle_icons", .{
        .root_source_file = b.path("src/icons.zig"),
        .target = target,
        .optimize = optimize,
    });
    icons.addImport("wattle_render", render.module("wattle_render"));
    b.addNamedLazyPath("wattle_lucide_license", b.path("assets/icons/lucide/LICENSE"));
    b.addNamedLazyPath("wattle_feather_license", b.path("assets/icons/lucide/LICENSE-FEATHER"));
    for ([_][]const u8{
        "lucide_search.bin",        "lucide_x.bin",                "lucide_plus.bin",
        "lucide_chevron_right.bin", "lucide_chevron_up.bin",       "lucide_chevron_down.bin",
        "lucide_ellipsis.bin",      "lucide_minus.bin",            "lucide_pencil.bin",
        "devicon_git_original.bin", "devicon_neovim_original.bin", "lucide_layout_grid.bin",
        "lucide_clipboard.bin",     "lucide_bell.bin",             "wattle_video.bin",
        "wattle_stop.bin",          "wattle_hourglass.bin",
    }) |name| {
        icons.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("assets/icons/raster/{s}", .{name})) });
    }
    const icon_tests = b.addTest(.{ .root_module = icons, .use_llvm = false, .use_lld = false });
    const tests = b.addTest(.{ .root_module = module, .use_llvm = font_linker, .use_lld = font_linker });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(icon_tests).step);
    test_step.dependOn(&render.builder.top_level_steps.get("test").?.step);

    test_step.dependOn(&text.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&text.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&text.builder.top_level_steps.get("check").?.step);
    audit.dependOn(&render.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&render.builder.top_level_steps.get("check").?.step);
}

/// Exact pure grapheme editing and composition module identities.
pub const EditingModules = struct {
    grapheme: *std.Build.Module,
    composition: *std.Build.Module,
};

/// Compose pure editing over caller-selected scalar Editor and Unicode
/// modules. The caller supplies the package path and owns its test graph.
/// This factory registers no global module exports or foreign dependencies.
pub fn addGraphemeEditing(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, editor: *std.Build.Module, unicode: *std.Build.Module, test_step: *std.Build.Step) EditingModules {
    const grapheme = b.createModule(.{ .root_source_file = package_root.path(b, "src/grapheme_editor.zig"), .target = target, .optimize = optimize });
    grapheme.addImport("wattle_ui_editor", editor);
    grapheme.addImport("wattle_unicode", unicode);
    const composition = b.createModule(.{ .root_source_file = package_root.path(b, "src/composition.zig"), .target = target, .optimize = optimize });
    composition.addImport("wattle_ui_editor", editor);
    composition.addImport("wattle_unicode", unicode);
    for ([_]*std.Build.Module{ grapheme, composition }) |module|
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module, .use_llvm = false, .use_lld = false })).step);
    return .{ .grapheme = grapheme, .composition = composition };
}

/// Compose display-only projection over the exact selected Text
/// visual module, without a renderer or another Unicode identity.
pub fn addDisplayModule(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, visual: *std.Build.Module) *std.Build.Module {
    const display = b.createModule(.{ .root_source_file = package_root.path(b, "src/display.zig"), .target = target, .optimize = optimize });
    display.addImport("wattle_text_visual", visual);
    display.addImport("wattle_text", visual.import_table.get("wattle_text").?);
    display.addImport("wattle_unicode", visual.import_table.get("wattle_unicode").?);
    return display;
}

/// Compose the exact UI painter and components over already selected
/// renderer, editor and Text identities. An optional retained visual
/// module must borrow the same Text; its Unicode and display projection
/// are forwarded without selecting a second dependency graph. No exports
/// or dependency gates are registered by this factory.
pub fn addPresentationModule(b: *std.Build, package_root: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, renderer: *std.Build.Module, editor: *std.Build.Module, text: *std.Build.Module, visual: ?*std.Build.Module) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = package_root.path(b, "src/root.zig"), .target = target, .optimize = optimize });
    module.addImport("wattle_render", renderer);
    module.addImport("wattle_ui_editor", editor);
    module.addImport("wattle_text", text);
    module.addAnonymousImport("NotoSans-Regular.ttf", .{ .root_source_file = package_root.path(b, "assets/fonts/NotoSans-Regular.ttf") });
    if (visual) |value| {
        std.debug.assert(value.import_table.get("wattle_text").? == text);
        module.addImport("wattle_text_visual", value);
        module.addImport("wattle_unicode", value.import_table.get("wattle_unicode").?);
        module.addImport("wattle_ui_display", addDisplayModule(b, package_root, target, optimize, value));
    }
    return module;
}

fn forward(b: *std.Build, name: []const u8, module: *std.Build.Module) void {
    std.debug.assert(!b.modules.contains(name));
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    b.modules.put(b.allocator, name, module) catch @panic("OOM");
}

fn optimizeOption(b: *std.Build) std.builtin.OptimizeMode {
    if (b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode (default: ReleaseSafe)")) |mode| return mode;
    return switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
}
