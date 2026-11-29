const std = @import("std");
const render_build = @import("wattle_render");

/// Select independent child roots; UI includes the exact renderer it uses.
const Package = enum { render, image, ui, window };
const WindowBackends = enum { all, native, libwayland };

/// Forward selected child modules and their exact owned qualification graphs.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const requested: []const Package = b.option([]const Package, "packages", "Selected packages (repeat -Dpackages=NAME; default all)") orelse &.{ .render, .image, .ui, .window };
    var selected: std.EnumSet(Package) = .empty;
    for (requested) |pkg| selected.insert(pkg);
    const renderer_backends = b.option(render_build.BackendSet, "renderer-backends", "Included renderer backends") orelse .all;
    const window_backends = b.option(WindowBackends, "window-backends", "Included Wayland transports") orelse .all;
    const window_input = b.option(bool, "window-input", "Include window input/XKB modules and tests") orelse true;

    const test_step = b.step("test", "Run selected child tests");
    const audit = b.step("audit", "Audit root and selected child source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("bench"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    const check = b.step("check", "Check root and selected child qualification");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = test_step;

    var render_module: ?*std.Build.Module = null;
    var ui_module: ?*std.Build.Module = null;
    if (selected.contains(.ui)) {
        const ui = b.dependency("wattle_ui", .{ .target = target, .optimize = optimize, .backends = renderer_backends });
        for ([_][]const u8{ "wattle_ui", "wattle_render", "wattle_icons" }) |name| forward(b, name, ui.module(name));
        compose(ui, test_step, audit, check);
        render_module = ui.module("wattle_render");
        ui_module = ui.module("wattle_ui");
    } else if (selected.contains(.render)) {
        const render = b.dependency("wattle_render", .{ .target = target, .optimize = optimize, .backends = renderer_backends });
        render_module = render.module("wattle_render");
        forward(b, "wattle_render", render_module.?);
        compose(render, test_step, audit, check);
    }
    if (selected.contains(.image)) {
        const image = b.dependency("wattle_image", .{ .target = target, .optimize = optimize });
        forward(b, "wattle_image", image.module("wattle_image"));
        compose(image, test_step, audit, check);
    }
    if (selected.contains(.window)) {
        const window = b.dependency("wattle_window", .{ .target = target, .optimize = optimize, .backends = window_backends, .input = window_input });
        if (window_backends != .libwayland) {
            forward(b, "wattle_window_native_cpu", window.module("wattle_window_native_cpu"));
            if (window_input) forward(b, "wattle_window_native", window.module("wattle_window_native"));
        }
        if (window_backends != .native) {
            forward(b, "wattle_window_libwayland_cpu", window.module("wattle_window_libwayland_cpu"));
            if (window_input) forward(b, "wattle_window_libwayland", window.module("wattle_window_libwayland"));
        }
        forward(b, "wattle_window_test_support", window.module("wattle_window_test_support"));
        compose(window, test_step, audit, check);
        test_step.dependOn(&window.builder.top_level_steps.get("sim-test").?.step);
        check.dependOn(&window.builder.top_level_steps.get("vendor-check").?.step);
        // The child owns every diagnostic executable and benchmark; root
        // only forwards their opt-in build steps, never launches a fixture.
        b.step("window-sim", "Build selected window simulator").dependOn(&window.builder.top_level_steps.get("sim").?.step);
        b.step("window-bench-build", "Build selected window benchmark").dependOn(&window.builder.top_level_steps.get("bench").?.step);
    }
    if (render_module) |render| {
        // Host-side measurement is deliberately opt-in, not a test gate.
        if (target.result.os.tag == .linux and b.graph.host.result.os.tag == .linux and
            target.result.cpu.arch == b.graph.host.result.cpu.arch)
        {
            addBenchmarks(b, target, optimize, render, ui_module);
        }
    }
}

fn forward(b: *std.Build, name: []const u8, module: *std.Build.Module) void {
    std.debug.assert(!b.modules.contains(name));
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    b.modules.put(b.allocator, name, module) catch @panic("OOM");
}

fn compose(child: *std.Build.Dependency, test_step: *std.Build.Step, audit: *std.Build.Step, check: *std.Build.Step) void {
    test_step.dependOn(&child.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&child.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&child.builder.top_level_steps.get("check").?.step);
}

fn addBenchmarks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    native_module: *std.Build.Module,
    ui_module: ?*std.Build.Module,
) void {
    const workloads = b.option(enum { all, synthetic, core, fractional, wallpaper, ui }, "bench-workloads", "Benchmark workload subset (default: synthetic)") orelse .synthetic;
    const compile = b.step("bench-build", "Compile the selected native LLVM benchmark executable");
    if (workloads == .ui and ui_module == null) {
        compile.dependOn(&b.addFail("UI benchmark requires the ui package selection").step);
        b.step("bench", "Measure native CPU, full RAM accounting and pixels").dependOn(compile);
        return;
    }
    const runner = b.addSystemCommand(&.{ "python3", "-B" });
    runner.addFileArg(b.path("bench/measure.py"));
    runner.setCwd(b.path("."));
    runner.has_side_effects = true;
    const root = b.createModule(.{
        .root_source_file = b.path(if (workloads == .ui) "bench/ui.zig" else "bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
    });
    root.addImport("wattle_render", native_module);
    if (workloads == .ui) root.addImport("wattle_ui", ui_module.?);
    const exe = b.addExecutable(.{
        .name = "native-bench",
        .root_module = root,
        .use_llvm = true,
        .use_lld = false,
    });
    compile.dependOn(&exe.step);
    runner.addArtifactArg2(exe, .{});
    runner.addArgs(&.{ "--zig", b.graph.zig_exe, "--optimize", @tagName(optimize) });
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    const triple = target.query.zigTriple(b.allocator) catch @panic("OOM");
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    const cpu_query = target.query.serializeCpuAlloc(b.allocator) catch @panic("OOM");
    runner.addArgs(&.{ "--target", triple, "--cpu-query", cpu_query, "--cpu-model", target.result.cpu.model.name });
    if (b.option([]const u8, "bench-out", "Fresh evidence directory (default: unique zig-out/bench run)")) |out| {
        runner.addArgs(&.{ "--out", out });
    }

    runner.addArgs(&.{ "--workloads", @tagName(workloads) });
    const repeats = b.option(u32, "bench-repeats", "Timing repetitions per workload/backend (1..20, default 5)") orelse 5;
    runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{repeats}) });
    if (b.option(u32, "bench-cpu", "Logical CPU for benchmark processes")) |cpu| {
        runner.addArgs(&.{ "--cpu", b.fmt("{d}", .{cpu}) });
    }
    if (b.option(u32, "bench-controller-cpu", "Logical CPU for the measurement controller")) |cpu| {
        runner.addArgs(&.{ "--controller-cpu", b.fmt("{d}", .{cpu}) });
    }
    if (b.option([]const u8, "bench-baseline", "Frozen native benchmark executable for exact-pixel A/B")) |baseline| {
        runner.addArgs(&.{ "--baseline-native", baseline });
    }
    if (b.option([]const u8, "bench-reference", "Frozen comparison executable; report pixel differences without requiring equality")) |reference| {
        runner.addArgs(&.{ "--reference", reference });
    }
    const bench = b.step("bench", "Measure native CPU, full RAM accounting and pixels");
    bench.dependOn(compile);
    bench.dependOn(&runner.step);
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
