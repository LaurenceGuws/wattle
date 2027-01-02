//! Matched finite Win32 Zoo lanes. The measured process owns the actual
//! window, renderer, stream and painter. Optional external observations
//! occur only at explicitly acknowledged, quiescent phase boundaries.
const std = @import("std");
const cli = @import("cli");
const abi = @import("win32-abi");
const window = @import("wattle_window_win32");
const render = @import("wattle_render");
const scene = @import("scene.zig");
const frame_timing = @import("frame-timing");
const use_d3d12 = @import("race_selection").d3d12;
const gpu = if (use_d3d12) @import("wattle_render_d3d12") else struct {};
const d3d12_scene = if (use_d3d12) @import("d3d12_scene.zig") else struct {};

const name = if (use_d3d12) "d3d12" else "cpu";
const timeout_ms = 5000;
const max_windows = 4;
const max_frames = frame_timing.max_frames;
const full: window.Extent = .{ .width = 720, .height = 520 };
const reduced: window.Extent = .{ .width = 360, .height = 260 };
const seed = 19;
const doses = [_]u32{ 0, 64, 1024, 4096 };

const G = cli.Grammar(enum { race, verify, render_only, idle_probe });
const grammar: G.Command = .{
    .name = if (use_d3d12) "wattle-zoo-win32-d3d12-race" else "wattle-zoo-win32-cpu-race",
    .description = "Matched visible Win32 Zoo resource and timing trials",
    .children = &.{
        .{ .name = "verify", .description = "Compare deterministic frame identities outside measured work", .action = .verify },
        .{
            .name = "idle-probe",
            .description = "Distinguish caller thread and process CPU across idle transition",
            .action = .idle_probe,
            .options = &.{.{ .name = "seconds", .kind = .unsigned, .default_value = .{ .unsigned = 5 }, .description = "Observed idle time, 1..30 seconds" }},
        },
        .{
            .name = "render-only",
            .description = "Measure the same scene without native window presentation",
            .action = .render_only,
            .options = &.{
                .{ .name = "seconds", .kind = .unsigned, .default_value = .{ .unsigned = 2 }, .description = "Active interval per dose, 1..10 seconds" },
            },
        },
        .{
            .name = "race",
            .description = "Run idle, paced, uncapped, lifecycle and resize tracks",
            .action = .race,
            .options = &.{
                .{ .name = "seconds", .kind = .unsigned, .default_value = .{ .unsigned = 2 }, .description = "Active interval per dose, 1..10 seconds" },
                .{ .name = "observe", .kind = .flag, .description = "Wait for external process/GPU snapshots at quiescent boundaries" },
            },
        },
    },
};

const Clock = struct {
    frequency: u64,
    period: u64,
    refresh_numerator: u32,
    refresh_denominator: u32,

    fn init() !Clock {
        var frequency: abi.LARGE_INTEGER = undefined;
        if (abi.QueryPerformanceFrequency(&frequency) == 0 or frequency.QuadPart <= 0) return error.Clock;
        var timing: abi.DWM_TIMING_INFO = .{ .cbSize = @sizeOf(abi.DWM_TIMING_INFO) };
        if (abi.DwmGetCompositionTimingInfo(null, &timing) < 0 or timing.qpcRefreshPeriod == 0 or
            timing.rateRefresh.uiNumerator == 0 or timing.rateRefresh.uiDenominator == 0) return error.RefreshGeometry;
        return .{
            .frequency = @intCast(frequency.QuadPart),
            .period = timing.qpcRefreshPeriod,
            .refresh_numerator = timing.rateRefresh.uiNumerator,
            .refresh_denominator = timing.rateRefresh.uiDenominator,
        };
    }

    fn now() !u64 {
        var ticks: abi.LARGE_INTEGER = undefined;
        if (abi.QueryPerformanceCounter(&ticks) == 0 or ticks.QuadPart < 0) return error.Clock;
        return @intCast(ticks.QuadPart);
    }

    fn nanos(self: Clock, ticks: u64) u64 {
        return @intCast(@as(u128, ticks) * 1_000_000_000 / self.frequency);
    }
};

fn fileTime(value: abi.FILETIME) u64 {
    return @as(u64, value.dwHighDateTime) << 32 | value.dwLowDateTime;
}

