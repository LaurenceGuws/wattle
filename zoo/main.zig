//! Finite graphical consumer. No dependency on a particular compositor or
//! benchmark controller beyond the explicitly private capture mode.
const std = @import("std");
const render = @import("wattle_render");
const live_enabled = @import("selection").live;
const api = if (live_enabled) @import("window") else struct {};
const Window = if (live_enabled) api.Window else struct {};
const Scene = @import("scene.zig").Scene;
const use_gpu = @import("selection").gpu;
const use_gles = @import("selection").gles;
const use_sdl = @import("selection").sdl != .none;
const offscreen = use_gpu or use_gles or use_sdl;
const reactor = @import("reactor");
const harness = @import("harness");
const live_profile = @import("live_profile.zig");

const Resize = enum { none, density, letterbox };

const Options = struct {
    live: bool = false,
    hold: bool = false,
    measure: bool = false,
    profile: bool = false,
    asynchronous: bool = false,
    resize: Resize = .none,
    width: u32 = 720,
    height: u32 = 520,
    frames: u32 = 60,
    dose: u32 = 64,
    seed: u32 = 7,

    fn parse(args: []const [:0]const u8) !Options {
        var result: Options = .{};
        var i: usize = 0;
        while (i < args.len) {
            const name = args[i];
            i += 1;
            if (std.mem.eql(u8, name, "--live")) {
                result.live = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--resize") or std.mem.eql(u8, name, "--resize-letterbox")) {
                if (result.resize != .none) return error.InvalidOptions;
                result.resize = if (std.mem.eql(u8, name, "--resize")) .density else .letterbox;
                continue;
            }
            if (std.mem.eql(u8, name, "--async")) {
                result.asynchronous = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--measure")) {
                result.measure = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--profile")) {
                result.profile = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--hold")) {
                result.hold = true;
                continue;
            }
            if (i == args.len) return error.MissingValue;
            const value = std.fmt.parseInt(u32, args[i], 0) catch return error.InvalidValue;
            i += 1;
            if (std.mem.eql(u8, name, "--frames")) result.frames = value else if (std.mem.eql(u8, name, "--dose")) result.dose = value else if (std.mem.eql(u8, name, "--seed")) result.seed = value else if (std.mem.eql(u8, name, "--width")) result.width = value else if (std.mem.eql(u8, name, "--height")) result.height = value else return error.UnknownOption;
        }
        if (result.frames == 0 or result.frames > 3600 or result.dose > @import("scene.zig").max_dose or
            result.width < 96 or result.width > 4096 or result.height < 96 or result.height > 4096 or
            (result.hold and !result.live) or (result.measure and result.live) or (!live_enabled and result.live) or (!use_gpu and result.asynchronous) or
            (result.resize != .none and (use_sdl or result.live or result.width < 192 or result.height < 192 or result.frames % 2 != 0))) return error.InvalidOptions;
        if (result.profile and (!result.live or !result.hold or result.measure or result.frames != live_profile.total_frames)) return error.InvalidOptions;
        if (result.resize == .letterbox) {
            // zig-audit: acknowledge discard
            // reason: Admit the alternate extent before constructing the scene.
            _ = try letterboxExtent(.{ .width = result.width, .height = result.height });
        }
        return result;
    }
};

fn receipt(options: Options, extent: render.Extent, hash: [32]u8, frames: u64, callbacks: u64, releases: u64) void {
    std.debug.print("{{\"schema\":\"wattle-zoo.frame/v1\",\"seed\":{d},\"dose\":{d},\"frames\":{d},\"width\":{d},\"height\":{d},\"sha256\":\"{s}\",\"callbacks\":{d},\"releases\":{d}}}\n", .{
        options.seed, options.dose, frames, extent.width, extent.height, std.fmt.bytesToHex(hash, .lower), callbacks, releases,
    });
}

fn digest(pixels: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pixels, &hash, .{});
    return hash;
}

