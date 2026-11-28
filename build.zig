const std = @import("std");
const ui_build = @import("wattle_ui");

/// Export the exact native UI, render, icons and image modules.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const backends = b.option(ui_build.BackendSet, "backends", "Included renderer backends (default: all qualified, currently cpu)") orelse .all;
    const ui = b.dependency("wattle_ui", .{ .target = target, .optimize = optimize, .backends = backends });
    for ([_][]const u8{ "wattle_ui", "wattle_render", "wattle_icons" }) |name| {
        std.debug.assert(!b.modules.contains(name));
        // zig-audit: acknowledge panic
        // reason: Build configuration cannot recover from allocation failure.
        b.modules.put(b.allocator, name, ui.module(name)) catch @panic("OOM");
    }
    const image = b.dependency("wattle_image", .{ .target = target, .optimize = optimize });
    std.debug.assert(!b.modules.contains("wattle_image"));
    // zig-audit: acknowledge panic
    // reason: Build configuration cannot recover from allocation failure.
    b.modules.put(b.allocator, "wattle_image", image.module("wattle_image")) catch @panic("OOM");
    const test_step = b.step("test", "Run native UI, renderer and image tests");
    const audit = b.step("audit", "Audit owned Zig source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);
    const format = b.addFmt(.{ .paths = &.{ b.path("bench"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    const check = b.step("check", "Check formatting, audit, and test");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    // Child-owned gates retain the exact module and proof identities.
    test_step.dependOn(&ui.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&ui.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&ui.builder.top_level_steps.get("check").?.step);
    test_step.dependOn(&image.builder.top_level_steps.get("test").?.step);
    audit.dependOn(&image.builder.top_level_steps.get("audit").?.step);
    check.dependOn(&image.builder.top_level_steps.get("check").?.step);
    b.default_step = test_step;
    // Host-side /proc measurement is deliberately opt-in, not a test gate.
    if (target.result.os.tag == .linux and b.graph.host.result.os.tag == .linux and
        target.result.cpu.arch == b.graph.host.result.cpu.arch)
    {
        addBenchmarks(b, target, optimize, ui.module("wattle_render"), ui.module("wattle_ui"));
    }
}

fn addBenchmarks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    native_module: *std.Build.Module,
    ui_module: *std.Build.Module,
) void {
    const workloads = b.option(enum { all, synthetic, core, fractional, wallpaper, ui }, "bench-workloads", "Benchmark workload subset (default: synthetic)") orelse .synthetic;
    const compile = b.step("bench-build", "Compile the selected native LLVM benchmark executable");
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
    if (workloads == .ui) root.addImport("wattle_ui", ui_module);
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
