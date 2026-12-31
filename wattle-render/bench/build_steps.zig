const std = @import("std");

/// Workload selection for the isolated renderer or root-owned UI scene.
pub const Workloads = enum { all, synthetic, core, fractional, wallpaper, ui };

/// Exact caller options forwarded to the owner of the selected workload.
pub const Options = struct {
    workloads: Workloads,
    out: ?[]const u8,
    repeats: u32,
    hardware_counters: bool,
    frame_trace: bool,
    cpu: ?u32,
    controller_cpu: ?u32,
    baseline: ?[]const u8,
    reference: ?[]const u8,
    cwd: std.Build.LazyPath,

    /// Read measurement policy once at the invocation root.
    pub fn read(b: *std.Build) Options {
        return .{
            .workloads = b.option(Workloads, "drawing-bench-workloads", "Benchmark workload subset (default: synthetic)") orelse .synthetic,
            .out = b.option([]const u8, "drawing-bench-out", "Fresh evidence directory (default: unique zig-out/bench/render run)"),
            .frame_trace = b.option(bool, "drawing-bench-frame-trace", "Capture a separate native draw-call timeline") orelse false,
            .hardware_counters = b.option(bool, "drawing-bench-hardware-counters", "Observe user-mode main-thread hardware counters") orelse false,
            .repeats = b.option(u32, "drawing-bench-repeats", "Timing repetitions per workload/backend (1..20, default 5)") orelse 5,
            .cpu = b.option(u32, "drawing-bench-cpu", "Logical CPU for benchmark processes"),
            .controller_cpu = b.option(u32, "drawing-bench-controller-cpu", "Logical CPU for the measurement controller"),
            .baseline = b.option([]const u8, "drawing-bench-baseline", "Frozen Wattle benchmark executable for exact-pixel A/B"),
            .reference = b.option([]const u8, "drawing-bench-reference", "Frozen comparison executable; report pixel differences without requiring equality"),
            .cwd = b.option(std.Build.LazyPath, "drawing-bench-cwd", "Owning measurement invocation directory") orelse b.path("."),
        };
    }
};

/// Add opt-in drawing measurements; the composition root may supply a UI workload.
pub fn addSteps(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    bench_dir: std.Build.LazyPath,
    utils_dir: std.Build.LazyPath,
    ui_source: ?std.Build.LazyPath,
    options: Options,
) void {
    const render_module = b.modules.get("wattle_render") orelse return;
    const ui_module = b.modules.get("wattle_ui");
    if (target.result.os.tag != .linux or b.graph.host.result.os.tag != .linux or
        target.result.cpu.arch != b.graph.host.result.cpu.arch) return;
    const workloads = options.workloads;
    const compile = b.step("drawing-bench-build", "Compile the selected LLVM benchmark executable");
    if (workloads == .ui and (ui_module == null or ui_source == null)) {
        compile.dependOn(&b.addFail("UI benchmark requires the ui package selection").step);
        b.step("drawing-bench", "Measure Wattle CPU, full RAM accounting and pixels").dependOn(compile);
        return;
    }
    const runner = measurementCommand(b, target, optimize, bench_dir, utils_dir) orelse return;
    compile.dependOn(&runner.producer.?.step);
    runner.setCwd(options.cwd);
    const root = b.createModule(.{
        .root_source_file = if (workloads == .ui) ui_source.? else bench_dir.path(b, "main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
    });
    root.addImport("wattle_render", render_module);
    root.addImport("harness", b.createModule(.{ .root_source_file = utils_dir.path(b, "harness.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "debug", .module = b.dependency("debug_mod", .{ .target = target, .optimize = optimize }).module("debug") }} }));
    if (workloads == .ui) root.addImport("wattle_ui", ui_module.?);
    const exe = b.addExecutable(.{
        .name = "native-bench",
        .root_module = root,
        .use_llvm = optimize != .debug,
        .use_lld = false,
    });
    compile.dependOn(&exe.step);
    runner.addArtifactArg2(exe, .{});
    if (options.hardware_counters) runner.addArg("--hardware-counters");
    if (options.frame_trace) runner.addArg("--frame-trace");
    if (options.out) |out| runner.addArgs(&.{ "--out", out });
    runner.addArgs(&.{ "--workloads", @tagName(workloads), "--repeats", b.fmt("{d}", .{options.repeats}) });
    if (options.cpu) |cpu| runner.addArgs(&.{ "--cpu", b.fmt("{d}", .{cpu}) });
    if (options.controller_cpu) |cpu| runner.addArgs(&.{ "--controller-cpu", b.fmt("{d}", .{cpu}) });
    if (options.baseline) |baseline| runner.addArgs(&.{ "--baseline-native", baseline });
    if (options.reference) |reference| runner.addArgs(&.{ "--reference", reference });
    const bench = b.step("drawing-bench", "Measure Wattle CPU, full RAM accounting and pixels");
    bench.dependOn(compile);
    bench.dependOn(&runner.step);
}

/// Use the same measurement runner and exact compiler/target metadata for
/// each renderer workload family.
pub fn measurementModule(b: *std.Build, bench_dir: std.Build.LazyPath, utils_dir: std.Build.LazyPath) ?*std.Build.Module {
    const process = b.lazyDependency("process_mod", .{ .target = b.graph.host, .optimize = .debug });
    const cli = b.lazyDependency("cli_mod", .{ .target = b.graph.host, .optimize = .debug });
    const process_module = (process orelse return null).module("process");
    const cli_module = (cli orelse return null).module("cli");
    const shared = b.createModule(.{ .root_source_file = utils_dir.path(b, "measurement.zig"), .target = b.graph.host, .optimize = .debug });
    shared.addImport("process", process_module);
    shared.addImport("debug", b.dependency("debug_mod", .{ .target = b.graph.host, .optimize = .debug }).module("debug"));
    const root = b.createModule(.{ .root_source_file = bench_dir.path(b, "measure.zig"), .target = b.graph.host, .optimize = .debug });
    root.addImport("measurement", shared);
    root.addImport("process", process_module);
    root.addImport("cli", cli_module);
    return root;
}

/// Create the native controller invocation and forward exact workload compiler metadata.
pub fn measurementCommand(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, bench_dir: std.Build.LazyPath, utils_dir: std.Build.LazyPath) ?*std.Build.Step.Run {
    const root = measurementModule(b, bench_dir, utils_dir) orelse return null;
    const exe = b.addExecutable(.{ .name = "wattle-measure", .root_module = root, .use_llvm = false, .use_lld = false });
    const runner = b.addRunArtifact(exe);
    runner.addArg("--fixture-dir");
    runner.addDirectoryArg(bench_dir.path(b, "fixtures"));
    runner.setCwd(b.path("."));
    runner.has_side_effects = true;
    runner.addArgs(&.{ "--zig", b.graph.zig_exe, "--optimize", @tagName(optimize) });
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    const triple = target.query.zigTriple(b.allocator) catch @panic("OOM");
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    const cpu_query = target.query.serializeCpuAlloc(b.allocator) catch @panic("OOM");
    runner.addArgs(&.{ "--target", triple, "--cpu-query", cpu_query, "--cpu-model", target.result.cpu.model.name });
    return runner;
}
