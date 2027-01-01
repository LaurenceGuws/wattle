const std = @import("std");
const render_build = @import("wattle_render");
/// Exact Text-owned layout build factory for advanced composition.
pub const text_build = @import("wattle_text");
/// Exact UI-owned pure editing composition factory for advanced consumers.
pub const ui_build = @import("wattle_ui");
/// Exact Unicode-owned bidi build factory for advanced bounded consumers.
pub const unicode_build = @import("wattle_unicode");
const window_build = @import("wattle_window");
const drawing_bench = render_build.benchmark;
const zoo = @import("zoo/build_steps.zig");

/// Select independent child roots; UI includes the exact renderer it uses.
const Package = enum { render, image, unicode, text, ui, window, platform };

/// Forward selected child modules and their exact owned qualification graphs.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const selected: std.EnumSet(Package) = if (b.option([]const Package, "packages", "Selected packages (repeat -Dpackages=NAME; default all)")) |requested|
        .initMany(requested)
    else
        .full;
    const grapheme_editor = b.option(bool, "ui-grapheme-editor", "Include pure grapheme editing and composition") orelse false;
    if (grapheme_editor and !selected.contains(.ui)) render_build.Selection.refuse("ui-grapheme-editor requires UI");
    const ui_editor_only = b.option(bool, "ui-editor-only", "Select UI editing without presentation or font dependencies") orelse false;
    if (ui_editor_only and !selected.contains(.ui)) render_build.Selection.refuse("ui-editor-only requires the UI package");
    const text_bundled = b.option(bool, "text-bundled", "Build pinned FreeType/HarfBuzz for selected Text") orelse false;
    const full_ui = selected.contains(.ui) and !ui_editor_only;
    const text_selected = selected.contains(.text) or full_ui;
    const line_layout = b.option(bool, "text-line-layout", "Include bounded horizontal text layout") orelse text_selected;
    if (line_layout and !text_selected) render_build.Selection.refuse("text-line-layout requires Text or full UI");
    const editor_unicode = ui_editor_only and grapheme_editor;
    const unicode_selected = selected.contains(.unicode) or line_layout or editor_unicode;
    const visual_requested = b.option(bool, "text-visual-layout", "Include bounded mixed-direction visual line layout");
    const unicode_bidi = b.option(bool, "unicode-bidi", "Include the independent bidi ordering module") orelse (selected.contains(.unicode) or (visual_requested orelse false));
    if (unicode_bidi and !unicode_selected) render_build.Selection.refuse("unicode-bidi requires Unicode or text layout");
    const unicode_scripts = b.option(bool, "unicode-scripts", "Include the independent script property module") orelse (selected.contains(.unicode) or (visual_requested orelse false));
    if (unicode_scripts and !unicode_selected) render_build.Selection.refuse("unicode-scripts requires Unicode or text layout");
    const visual_layout = visual_requested orelse (line_layout and unicode_bidi and unicode_scripts);
    if (visual_layout and (!line_layout or !unicode_bidi or !unicode_scripts)) render_build.Selection.refuse("text-visual-layout requires segment layout, bidi and scripts");

    const selection = render_build.Selection.read(b, "renderer-backends");
    const window_dmabuf = b.option(bool, "window-dmabuf", "Include Zig-wire DMA-BUF protocol ownership") orelse false;
    selection.validate(target, selected.contains(.render) or (selected.contains(.ui) and !ui_editor_only));
    if (window_dmabuf and !selected.contains(.window))
        render_build.Selection.refuse("window-dmabuf requires the window package");
    const window_backends: window_build.BackendSet = b.option(window_build.BackendSet, "window-backends", "Included window implementations") orelse if (target.result.os.tag == .windows) .win32 else .all;
    const window_input = b.option(bool, "window-input", "Include input-enabled Wayland modules and tests") orelse (window_backends != .win32);

    const bench_options = drawing_bench.Options.read(b);
    var child_bench = bench_options;
    if (bench_options.workloads == .ui) child_bench.workloads = .synthetic;

    const test_step = b.step("test", "Run selected child tests");
    const audit = b.step("audit", "Audit root and selected child source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("utils"), b.path("zoo"), b.path("tools"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    const check = b.step("check", "Check root and selected child qualification");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
    if (b.graph.host.result.os.tag == .linux) {
        const process = b.lazyDependency("process_mod", .{ .target = b.graph.host, .optimize = .debug });
        const cli = b.lazyDependency("cli_mod", .{ .target = b.graph.host, .optimize = .debug });
        if (process != null and cli != null) {
            const release = b.createModule(.{ .root_source_file = b.path("tools/package_release.zig"), .target = b.graph.host, .optimize = .debug });
            release.addImport("debug", b.dependency("debug_mod", .{ .target = b.graph.host, .optimize = .debug }).module("debug"));
            release.addImport("process", process.?.module("process"));
            release.addImport("cli", cli.?.module("cli"));
            const executable = b.addExecutable(.{ .name = "wattle-package-release", .root_module = release, .use_llvm = false, .use_lld = false });
            b.step("package-release-build", "Build the native release packager").dependOn(&b.addInstallArtifact(executable, .{}).step);
            test_step.dependOn(&executable.step);
            test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = release, .use_llvm = false, .use_lld = false })).step);
        }
    }
    if (selected.contains(.ui)) {
        const ui = if (ui_editor_only)
            b.dependency("wattle_ui", .{ .target = target, .optimize = optimize, .@"editor-only" = true, .@"grapheme-editor" = grapheme_editor, .@"unicode-bidi" = unicode_bidi and editor_unicode, .@"unicode-scripts" = unicode_scripts and editor_unicode })
        else
            b.dependency("wattle_ui", .{ .target = target, .optimize = optimize, .@"text-bundled" = text_bundled, .@"text-line-layout" = line_layout, .@"text-visual-layout" = visual_layout, .@"grapheme-editor" = grapheme_editor, .@"unicode-bidi" = unicode_bidi and line_layout, .@"unicode-scripts" = unicode_scripts and line_layout, .backends = selection.backends, .@"vulkan-tests" = selection.vulkan_tests, .@"gles-tests" = selection.gles_tests, .@"d3d12-tests" = selection.d3d12_tests, .@"vulkan-wsi" = selection.wsi, .@"vulkan-dmabuf" = selection.dmabuf, .@"drawing-bench-workloads" = child_bench.workloads, .@"drawing-bench-out" = child_bench.out, .@"drawing-bench-repeats" = child_bench.repeats, .@"drawing-bench-hardware-counters" = child_bench.hardware_counters, .@"drawing-bench-frame-trace" = child_bench.frame_trace, .@"drawing-bench-cpu" = child_bench.cpu, .@"drawing-bench-controller-cpu" = child_bench.controller_cpu, .@"drawing-bench-baseline" = child_bench.baseline, .@"drawing-bench-reference" = child_bench.reference, .@"drawing-bench-cwd" = child_bench.cwd });
        compose(b, ui, test_step, audit, check, bench_options.workloads != .ui);
    }
    if (selected.contains(.render) and (!selected.contains(.ui) or ui_editor_only)) {
        const render = b.dependency("wattle_render", .{ .target = target, .optimize = optimize, .backends = selection.backends, .@"vulkan-tests" = selection.vulkan_tests, .@"gles-tests" = selection.gles_tests, .@"d3d12-tests" = selection.d3d12_tests, .@"vulkan-wsi" = selection.wsi, .@"vulkan-dmabuf" = selection.dmabuf, .@"drawing-bench-workloads" = child_bench.workloads, .@"drawing-bench-out" = child_bench.out, .@"drawing-bench-repeats" = child_bench.repeats, .@"drawing-bench-hardware-counters" = child_bench.hardware_counters, .@"drawing-bench-frame-trace" = child_bench.frame_trace, .@"drawing-bench-cpu" = child_bench.cpu, .@"drawing-bench-controller-cpu" = child_bench.controller_cpu, .@"drawing-bench-baseline" = child_bench.baseline, .@"drawing-bench-reference" = child_bench.reference, .@"drawing-bench-cwd" = child_bench.cwd });
        compose(b, render, test_step, audit, check, bench_options.workloads != .ui);
    }
    // Full UI forwards the one Unicode identity used by its layout.
    // Otherwise select the local authoritative child once for the root.
    const unicode = if (unicode_selected and !(full_ui and line_layout) and !editor_unicode)
        b.dependency("wattle_unicode", .{ .target = target, .optimize = optimize, .bidi = unicode_bidi, .scripts = unicode_scripts })
    else
        null;
    if (unicode) |child| {
        compose(b, child, test_step, audit, check, false);
        if (child.builder.top_level_steps.get("generate-build")) |step| b.step("unicode-generate-build", step.description).dependOn(&step.step);
    }
    if (selected.contains(.text) and !full_ui) {
        const text = b.dependency("wattle_text", .{ .target = target, .optimize = optimize, .bundled = text_bundled, .@"line-layout" = false });
        compose(b, text, test_step, audit, check, false);
        if (line_layout) {
            const line = text_build.addLineModule(b, text.path("."), target, optimize, text.module("wattle_text"), b.modules.get("wattle_unicode").?);
            test_step.dependOn(text_build.addLineProof(b, text.path("."), target, optimize, line, text.module("wattle_text"), text.module("wattle_text_test_fonts")));
            if (visual_layout) {
                const visual = text_build.addVisualModule(b, text.path("."), target, optimize, line, b.modules.get("wattle_unicode_bidi").?, b.modules.get("wattle_unicode_script").?);
                test_step.dependOn(text_build.addVisualProof(b, text.path("."), target, optimize, visual, text.module("wattle_text_test_fonts")));
            }
        }
    }
    if (selected.contains(.image)) {
        const image = b.dependency("wattle_image", .{ .target = target, .optimize = optimize });
        compose(b, image, test_step, audit, check, false);
    }
    const sim_step = b.step("sim", "Build the private Window simulator");
    if (selected.contains(.window)) {
        const window = b.dependency("wattle_window", .{ .target = target, .optimize = optimize, .backends = window_backends, .input = window_input, .dmabuf = window_dmabuf });
        compose(b, window, test_step, audit, check, false);
        sim_step.dependOn(&window.builder.top_level_steps.get("sim").?.step);
        b.step("window-bench-build", "Build selected window benchmark").dependOn(&window.builder.top_level_steps.get("bench-build").?.step);
    } else {
        sim_step.dependOn(&b.addFail("Simulation requires the Window package").step);
    }
    if (selected.contains(.platform)) {
        const platform = b.dependency("wattle_platform", .{ .target = target, .optimize = optimize });
        compose(b, platform, test_step, audit, check, false);
    }
    if (bench_options.workloads == .ui) {
        drawing_bench.addSteps(b, target, optimize, b.path("wattle-render/bench"), b.path("utils"), b.path("zoo/ui_benchmark.zig"), bench_options);
    }
    zoo.addSteps(b, target, optimize, test_step, selection.vulkan_tests, selection.gles_tests, selection.d3d12_tests, selection.compute(), selection.wsi, selection.dmabuf and window_dmabuf);
    const clipboard_step = b.step("clipboard-test", "Run selected integrated clipboard wire and ownership proofs");
    if (b.modules.get("wattle_platform")) |platform| {
        const socket_proof = b.createModule(.{ .root_source_file = b.path("wattle-window/src/socket_test_support.zig"), .target = target, .optimize = optimize });
        for ([_][]const u8{ "native", "libwayland" }) |lane| {
            const window = b.modules.get(if (std.mem.eql(u8, lane, "native")) "wattle_window" else "wattle_window_libwayland") orelse continue;
            for ([_]bool{ false, true }) |primary| {
                const clipboard_test = b.createModule(.{ .root_source_file = b.path("zoo/clipboard_tests.zig"), .target = target, .optimize = optimize });
                clipboard_test.addImport("wattle_platform", platform);
                clipboard_test.addImport("window", window);
                clipboard_test.addImport("socket-proof", socket_proof);
                const options = b.addOptions();
                options.addOption(bool, "primary", primary);
                clipboard_test.addOptions("selection-options", options);
                const run = b.addRunArtifact(b.addTest(.{ .name = b.fmt("{s}-{s}-tests", .{ if (primary) "primary" else "clipboard", lane }), .root_module = clipboard_test, .use_llvm = false, .use_lld = false }));
                run.has_side_effects = true;
                test_step.dependOn(&run.step);
                clipboard_step.dependOn(&run.step);
            }
        }
    }
    if (target.result.os.tag == .windows) {
        clipboard_step.dependOn(&b.top_level_steps.get("zoo-win32-test").?.step);
    } else if (b.modules.get("wattle_platform") == null or (b.modules.get("wattle_window") == null and b.modules.get("wattle_window_libwayland") == null)) {
        clipboard_step.dependOn(&b.addFail("Clipboard tests require Platform and input-enabled Window").step);
    }
    if (target.result.os.tag == .linux) {
        const debug_dep = b.dependency("debug_mod", .{ .target = target, .optimize = optimize });
        test_step.dependOn(&debug_dep.builder.top_level_steps.get("test").?.step);
    }
}

