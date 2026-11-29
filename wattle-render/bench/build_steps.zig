const std = @import("std");

/// Add opt-in drawing measurements; the composition root may supply a UI workload.
pub fn addSteps(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    bench_dir: std.Build.LazyPath,
    utils_dir: std.Build.LazyPath,
    ui_source: ?std.Build.LazyPath,
) void {
    const native_module = b.modules.get("wattle_render") orelse return;
    const ui_module = b.modules.get("wattle_ui");
    if (target.result.os.tag != .linux or b.graph.host.result.os.tag != .linux or
        target.result.cpu.arch != b.graph.host.result.cpu.arch) return;
    const workloads = b.option(enum { all, synthetic, core, fractional, wallpaper, ui }, "drawing-bench-workloads", "Benchmark workload subset (default: synthetic)") orelse .synthetic;
    const compile = b.step("drawing-bench-build", "Compile the selected native LLVM benchmark executable");
    if (workloads == .ui and (ui_module == null or ui_source == null)) {
        compile.dependOn(&b.addFail("UI benchmark requires the ui package selection").step);
        b.step("drawing-bench", "Measure native CPU, full RAM accounting and pixels").dependOn(compile);
        return;
    }
    const runner = measurementCommand(b, target, optimize, bench_dir);
    const root = b.createModule(.{
        .root_source_file = if (workloads == .ui) ui_source.? else bench_dir.path(b, "main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
    });
    root.addImport("wattle_render", native_module);
    root.addImport("harness", b.createModule(.{ .root_source_file = utils_dir.path(b, "harness.zig"), .target = target, .optimize = optimize }));
    if (workloads == .ui) root.addImport("wattle_ui", ui_module.?);
    const exe = b.addExecutable(.{
        .name = "native-bench",
        .root_module = root,
        .use_llvm = true,
        .use_lld = false,
    });
    compile.dependOn(&exe.step);
    runner.addArtifactArg2(exe, .{});
    if (b.option([]const u8, "drawing-bench-out", "Fresh evidence directory (default: unique zig-out/bench/render run)")) |out| {
        runner.addArgs(&.{ "--out", out });
    }

    runner.addArgs(&.{ "--workloads", @tagName(workloads) });
    const repeats = b.option(u32, "drawing-bench-repeats", "Timing repetitions per workload/backend (1..20, default 5)") orelse 5;
    runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{repeats}) });
    if (b.option(u32, "drawing-bench-cpu", "Logical CPU for benchmark processes")) |cpu| {
        runner.addArgs(&.{ "--cpu", b.fmt("{d}", .{cpu}) });
    }
    if (b.option(u32, "drawing-bench-controller-cpu", "Logical CPU for the measurement controller")) |cpu| {
        runner.addArgs(&.{ "--controller-cpu", b.fmt("{d}", .{cpu}) });
    }
    if (b.option([]const u8, "drawing-bench-baseline", "Frozen native benchmark executable for exact-pixel A/B")) |baseline| {
        runner.addArgs(&.{ "--baseline-native", baseline });
    }
    if (b.option([]const u8, "drawing-bench-reference", "Frozen comparison executable; report pixel differences without requiring equality")) |reference| {
        runner.addArgs(&.{ "--reference", reference });
    }
    const bench = b.step("drawing-bench", "Measure native CPU, full RAM accounting and pixels");
    bench.dependOn(compile);
    bench.dependOn(&runner.step);
}

/// Use the same measurement runner and exact compiler/target metadata for
/// each renderer workload family.
pub fn measurementCommand(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, bench_dir: std.Build.LazyPath) *std.Build.Step.Run {
    const runner = b.addSystemCommand(&.{ "python3", "-B" });
    runner.addFileArg(bench_dir.path(b, "measure.py"));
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