fn letterboxExtent(full: render.Extent) !render.Extent {
    const fitted = (try render.Viewport.fitExtent(full, @import("scene.zig").logical)).physical;
    // Remove half the letterbox space rather than round a fitted dimension
    // twice. The limiting axis and exact viewport density stay unchanged.
    const reduced: render.Extent = .{
        .width = full.width - (full.width - fitted.width) / 2,
        .height = full.height - (full.height - fitted.height) / 2,
    };
    if (std.meta.eql(full, reduced)) return error.InvalidOptions;
    const second = (try render.Viewport.fitExtent(reduced, @import("scene.zig").logical)).physical;
    if (second.width != fitted.width or second.height != fitted.height) return error.InvalidOptions;
    return reduced;
}

// Each resize workload ends at the full extent after an even loop.
// The letterbox variant retains a constant fitted viewport and density.
fn drawAtExtent(scene: *Scene, options: Options, target: @import("scene.zig").DrawTarget, iteration: u32) !void {
    if (use_sdl or options.resize == .none) return scene.draw(target, options.seed, iteration, options.dose);
    const full: render.Extent = .{ .width = options.width, .height = options.height };
    const size: render.Extent = if (iteration % 2 != 0) full else switch (options.resize) {
        .none => full,
        .density => .{ .width = options.width / 2, .height = options.height / 2 },
        .letterbox => try letterboxExtent(full),
    };
    if (use_gpu) {
        // The caller explicitly chooses to retire its preceding frame
        // before replacing the target; the renderer never waits implicitly.
        try scene.finish();
        try scene.renderer.resize(size);
        try scene.draw({}, options.seed, iteration, options.dose);
    } else if (use_gles) {
        try scene.renderer.resizeTarget(scene.gles_target, size);
        try scene.draw({}, options.seed, iteration, options.dose);
    } else {
        const resized = try render.Target.init(target.pixels, .{
            .width_px = size.width,
            .height_px = size.height,
            .stride_bytes = size.width * 4,
            .max_bytes = target.max_bytes,
        });
        try scene.draw(resized, options.seed, iteration, options.dose);
    }
}

const MeasuredScene = struct {
    scene: *Scene,
    options: Options,
    target: render.Target,

    /// Report retained renderer texture bytes, separate from allocator totals.
    pub fn payload(self: MeasuredScene) ?usize {
        return self.scene.renderer.usage().texture_bytes;
    }

    /// Execute the ordinary deterministic scene without a second drawing path.
    pub fn draw(self: MeasuredScene, iteration: usize) !void {
        try drawAtExtent(self.scene, self.options, if (offscreen) {} else self.target, @intCast(iteration));
    }

    /// Include the last completion in warmup and timed work.
    pub fn finish(self: MeasuredScene) !void {
        try self.scene.finish();
    }

    /// Capture once after the measured loop.
    pub fn capture(self: MeasuredScene) !void {
        if (use_gpu) {
            const info = self.scene.renderer.info();
            // Observe the completed frame before diagnostic readback may grow transfer storage.
            std.debug.print("gpu allocation bytes: image={d} texture={d} transfer={d} export={d} import={d} idle_import={d}\n", .{
                info.image_bytes, info.texture_bytes, info.transfer_bytes, info.export_bytes, info.import_bytes, info.idle_import_bytes,
            });
        }
        if (use_gles) {
            const info = self.scene.renderer.info();
            std.debug.print("gles allocation bytes: target={d} texture_payload={d} commands={d} coordinates={d} schedule={d}\n", .{ info.target_bytes, info.textures.texture_bytes, info.command_bytes, info.coordinate_bytes, info.schedule_bytes });
        }
        try self.scene.capture(self.target);
    }
};

