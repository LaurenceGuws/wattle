const std = @import("std");
const Sdl = enum { none, software, vulkan };

/// Build the real cross-package canary, without acquiring unselected packages.
pub fn addSteps(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, test_step: *std.Build.Step, vulkan_tests: bool, gles_tests: bool, d3d12_tests: bool, compute_enabled: bool, wsi_enabled: bool, dmabuf_enabled: bool) void {
    const sdl_enabled = b.option(bool, "sdl-bench", "Build opt-in SDL3 reference Zoo executables") orelse false;
    const build_step = b.step("zoo-build", "Build Wattle Zoo");
    const bench = b.step("zoo-bench", "Measure the finite CPU sprite dose curve");
    const wsi_build = b.step("zoo-wsi-build", "Build private Vulkan WSI diagnostic consumers");
    const dmabuf_build = b.step("zoo-dmabuf-build", "Build private direct DMA-BUF Zoo consumers");
    const render = b.modules.get("wattle_render");
    const image = b.modules.get("wattle_image");
    const ui = b.modules.get("wattle_ui");
    const window = b.modules.get("wattle_window_cpu");
    const lab_build = b.step("clipboard-lab-build", "Build the selected private interactive Clipboard Lab transports");
    if (target.result.os.tag == .windows) {
        const win32_test = b.step("zoo-win32-test", "Execute the private Win32 CPU Zoo and clipboard proof");
        if (render != null and image != null and ui != null and b.modules.get("wattle_window_win32") != null and b.modules.get("wattle_platform_win32") != null) {
            const win32 = b.modules.get("wattle_window_win32").?;
            const canary = b.createModule(.{ .root_source_file = b.path("zoo/win32_cpu.zig"), .target = target, .optimize = optimize });
            canary.addImport("wattle_render", render.?);
            canary.addImport("wattle_image", image.?);
            canary.addImport("wattle_ui", ui.?);
            canary.addImport("wattle_window_win32", win32);
            canary.addImport("wattle_platform_win32", b.modules.get("wattle_platform_win32").?);
            canary.addImport("win32-abi", win32.import_table.get("win32-abi").?);
            const options = b.addOptions();
            options.addOption(bool, "gpu", false);
            options.addOption(bool, "gles", false);
            options.addOption(bool, "compute", false);
            options.addOption(Sdl, "sdl", .none);
            canary.addOptions("selection", options);
            // Text's Windows CRT import record is not yet supported by the pinned self-hosted COFF linker.
            const executable = b.addExecutable(.{ .name = "wattle-zoo-win32", .root_module = canary, .use_llvm = true, .use_lld = true });
            build_step.dependOn(&b.addInstallArtifact(executable, .{}).step);
            test_step.dependOn(&executable.step);
            const run = b.addRunArtifact(executable);
            run.addArg("--private");
            run.has_side_effects = true;
            win32_test.dependOn(&run.step);
            // Exercise the same owner and capture proof with native codegen and no Text or CRT linkage.
            const ownership = b.createModule(.{ .root_source_file = b.path("zoo/win32_cpu.zig"), .target = target, .optimize = optimize });
            ownership.addImport("wattle_render", render.?);
            ownership.addImport("wattle_window_win32", win32);
            ownership.addImport("wattle_platform_win32", b.modules.get("wattle_platform_win32").?);
            ownership.addImport("win32-abi", win32.import_table.get("win32-abi").?);
            const owner_tests = b.addTest(.{ .name = "wattle-zoo-win32-ownership", .root_module = ownership, .use_llvm = false, .use_lld = false });
            test_step.dependOn(&owner_tests.step);
            b.step("zoo-win32-test-build", "Build the native Win32 private ownership test executable").dependOn(&b.addInstallArtifact(owner_tests, .{}).step);
            const owner_run = b.addRunArtifact(owner_tests);
            owner_run.has_side_effects = true;
            win32_test.dependOn(&owner_run.step);
        } else {
            const refusal = b.addFail("Win32 Zoo requires Render, Image, full UI, Window and Platform");
            build_step.dependOn(&refusal.step);
            win32_test.dependOn(&refusal.step);
        }
        if (render != null and ui != null and b.modules.get("wattle_render_d3d12") != null) {
            const d3d12_proof = b.createModule(.{ .root_source_file = b.path("zoo/d3d12_tests.zig"), .target = target, .optimize = optimize });
            d3d12_proof.addImport("wattle_render", render.?);
            d3d12_proof.addImport("wattle_render_d3d12", b.modules.get("wattle_render_d3d12").?);
            d3d12_proof.addImport("wattle_ui", ui.?);
            if (image) |module| d3d12_proof.addImport("wattle_image", module);
            const options = b.addOptions();
            options.addOption(bool, "hardware_tests", d3d12_tests);
            options.addOption(bool, "full_scene", image != null);
            options.addOption(bool, "gpu", false);
            options.addOption(bool, "gles", false);
            options.addOption(bool, "compute", false);
            options.addOption(Sdl, "sdl", .none);
            d3d12_proof.addOptions("selection", options);
            // The Windows Text dependencies require the qualified CRT COFF linker.
            const proof = b.addTest(.{ .name = "wattle-zoo-d3d12", .root_module = d3d12_proof, .use_llvm = true, .use_lld = true });
            const run = b.addRunArtifact(proof);
            run.has_side_effects = d3d12_tests;
            test_step.dependOn(&run.step);
            b.step("zoo-d3d12-test-build", "Build D3D12 real glyph-cache and Zoo scene proofs").dependOn(&b.addInstallArtifact(proof, .{}).step);
            if (image != null and b.modules.get("wattle_window_win32") != null) {
                const win32 = b.modules.get("wattle_window_win32").?;
                const presentation = b.createModule(.{ .root_source_file = b.path("zoo/win32_d3d12.zig"), .target = target, .optimize = optimize });
                presentation.addImport("wattle_render", render.?);
                presentation.addImport("wattle_render_d3d12", b.modules.get("wattle_render_d3d12").?);
                presentation.addImport("wattle_ui", ui.?);
                presentation.addImport("wattle_image", image.?);
                presentation.addImport("wattle_window_win32", win32);
                presentation.addImport("win32-abi", win32.import_table.get("win32-abi").?);
                presentation.addOptions("selection", options);
                // Compositor readback is a canary-only DLL dependency.
                presentation.linkSystemLibrary("dwmapi", .{});
                const presentation_tests = b.addTest(.{ .name = "wattle-zoo-win32-d3d12-tests", .root_module = presentation, .use_llvm = true, .use_lld = true });
                const presentation_run = b.addRunArtifact(presentation_tests);
                presentation_run.has_side_effects = d3d12_tests;
                test_step.dependOn(&presentation_run.step);
                const canary = b.addExecutable(.{ .name = "wattle-zoo-win32-d3d12", .root_module = presentation, .use_llvm = true, .use_lld = true });
                test_step.dependOn(&canary.step);
                const presentation_build = b.step("zoo-d3d12-presentation-build", "Build hidden flip-chain proofs and the explicitly visible Win32 Zoo");
                presentation_build.dependOn(&b.addInstallArtifact(presentation_tests, .{}).step);
                const canary_install = &b.addInstallArtifact(canary, .{}).step;
                presentation_build.dependOn(canary_install);
                build_step.dependOn(canary_install);
                const race_build = b.step("zoo-win32-race-build", "Build the matched native Win32 CPU and D3D12 Zoo racers");
                if (b.lazyDependency("cli_mod", .{ .target = target, .optimize = optimize })) |cli_dep| {
                    const frame_timing = b.createModule(.{ .root_source_file = b.path("utils/frame_timing.zig"), .target = target, .optimize = optimize });
                    const timing_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("utils/frame_timing.zig"), .target = b.graph.host, .optimize = .debug }), .use_llvm = false, .use_lld = false });
                    const timing_run = b.addRunArtifact(timing_tests);
                    race_build.dependOn(&timing_run.step);
                    test_step.dependOn(&timing_run.step);
                    inline for ([_]bool{ false, true }) |d3d12| {
                        const race = b.createModule(.{ .root_source_file = b.path("zoo/win32_race.zig"), .target = target, .optimize = optimize });
                        race.addImport("wattle_render", render.?);
                        race.addImport("wattle_ui", ui.?);
                        race.addImport("wattle_image", image.?);
                        race.addImport("wattle_window_win32", win32);
                        race.addImport("win32-abi", win32.import_table.get("win32-abi").?);
                        race.addImport("cli", cli_dep.module("cli"));
                        race.addImport("frame-timing", frame_timing);
                        if (d3d12) race.addImport("wattle_render_d3d12", b.modules.get("wattle_render_d3d12").?);
                        race.addOptions("selection", options);
                        const race_selection = b.addOptions();
                        race_selection.addOption(bool, "d3d12", d3d12);
                        race.addOptions("race_selection", race_selection);
                        race.linkSystemLibrary("dwmapi", .{});
                        const executable_name = if (d3d12) "wattle-zoo-win32-d3d12-race" else "wattle-zoo-win32-cpu-race";
                        const racer = b.addExecutable(.{ .name = executable_name, .root_module = race, .use_llvm = true, .use_lld = true });
                        race_build.dependOn(&b.addInstallArtifact(racer, .{}).step);
                        test_step.dependOn(&racer.step);
                    }
                }
            }
        }
        const refusal = b.addFail("Selected operation requires a Wayland Zoo implementation");
        bench.dependOn(&refusal.step);
        lab_build.dependOn(&refusal.step);
        wsi_build.dependOn(&refusal.step);
        dmabuf_build.dependOn(&refusal.step);
        return;
    }

    if (render != null and image != null and ui != null and target.result.os.tag == .linux and
        b.modules.get("wattle_platform") != null and
        (b.modules.get("wattle_window") != null or b.modules.get("wattle_window_libwayland") != null))
    {
        var lab_proof: ?*std.Build.Module = null;
        for ([_][]const u8{ "native", "libwayland" }) |lane| {
            const selected_window = b.modules.get(if (std.mem.eql(u8, lane, "native")) "wattle_window" else "wattle_window_libwayland") orelse continue;
            for ([_]bool{ false, true }) |primary| {
                const lab = b.createModule(.{ .root_source_file = b.path("zoo/clipboard_lab.zig"), .target = target, .optimize = optimize });
                lab.addImport("wattle_render", render.?);
                lab.addImport("wattle_image", image.?);
                lab.addImport("wattle_ui", ui.?);
                lab.addImport("wattle_platform", b.modules.get("wattle_platform").?);
                lab.addImport("window", selected_window);
                lab.addImport("harness", b.createModule(.{ .root_source_file = b.path("utils/harness.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "debug", .module = b.dependency("debug_mod", .{ .target = target, .optimize = optimize }).module("debug") }} }));
                lab.addImport("private_fixture", b.createModule(.{ .root_source_file = b.path("wattle-window/simulation/private.zig"), .target = target, .optimize = optimize }));
                const options = b.addOptions();
                options.addOption(bool, "primary", primary);
                lab.addOptions("selection-options", options);
                const name = b.fmt("wattle-{s}-lab{s}", .{ if (primary) "primary" else "clipboard", if (std.mem.eql(u8, lane, "native")) "" else "-libwayland" });
                const executable = b.addExecutable(.{ .name = name, .root_module = lab, .use_llvm = optimize != .debug, .use_lld = false });
                lab_build.dependOn(&b.addInstallArtifact(executable, .{}).step);
                if (lab_proof == null) lab_proof = lab;
            }
        }
        // Lab geometry and fixture admission are independent of selection and transport.
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "clipboard-lab-tests", .root_module = lab_proof.?, .use_llvm = false, .use_lld = false })).step);
    } else {
        lab_build.dependOn(&b.addFail("Clipboard Lab requires Linux, Platform, input-enabled Window, Render, UI and Image").step);
    }
    if (render == null or image == null or ui == null or target.result.os.tag != .linux) {
        const refusal = b.addFail("Zoo requires Linux and render, image and UI");
        build_step.dependOn(&refusal.step);
        bench.dependOn(&refusal.step);
        wsi_build.dependOn(&refusal.step);
        dmabuf_build.dependOn(&refusal.step);
        if (sdl_enabled) {
            b.step("zoo-sdl-build", "Build SDL reference Zoo executables").dependOn(&refusal.step);
            test_step.dependOn(&refusal.step);
        }
        return;
    }
    const root = b.createModule(.{
        .root_source_file = b.path("zoo/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("harness", b.createModule(.{ .root_source_file = b.path("utils/harness.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "debug", .module = b.dependency("debug_mod", .{ .target = target, .optimize = optimize }).module("debug") }} }));
    root.addImport("wattle_render", render.?);
    root.addImport("wattle_image", image.?);
    root.addImport("wattle_ui", ui.?);
    const reactor = b.createModule(.{ .root_source_file = b.path("wattle-window/simulation/reactor.zig"), .target = target, .optimize = optimize });
    const fixture = b.createModule(.{ .root_source_file = b.path("wattle-window/simulation/private.zig"), .target = target, .optimize = optimize });
    if (window) |zig_window| {
        root.addImport("window", zig_window);
        root.addImport("reactor", reactor);
        root.addImport("private_fixture", fixture);
    }
    const selection = b.addOptions();
    selection.addOption(bool, "live", window != null);
    selection.addOption(bool, "gpu", false);
    selection.addOption(bool, "gles", false);
    selection.addOption(bool, "compute", false);
    selection.addOption(Sdl, "sdl", .none);
    root.addOptions("selection", selection);
    const exe = b.addExecutable(.{ .name = "wattle-zoo", .root_module = root, .use_llvm = optimize != .debug, .use_lld = false });
    build_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    const process = b.lazyDependency("process_mod", .{ .target = b.graph.host, .optimize = .debug });
    const cli = b.lazyDependency("cli_mod", .{ .target = b.graph.host, .optimize = .debug });
    if (process == null or cli == null) return;
    const measurement = b.createModule(.{ .root_source_file = b.path("utils/measurement.zig"), .target = b.graph.host, .optimize = .debug });
    measurement.addImport("process", process.?.module("process"));
    measurement.addImport("debug", b.dependency("debug_mod", .{ .target = b.graph.host, .optimize = .debug }).module("debug"));
    const controller = b.createModule(.{ .root_source_file = b.path("zoo/measure.zig"), .target = b.graph.host, .optimize = .debug });
    controller.addImport("measurement", measurement);
    controller.addImport("cli", cli.?.module("cli"));
    const measure_exe = b.addExecutable(.{ .name = "wattle-zoo-measure", .root_module = controller, .use_llvm = false, .use_lld = false });
    test_step.dependOn(&measure_exe.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = controller, .use_llvm = false, .use_lld = false })).step);
    build_step.dependOn(&b.addInstallArtifact(measure_exe, .{}).step);
    const session = b.createModule(.{ .root_source_file = b.path("utils/snowman_session.zig"), .target = b.graph.host, .optimize = .debug });
    session.addImport("process", process.?.module("process"));
    session.addImport("measurement", measurement);
    const live_measure = b.createModule(.{ .root_source_file = b.path("zoo/live_measure.zig"), .target = b.graph.host, .optimize = .debug });
    live_measure.addImport("measurement", measurement);
    live_measure.addImport("process", process.?.module("process"));
    live_measure.addImport("cli", cli.?.module("cli"));
    live_measure.addImport("snowman_session", session);
    live_measure.addImport("debug", b.dependency("debug_mod", .{ .target = b.graph.host, .optimize = .debug }).module("debug"));
    const live_measure_exe = b.addExecutable(.{ .name = "wattle-zoo-live-measure", .root_module = live_measure, .use_llvm = false, .use_lld = false });
    test_step.dependOn(&live_measure_exe.step);
    build_step.dependOn(&b.addInstallArtifact(live_measure_exe, .{}).step);
    wsi_build.dependOn(&b.addInstallArtifact(live_measure_exe, .{}).step);
    const runner = b.addRunArtifact(measure_exe);
    runner.addArg("--binary");
    runner.addArtifactArg2(exe, .{});
    runner.setCwd(b.path("."));
    runner.has_side_effects = true;
    const out = b.option([]const u8, "zoo-bench-out", "Fresh evidence directory");
    const frames = b.option(u32, "zoo-bench-frames", "Measured frames per workload (default 60)");
    const repeats = b.option(u32, "zoo-bench-repeats", "Timing repetitions (default 3)");
    if (out) |path| runner.addArgs(&.{ "--out", path });
    if (frames) |count| runner.addArgs(&.{ "--frames", b.fmt("{d}", .{count}) });
    if (repeats) |count| runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{count}) });
    bench.dependOn(&runner.step);
    if (b.modules.get("wattle_window_libwayland_cpu")) |lib_window| {
        const cpu_live = b.createModule(.{ .root_source_file = b.path("zoo/main.zig"), .target = target, .optimize = optimize });
        var imports = root.import_table.iterator();
        while (imports.next()) |entry| {
            if (!std.mem.eql(u8, entry.key_ptr.*, "window") and !std.mem.eql(u8, entry.key_ptr.*, "selection"))
                cpu_live.addImport(entry.key_ptr.*, entry.value_ptr.*);
        }
        cpu_live.addImport("window", lib_window);
        if (window == null) {
            cpu_live.addImport("reactor", reactor);
            cpu_live.addImport("private_fixture", fixture);
        }
        const live_selection = b.addOptions();
        live_selection.addOption(bool, "live", true);
        live_selection.addOption(bool, "gpu", false);
        live_selection.addOption(bool, "gles", false);
        live_selection.addOption(bool, "compute", false);
        live_selection.addOption(Sdl, "sdl", .none);
        cpu_live.addOptions("selection", live_selection);
        const cpu_live_exe = b.addExecutable(.{ .name = "wattle-zoo-live-libwayland", .root_module = cpu_live, .use_llvm = optimize != .debug, .use_lld = false });
        const install = b.addInstallArtifact(cpu_live_exe, .{});
        build_step.dependOn(&install.step);
        if (wsi_enabled) wsi_build.dependOn(&install.step);
    }
    if (b.modules.get("wattle_render_gles")) |gles| {
        const gles_root = b.createModule(.{ .root_source_file = b.path("zoo/main.zig"), .target = target, .optimize = optimize });
        var imports = root.import_table.iterator();
        while (imports.next()) |entry| {
            if (!std.mem.eql(u8, entry.key_ptr.*, "selection") and !std.mem.eql(u8, entry.key_ptr.*, "window") and !std.mem.eql(u8, entry.key_ptr.*, "reactor") and !std.mem.eql(u8, entry.key_ptr.*, "private_fixture"))
                gles_root.addImport(entry.key_ptr.*, entry.value_ptr.*);
        }
        const gles_selection = b.addOptions();
        gles_selection.addOption(bool, "live", false);
        gles_selection.addOption(bool, "gpu", false);
        gles_selection.addOption(bool, "gles", true);
        gles_selection.addOption(bool, "compute", false);
        gles_selection.addOption(Sdl, "sdl", .none);
        gles_root.addOptions("selection", gles_selection);
        gles_root.addImport("wattle_render_gles", gles);
        const gles_exe = b.addExecutable(.{ .name = "wattle-zoo-gles", .root_module = gles_root, .use_llvm = optimize != .debug, .use_lld = false });
        build_step.dependOn(&b.addInstallArtifact(gles_exe, .{}).step);
        runner.addArg("--reference");
        runner.addArtifactArg2(gles_exe, .{});
        if (gles_tests) {
            const proof = b.addTest(.{ .name = "zoo-gles-tests", .root_module = gles_root, .use_llvm = false, .use_lld = false });
            const run = b.addRunArtifact(proof);
            run.has_side_effects = true;
            test_step.dependOn(&run.step);
        }
    }
    var vulkan_exe: ?*std.Build.Step.Compile = null;
    if (!wsi_enabled or b.modules.get("wattle_render_vulkan_frame") == null or b.modules.get("wattle_window_libwayland_cpu") == null)
        wsi_build.dependOn(&b.addFail("WSI requires -Dvulkan-wsi=true and explicit Vulkan and libwayland graphs").step);
    if (!dmabuf_enabled or window == null or b.modules.get("wattle_render_vulkan_frame") == null)
        dmabuf_build.dependOn(&b.addFail("DMA-BUF requires -Dvulkan-dmabuf=true -Dwindow-dmabuf=true and Vulkan + Zig-wire Window").step);
    if (b.modules.get("wattle_render_vulkan_frame")) |gpu| {
        for ([_]bool{ false, true }) |compute| {
            if (compute and !compute_enabled) continue;
            const gpu_root = b.createModule(.{ .root_source_file = b.path("zoo/main.zig"), .target = target, .optimize = optimize });
            var imports = root.import_table.iterator();
            while (imports.next()) |entry| {
                if (!std.mem.eql(u8, entry.key_ptr.*, "selection") and !std.mem.eql(u8, entry.key_ptr.*, "window") and !std.mem.eql(u8, entry.key_ptr.*, "reactor") and !std.mem.eql(u8, entry.key_ptr.*, "private_fixture")) gpu_root.addImport(entry.key_ptr.*, entry.value_ptr.*);
            }
            const gpu_selection = b.addOptions();
            gpu_selection.addOption(bool, "live", false);
            gpu_selection.addOption(bool, "gpu", true);
            gpu_selection.addOption(bool, "gles", false);
            gpu_selection.addOption(bool, "compute", compute);
            gpu_selection.addOption(Sdl, "sdl", .none);
            gpu_root.addOptions("selection", gpu_selection);
            gpu_root.addImport("wattle_render_vulkan_frame", gpu);
            const gpu_exe = b.addExecutable(.{ .name = if (compute) "wattle-zoo-vulkan-compute" else "wattle-zoo-vulkan", .root_module = gpu_root, .use_llvm = optimize != .debug, .use_lld = false });
            build_step.dependOn(&b.addInstallArtifact(gpu_exe, .{}).step);
            if (wsi_enabled) if (b.modules.get("wattle_window_libwayland_cpu")) |lib_window| {
                const wsi_root = b.createModule(.{ .root_source_file = b.path("zoo/wsi.zig"), .target = target, .optimize = optimize });
                var wsi_imports = gpu_root.import_table.iterator();
                while (wsi_imports.next()) |entry| wsi_root.addImport(entry.key_ptr.*, entry.value_ptr.*);
                wsi_root.addImport("window", lib_window);
                wsi_root.addImport("reactor", reactor);
                wsi_root.addImport("private_fixture", fixture);
                const wsi_exe = b.addExecutable(.{ .name = if (compute) "wattle-zoo-wsi-compute" else "wattle-zoo-wsi-raster", .root_module = wsi_root, .use_llvm = optimize != .debug, .use_lld = false });
                wsi_build.dependOn(&b.addInstallArtifact(wsi_exe, .{}).step);
                const multi_root = b.createModule(.{ .root_source_file = b.path("zoo/wsi_multi.zig"), .target = target, .optimize = optimize });
                var multi_imports = wsi_root.import_table.iterator();
                while (multi_imports.next()) |entry| multi_root.addImport(entry.key_ptr.*, entry.value_ptr.*);
                const multi_exe = b.addExecutable(.{ .name = if (compute) "wattle-zoo-wsi-multi-compute" else "wattle-zoo-wsi-multi-raster", .root_module = multi_root, .use_llvm = optimize != .debug, .use_lld = false });
                wsi_build.dependOn(&b.addInstallArtifact(multi_exe, .{}).step);
            };
            if (dmabuf_enabled and window != null) {
                const direct = b.createModule(.{ .root_source_file = b.path("zoo/dmabuf.zig"), .target = target, .optimize = optimize });
                var direct_imports = gpu_root.import_table.iterator();
                while (direct_imports.next()) |entry| direct.addImport(entry.key_ptr.*, entry.value_ptr.*);
                direct.addImport("window", window.?);
                direct.addImport("reactor", reactor);
                direct.addImport("private_fixture", fixture);
                const direct_exe = b.addExecutable(.{ .name = if (compute) "wattle-zoo-dmabuf-compute" else "wattle-zoo-dmabuf-raster", .root_module = direct, .use_llvm = optimize != .debug, .use_lld = false });
                dmabuf_build.dependOn(&b.addInstallArtifact(direct_exe, .{}).step);
                const multi = b.createModule(.{ .root_source_file = b.path("zoo/dmabuf_multi.zig"), .target = target, .optimize = optimize });
                var multi_imports = direct.import_table.iterator();
                while (multi_imports.next()) |entry| multi.addImport(entry.key_ptr.*, entry.value_ptr.*);
                const multi_exe = b.addExecutable(.{ .name = if (compute) "wattle-zoo-dmabuf-multi-compute" else "wattle-zoo-dmabuf-multi-raster", .root_module = multi, .use_llvm = optimize != .debug, .use_lld = false });
                dmabuf_build.dependOn(&b.addInstallArtifact(multi_exe, .{}).step);
            }
            if (!compute) vulkan_exe = gpu_exe;
            const gpu_bench = b.step(if (compute) "zoo-vulkan-compute-bench" else "zoo-vulkan-bench", "Measure matched actual CPU/Vulkan Zoo scenes");
            const gpu_runner = b.addRunArtifact(measure_exe);
            gpu_runner.addArg("--binary");
            gpu_runner.addArtifactArg2(exe, .{});
            gpu_runner.addArg("--reference");
            gpu_runner.addArtifactArg2(gpu_exe, .{});
            if (compute) gpu_runner.addArg("--reference-async");
            gpu_runner.setCwd(b.path("."));
            gpu_runner.has_side_effects = true;
            if (out) |path| gpu_runner.addArgs(&.{ "--out", path });
            if (frames) |count| gpu_runner.addArgs(&.{ "--frames", b.fmt("{d}", .{count}) });
            if (repeats) |count| gpu_runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{count}) });
            gpu_bench.dependOn(&gpu_runner.step);
            if (vulkan_tests) {
                const gpu_tests = b.addTest(.{ .name = if (compute) "zoo-vulkan-compute-tests" else "zoo-vulkan-tests", .root_module = gpu_root, .use_llvm = false, .use_lld = false });
                const gpu_run = b.addRunArtifact(gpu_tests);
                gpu_run.has_side_effects = true;
                test_step.dependOn(&gpu_run.step);
            }
        }
    }
    if (sdl_enabled) {
        const sdl_build = b.step("zoo-sdl-build", "Build SDL software and Vulkan reference Zoo executables");
        const competition = b.step("zoo-competition", "Measure Wattle Vulkan/CPU and SDL references in one Zoo");
        const competition_runner = b.addRunArtifact(measure_exe);
        competition_runner.setCwd(b.path("."));
        competition_runner.has_side_effects = true;
        if (vulkan_exe) |gpu_exe| {
            competition_runner.addArg("--binary");
            competition_runner.addArtifactArg2(gpu_exe, .{});
            competition_runner.addArg("--reference");
            competition_runner.addArtifactArg2(exe, .{});
            competition.dependOn(&competition_runner.step);
        } else competition.dependOn(&b.addFail("Zoo competition requires a selected Vulkan renderer").step);
        if (out) |path| competition_runner.addArgs(&.{ "--out", path });
        if (frames) |count| competition_runner.addArgs(&.{ "--frames", b.fmt("{d}", .{count}) });
        if (repeats) |count| competition_runner.addArgs(&.{ "--repeats", b.fmt("{d}", .{count}) });
        if (b.option([]const u8, "zoo-bench-baseline", "Frozen previous Wattle Vulkan Zoo executable")) |baseline| {
            competition_runner.addArgs(&.{ "--baseline", baseline });
        }
        const headers = b.addWriteFiles();
        const header = headers.add("sdl-reference.h", "#include <SDL3/SDL.h>\n");
        const abi = b.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize });
        abi.linkSystemLibrary("SDL3", .{});
        const reference = b.createModule(.{
            .root_source_file = b.path("zoo/sdl_reference.zig"),
            .target = target,
            .optimize = optimize,
        });
        reference.addImport("wattle_render", render.?);
        reference.addImport("sdl_abi", abi.createModule());
        reference.linkSystemLibrary("SDL3", .{});
        for ([_]Sdl{ .software, .vulkan }) |backend| {
            const sdl_root = b.createModule(.{ .root_source_file = b.path("zoo/main.zig"), .target = target, .optimize = optimize });
            var imports = root.import_table.iterator();
            while (imports.next()) |entry| {
                if (!std.mem.eql(u8, entry.key_ptr.*, "selection") and !std.mem.eql(u8, entry.key_ptr.*, "window") and !std.mem.eql(u8, entry.key_ptr.*, "reactor") and !std.mem.eql(u8, entry.key_ptr.*, "private_fixture")) sdl_root.addImport(entry.key_ptr.*, entry.value_ptr.*);
            }
            const sdl_selection = b.addOptions();
            sdl_selection.addOption(bool, "live", false);
            sdl_selection.addOption(bool, "gpu", false);
            sdl_selection.addOption(bool, "gles", false);
            sdl_selection.addOption(bool, "compute", false);
            sdl_selection.addOption(Sdl, "sdl", backend);
            sdl_root.addOptions("selection", sdl_selection);
            sdl_root.addImport("sdl_reference", reference);
            const name = b.fmt("wattle-zoo-sdl-{s}", .{@tagName(backend)});
            const sdl_exe = b.addExecutable(.{ .name = name, .root_module = sdl_root, .use_llvm = optimize != .debug, .use_lld = false });
            sdl_build.dependOn(&b.addInstallArtifact(sdl_exe, .{}).step);
            competition_runner.addArg(if (backend == .vulkan) "--sdl-vulkan" else "--sdl-software");
            competition_runner.addArtifactArg2(sdl_exe, .{});
            const sdl_tests = b.addTest(.{ .name = b.fmt("{s}-tests", .{name}), .root_module = sdl_root, .use_llvm = false, .use_lld = false });
            const sdl_run = b.addRunArtifact(sdl_tests);
            sdl_run.has_side_effects = true;
            test_step.dependOn(&sdl_run.step);
        }
    }
    const tests = b.addTest(.{ .root_module = root, .use_llvm = false, .use_lld = false });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
