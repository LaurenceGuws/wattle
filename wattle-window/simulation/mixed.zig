//! Two simultaneous real role owners, one domain, one caller-owned wait set.
const std = @import("std");
const linux = std.os.linux;
const native_api = @import("native-cpu");
const lib_api = @import("lib-cpu");
const native = native_api.client;
const lib = lib_api.client;
const h = @import("harness");
const reactor = @import("reactor.zig");
const wait = native.wait;
const Raw = native_api.Window;
const Lib = lib_api.Window;
const extent: Raw.Extent = .{ .width = 128, .height = 64 };
const a_color: u32 = 0x0011cc55;
const b_color: u32 = 0x00cc9933;

fn pump(a: ?*Raw.Display, b: ?*Lib.Display, deadline: u64, control: bool) !?u8 {
    return switch (try reactor.turn(native_api, lib_api, a, b, deadline, if (control) 0 else -1, false)) {
        .timeout => error.Timeout,
        .control => try h.readByte(),
        .interrupted, .progress => null,
    };
}

fn paint(comptime W: type) type {
    return struct {
        fn apply(color: u32, frame: W.Frame) !void {
            @memset(frame.pixels, color);
        }
    };
}

fn layer(comptime W: type, d: *W.Display, output_name: []const u8, namespace: [:0]const u8) !*W.Surface {
    return W.Surface.create(d, extent, .{ .layer = .{
        .output = d.outputNamed(output_name) orelse return error.OutputMissing,
        .namespace = namespace,
        .level = .overlay,
        .anchor = .{ .top = true, .right = true },
        .exclusive_zone = -1,
        .keyboard = .none,
        .margin = .{ 16, 16, 0, 0 },
    } });
}

fn settled(comptime W: type, s: *W.Surface, scale: u32, color: u32) !bool {
    if (s.closed) return error.UnexpectedClose;
    if (try s.draw(color, paint(W).apply) == .closed) return error.UnexpectedClose;
    return s.logical != null and std.meta.eql(s.logical.?, extent) and s.scale == scale and
        !s.dirty and s.callback == null and s.last_layout != null and
        s.presents == s.frames and s.presents == s.releases;
}

fn settle(a: ?*Raw.Display, b: ?*Lib.Display, sa: ?*Raw.Surface, sb: ?*Lib.Surface, color_b: u32) !void {
    const deadline = (try wait.nowNs()) + 5 * std.time.ns_per_s;
    while (true) {
        const ra = if (sa) |s| try settled(Raw, s, 120, a_color) else true;
        const rb = if (sb) |s| try settled(Lib, s, 180, color_b) else true;
        if (ra and rb) break;
        if (try pump(a, b, deadline, false) != null) return error.UnexpectedControl;
    }
}

fn fence(a: ?*Raw.Display, b: ?*Lib.Display) !void {
    if (a) |d| try d.barrier();
    if (b) |d| try d.barrier();
    const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
    while ((a != null and a.?.sync != null) or (b != null and b.?.sync != null)) if (try pump(a, b, deadline, false) != null) return error.UnexpectedControl;
}

fn command(a: ?*Raw.Display, b: ?*Lib.Display, expected: u8) !void {
    const deadline = (try wait.nowNs()) + 15 * std.time.ns_per_s;
    while (true) if (try pump(a, b, deadline, true)) |ch| {
        if (ch != expected) return error.Command;
        return;
    };
}

fn describe(comptime W: type, s: *W.Surface, name: []const u8) !void {
    try h.record("layer {s} {d} {d} {d} {d} {d} {d} {d}\n", .{ name, s.surface.stamp, s.scale, s.presents, s.frames, s.releases, s.last_layout.?.extent.width, s.last_layout.?.extent.height });
}