fn headless(allocator: std.mem.Allocator, options: Options, scene: *Scene, tracker: ?*harness.Tracker) !void {
    if (offscreen and tracker == null) {
        // The ordinary GPU lane needs host pixels only for its final receipt.
        for (0..options.frames) |index| try drawAtExtent(scene, options, {}, @intCast(index));
        try scene.finish();
    }
    const bytes = try allocator.alloc(u8, @as(usize, options.width) * options.height * 4);
    defer allocator.free(bytes);
    const target = try render.Target.init(bytes, .{ .width_px = options.width, .height_px = options.height, .stride_bytes = options.width * 4, .max_bytes = bytes.len });
    if (tracker) |tracking| {
        try harness.measure(MeasuredScene, tracking, bytes, options.frames, .{
            .scene = scene,
            .options = options,
            .target = target,
        });
        return;
    }
    if (!offscreen) for (0..options.frames) |index| try drawAtExtent(scene, options, target, @intCast(index));
    try scene.capture(target);
    receipt(options, .{ .width = options.width, .height = options.height }, digest(bytes), options.frames, 0, 0);
}

const Live = struct {
    scene: *Scene,
    options: Options,
    iteration: u32 = 0,
    extent: render.Extent = undefined,
    hash: [32]u8 = undefined,
    measuring: bool = false,
    paint_ns: u64 = 0,

    fn paint(self: *Live, frame: Window.Frame) !void {
        const pixels = std.mem.sliceAsBytes(frame.pixels);
        self.extent = .{ .width = frame.layout.extent.width, .height = frame.layout.extent.height };
        const target = try render.Target.init(pixels, .{
            .width_px = self.extent.width,
            .height_px = self.extent.height,
            .stride_bytes = frame.layout.stride,
            .max_bytes = frame.layout.bytes,
        });
        const start = if (self.measuring) try harness.clock(.MONOTONIC) else 0;
        try self.scene.draw(target, self.options.seed, self.iteration, self.options.dose);
        if (self.measuring) self.paint_ns = (try harness.clock(.MONOTONIC)) - start;
        // Final proof capture only, not part of every draw.
        if (self.iteration + 1 == self.options.frames) self.hash = digest(pixels);
    }
};

fn pump(display: *Window.Display, deadline: u64) !void {
    switch (try reactor.turn(api, api, display, null, deadline, -1, false)) {
        .timeout => return error.Deadline,
        .control => return error.UnexpectedControl,
        .progress, .interrupted => {},
    }
}

fn live(init: std.process.Init, options: Options, scene: *Scene) !void {
    if (options.hold) try @import("private_fixture").requireCapture(init.environ_map, init.io, init.arena.allocator());
    var domain = api.Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("zoo domain retirement: {t}", .{err});
    const display = try Window.Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 3,
        .max_side = 8192,
        .max_buffer_bytes = 128 * 1024 * 1024,
        .mapped_bytes = 256 * 1024 * 1024,
    });
    defer display.destroy() catch |err| std.debug.panic("zoo display retirement: {t}", .{err});
    const ready = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
    while (!display.ready()) try pump(display, ready);

    const surface = try Window.Surface.create(display, .{ .width = options.width, .height = options.height }, .{ .toplevel = .{
        .title = "Wattle Zoo",
        .app_id = "wattle-zoo",
    } });
    defer surface.destroy() catch |err| std.debug.panic("zoo surface retirement: {t}", .{err});
    var state: Live = .{ .scene = scene, .options = options };
    if (options.profile) {
        try profileLive(display, surface, &state);
        return;
    }
    var deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
    while (state.iteration < options.frames) {
        surface.invalidate();
        switch (try surface.draw(&state, Live.paint)) {
            .presented => {
                state.iteration += 1;
                deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
            },
            .closed => return error.SurfaceClosed,
            .not_configured, .clean, .frame_pending, .buffers_busy, .budget_busy => try pump(display, deadline),
        }
    }
    // A compositor may retain the last buffer indefinitely. Wait for
    // frame completion, not release of the still displayed allocation.
    while (surface.callback != null) {
        if (surface.closed) return error.SurfaceClosed;
        try pump(display, deadline);
    }
    receipt(options, state.extent, state.hash, surface.presents, surface.frames, surface.releases);
    if (options.hold) {
        const hold_deadline = (try api.wait.nowNs()) + 15 * std.time.ns_per_s;
        while (true) {
            if (surface.closed) return error.SurfaceClosed;
            switch (try reactor.turn(api, api, display, null, hold_deadline, 0, false)) {
                .control => break,
                .timeout => return error.CaptureDeadline,
                .progress, .interrupted => {},
            }
        }
    }
}