fn cpuTime() !u64 {
    var created: abi.FILETIME = undefined;
    var exited: abi.FILETIME = undefined;
    var kernel: abi.FILETIME = undefined;
    var user: abi.FILETIME = undefined;
    if (abi.GetProcessTimes(abi.GetCurrentProcess(), &created, &exited, &kernel, &user) == 0) return error.ProcessTime;
    return fileTime(kernel) + fileTime(user);
}

fn threadTime() !u64 {
    var created: abi.FILETIME = undefined;
    var exited: abi.FILETIME = undefined;
    var kernel: abi.FILETIME = undefined;
    var user: abi.FILETIME = undefined;
    if (abi.GetThreadTimes(abi.GetCurrentThread(), &created, &exited, &kernel, &user) == 0) return error.ThreadTime;
    return fileTime(kernel) + fileTime(user);
}

// zig-audit: acknowledge anytype
// reason: Typed finite benchmark receipts share the same bounded JSON writer.
fn emit(value: anytype) !void {
    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try std.json.Stringify.value(value, .{}, &writer);
    std.debug.print("RACE {s}\n", .{writer.buffered()});
}

const Observer = struct {
    event: abi.HANDLE,
    name_bytes: [64]u8 = undefined,
    name_len: usize,

    fn init() !Observer {
        var result: Observer = undefined;
        const name_utf8 = try std.fmt.bufPrint(&result.name_bytes, "Local\\WattleZooRace-{d}", .{abi.GetCurrentProcessId()});
        result.name_len = name_utf8.len;
        var wide: [65:0]u16 = undefined;
        const units = try std.unicode.utf8ToUtf16Le(wide[0..64], name_utf8);
        wide[units] = 0;
        abi.SetLastError(0);
        result.event = abi.CreateEventW(null, 0, 0, wide[0..units :0]) orelse return error.SnapshotEvent;
        if (abi.GetLastError() == abi.ERROR_ALREADY_EXISTS) {
            result.deinit();
            return error.SnapshotEvent;
        }
        return result;
    }

    fn deinit(self: Observer) void {
        // zig-audit: acknowledge panic
        // reason: The uniquely owned snapshot event must retire successfully.
        if (abi.CloseHandle(self.event) == 0) @panic("Race event retirement");
    }

    fn wait(self: *Observer, display: *window.Display) !void {
        const deadline = abi.GetTickCount64() + 20000;
        for (0..4096) |_| {
            const remaining = deadline -| abi.GetTickCount64();
            if (remaining == 0) return error.SnapshotTimeout;
            switch (abi.MsgWaitForMultipleObjectsEx(1, &self.event, @intCast(remaining), abi.QS_ALLINPUT, abi.MWMO_INPUTAVAILABLE)) {
                abi.WAIT_OBJECT_0 => return,
                abi.WAIT_OBJECT_0 + 1 => if ((try display.pump(64)).quit) return error.WindowClosed,
                abi.WAIT_TIMEOUT => return error.SnapshotTimeout,
                else => return error.SnapshotEvent,
            }
        }
        return error.SnapshotTimeout;
    }
};

const Slot = struct {
    surface: *window.Surface,
    extent: window.Extent,
    lease: if (use_d3d12) window.PresentationLease else void,
    chain: if (use_d3d12) *gpu.Swapchain else void,
};

const Backing = struct {
    windows: u32,
    mapped_bytes: usize,
    target_bytes: u64 = 0,
    frame_upload_bytes: u64 = 0,
    texture_arena_bytes: u64 = 0,
    texture_payload_bytes: usize,
    texture_count: u32,
};

const Draw = struct {
    busy: u32 = 0,
    hash: ?[32]u8 = null,
};