/// Run the finite mixed-domain scenario with distinct live owners.
pub fn run(init: std.process.Init) !void {
    var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
    var domain = native.Domain.init(2);
    defer domain.deinit() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
    try h.stage("cold", &tracker, 0);
    if (try h.readByte() != 's') return error.Command;
    const raw_limits: Raw.Limits = .{ .surfaces = 1, .buffers_per_surface = 2, .max_side = 4096, .max_buffer_bytes = 4 * 1024 * 1024, .mapped_bytes = 8 * 1024 * 1024 };
    const lib_limits: Lib.Limits = .{ .surfaces = 1, .buffers_per_surface = 2, .max_side = 4096, .max_buffer_bytes = 4 * 1024 * 1024, .mapped_bytes = 8 * 1024 * 1024 };
    var a: ?*Raw.Display = try Raw.Display.open(tracker.allocator(), &domain, init.environ_map, raw_limits);
    defer if (a) |d| d.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
    const b = try Lib.Display.open(tracker.allocator(), &domain, init.environ_map, lib_limits);
    var b_live = true;
    defer if (b_live) b.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
    if (domain.count != 2) return error.DomainCount;
    const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
    while (!a.?.ready() or !b.ready()) if (try pump(a, b, deadline, false) != null) return error.UnexpectedControl;
    const original_display = a.?.conn.requests().display().stamp;
    const original_output = a.?.outputNamed("HEADLESS-2") orelse return error.OutputMissing;
    if (original_display == b.conn.requests().display().stamp) return error.OwnerAlias;
    var sa: ?*Raw.Surface = try layer(Raw, a.?, "HEADLESS-2", "mixed-native");
    defer if (sa) |s| s.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
    var sb: ?*Lib.Surface = try layer(Lib, b, "HEADLESS-1", "mixed-lib");
    defer if (sb) |s| s.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
    const b_stamp = sb.?.surface.stamp;
    const old_a_stamp = sa.?.surface.stamp;
    try settle(a, b, sa, sb, b_color);
    try fence(a, b);
    try describe(Raw, sa.?, "a");
    try describe(Lib, sb.?, "b");
    try h.record("stage both {d} {d}\n", .{ domain.count, a.?.mapped_bytes + b.mapped_bytes });
    try command(a, b, 'r');
    const first = sa.?;
    sa = null;
    try first.destroy();
    try fence(a, b);
    const first_display = a.?;
    a = null;
    try first_display.destroy();
    if (domain.count != 1) return error.DomainCount;
    sb.?.invalidate();
    try settle(null, b, null, sb, 0x009933cc);
    try fence(null, b);
    if (sb.?.surface.stamp != b_stamp) return error.SurfaceRecreated;
    try describe(Lib, sb.?, "b");
    try h.record("stage survivor {d} {d}\n", .{ domain.count, b.mapped_bytes });
    try command(null, b, 'n');
    a = try Raw.Display.open(tracker.allocator(), &domain, init.environ_map, raw_limits);
    const next_deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
    while (!a.?.ready()) if (try pump(a, b, next_deadline, false) != null) return error.UnexpectedControl;
    if (a.?.conn.requests().display().stamp == original_display) return error.OwnerAlias;
    if (a.?.conn.requests().versionOf(native_api.wire.handle(original_output)) != null) return error.StaleOutput;
    sa = try layer(Raw, a.?, "HEADLESS-2", "mixed-native-reopened");
    if (sa.?.surface.stamp == old_a_stamp) return error.SurfaceRecreated;
    try settle(a, b, sa, sb, 0x009933cc);
    try fence(a, b);
    try describe(Raw, sa.?, "a");
    try describe(Lib, sb.?, "b");
    try h.record("stage reopened {d} {d}\n", .{ domain.count, a.?.mapped_bytes + b.mapped_bytes });
    try command(a, b, 'q');
    const last_a = sa.?;
    sa = null;
    try last_a.destroy();
    const last_b = sb.?;
    sb = null;
    try last_b.destroy();
    try fence(a, b);
    const stats = try b.owner.leaseStats();
    if (stats.prepared != stats.completed + stats.cancelled) return error.PreparedReadLeak;
    try h.record("leases {d} {d} {d} {d}\n", .{ stats.prepared, stats.completed, stats.cancelled, stats.blocked });
    const last_display = a.?;
    a = null;
    try last_display.destroy();
    try b.destroy();
    b_live = false;
    if (domain.count != 0 or tracker.live != 0 or tracker.allocations != tracker.frees) return error.AllocationLeak;
    try h.stage("released", &tracker, 0);
    if (try h.readByte() != 'x') return error.Command;
}