fn profileHold(display: *Window.Display) !void {
    const deadline = (try api.wait.nowNs()) + 15 * std.time.ns_per_s;
    while (true) switch (try reactor.turn(api, api, display, null, deadline, 0, false)) {
        .control => break,
        .timeout => return error.Deadline,
        .progress, .interrupted => {},
    };
    if (try harness.readByte() != 'n') return error.Protocol;
}

fn profileLive(display: *Window.Display, surface: *Window.Surface, state: *Live) !void {
    var profile: live_profile.Profile = .{};
    for (0..live_profile.total_frames) |index| {
        if (index == live_profile.warmup_frames) {
            try harness.record("WARM {{\"width\":{d},\"height\":{d},\"frames\":{d},\"mapped_bytes\":{d},\"explicit_bytes\":0,\"logical_bytes\":0,\"reservation_bytes\":0}}\n", .{ state.extent.width, state.extent.height, surface.frames, display.mapped_bytes });
            try profileHold(display);
            try profile.begin(state.extent);
        }
        if (index == live_profile.warmup_frames + live_profile.measured_frames) {
            try profile.finish();
            try profileHold(display);
        }
        state.measuring = index >= live_profile.warmup_frames and index < live_profile.warmup_frames + live_profile.measured_frames;
        state.paint_ns = 0;
        const start = if (state.measuring) try harness.clock(.MONOTONIC) else 0;
        const deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
        surface.invalidate();
        while (true) switch (try surface.draw(state, Live.paint)) {
            .presented => break,
            .closed => return error.SurfaceClosed,
            .not_configured, .clean, .frame_pending, .buffers_busy, .budget_busy => try pump(display, deadline),
        };
        const published = if (state.measuring) try harness.clock(.MONOTONIC) else 0;
        while (surface.callback != null) {
            if (surface.closed) return error.SurfaceClosed;
            try pump(display, deadline);
        }
        if (state.measuring) try profile.append(state.extent, state.paint_ns, published - start - state.paint_ns, (try harness.clock(.MONOTONIC)) - published);
        state.iteration += 1;
        if (surface.frames != state.iteration or surface.presents != state.iteration) return error.FrameAccounting;
    }
    try harness.record("CAPTURE {{\"frame\":{d},\"width\":{d},\"height\":{d},\"callbacks\":{d},\"mapped_bytes\":{d},\"sha256\":\"{s}\"}}\n", .{ state.iteration, state.extent.width, state.extent.height, surface.frames, display.mapped_bytes, std.fmt.bytesToHex(state.hash, .lower) });
    try profileHold(display);
}

/// Execute a finite headless or explicitly selected Wayland workload.
pub fn main(init: std.process.Init) !void {
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    const options = try Options.parse(args);
    if (options.measure) {
        var tracker: harness.Tracker = .{ .backing = init.gpa };
        try harness.stage("cold", &tracker, 0);
        {
            const allocator = tracker.allocator();
            var scene = if (use_gles) try Scene.initGles(allocator, .{ .width = options.width, .height = options.height }, options.dose, init.minimal.environ) else try Scene.init(allocator, .{ .width = options.width, .height = options.height }, options.dose);
            defer scene.deinit();
            scene.asynchronous = options.asynchronous;
            try headless(allocator, options, &scene, &tracker);
        }
        try harness.stage("released", &tracker, 0);
        if (try harness.readByte() != 'q') return error.Protocol;
        return;
    }
    var scene = if (use_gles) try Scene.initGles(init.gpa, .{ .width = options.width, .height = options.height }, options.dose, init.minimal.environ) else try Scene.init(init.gpa, .{ .width = options.width, .height = options.height }, options.dose);
    defer scene.deinit();
    scene.asynchronous = options.asynchronous;
    if (live_enabled and options.live) try live(init, options, &scene) else try headless(init.gpa, options, &scene, null);
}