const Race = struct {
    allocator: std.mem.Allocator,
    display: *window.Display,
    renderer: if (use_d3d12) *gpu.Renderer else void,
    workload: if (use_d3d12) d3d12_scene.Scene else scene.Scene,
    slots: [max_windows]?Slot = @splat(null),
    pending: if (use_d3d12) [2]?gpu.Submission else void = if (use_d3d12) @splat(null) else {},
    clock: Clock,

    fn init(allocator: std.mem.Allocator) !Race {
        const clock = try Clock.init();
        const display = try window.Display.create(allocator, .{
            .windows = max_windows,
            .max_side = full.width,
            .max_surface_bytes = 4 * 1024 * 1024,
            .max_mapped_bytes = if (use_d3d12) 0 else max_windows * 4 * 1024 * 1024,
        });
        errdefer display.destroy() catch |err| std.debug.panic("display retirement: {t}", .{err});
        const renderer = if (use_d3d12) gpu_owner: {
            var options = d3d12_scene.options(max_windows * 2);
            options.limits.max_side = full.width;
            options.limits.max_target_bytes = 4 * 1024 * 1024;
            options.limits.max_total_target_bytes = max_windows * 2 * 4 * 1024 * 1024;
            options.limits.max_readback_bytes = 4 * 1024 * 1024;
            options.limits.max_coordinates = 65536 + scene.max_dose * 72;
            options.limits.max_tile_references = 65536;
            options.limits.max_frame_bytes = 4 * 1024 * 1024;
            break :gpu_owner try gpu.Renderer.init(allocator, options);
        } else {};
        errdefer if (use_d3d12) renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
        const workload = if (use_d3d12) try d3d12_scene.Scene.init(allocator, renderer, 2) else try scene.Scene.init(allocator, scene.logical, scene.max_dose);
        return .{ .allocator = allocator, .display = display, .renderer = renderer, .workload = workload, .clock = clock };
    }

    fn deinit(self: *Race) void {
        self.finish() catch |err| std.debug.panic("stream retirement: {t}", .{err});
        var index: usize = self.slots.len;
        while (index != 0) {
            index -= 1;
            if (self.slots[index] != null) self.close(index) catch |err| std.debug.panic("race window retirement: {t}", .{err});
        }
        self.workload.deinit();
        if (use_d3d12) self.renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
        self.display.destroy() catch |err| std.debug.panic("display retirement: {t}", .{err});
    }

    fn create(self: *Race, index: usize, visible: bool) !void {
        std.debug.assert(index < self.slots.len and self.slots[index] == null);
        var title: [64]u8 = undefined;
        const label = try std.fmt.bufPrint(&title, "Wattle Zoo {s} {d}", .{ name, index + 1 });
        const surface = if (use_d3d12) try window.Surface.createExternal(self.display, full, label) else try window.Surface.create(self.display, full, label);
        errdefer surface.destroy() catch |err| std.debug.panic("surface retirement: {t}", .{err});
        const lease = if (use_d3d12) try surface.borrowPresentation() else {};
        errdefer if (use_d3d12) surface.releasePresentation(lease) catch |err| std.debug.panic("lease retirement: {t}", .{err});
        const chain = if (use_d3d12) try self.renderer.createSwapchain(try lease.hwnd(surface), .{ .width = full.width, .height = full.height }) else {};
        errdefer if (use_d3d12) chain.destroy(timeout_ms) catch |err| std.debug.panic("chain retirement: {t}", .{err});
        if (visible) {
            // zig-audit: acknowledge ptr_cast
            // reason: The surface lends the exact native HWND on its owner thread.
            const hwnd: abi.HWND = @ptrCast(try surface.windowHandle());
            const monitor = abi.MonitorFromWindow(hwnd, abi.MONITOR_DEFAULTTONEAREST) orelse return error.WindowGeometry;
            var info: abi.MONITORINFO = .{ .cbSize = @sizeOf(abi.MONITORINFO) };
            if (abi.GetMonitorInfoW(monitor, &info) == 0) return error.WindowGeometry;
            const corners: abi.DWM_WINDOW_CORNER_PREFERENCE = abi.DWMWCP_DONOTROUND;
            const result = abi.DwmSetWindowAttribute(hwnd, abi.DWMWA_WINDOW_CORNER_PREFERENCE, &corners, @sizeOf(@TypeOf(corners)));
            if (result < 0 and result != abi.E_INVALIDARG) return error.WindowGeometry;
            const x = info.rcWork.left + 8 + @as(i32, @intCast(index)) * 800;
            if (x + @as(i32, @intCast(full.width)) + 16 > info.rcWork.right) return error.WindowGeometry;
            if (abi.SetWindowPos(hwnd, abi.HWND_TOPMOST, x, info.rcWork.top + 8, 0, 0, abi.SWP_NOACTIVATE | abi.SWP_NOSIZE) == 0) return error.WindowGeometry;
            try surface.show();
        }
        if (!std.meta.eql((try surface.status()).extent, @as(?window.Extent, full))) return error.WindowGeometry;
        self.slots[index] = .{ .surface = surface, .extent = full, .lease = lease, .chain = chain };
    }

    fn finish(self: *Race) !void {
        if (use_d3d12) {
            for (&self.pending) |*pending| {
                if (pending.*) |receipt| {
                    try receipt.wait(timeout_ms);
                    pending.* = null;
                }
            }
        }
    }

    fn close(self: *Race, index: usize) !void {
        try self.finish();
        const slot = self.slots[index].?;
        if (use_d3d12) {
            slot.chain.discardReady(timeout_ms) catch |err| switch (err) {
                error.PresentRequired, error.DeviceLost => {},
                else => return err,
            };
            try slot.chain.destroy(timeout_ms);
            try slot.surface.releasePresentation(slot.lease);
        }
        try slot.surface.destroy();
        self.slots[index] = null;
    }

    fn resize(self: *Race, index: usize, extent: window.Extent) !void {
        try self.finish();
        const slot = &self.slots[index].?;
        try slot.surface.setExtent(extent);
        if (!std.meta.eql((try slot.surface.status()).extent, @as(?window.Extent, extent))) return error.WindowGeometry;
        if (use_d3d12) try slot.chain.resize(.{ .width = extent.width, .height = extent.height }, timeout_ms);
        slot.extent = extent;
    }

    fn pump(self: *Race) !void {
        if ((try self.display.pump(64)).quit) return error.WindowClosed;
        for (self.slots) |entry| if (entry) |slot| {
            if ((try slot.surface.status()).close_requested) return error.WindowClosed;
        };
    }

    fn waitUntil(self: *Race, deadline: u64) !void {
        while (true) {
            const now = try Clock.now();
            if (now >= deadline) return;
            try self.pump();
            const remaining = self.clock.nanos(deadline - now);
            // zig-audit: acknowledge discard
            // reason: The bounded window owner wait is followed by message pumping and the exact clock.
            _ = try self.display.wait(&.{}, @intCast(@min(100, (remaining + 999999) / 1_000_000)));
        }
    }

    fn draw(self: *Race, index: usize, step: u32, dose: u32, interval: u32, capture: bool) !Draw {
        const slot = &self.slots[index].?;
        if (use_d3d12) {
            const physical: render.Extent = .{ .width = slot.extent.width, .height = slot.extent.height };
            const viewport = try render.Viewport.fitExtent(physical, scene.logical);
            const stream = try slot.chain.currentIndex();
            if (self.pending[stream]) |receipt| {
                try receipt.wait(timeout_ms);
                self.pending[stream] = null;
            }
            try self.workload.prepare(viewport, seed, step, stream);
            const frame = try slot.chain.begin(viewport, timeout_ms);
            var recording = true;
            errdefer if (recording) frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
            try self.workload.draw(frame, seed, step, dose, stream);
            self.pending[stream] = try frame.submit();
            recording = false;
            var result: Draw = .{};
            if (capture) {
                try self.pending[stream].?.wait(timeout_ms);
                self.pending[stream] = null;
                const pixels = try self.allocator.alloc(u8, @as(usize, physical.width) * physical.height * 4);
                defer self.allocator.free(pixels);
                const target = try render.Target.init(pixels, .{ .width_px = physical.width, .height_px = physical.height, .stride_bytes = physical.width * 4, .max_bytes = pixels.len });
                try slot.chain.captureReady(target, timeout_ms);
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(pixels, &hash, .{});
                result.hash = hash;
            }
            const deadline = abi.GetTickCount64() + timeout_ms;
            for (0..4096) |_| {
                switch (try slot.chain.present(interval)) {
                    .presented => {
                        try slot.lease.presented(slot.surface, slot.extent);
                        return result;
                    },
                    .busy => {
                        result.busy += 1;
                        try self.pump();
                        if (abi.GetTickCount64() >= deadline) break;
                        // zig-audit: acknowledge discard
                        // reason: Yield a bounded wait between busy presentation attempts.
                        _ = try self.display.wait(&.{}, 1);
                    },
                    .status => return error.PresentationFailed,
                }
            }
            return error.PresentTimeout;
        } else {
            const frame = try slot.surface.begin();
            var borrowed = true;
            errdefer if (borrowed) slot.surface.cancel(frame) catch |err| std.debug.panic("frame retirement: {t}", .{err});
            const buffer = try frame.buffer(slot.surface);
            const target = try render.Target.init(buffer.pixels, .{
                .width_px = buffer.layout.extent.width,
                .height_px = buffer.layout.extent.height,
                .stride_bytes = buffer.layout.stride,
                .max_bytes = buffer.layout.bytes,
            });
            try self.workload.draw(target, seed, step, dose);
            var result: Draw = .{};
            if (capture) {
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(buffer.pixels, &hash, .{});
                result.hash = hash;
            }
            borrowed = false;
            try slot.surface.present(frame);
            return result;
        }
    }

    fn backing(self: *Race) !Backing {
        var count: u32 = 0;
        for (self.slots) |slot| if (slot != null) {
            count += 1;
        };
        const usage = if (use_d3d12) self.renderer.usage() else self.workload.renderer.usage();
        return .{
            .windows = count,
            .mapped_bytes = try self.display.mappedBytes(),
            .target_bytes = if (use_d3d12) self.renderer.targetBytes() else 0,
            .frame_upload_bytes = if (use_d3d12) self.renderer.frameBytes() else 0,
            .texture_arena_bytes = if (use_d3d12) self.renderer.textureBytes() else 0,
            .texture_payload_bytes = usage.texture_bytes,
            .texture_count = usage.textures,
        };
    }

    fn snapshot(self: *Race, observer: ?*Observer, phase: []const u8) !void {
        try self.finish();
        if (abi.DwmFlush() < 0) return error.CompositorFlush;
        var handles: u32 = 0;
        if (abi.GetProcessHandleCount(abi.GetCurrentProcess(), &handles) == 0) return error.ProcessHandles;
        try emit(.{
            .event = "snapshot",
            .backend = name,
            .pid = abi.GetCurrentProcessId(),
            .phase = phase,
            .ack = if (observer) |o| o.name_bytes[0..o.name_len] else "",
            .handles = handles,
            .backing = try self.backing(),
        });
        if (observer) |o| try o.wait(self.display);
    }

    fn idle(self: *Race, phase: []const u8, seconds: u32) !void {
        try self.finish();
        const cpu_start = try cpuTime();
        const start = try Clock.now();
        try self.waitUntil(start + self.clock.frequency * seconds);
        const end = try Clock.now();
        try emit(.{
            .event = "idle",
            .backend = name,
            .phase = phase,
            .wall_ns = self.clock.nanos(end - start),
            .cpu_100ns = (try cpuTime()) - cpu_start,
            .backing = try self.backing(),
        });
    }

    fn measure(self: *Race, phase: []const u8, dose: u32, seconds: u32, paced: bool, samples: []u64) !void {
        try self.finish();
        const cpu_start = try cpuTime();
        const start = try Clock.now();
        const deadline = start + self.clock.frequency * seconds;
        var next = start;
        var count: usize = 0;
        var missed: u64 = 0;
        var busy: u64 = 0;
        while (count < samples.len) {
            if (paced) {
                if (next >= deadline) break;
                try self.waitUntil(next);
            }
            try self.pump();
            const frame_start = try Clock.now();
            if (frame_start >= deadline) break;
            if (paced) {
                const skipped = (frame_start -| next) / self.clock.period;
                missed += skipped;
                next += (skipped + 1) * self.clock.period;
            }
            const result = try self.draw(0, @intCast(count), dose, if (paced) 1 else 0, false);
            const end = try Clock.now();
            samples[count] = self.clock.nanos(end - frame_start);
            count += 1;
            busy += result.busy;
        }
        try self.finish();
        const end = try Clock.now();
        const cpu_end = try cpuTime();
        if (count == 0) return error.NoFrames;
        const statistics = frame_timing.summarize(samples[0..count]);
        try emit(.{
            .event = "trial",
            .backend = name,
            .phase = phase,
            .mode = if (paced) "paced" else "uncapped",
            .dose = dose,
            .frames = count,
            .wall_ns = self.clock.nanos(end - start),
            .cpu_100ns = cpu_end - cpu_start,
            .missed_slots = missed,
            .present_busy_retries = busy,
            .frame_ns = statistics,
            .sample_cap_reached = count == samples.len,
            .backing = try self.backing(),
        });
    }
};

