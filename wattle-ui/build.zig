const std = @import("std");
const render_build = @import("wattle_render");
const text_build = @import("wattle_text");

/// The exact renderer build-selection vocabulary, not a second selector.
pub const BackendSet = render_build.BackendSet;

/// Export native UI, the exact renderer module and the exact Text module.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    // The editing mechanism has no renderer, font or platform imports.
    const editor_only = b.option(bool, "editor-only", "Select only the dependency-free UI editor") orelse false;
    const editor = b.addModule("wattle_ui_editor", .{
        .root_source_file = b.path("src/editor.zig"),
        .target = target,
        .optimize = optimize,
    });
    const editor_tests = b.addTest(.{ .name = "wattle-ui-editor", .root_module = editor, .use_llvm = true, .use_lld = false });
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
    if (editor_only) return;
    const selection = render_build.Selection.read(b, "backends");
    selection.validate(target, true);
    const bench_options = render_build.benchmark.Options.read(b);
    const render = b.dependency("wattle_render", .{ .target = target, .optimize = optimize, .backends = selection.backends, .@"vulkan-tests" = selection.vulkan_tests, .@"vulkan-wsi" = selection.wsi, .@"vulkan-dmabuf" = selection.dmabuf, .@"drawing-bench-workloads" = bench_options.workloads, .@"drawing-bench-out" = bench_options.out, .@"drawing-bench-repeats" = bench_options.repeats, .@"drawing-bench-cpu" = bench_options.cpu, .@"drawing-bench-controller-cpu" = bench_options.controller_cpu, .@"drawing-bench-baseline" = bench_options.baseline, .@"drawing-bench-reference" = bench_options.reference, .@"drawing-bench-cwd" = bench_options.cwd });
    for ([_][]const u8{ "drawing-bench-build", "drawing-bench" }) |name| {
        if (render.builder.top_level_steps.get(name)) |step|
            b.step(name, step.description).dependOn(&step.step);
    }
    if (selection.gpu()) {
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
    if (visual_layout and (!line_layout or !unicode_bidi or !unicode_scripts)) render_build.Selection.refuse("text-visual-layout requires segment layout, bidi and scripts");

    if (line_layout) {
        const unicode = b.dependency("wattle_unicode", .{ .target = target, .optimize = optimize, .bidi = unicode_bidi, .scripts = unicode_scripts });
        const shared = unicode.module("wattle_unicode");
        forward(b, "wattle_unicode", shared);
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
    const font = b.path("assets/fonts/NotoSans-Regular.ttf");

    const module = b.addModule("wattle_ui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("wattle_render", render.module("wattle_render"));
    module.addImport("wattle_ui_editor", editor);
    module.addImport("wattle_text", text.module("wattle_text"));
    forward(b, "wattle_text", text.module("wattle_text"));
    forward(b, "wattle_text_test_fonts", text.module("wattle_text_test_fonts"));
    b.addNamedLazyPath("wattle_text_test_font", text.namedLazyPath("wattle_text_test_font"));
    module.addAnonymousImport("NotoSans-Regular.ttf", .{ .root_source_file = font });
    forward(b, "wattle_render", render.module("wattle_render"));
    if (selection.gpu()) forward(b, "wattle_render_vulkan_frame", render.module("wattle_render_vulkan_frame"));

    const icons = b.addModule("wattle_icons", .{
        .root_source_file = b.path("src/icons.zig"),
        .target = target,
        .optimize = optimize,
    });
    icons.addImport("wattle_render", render.module("wattle_render"));
    for ([_][]const u8{
        "lucide_search.bin",        "lucide_x.bin",                "lucide_plus.bin",
        "lucide_chevron_right.bin", "lucide_chevron_up.bin",       "lucide_chevron_down.bin",
        "lucide_ellipsis.bin",      "lucide_minus.bin",            "lucide_pencil.bin",
        "devicon_git_original.bin", "devicon_neovim_original.bin",
    }) |name| {
        icons.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("assets/icons/raster/{s}", .{name})) });
    }
    const icon_tests = b.addTest(.{ .root_module = icons, .use_llvm = true, .use_lld = false });
    const tests = b.addTest(.{ .root_module = module, .use_llvm = true, .use_lld = false });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(icon_tests).step);
    test_step.dependOn(&render.builder.top_level_steps.get("test").?.step);

    test_step.dependOn(&text.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&text.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&text.builder.top_level_steps.get("check").?.step);
    audit.dependOn(&render.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&render.builder.top_level_steps.get("check").?.step);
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
