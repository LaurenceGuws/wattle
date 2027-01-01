const std = @import("std");
/// Compile only the selected transport implementations.
pub const BackendSet = enum { all, wattle, libwayland, win32 };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const backends: BackendSet = b.option(BackendSet, "backends", "Included window implementations") orelse if (target.result.os.tag == .windows) .win32 else .all;
    const input_enabled = b.option(bool, "input", "Include input-enabled Wayland modules and tests") orelse (backends != .win32);
    const dmabuf_enabled = b.option(bool, "dmabuf", "Include private Zig-wire DMA-BUF protocol ownership") orelse false;
    if (backends == .win32) {
        if (target.result.os.tag != .windows or target.result.cpu.arch != .x86_64 or input_enabled or dmabuf_enabled) {
            std.log.err("Win32 Window requires Windows x86_64; input/XKB and DMA-BUF selections are Wayland-specific", .{});
            std.process.exit(1);
        }
        buildWin32(b, target, optimize);
        return;
    }
    if (target.result.os.tag == .windows) {
        std.log.err("Windows requires the Win32 Window implementation", .{});
        std.process.exit(1);
    }
    const dep = b.dependency("wayland", .{ .target = target, .optimize = optimize });
    if (dmabuf_enabled and (backends == .libwayland or target.result.os.tag != .linux)) {
        std.log.err("Wattle selection: DMA-BUF protocol ownership requires the Linux Zig-wire transport", .{});
        std.process.exit(1);
    }
    const wire = dep.module("protocol");
    const zig_client = dep.module("client");
    const bindings = b.createModule(.{
        .root_source_file = b.path("protocols/bindings.zig"),
        .target = target,
        .optimize = optimize,
    });
    bindings.addImport("protocol", wire);
    const protocols = if (dmabuf_enabled) bindings else b.createModule(.{
        .root_source_file = b.path("src/protocols.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bindings", .module = bindings }},
    });
    addBindingMaintenance(b, dep);
    // Export the pinned protocol XML needed by existing C consumers.
    b.addNamedLazyPath("xdg-shell.xml", dep.namedLazyPath("wayland-protocols").path(b, "stable/xdg-shell/xdg-shell.xml"));
    const test_step = b.step("test", "Run the selected window/transport qualification graph");
    if (target.result.os.tag == .linux) {
        const debug_dep = b.dependency("debug_mod", .{ .target = target, .optimize = optimize });
        test_step.dependOn(&debug_dep.builder.top_level_steps.get("test").?.step);
    }
    addTest(b, test_step, bindings);
    if (target.result.os.tag == .linux) {
        const data_control = b.addModule("wattle_data_control", .{
            .root_source_file = b.path("src/data_control.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-client", .module = zig_client },
                .{ .name = "wire", .module = wire },
                .{ .name = "bindings", .module = bindings },
            },
        });
        addTest(b, test_step, data_control);
    }
    const resources = b.createModule(.{ .root_source_file = b.path("src/resources.zig"), .target = target, .optimize = optimize });
    const socket_proof = b.createModule(.{ .root_source_file = b.path("src/socket_test_support.zig"), .target = target, .optimize = optimize });
    const xkb = if (input_enabled) b.addTranslateC(.{ .root_source_file = b.path("src/input_abi.h"), .target = target, .optimize = optimize }) else null;
    if (xkb) |translation| translation.linkSystemLibrary("xkbcommon", .{});
    const input_abi = if (xkb) |translation| translation.createModule() else null;
    const model = b.createModule(.{ .root_source_file = b.path("src/model.zig"), .target = target, .optimize = optimize });
    model.addImport("wire", wire);
    model.addImport("protocols", protocols);
    model.addImport("resources", resources);
    // Zig requires each source file to belong to one module per binary.
    // Copy only the thin entrypoint templates to distinct generated paths;
    // the semantic implementation and protocol types have one identity.
    const entries = b.addWriteFiles();
    if (backends != .libwayland) {
        addConsumerModules(b, target, optimize, "native", zig_client, wire, protocols, input_abi, model, entries);
        for ([_]bool{ false, true }) |libc| {
            const m = testModule(b, "src/transport_tests.zig", target, optimize, zig_client, wire, protocols, libc, resources);
            m.addImport("socket-proof", socket_proof);
            addTest(b, test_step, m);
        }
        const window_test = testModule(b, "src/window_tests.zig", target, optimize, zig_client, wire, protocols, false, resources);
        window_test.addImport("socket-proof", socket_proof);
        const window_run = b.addRunArtifact(b.addTest(.{ .root_module = window_test, .use_llvm = false, .use_lld = false }));
        // DMA-BUF socket tests can explicitly admit an external DRM node.
        // Re-run rather than treating an earlier environment-based skip
        // as qualification of a later selected hardware invocation.
        window_run.has_side_effects = dmabuf_enabled;
        test_step.dependOn(&window_run.step);
        if (dmabuf_enabled) {
            addTest(b, test_step, testModule(b, "src/dmabuf.zig", target, optimize, zig_client, wire, protocols, false, resources));
            addTest(b, test_step, testModule(b, "src/drm_sync.zig", target, optimize, zig_client, wire, protocols, false, resources));
        }
        const layer_surface_test = testModule(b, "src/layer_surface_tests.zig", target, optimize, zig_client, wire, protocols, false, resources);
        layer_surface_test.addImport("socket-proof", socket_proof);
        addTest(b, test_step, layer_surface_test);
        if (input_abi) |abi| {
            const m = testModule(b, "src/input_tests.zig", target, optimize, zig_client, wire, protocols, true, resources);
            m.addImport("input-abi", abi);
            m.addImport("socket-proof", socket_proof);
            m.linkSystemLibrary("xkbcommon", .{});
            addTest(b, test_step, m);
            addImeTest(b, test_step, target, optimize, zig_client, wire, protocols, socket_proof, abi, false, resources);
        }
    }
    if (backends != .wattle) {
        const abi = b.addTranslateC(.{ .root_source_file = b.path("src/role_abi.h"), .target = target, .optimize = optimize });
        abi.addIncludePath(b.path("protocols"));
        abi.linkSystemLibrary("wayland-client", .{});
        const lib = b.createModule(.{ .root_source_file = b.path("src/libwayland.zig"), .target = target, .optimize = optimize, .link_libc = true });
        lib.addImport("zig-client", zig_client);
        lib.addImport("wire", wire);
        lib.addImport("protocols", protocols);
        lib.addImport("role-abi", abi.createModule());
        lib.addImport("resources", resources);
        for ([_][]const u8{ "protocols/xdg-shell.c", "protocols/xdg-output.c", "protocols/layer-shell.c", "protocols/viewporter.c", "protocols/fractional-scale.c", "protocols/tablet.c", "protocols/cursor-shape.c", "protocols/text-input.c", "protocols/primary-selection.c", "protocols/xdg-activation.c" }) |file| lib.addCSourceFile(.{ .file = b.path(file) });
        lib.linkSystemLibrary("wayland-client", .{});
        addConsumerModules(b, target, optimize, "libwayland", lib, wire, protocols, input_abi, model, entries);
        // The test executable borrows the production module's link recipe and
        // imports, with the socket fixture admitted only on this root.
        const lib_test = b.createModule(.{ .root_source_file = b.path("src/libwayland.zig"), .target = target, .optimize = optimize, .link_libc = true });
        lib_test.link_objects = lib.link_objects;
        var imports = lib.import_table.iterator();
        while (imports.next()) |entry| lib_test.addImport(entry.key_ptr.*, entry.value_ptr.*);
        lib_test.addImport("socket-proof", socket_proof);
        addTest(b, test_step, lib_test);
        const layer_surface_test = testModule(b, "src/layer_surface_tests.zig", target, optimize, lib, wire, protocols, true, resources);
        layer_surface_test.addImport("socket-proof", socket_proof);
        addTest(b, test_step, layer_surface_test);
        if (input_abi) |xkb_abi| addImeTest(b, test_step, target, optimize, lib, wire, protocols, socket_proof, xkb_abi, true, resources);
        if (backends == .all) {
            const mixed = b.createModule(.{ .root_source_file = b.path("src/mixed_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
            mixed.addImport("zig-client", zig_client);
            mixed.addImport("lib-client", lib);
            mixed.addImport("wire", wire);
            mixed.addImport("protocols", protocols);
            mixed.addImport("socket-proof", socket_proof);
            mixed.addImport("resources", resources);
            addTest(b, test_step, mixed);
        }
    }
    if (backends == .all) {
        const selection = b.createModule(.{ .root_source_file = b.path("src/package_selection_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
        selection.addImport("zig-cpu", b.modules.get("wattle_window_cpu").?);
        selection.addImport("lib-cpu", b.modules.get("wattle_window_libwayland_cpu").?);
        selection.addImport("socket-proof", socket_proof);
        const opts = b.addOptions();
        opts.addOption(bool, "input", input_enabled);
        selection.addOptions("selection", opts);
        if (input_enabled) {
            selection.addImport("zig-input", b.modules.get("wattle_window").?);
            selection.addImport("lib-input", b.modules.get("wattle_window_libwayland").?);
        }
        addTest(b, test_step, selection);
    }
    // Full distribution and standalone archive have explicit source layouts.
    const utils_dir = if (b.root.access(b.graph.io, "utils/harness.zig", .{})) |_| b.path("utils") else |err| switch (err) {
        error.FileNotFound => b.path("../utils"),
        else => std.debug.panic("utility source admission: {t}", .{err}),
    };
    const harness = b.createModule(.{ .root_source_file = utils_dir.path(b, "harness.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "debug", .module = b.dependency("debug_mod", .{ .target = target, .optimize = optimize }).module("debug") }}, .link_libc = true });
    const sim = b.step("sim", "Build the private Window simulator");
    const sim_module = b.createModule(.{ .root_source_file = b.path("simulation/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const sim_options = b.addOptions();
    sim_options.addOption(bool, "zig", backends != .libwayland);
    sim_options.addOption(bool, "libwayland", backends != .wattle);
    sim_options.addOption(bool, "input", input_enabled);
    sim_module.addOptions("selection", sim_options);
    sim_module.addImport("harness", harness);
    if (backends != .libwayland) {
        sim_module.addImport("zig-cpu", b.modules.get("wattle_window_cpu").?);
        if (input_enabled) sim_module.addImport("zig-input", b.modules.get("wattle_window").?);
    }
    if (backends != .wattle) {
        sim_module.addImport("lib-cpu", b.modules.get("wattle_window_libwayland_cpu").?);
        if (input_enabled) sim_module.addImport("lib-input", b.modules.get("wattle_window_libwayland").?);
    }
    const sim_test_module = b.createModule(.{ .root_source_file = b.path("simulation/reactor_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    sim_test_module.addOptions("selection", sim_options);
    sim_test_module.addImport("socket-proof", socket_proof);
    if (backends != .libwayland) sim_test_module.addImport("zig-cpu", b.modules.get("wattle_window_cpu").?);
    if (backends != .wattle) sim_test_module.addImport("lib-cpu", b.modules.get("wattle_window_libwayland_cpu").?);
    addTest(b, test_step, sim_test_module);
    const sim_name = switch (backends) {
        // zig-audit: acknowledge unreachable
        // reason: The Win32 build returned before composing the Wayland simulator.
        .win32 => unreachable,
        .all => "wattle-sim",
        .wattle => "wattle-sim-native",
        .libwayland => "wattle-sim-libwayland",
    };
    const sim_exe = b.addExecutable(.{ .name = if (input_enabled) sim_name else b.fmt("{s}-cpu", .{sim_name}), .root_module = sim_module, .use_llvm = optimize != .debug, .use_lld = false });
    sim.dependOn(&b.addInstallArtifact(sim_exe, .{}).step);
    if (backends != .libwayland) {
        const capture_probe = b.addExecutable(.{
            .name = "wattle-output-capture-proof",
            .root_module = b.createModule(.{
                .root_source_file = b.path("simulation/output_capture.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "zig-cpu", .module = b.modules.get("wattle_window_cpu").? }},
            }),
            .use_llvm = optimize != .debug,
            .use_lld = false,
        });
        b.step("capture-proof-build", "Build the native output capture witness").dependOn(&b.addInstallArtifact(capture_probe, .{}).step);
    }
    const bench = b.step("bench-build", "Build opt-in matched transport benchmark binaries and controller");
    if (b.graph.host.result.os.tag == .linux and target.result.os.tag == .linux) {
        const process = b.lazyDependency("process_mod", .{ .target = b.graph.host, .optimize = .debug });
        const cli = b.lazyDependency("cli_mod", .{ .target = b.graph.host, .optimize = .debug });
        if (process != null and cli != null) {
            const process_module = process.?.module("process");
            const measure = b.createModule(.{ .root_source_file = utils_dir.path(b, "measurement.zig"), .target = b.graph.host, .optimize = .debug });
            measure.addImport("process", process_module);
            measure.addImport("debug", b.dependency("debug_mod", .{ .target = b.graph.host, .optimize = .debug }).module("debug"));
            const session = b.createModule(.{ .root_source_file = utils_dir.path(b, "snowman_session.zig"), .target = b.graph.host, .optimize = .debug });
            session.addImport("process", process_module);
            session.addImport("measurement", measure);
            const controller = b.createModule(.{ .root_source_file = b.path("simulation/measure.zig"), .target = b.graph.host, .optimize = .debug });
            controller.addImport("cli", cli.?.module("cli"));
            controller.addImport("measurement", measure);
            controller.addImport("snowman_session", session);
            const executable = b.addExecutable(.{ .name = "wattle-window-measure", .root_module = controller, .use_llvm = false, .use_lld = false });
            test_step.dependOn(&executable.step);
            addTest(b, test_step, controller);
            addTest(b, test_step, measure);
            bench.dependOn(&b.addInstallArtifact(executable, .{}).step);
        }
    }
    for ([_][]const u8{ "native", "libwayland" }) |lane| {
        const selected = b.modules.get(if (std.mem.eql(u8, lane, "native")) "wattle_window_cpu" else "wattle_window_libwayland_cpu") orelse continue;
        const bench_module = b.createModule(.{ .root_source_file = b.path("simulation/benchmark.zig"), .target = target, .optimize = optimize, .link_libc = true });
        bench_module.addImport("bench-api", selected);
        bench_module.addImport("harness", harness);
        bench_module.addImport("resources", resources);
        const exe = b.addExecutable(.{ .name = b.fmt("wattle-window-bench-{s}", .{lane}), .root_module = bench_module, .use_llvm = optimize != .debug, .use_lld = false });
        bench.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
    addChecks(b, test_step);
    b.step("vendor-check", "Run upstream vendor checks, including scanner tests").dependOn(&dep.builder.top_level_steps.get("check").?.step);
}

fn buildWin32(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const module = b.addModule("wattle_window_win32", .{ .root_source_file = b.path("src/win32.zig"), .target = target, .optimize = optimize });
    const translated = b.addTranslateC(.{ .root_source_file = b.path("src/win32.h"), .target = target, .optimize = optimize, .link_libc = true });
    // Translate against the compiler's SDK headers; the generated declarations do not link libc.
    module.addImport("win32-abi", b.createModule(.{ .root_source_file = translated.getOutput(), .target = target, .optimize = optimize, .link_libc = false }));
    for ([_][]const u8{ "user32", "gdi32", "kernel32", "imm32" }) |name| module.linkSystemLibrary(name, .{});
    const tests = b.addTest(.{ .name = "wattle-window-win32-tests", .root_module = module, .use_llvm = false, .use_lld = false });
    const test_step = b.step("test", "Run Win32 CPU storage proofs");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    b.step("test-build", "Build Win32 Window test executable").dependOn(&b.addInstallArtifact(tests, .{}).step);
    addChecks(b, test_step);
    b.step("sim", "Build the private Window simulator").dependOn(&b.addFail("Wayland simulator requires a Wayland implementation").step);
    b.step("bench-build", "Build selected window benchmark").dependOn(&b.addFail("Window transport benchmark requires a Wayland implementation").step);
}

fn addChecks(b: *std.Build, test_step: *std.Build.Step) void {
    const format = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("simulation") }, .check = true });
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit_command.has_side_effects = true;
    const audit = b.step("audit", "Audit all owned package Zig source");
    audit.dependOn(&audit_command.step);
    const check = b.step("check", "Strict release gate: qualification and source audit");
    check.dependOn(&format.step);
    check.dependOn(audit);
    check.dependOn(test_step);
    b.default_step = check;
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
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module, .use_llvm = false, .use_lld = false })).step);
}

fn addImeTest(b: *std.Build, step: *std.Build.Step, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, client: *std.Build.Module, wire: *std.Build.Module, protocols: *std.Build.Module, socket_proof: *std.Build.Module, input_abi: *std.Build.Module, lib: bool, resources: *std.Build.Module) void {
    const m = testModule(b, "src/ime_tests.zig", target, optimize, client, wire, protocols, true, resources);
    m.addImport("socket-proof", socket_proof);
    m.addImport("input-abi", input_abi);
    m.linkSystemLibrary("xkbcommon", .{});
    const opts = b.addOptions();
    opts.addOption(bool, "lib", lib);
    m.addOptions("ime-options", opts);
    addTest(b, step, m);
}

fn addConsumerModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, lane: []const u8, client: *std.Build.Module, wire: *std.Build.Module, protocols: *std.Build.Module, xkb: ?*std.Build.Module, model: *std.Build.Module, entries: *std.Build.Step.WriteFile) void {
    const cpu = b.addModule(if (std.mem.eql(u8, lane, "native")) "wattle_window_cpu" else "wattle_window_libwayland_cpu", .{ .root_source_file = entries.addCopyFile(b.path("src/cpu.zig"), b.fmt("{s}_cpu.zig", .{lane})), .target = target, .optimize = optimize });
    cpu.addImport("client", client);
    cpu.addImport("wire", wire);
    cpu.addImport("protocols", protocols);
    cpu.addImport("window-model", model);
    const abi = xkb orelse return;
    const input = b.addModule(if (std.mem.eql(u8, lane, "native")) "wattle_window" else "wattle_window_libwayland", .{ .root_source_file = entries.addCopyFile(b.path("src/root.zig"), b.fmt("{s}_input.zig", .{lane})), .target = target, .optimize = optimize });
    input.addImport("client", client);
    input.addImport("wire", wire);
    input.addImport("protocols", protocols);
    input.addImport("window-model", model);
    input.addImport("input-abi", abi);
    input.linkSystemLibrary("xkbcommon", .{});
}

// One reviewed snapshot serves all release modes. Only these explicit
// maintainer steps depend on the host scanner.
fn addBindingMaintenance(b: *std.Build, dep: *std.Build.Dependency) void {
    const xml = dep.namedLazyPath("wayland-protocols");
    const generate = b.addRunArtifact(dep.artifact("wayland-scanner"));
    const generated = generate.addOutputFileArg("bindings.zig");
    generate.addFileArg(dep.namedLazyPath("wayland-core").path(b, "wayland.xml"));
    for ([_][]const u8{
        "stable/xdg-shell/xdg-shell.xml",
        "stable/viewporter/viewporter.xml",
        "staging/fractional-scale/fractional-scale-v1.xml",
        "stable/tablet/tablet-v2.xml",
        "staging/cursor-shape/cursor-shape-v1.xml",
        "unstable/text-input/text-input-unstable-v3.xml",
        "unstable/primary-selection/primary-selection-unstable-v1.xml",
        "staging/xdg-activation/xdg-activation-v1.xml",
        "stable/linux-dmabuf/linux-dmabuf-v1.xml",
        "staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml",
        "staging/ext-data-control/ext-data-control-v1.xml",
        "unstable/xdg-output/xdg-output-unstable-v1.xml",
        "staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml",
        "staging/ext-image-capture-source/ext-image-capture-source-v1.xml",
        "staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml",
    }, 0..) |path, index| {
        // Match the original generator's order: core, XDG, layer shell, extensions.
        if (index == 1) generate.addFileArg(b.path("protocols/wlr-layer-shell-unstable-v1.xml"));
        generate.addFileArg(xml.path(b, path));
    }
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(generated, "protocols/bindings.zig");
    b.step("regenerate-bindings", "Refresh the checked-in Wayland Zig bindings").dependOn(&update.step);

    const compare = b.addSystemCommand(&.{"cmp"});
    compare.addFileArg(b.path("protocols/bindings.zig"));
    compare.addFileArg(generated);
    b.step("verify-bindings", "Compare pinned scanner output with the checked-in bindings").dependOn(&compare.step);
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