test "finite bounded CLI admission" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 1024), (try Options.parse(&.{ "--dose", "1024", "--frames", "10" })).dose);
    try t.expectError(error.InvalidOptions, Options.parse(&.{ "--frames", "0" }));
    if (use_sdl) {
        try t.expectError(error.InvalidOptions, Options.parse(&.{"--resize"}));
        try t.expectError(error.InvalidOptions, Options.parse(&.{"--live"}));
    } else {
        try t.expectEqual(Resize.density, (try Options.parse(&.{ "--resize", "--frames", "12" })).resize);
        try t.expectEqual(Resize.letterbox, (try Options.parse(&.{ "--resize-letterbox", "--width", "900" })).resize);
        try t.expectEqual(Resize.letterbox, (try Options.parse(&.{ "--resize-letterbox", "--width", "3840", "--height", "2160" })).resize);
        try t.expectError(error.InvalidOptions, Options.parse(&.{"--resize-letterbox"}));
        try t.expectError(error.InvalidOptions, Options.parse(&.{ "--resize", "--resize-letterbox" }));
    }
    try t.expectError(error.InvalidOptions, Options.parse(&.{ "--resize", "--frames", "3" }));
    try t.expectError(error.InvalidOptions, Options.parse(&.{ "--resize", "--width", "191" }));
    try t.expectError(error.InvalidOptions, Options.parse(&.{ "--resize", "--live" }));
    try t.expectError(error.InvalidOptions, Options.parse(&.{"--hold"}));
    try t.expectError(error.InvalidOptions, Options.parse(&.{ "--live", "--measure" }));
    if (!live_enabled) try t.expectError(error.InvalidOptions, Options.parse(&.{"--live"}));
    if (use_gpu) {
        try t.expect((try Options.parse(&.{"--async"})).asynchronous);
    } else try t.expectError(error.InvalidOptions, Options.parse(&.{"--async"}));
    try t.expect((try Options.parse(&.{"--measure"})).measure);
    try t.expectError(error.InvalidOptions, Options.parse(&.{ "--dose", "4097" }));
    try t.expectError(error.InvalidOptions, Options.parse(&.{ "--width", "4294967295" }));
    try t.expectError(error.MissingValue, Options.parse(&.{"--seed"}));
    try t.expectError(error.UnknownOption, Options.parse(&.{ "--nonsense", "1" }));
}

test {
    // zig-audit: acknowledge discard
    // reason: Include the deterministic consumer scene proof.
    _ = @import("scene.zig");
    if (use_sdl) {
        // zig-audit: acknowledge discard
        // reason: Include independent SDL raster expectations.
        _ = @import("sdl_tests.zig");
    }
    if (use_gpu) {
        // zig-audit: acknowledge discard
        // reason: Include the actual GPU painter retirement proof only in the GPU graph.
        _ = @import("gpu_tests.zig");
    }
}

test "held capture refuses unmarked and ambiguous inherited displays" {
    if (!live_enabled) return;
    const fixture = @import("private_fixture");
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", "/private");
    try env.put("WATTLE_SIM_RUNTIME", "/private");
    try env.put("WAYLAND_DISPLAY", "wayland-0");
    try fixture.requireCapture(&env, std.testing.io, std.testing.allocator);
    try env.put("WAYLAND_SOCKET", "3");
    try std.testing.expectError(error.PrivateFixtureRequired, fixture.requireCapture(&env, std.testing.io, std.testing.allocator));
    try env.put("WAYLAND_DISPLAY", "/dev/null");
    try env.put("WATTLE_SIM_RUNTIME", "/different");
    try std.testing.expectError(error.PrivateFixtureRequired, fixture.requireCapture(&env, std.testing.io, std.testing.allocator));
    try env.put("WATTLE_SIM_RUNTIME", "/private");
    for ([_][]const u8{ "0", "2", "03", "-1", "bad" }) |value| {
        try env.put("WAYLAND_SOCKET", value);
        try std.testing.expectError(error.InheritedSocketRefused, fixture.requireCapture(&env, std.testing.io, std.testing.allocator));
    }
}
