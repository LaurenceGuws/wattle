const std = @import("std");
/// Compile only the selected transport implementations.
pub const Backends = enum { all, native, libwayland };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const backends = b.option(Backends, "backends", "Included transport modules") orelse .all;
    const dep = b.dependency("wayland", .{ .target = target, .optimize = optimize });
    const protocols = @import("wayland").addProtocols(b, dep, .{
        .target = target,
        .optimize = optimize,
        .extra = &.{
            b.path("protocols/wlr-layer-shell-unstable-v1.xml"),
            dep.namedLazyPath("wayland-protocols").path(b, "stable/viewporter/viewporter.xml"),
            dep.namedLazyPath("wayland-protocols").path(b, "staging/fractional-scale/fractional-scale-v1.xml"),
            dep.namedLazyPath("wayland-protocols").path(b, "stable/tablet/tablet-v2.xml"),
            dep.namedLazyPath("wayland-protocols").path(b, "staging/cursor-shape/cursor-shape-v1.xml"),
            dep.namedLazyPath("wayland-protocols").path(b, "unstable/text-input/text-input-unstable-v3.xml"),
        },
    });
    // Export the pinned protocol XML needed by existing C consumers.
    b.addNamedLazyPath("xdg-shell.xml", dep.namedLazyPath("wayland-protocols").path(b, "stable/xdg-shell/xdg-shell.xml"));
    const input_enabled = b.option(bool, "input", "Include input/XKB modules and tests") orelse true;
    const test_step = b.step("test", "Run the selected window/transport qualification graph");
    const vendor_check = b.step("vendor-check", "Compile pinned vendor qualification");
    vendor_check.dependOn(&dep.builder.top_level_steps.get("check").?.step);
    const resources = b.createModule(.{ .root_source_file = b.path("resources.zig"), .target = target, .optimize = optimize });
    const socket_proof = b.addModule("wattle_window_test_support", .{ .root_source_file = b.path("socket_proof.zig"), .target = target, .optimize = optimize });
    const xkb = if (input_enabled) b.addTranslateC(.{ .root_source_file = b.path("input_abi.h"), .target = target, .optimize = optimize }) else null;
    if (xkb) |translation| translation.linkSystemLibrary("xkbcommon", .{});
    const input_abi = if (xkb) |translation| translation.createModule() else null;
    const wire = dep.module("protocol");
    const native = dep.module("client");
    const model = b.createModule(.{ .root_source_file = b.path("model_api.zig"), .target = target, .optimize = optimize });
    model.addImport("wire", wire);
    model.addImport("protocols", protocols);
    model.addImport("resources", resources);
    // Zig requires each source file to belong to one module per binary.
    // Copy only the thin entrypoint templates to distinct generated paths;
    // the semantic implementation and protocol types have one identity.
    const entries = b.addWriteFiles();
    if (backends != .libwayland) {
        addConsumerModules(b, target, optimize, "native", native, wire, protocols, input_abi, model, entries);
        test_step.dependOn(&dep.builder.top_level_steps.get("test").?.step);
        for ([_]bool{ false, true }) |libc| {
            const m = testModule(b, "transport_test.zig", target, optimize, native, wire, protocols, libc, resources);
            m.addImport("socket-proof", socket_proof);
            addTest(b, test_step, m);
        }
        addTest(b, test_step, testModule(b, "window_test.zig", target, optimize, native, wire, protocols, false, resources));
        const immutable_test = testModule(b, "immutable_test.zig", target, optimize, native, wire, protocols, false, resources);
        immutable_test.addImport("socket-proof", socket_proof);
        addTest(b, test_step, immutable_test);
        if (input_abi) |abi| {
            const m = testModule(b, "input_test.zig", target, optimize, native, wire, protocols, true, resources);
            m.addImport("input-abi", abi);
            m.addImport("socket-proof", socket_proof);
            m.linkSystemLibrary("xkbcommon", .{});
            addTest(b, test_step, m);
            addImeTest(b, test_step, target, optimize, native, wire, protocols, socket_proof, abi, false, resources);
        }
    }
    if (backends != .native) {
        const abi = b.addTranslateC(.{ .root_source_file = b.path("role_abi.h"), .target = target, .optimize = optimize });
        abi.addIncludePath(b.path("."));
        abi.linkSystemLibrary("wayland-client", .{});
        const lib = b.createModule(.{ .root_source_file = b.path("lib_client.zig"), .target = target, .optimize = optimize, .link_libc = true });
        lib.addImport("native-client", native);
        lib.addImport("wire", wire);
        lib.addImport("protocols", protocols);
        lib.addImport("role-abi", abi.createModule());
        lib.addImport("socket-proof", socket_proof);
        lib.addImport("resources", resources);
        for ([_][]const u8{ "xdg-shell.c", "layer-shell.c", "viewporter.c", "fractional-scale.c", "tablet.c", "cursor-shape.c", "text-input.c" }) |file| lib.addCSourceFile(.{ .file = b.path(file) });
        lib.linkSystemLibrary("wayland-client", .{});
        addConsumerModules(b, target, optimize, "libwayland", lib, wire, protocols, input_abi, model, entries);
        addTest(b, test_step, lib);
        const immutable_test = testModule(b, "immutable_test.zig", target, optimize, lib, wire, protocols, true, resources);
        immutable_test.addImport("socket-proof", socket_proof);
        addTest(b, test_step, immutable_test);
        if (input_abi) |xkb_abi| addImeTest(b, test_step, target, optimize, lib, wire, protocols, socket_proof, xkb_abi, true, resources);
        if (backends == .all) {
            const mixed = b.createModule(.{ .root_source_file = b.path("mixed_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
            mixed.addImport("native-client", native);
            mixed.addImport("lib-client", lib);
            mixed.addImport("wire", wire);
            mixed.addImport("protocols", protocols);
            mixed.addImport("socket-proof", socket_proof);
            mixed.addImport("resources", resources);
            addTest(b, test_step, mixed);
        }
    }
    if (backends == .all) {
        const selection = b.createModule(.{ .root_source_file = b.path("package_selection_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
        selection.addImport("native-cpu", b.modules.get("wattle_window_native_cpu").?);
        selection.addImport("lib-cpu", b.modules.get("wattle_window_libwayland_cpu").?);
        selection.addImport("socket-proof", socket_proof);
        const opts = b.addOptions();
        opts.addOption(bool, "input", input_enabled);
        selection.addOptions("selection", opts);
        if (input_enabled) {
            selection.addImport("native-input", b.modules.get("wattle_window_native").?);
            selection.addImport("lib-input", b.modules.get("wattle_window_libwayland").?);
        }
        addTest(b, test_step, selection);
    }
    const sim = b.step("sim", "Build the opt-in private simulated caller");
    const sim_module = b.createModule(.{ .root_source_file = b.path("sim/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const sim_options = b.addOptions();
    sim_options.addOption(bool, "native", backends != .libwayland);
    sim_options.addOption(bool, "libwayland", backends != .native);
    sim_options.addOption(bool, "input", input_enabled);
    sim_module.addOptions("selection", sim_options);
    if (backends != .libwayland) {
        sim_module.addImport("native-cpu", b.modules.get("wattle_window_native_cpu").?);
        if (input_enabled) sim_module.addImport("native-input", b.modules.get("wattle_window_native").?);
    }
    if (backends != .native) {
        sim_module.addImport("lib-cpu", b.modules.get("wattle_window_libwayland_cpu").?);
        if (input_enabled) sim_module.addImport("lib-input", b.modules.get("wattle_window_libwayland").?);
    }
    const sim_test_module = b.createModule(.{ .root_source_file = b.path("sim/reactor_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    sim_test_module.addOptions("selection", sim_options);
    sim_test_module.addImport("socket-proof", socket_proof);
    if (backends != .libwayland) sim_test_module.addImport("native-cpu", b.modules.get("wattle_window_native_cpu").?);
    if (backends != .native) sim_test_module.addImport("lib-cpu", b.modules.get("wattle_window_libwayland_cpu").?);
    const sim_test = b.step("sim-test", "Run the opt-in simulated caller socket tests");
    addTest(b, sim_test, sim_test_module);
    const sim_exe = b.addExecutable(.{ .name = b.fmt("wattle-window-sim-{s}{s}", .{ @tagName(backends), if (input_enabled) "" else "-cpu" }), .root_module = sim_module, .use_llvm = true, .use_lld = false });
    sim.dependOn(&b.addInstallArtifact(sim_exe, .{}).step);
    const bench = b.step("bench", "Build opt-in matched transport benchmark binaries");
    for ([_][]const u8{ "native", "libwayland" }) |lane| {
        const selected = b.modules.get(b.fmt("wattle_window_{s}_cpu", .{lane})) orelse continue;
        const bench_module = b.createModule(.{ .root_source_file = b.path("sim/bench_main.zig"), .target = target, .optimize = optimize, .link_libc = true });
        bench_module.addImport("bench-api", selected);
        bench_module.addImport("resources", resources);
        const exe = b.addExecutable(.{ .name = b.fmt("wattle-window-bench-{s}", .{lane}), .root_module = bench_module, .use_llvm = true, .use_lld = false });
        bench.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("root.zig"), b.path("cpu.zig"), b.path("model_api.zig"), b.path("package_selection_test.zig"), b.path("window.zig"), b.path("geometry.zig"), b.path("immutable.zig"), b.path("immutable_test.zig"), b.path("resources.zig"), b.path("input.zig"), b.path("cursor.zig"), b.path("ime.zig"), b.path("lib_client.zig"), b.path("socket_proof.zig"), b.path("window_test.zig"), b.path("input_test.zig"), b.path("ime_test.zig"), b.path("mixed_test.zig"), b.path("transport_test.zig"), b.path("sim") }, .check = true });
    const qualify = b.step("qualify", "Format and run selected package regression graph");
    qualify.dependOn(&format.step);
    qualify.dependOn(test_step);
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit_command.has_side_effects = true;
    const audit = b.step("audit", "Audit all owned package Zig source");
    audit.dependOn(&audit_command.step);
    const check = b.step("check", "Strict release gate: qualification and source audit");
    check.dependOn(qualify);
    check.dependOn(audit);
    b.default_step = test_step;
}

fn testModule(b: *std.Build, file: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, client: *std.Build.Module, wire: *std.Build.Module, protocols: *std.Build.Module, libc: bool, resources: *std.Build.Module) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(file), .target = target, .optimize = optimize, .link_libc = libc });
    m.addImport("client", client);
    m.addImport("wire", wire);
    m.addImport("protocols", protocols);
    m.addImport("resources", resources);
    return m;
}

fn addTest(b: *std.Build, step: *std.Build.Step, module: *std.Build.Module) void {
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module, .use_llvm = true, .use_lld = false })).step);
}

fn addImeTest(b: *std.Build, step: *std.Build.Step, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, client: *std.Build.Module, wire: *std.Build.Module, protocols: *std.Build.Module, socket_proof: *std.Build.Module, input_abi: *std.Build.Module, lib: bool, resources: *std.Build.Module) void {
    const m = testModule(b, "ime_test.zig", target, optimize, client, wire, protocols, true, resources);
    m.addImport("socket-proof", socket_proof);
    m.addImport("input-abi", input_abi);
    m.linkSystemLibrary("xkbcommon", .{});
    const opts = b.addOptions();
    opts.addOption(bool, "lib", lib);
    m.addOptions("ime-options", opts);
    addTest(b, step, m);
}

fn addConsumerModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, lane: []const u8, client: *std.Build.Module, wire: *std.Build.Module, protocols: *std.Build.Module, xkb: ?*std.Build.Module, model: *std.Build.Module, entries: *std.Build.Step.WriteFile) void {
    const cpu = b.addModule(b.fmt("wattle_window_{s}_cpu", .{lane}), .{ .root_source_file = entries.addCopyFile(b.path("cpu.zig"), b.fmt("{s}_cpu.zig", .{lane})), .target = target, .optimize = optimize });
    cpu.addImport("client", client);
    cpu.addImport("wire", wire);
    cpu.addImport("protocols", protocols);
    cpu.addImport("window-model", model);
    const abi = xkb orelse return;
    const input = b.addModule(b.fmt("wattle_window_{s}", .{lane}), .{ .root_source_file = entries.addCopyFile(b.path("root.zig"), b.fmt("{s}_input.zig", .{lane})), .target = target, .optimize = optimize });
    input.addImport("client", client);
    input.addImport("wire", wire);
    input.addImport("protocols", protocols);
    input.addImport("window-model", model);
    input.addImport("input-abi", abi);
    input.linkSystemLibrary("xkbcommon", .{});
}