fn verify(race: *Race) !void {
    try race.create(0, true);
    for ([_]u32{ 0, 64, 1024, 4096 }, 0..) |dose, index| {
        try race.pump();
        const result = try race.draw(0, @intCast(index), dose, 1, true);
        const hash = result.hash orelse return error.MissingVerification;
        try emit(.{ .event = "verify", .backend = name, .step = index, .dose = dose, .sha256 = std.fmt.bytesToHex(hash, .lower) });
    }
    try race.finish();
}

fn lifecycle(race: *Race, observer: ?*Observer, seconds: u32, samples: []u64, phase: []const u8) !void {
    try race.idle(phase, 1);
    try race.measure(phase, 64, seconds, true, samples);
    try race.snapshot(observer, phase);
}

fn run(race: *Race, observer: ?*Observer, seconds: u32) !void {
    var samples: [max_frames]u64 = undefined;
    try race.snapshot(observer, "renderer_ready");
    try race.create(0, true);
    for (0..12) |step| {
        // zig-audit: acknowledge discard
        // reason: Warmup frames have no timing or capture receipt.
        _ = try race.draw(0, @intCast(step), 64, 1, false);
    }
    try race.idle("warm_idle", seconds);
    try race.snapshot(observer, "warm_idle");
    for (doses) |dose| {
        try race.measure("single", dose, seconds, true, &samples);
    }
    try race.snapshot(observer, "paced_loaded");
    for (doses) |dose| {
        try race.measure("single", dose, seconds, false, &samples);
    }
    try race.snapshot(observer, "uncapped_loaded");
    try lifecycle(race, observer, seconds, &samples, "multi1");
    try race.create(1, true);
    // zig-audit: acknowledge discard
    // reason: Initialize the passive visible window exactly once.
    _ = try race.draw(1, 0, 64, 1, false);
    try lifecycle(race, observer, seconds, &samples, "multi2");
    for (2..max_windows) |index| {
        try race.create(index, false);
        // zig-audit: acknowledge discard
        // reason: Initialize each hidden passive window exactly once.
        _ = try race.draw(index, 0, 64, 0, false);
    }
    try lifecycle(race, observer, seconds, &samples, "multi4");
    try race.close(3);
    try race.close(2);
    try lifecycle(race, observer, seconds, &samples, "multi2_return");
    try race.close(1);
    try lifecycle(race, observer, seconds, &samples, "multi1_return");

    const cpu_start = try cpuTime();
    const start = try Clock.now();
    var resize_samples: [16]u64 = undefined;
    var min_backing: u64 = std.math.maxInt(u64);
    var max_backing: u64 = 0;
    for (&resize_samples, 0..) |*sample, index| {
        const before = try Clock.now();
        try race.resize(0, if (index % 2 == 0) reduced else full);
        // zig-audit: acknowledge discard
        // reason: The resize track observes completed draw and presentation time, not a pixel capture.
        _ = try race.draw(0, @intCast(index), 64, 1, false);
        try race.finish();
        sample.* = race.clock.nanos((try Clock.now()) - before);
        const backing = try race.backing();
        const bytes = if (use_d3d12) backing.target_bytes else backing.mapped_bytes;
        min_backing = @min(min_backing, bytes);
        max_backing = @max(max_backing, bytes);
    }
    const end = try Clock.now();
    try emit(.{
        .event = "resize",
        .backend = name,
        .frames = resize_samples.len,
        .wall_ns = race.clock.nanos(end - start),
        .cpu_100ns = (try cpuTime()) - cpu_start,
        .frame_ns = frame_timing.summarize(&resize_samples),
        .min_backing_bytes = min_backing,
        .max_backing_bytes = max_backing,
        .backing = try race.backing(),
    });
    try race.snapshot(observer, "resize_return");
    try race.close(0);
    try race.snapshot(observer, "windows_retired");
}

