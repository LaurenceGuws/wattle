//! Actual private input owner integration canary; no product editing policy.
//! Exercises the shared Display registry and role lifetime.
const std = @import("std");
const linux = std.os.linux;

/// Specialize the caller scenario for a selected public API.
pub fn Scenario(comptime api: type) type {
    return struct {
        const client = api.client;
        const window = api.Window;
        const h = @import("harness");
        const reactor = @import("reactor.zig");
        const cursor = api.cursor;
        const wait = client.wait;

        fn pump(d: *window.Display, deadline: u64, control: bool) !?u8 {
            return switch (try reactor.turn(api, api, d, null, deadline, if (control) 0 else -1, false)) {
                .timeout => error.Timeout,
                .control => try h.readByte(),
                .interrupted, .progress => null,
            };
        }

        fn fence(d: *window.Display) !void {
            try d.barrier();
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (d.sync != null) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
        }
        fn paint(_: void, frame: window.Frame) !void {
            @memset(frame.pixels, 0x002244aa);
        }
        fn command(d: *window.Display, expected: u8) !void {
            const deadline = (try wait.nowNs()) + 15 * std.time.ns_per_s;
            while (true) if (try pump(d, deadline, true)) |ch| {
                if (ch != expected) return error.Command;
                return;
            };
        }

        fn layer(d: *window.Display, name: []const u8, size: window.Extent) !*window.Surface {
            return window.Surface.create(d, size, .{ .layer = .{
                .output = d.outputNamed(name) orelse return error.MissingOutput,
                .namespace = "wattle-cursor-canary",
                .level = .overlay,
                .anchor = .{ .top = true, .left = true },
                .exclusive_zone = -1,
                .keyboard = .none,
                .margin = .{ 0, 0, 0, 0 },
            } });
        }
        fn settle(d: *window.Display, a: ?*window.Surface, b: ?*window.Surface, scale_a: u32, scale_b: u32) !void {
            const deadline = (try wait.nowNs()) + 5 * std.time.ns_per_s;
            while (true) {
                var settled = true;
                if (a) |s| {
                    if (try s.draw({}, paint) == .closed) return error.UnexpectedClose;
                    settled = settled and !s.closed and s.scale == scale_a and s.logical != null and !s.dirty and s.callback == null and s.presents > 0 and s.releases == s.presents;
                }
                if (b) |s| {
                    if (try s.draw({}, paint) == .closed) return error.UnexpectedClose;
                    settled = settled and !s.closed and s.scale == scale_b and s.logical != null and !s.dirty and s.callback == null and s.presents > 0 and s.releases == s.presents;
                }
                if (settled) break;
                if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            }
            try fence(d);
        }
        fn focus(d: *window.Display, s: *window.Surface, x: i32, y: i32) !cursor.Focus {
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (true) {
                if (d.input.cursorFocus()) |current| {
                    if (current.surface.stamp == s.surface.stamp and @backingInt(d.input.point.x) == x * 256 and @backingInt(d.input.point.y) == y * 256) return current;
                }
                if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            }
        }
        fn describe(d: *window.Display, name: []const u8, s: *window.Surface) !void {
            const c = &d.input.cursor;
            const f = d.input.cursorFocus() orelse return error.MissingFocus;
            if (f.surface.stamp != s.surface.stamp) return error.FocusMismatch;
            try h.record("cursor {s} {s} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
                name,                             @tagName(c.applied),                        f.surface.stamp, f.pointer.stamp, f.occurrence, f.serial,
                if (c.buffer) |b| b.stamp else 0, if (c.device) |device| device.stamp else 0, c.allocations,   c.publications,  s.scale,      @backingInt(d.input.point.x),
                @backingInt(d.input.point.y),     if (c.manager) |m| m.stamp else 0,
            });
            while (d.input.popFor(s.surface)) |_| {}
        }

        /// Execute the selected finite private scenario.
        pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
            if (args.len != 1) return error.InvalidArgument;
            const mode = std.meta.stringToEnum(cursor.Mode, args[0]) orelse return error.InvalidArgument;
            if (mode == .disabled) return error.InvalidArgument;
            var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
            var domain = client.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            try h.stage("cold", &tracker, 0);
            if (try h.readByte() != 's') return error.Command;
            const d = try window.Display.open(tracker.allocator(), &domain, init.environ_map, .{
                .surfaces = 2,
                .buffers_per_surface = 3,
                .max_side = 8192,
                .max_buffer_bytes = 64 * 1024 * 1024,
                .mapped_bytes = 128 * 1024 * 1024,
                .seat_name = "seat0",
                .cursor_mode = mode,
            });
            var alive = true;
            defer if (alive) d.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (!d.ready()) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            var a: ?*window.Surface = try layer(d, "HEADLESS-2", .{ .width = 1280, .height = 720 });
            defer if (a) |s| s.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            var b: ?*window.Surface = try layer(d, "HEADLESS-1", .{ .width = 1024, .height = 640 });
            defer if (b) |s| s.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const stamp_a = a.?.surface.stamp;
            const stamp_b = b.?.surface.stamp;
            try settle(d, a, b, 120, 180);
            try h.record("ready {d} {d}\n", .{ stamp_a, stamp_b });
            try command(d, 'f');
            const original = try focus(d, a.?, 640, 360);
            try fence(d);
            if ((mode == .prefer_shape and d.input.cursor.applied != .shape) or (mode == .shm and d.input.cursor.applied != .fallback)) return error.CursorMode;
            try describe(d, "default", a.?);
            const c = &d.input.cursor;
            const initial_buffer = c.buffer;
            const initial_device = c.device;
            try command(d, 't');
            if (mode == .prefer_shape) try d.setCursor(original, .text) else {
                if (d.setCursor(original, .text)) return error.UnsupportedShapeAccepted else |err| {
                    if (err != error.CursorShapeUnavailable) return err;
                }
            }
            try fence(d);
            try describe(d, "text", a.?);
            try command(d, 'h');
            try d.setCursor(original, null);
            try fence(d);
            try describe(d, "hidden", a.?);
            try command(d, 'r');
            try d.setCursor(original, .default);
            try fence(d);
            try describe(d, "restored", a.?);
            try command(d, 'd');
            try settle(d, a, b, 240, 210);
            const dense = try focus(d, a.?, 640, 360);
            try d.setCursor(dense, .default);
            try fence(d);
            try describe(d, "dense", a.?);
            try command(d, 'm');
            const second = try focus(d, b.?, 512, 320);
            if (d.setCursor(original, null)) return error.StaleFocusAccepted else |err| {
                if (err != error.StaleCursorFocus) return err;
            }
            try fence(d);
            try describe(d, "migrated", b.?);
            try command(d, 'c');
            // Actual device loss while the cursor is focused on B.
            const loss = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (d.input.pointer != null) if (try pump(d, loss, false) != null) return error.UnexpectedControl;
            try fence(d);
            if (c.device != null or d.input.cursorFocus() != null or c.applied != .none) return error.CursorLoss;
            if (d.setCursor(second, .default)) return error.StaleFocusAccepted else |err| {
                if (err != error.StaleCursorFocus) return err;
            }
            try h.record("lost {d} {d}\n", .{ if (c.buffer) |buf| buf.stamp else 0, c.allocations });
            try command(d, 'n');
            const recovered = try focus(d, b.?, 512, 320);
            if (recovered.pointer.stamp == second.pointer.stamp) return error.PointerReused;
            if (initial_device) |dev| if (c.device.?.stamp == dev.stamp) return error.DeviceReused;
            if (initial_buffer) |buf| if (c.buffer.?.stamp != buf.stamp or c.allocations != 1) return error.BufferRecreated;
            try fence(d);
            try describe(d, "recovered", b.?);
            try command(d, 'a');
            const before_hotplug = try focus(d, a.?, 640, 360);
            try fence(d);
            try describe(d, "before-hotplug", a.?);
            try command(d, 'x');
            const removal = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (!a.?.closed or d.outputNamed("HEADLESS-2") != null) if (try pump(d, removal, false) != null) return error.UnexpectedControl;
            if (d.setCursor(before_hotplug, null)) return error.StaleFocusAccepted else |err| {
                if (err != error.StaleCursorFocus) return err;
            }
            const retired = a.?;
            a = null;
            try retired.destroy();
            try fence(d);
            try h.record("output-retired {d} {d}\n", .{ stamp_a, stamp_b });
            try command(d, 'y');
            const replug = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (d.outputNamed("HEADLESS-3") == null) if (try pump(d, replug, false) != null) return error.UnexpectedControl;
            a = try layer(d, "HEADLESS-3", .{ .width = 1280, .height = 720 });
            if (a.?.surface.stamp == stamp_a or b.?.surface.stamp != stamp_b) return error.SurfaceIdentity;
            try settle(d, a, b, 120, 210);
            try h.record("replacement {d} {d}\n", .{ a.?.surface.stamp, stamp_b });
            try command(d, 'p');
            const replaced_focus = try focus(d, a.?, 640, 360);
            if (replaced_focus.surface.stamp != a.?.surface.stamp) return error.FocusMismatch;
            if (initial_buffer) |buf| if (c.buffer.?.stamp != buf.stamp or c.allocations != 1) return error.BufferRecreated;
            try fence(d);
            try describe(d, "replacement", a.?);
            try command(d, 'q');
            const last_a = a.?;
            a = null;
            try last_a.destroy();
            const last_b = b.?;
            b = null;
            try last_b.destroy();
            try d.retireCursor();
            try fence(d);
            if (c.buffer != null or c.surface != null or c.device != null or d.mapped_bytes != 0) return error.CursorRetirement;
            if (@hasDecl(client.Owner, "leaseStats")) {
                const stats = try d.owner.leaseStats();
                if (stats.prepared != stats.completed + stats.cancelled) return error.LeaseLeak;
                try h.record("leases {d} {d} {d} {d}\n", .{ stats.prepared, stats.completed, stats.cancelled, stats.blocked });
            } else try h.record("leases 0 0 0 0\n", .{});
            try d.destroy();
            alive = false;
            if (tracker.live != 0 or tracker.allocations != tracker.frees or domain.count != 0) return error.AllocationLeak;
            try h.stage("released", &tracker, 0);
            if (try h.readByte() != 'z') return error.Command;
        }
    };
}