fn compose(b: *std.Build, child: *std.Build.Dependency, test_step: *std.Build.Step, audit: *std.Build.Step, check: *std.Build.Step, forward_drawing: bool) void {
    // Child exports own module identity. A collision is a graph defect,
    // not permission to replace a module with an equivalent second copy.
    var modules = child.builder.modules.iterator();
    while (modules.next()) |entry| {
        std.debug.assert(!b.modules.contains(entry.key_ptr.*));
        // zig-audit: acknowledge panic
        // reason: Build configuration cannot recover from allocation failure.
        b.modules.put(b.allocator, entry.key_ptr.*, entry.value_ptr.*) catch @panic("OOM");
    }
    for (child.builder.named_lazy_paths.keys(), child.builder.named_lazy_paths.values()) |name, path| {
        b.addNamedLazyPath(name, path);
    }
    if (forward_drawing) {
        for ([_][]const u8{ "drawing-bench-build", "drawing-bench" }) |name| {
            if (child.builder.top_level_steps.get(name)) |step|
                b.step(name, step.description).dependOn(&step.step);
        }
    }
    if (child.builder.top_level_steps.get("d3d12-test-build")) |proof| {
        b.step("d3d12-test-build", proof.description).dependOn(&proof.step);
    }
    if (child.builder.top_level_steps.get("vulkan-bench-build")) |bench| {
        b.step("vulkan-bench-build", "Build matched CPU and Vulkan sampling benchmarks").dependOn(&bench.step);
        b.step("vulkan-bench", "Measure matched CPU and Vulkan sampling").dependOn(&child.builder.top_level_steps.get("vulkan-bench").?.step);
    }
    test_step.dependOn(&child.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&child.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&child.builder.top_level_steps.get("check").?.step);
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