const OffscreenTargets = if (use_d3d12) [2]gpu.TargetId else render.Target;
const Stages = struct {
    wait_ticks: u64 = 0,
    prepare_ticks: u64 = 0,
    record_ticks: u64 = 0,
    submit_ticks: u64 = 0,
};

fn renderOnlyFrame(race: *Race, targets: OffscreenTargets, viewport: render.Viewport, step: u32, dose: u32, stages: *Stages, frame_start: u64) !void {
    if (use_d3d12) {
        const stream = step % targets.len;
        if (race.pending[stream]) |receipt| {
            try receipt.wait(timeout_ms);
            race.pending[stream] = null;
        }
        const prepared_start = try Clock.now();
        stages.wait_ticks += prepared_start - frame_start;
        try race.workload.prepare(viewport, seed, step, stream);
        const record_start = try Clock.now();
        stages.prepare_ticks += record_start - prepared_start;
        const frame = try race.renderer.begin(targets[stream], viewport);
        var recording = true;
        errdefer if (recording) frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
        try race.workload.draw(frame, seed, step, dose, stream);
        const submit_start = try Clock.now();
        stages.record_ticks += submit_start - record_start;
        race.pending[stream] = try frame.submit();
        recording = false;
        stages.submit_ticks += (try Clock.now()) - submit_start;
    } else try race.workload.draw(targets, seed, step, dose);
}

// Pure renderer calibration on the same decoded sprite, stream and
// text painter. Explicit completion fences distinguish completed work
// from queued commands and leave presentation entirely outside this track.
fn renderOnly(race: *Race, seconds: u32) !void {
    const physical: render.Extent = .{ .width = full.width, .height = full.height };
    const viewport = try render.Viewport.fitExtent(physical, scene.logical);
    const ids = if (use_d3d12) pair: {
        const a = try race.renderer.createTarget(physical);
        errdefer race.renderer.destroyTarget(a) catch |err| std.debug.panic("target retirement: {t}", .{err});
        break :pair [2]gpu.TargetId{ a, try race.renderer.createTarget(physical) };
    } else {};
    defer if (use_d3d12) {
        race.finish() catch |err| std.debug.panic("stream retirement: {t}", .{err});
        for (ids) |id| race.renderer.destroyTarget(id) catch |err| std.debug.panic("target retirement: {t}", .{err});
    };
    const pixels = if (!use_d3d12) try race.allocator.alloc(u8, @as(usize, full.width) * full.height * 4) else {};
    defer if (!use_d3d12) race.allocator.free(pixels);
    const target = if (!use_d3d12) try render.Target.init(pixels, .{ .width_px = full.width, .height_px = full.height, .stride_bytes = full.width * 4, .max_bytes = pixels.len }) else {};
    const owned = if (use_d3d12) ids else target;
    var samples: [max_frames]u64 = undefined;
    for (doses) |dose| {
        var warm: Stages = .{};
        for (0..8) |step| try renderOnlyFrame(race, owned, viewport, @intCast(step), dose, &warm, try Clock.now());
        try race.finish();
        var count: usize = 0;
        var stages: Stages = .{};
        const cpu_start = try cpuTime();
        const start = try Clock.now();
        const deadline = start + race.clock.frequency * seconds;
        while (count < samples.len) : (count += 1) {
            const frame_start = try Clock.now();
            if (frame_start >= deadline) break;
            try renderOnlyFrame(race, owned, viewport, @intCast(count), dose, &stages, frame_start);
            samples[count] = race.clock.nanos((try Clock.now()) - frame_start);
        }
        try race.finish();
        const end = try Clock.now();
        const cpu_end = try cpuTime();
        if (count == 0) return error.NoFrames;
        try emit(.{
            .event = "render_only",
            .backend = name,
            .dose = dose,
            .frames = count,
            .wall_ns = race.clock.nanos(end - start),
            .cpu_100ns = cpu_end - cpu_start,
            .frame_ns = frame_timing.summarize(samples[0..count]),
            .reuse_wait_ns = race.clock.nanos(stages.wait_ticks),
            .stream_prepare_ns = race.clock.nanos(stages.prepare_ticks),
            .record_ns = race.clock.nanos(stages.record_ticks),
            .submit_ns = race.clock.nanos(stages.submit_ticks),
            .sample_cap_reached = count == samples.len,
            .cpu_target_bytes = if (use_d3d12) 0 else pixels.len,
            .backing = try race.backing(),
        });
    }
}

// The initial idle transition can include asynchronous driver work.
// Attribute caller-thread CPU and process-wide CPU separately while the
// window is quiescent, then observe the settled state after DwmFlush.
fn idleProbe(race: *Race, seconds: u32) !void {
    try race.create(0, true);
    for (0..12) |step| {
        // zig-audit: acknowledge discard
        // reason: Warm the same real painter, stream and presentation chain as the race.
        _ = try race.draw(0, @intCast(step), 64, 1, false);
    }
    try race.finish();
    for (0..seconds) |slice| {
        if (slice == 2 and abi.DwmFlush() < 0) return error.CompositorFlush;
        if (slice == 20) {
            // zig-audit: acknowledge discard
            // reason: Observe whether a single interval-zero Present changes settled idle behavior.
            _ = try race.draw(0, 12, 64, 0, false);
            try race.finish();
        }
        const cpu_start = try cpuTime();
        const thread_start = try threadTime();
        const start = try Clock.now();
        const deadline = start + race.clock.frequency;
        var waits: u32 = 0;
        var ready: u32 = 0;
        var messages: u64 = 0;
        for (0..100000) |_| {
            const now = try Clock.now();
            if (now >= deadline) break;
            const pump = try race.display.pump(64);
            if (pump.quit or (try race.slots[0].?.surface.status()).close_requested) return error.WindowClosed;
            messages += pump.messages;
            const remaining = race.clock.nanos(deadline - now);
            const outcome = try race.display.wait(&.{}, @intCast(@min(100, (remaining + 999999) / 1_000_000)));
            waits += 1;
            if (outcome == .messages) ready += 1;
        }
        const end = try Clock.now();
        if (end < deadline) return error.IdleProbeLimit;
        try emit(.{
            .event = "idle_probe",
            .backend = name,
            .slice = slice,
            .after_dwm_flush = slice >= 2,
            .after_interval_zero = slice >= 20,
            .wall_ns = race.clock.nanos(end - start),
            .cpu_100ns = (try cpuTime()) - cpu_start,
            .thread_100ns = (try threadTime()) - thread_start,
            .waits = waits,
            .ready_waits = ready,
            .messages = messages,
        });
    }
}

/// Execute a bounded, deterministic Win32 race or a separate correctness proof.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    const call = switch (G.parse(&grammar, args[1..], &bindings, .{})) {
        .invoke => |value| value,
        .help => |scope| {
            var buffer: [4096]u8 = undefined;
            var writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
            try G.writeHelp(scope, &writer.interface, .plain);
            try writer.interface.flush();
            return;
        },
        else => return error.InvalidArguments,
    };
    const seconds: u32 = if (call.action != .verify) std.math.cast(u32, (call.effectiveOption("seconds") orelse return error.InvalidArguments).unsigned) orelse return error.InvalidArguments else 0;
    if (call.action != .verify and (seconds == 0 or seconds > (if (call.action == .idle_probe) @as(u32, 30) else 10))) return error.InvalidArguments;
    var observer: ?Observer = if (call.action == .race and call.effectiveOption("observe") != null) try Observer.init() else null;
    defer if (observer) |o| o.deinit();
    var race = try Race.init(init.gpa);
    defer race.deinit();
    try emit(.{
        .event = "start",
        .backend = name,
        .pid = abi.GetCurrentProcessId(),
        .refresh_numerator = race.clock.refresh_numerator,
        .refresh_denominator = race.clock.refresh_denominator,
        .width = full.width,
        .height = full.height,
        .duration_seconds = seconds,
    });
    switch (call.action) {
        .verify => try verify(&race),
        .idle_probe => try idleProbe(&race, seconds),
        .render_only => try renderOnly(&race, seconds),
        .race => try run(&race, if (observer != null) &observer.? else null, seconds),
    }
    try emit(.{ .event = "complete", .backend = name });
}
