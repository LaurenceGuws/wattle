//! Actual private XDG activation consumer; input and focus stay compositor-owned.
const std = @import("std");
const h = @import("harness");
const reactor = @import("reactor.zig");

/// Finite attention and explicit activation on one selected Window API.
pub fn Scenario(comptime api: type) type {
    return struct {
        const W = api.Window;
        const wait = api.wait;

        fn paint(color: u32, frame: W.Frame) !void {
            @memset(frame.pixels, color);
        }

        fn pump(d: *W.Display, deadline: u64, control: bool) !?u8 {
            try d.serviceActivation();
            const limit = @min(deadline, d.activationDeadline() orelse deadline);
            return switch (try reactor.turn(api, api, d, null, limit, if (control) 0 else -1, false)) {
                .timeout => blk: {
                    try d.serviceActivation();
                    if (try wait.nowNs() >= deadline) return error.Timeout;
                    break :blk null;
                },
                .control => try h.readByte(),
                .progress, .interrupted => null,
            };
        }

        fn fence(d: *W.Display) !void {
            try d.barrier();
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (d.sync != null) {
                if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            }
        }

        fn drain(d: *W.Display, s: *W.Surface) void {
            while (d.input.popFor(s.surface)) |fact| {
                // All ordinary facts here precede the deliberately
                // admitted trigger. None authorizes a request.
                if (fact.value == .key) std.debug.assert(!fact.value.key.repeated);
            }
        }

        fn settle(d: *W.Display, a: *W.Surface, b: *W.Surface) !void {
            const deadline = (try wait.nowNs()) + 5 * std.time.ns_per_s;
            while (true) {
                if (try a.draw(0x002244aa, paint) == .closed or try b.draw(0x0011cc55, paint) == .closed)
                    return error.UnexpectedClose;
                if (a.presents != 0 and b.presents != 0 and !a.dirty and !b.dirty and a.callback == null and b.callback == null) return;
                if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            }
        }

        fn command(d: *W.Display, a: *W.Surface, b: *W.Surface, expected: u8) !void {
            const deadline = (try wait.nowNs()) + 20 * std.time.ns_per_s;
            while (true) {
                drain(d, a);
                drain(d, b);
                try settle(d, a, b);
                if (try pump(d, deadline, true)) |ch| {
                    if (ch != expected) return error.Command;
                    return;
                }
            }
        }

        fn focused(d: *W.Display, s: *W.Surface) bool {
            return if (d.input.keyboard_focus) |focus| std.meta.eql(focus, s.surface) else false;
        }

        fn receipt(d: *W.Display, id: W.ActivationId) !W.ActivationView {
            const deadline = (try wait.nowNs()) + 6 * std.time.ns_per_s;
            while (true) {
                const view = d.activationStatus() orelse return error.MissingReceipt;
                if (!std.meta.eql(view.id, id)) return error.ActivationOccurrence;
                if (view.phase != .pending) return view;
                if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            }
        }

        /// The controller uses actual private input and checks external
        /// compositor focus independently of these local receipts.
        pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
            if (args.len != 0) return error.InvalidArgument;
            var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
            var domain = api.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("activation domain retirement: {t}", .{err});
            const d = try W.Display.open(tracker.allocator(), &domain, init.environ_map, .{
                .surfaces = 2,
                .buffers_per_surface = 2,
                .max_side = 4096,
                .max_buffer_bytes = 16 * 1024 * 1024,
                .mapped_bytes = 64 * 1024 * 1024,
                .seat_name = "seat0",
                .activation = true,
            });
            var live = true;
            defer if (live) d.destroy() catch |err| std.debug.panic("activation display retirement: {t}", .{err});
            const discovery = (try wait.nowNs()) + 5 * std.time.ns_per_s;
            while (!d.ready() or d.input.selected == null) {
                if (try pump(d, discovery, false) != null) return error.UnexpectedControl;
            }
            if (!d.activationAvailable()) return error.ActivationUnavailable;
            const a = try W.Surface.create(d, .{ .width = 480, .height = 360 }, .{ .toplevel = .{ .title = "Activation origin", .app_id = "wattle-activation-origin" } });
            var a_live = true;
            defer if (a_live) a.destroy() catch |err| std.debug.panic("activation origin retirement: {t}", .{err});
            const b = try W.Surface.create(d, .{ .width = 480, .height = 360 }, .{ .toplevel = .{ .title = "Activation target", .app_id = "wattle-activation-target" } });
            var b_live = true;
            defer if (b_live) b.destroy() catch |err| std.debug.panic("activation target retirement: {t}", .{err});
            try settle(d, a, b);
            try h.record("ready {d} {d}\n", .{ a.surface.stamp, b.surface.stamp });
            try command(d, a, b, 'a');
            try fence(d);
            if (!focused(d, a) or focused(d, b)) return error.OriginNotFocused;
            const hint = try d.requestAttention(b.surface);
            const attention = try receipt(d, hint);
            try fence(d);
            try h.record("attention {t} {d} {d}\n", .{ attention.phase, @intFromBool(focused(d, a)), @intFromBool(focused(d, b)) });
            if (attention.phase != .submitted or !focused(d, a)) return error.AttentionChangedFocus;
            const suppressed = try d.requestAttention(a.surface);
            try h.record("focused-attention {t}\n", .{(try receipt(d, suppressed)).phase});

            // Wait for the controller to arm, then consume the genuine
            // held pointer press. No synthesized or caller-supplied serial.
            try command(d, a, b, 'g');
            try h.record("armed\n", .{});
            const gesture_deadline = (try wait.nowNs()) + 10 * std.time.ns_per_s;
            const trigger = blk: while (true) {
                while (d.input.popFor(a.surface)) |fact| {
                    if (fact.value == .button and fact.value.button.pressed and fact.value.button.code == 272) {
                        break :blk fact.activationTrigger() orelse return error.MissingTrigger;
                    }
                }
                drain(d, b);
                if (try pump(d, gesture_deadline, false) != null) return error.UnexpectedControl;
            };
            const requested = try d.requestActivation(b.surface, trigger);
            const activation = try receipt(d, requested);
            try fence(d);
            try h.record("activation {t}\n", .{activation.phase});
            if (activation.phase != .submitted) return error.ActivationNotSubmitted;
            const focus_deadline = (try wait.nowNs()) + 5 * std.time.ns_per_s;
            while (!focused(d, b)) {
                if (try pump(d, focus_deadline, false) != null) return error.UnexpectedControl;
            }
            try settle(d, a, b);
            try h.record("focus {d} {d}\n", .{ @intFromBool(focused(d, a)), @intFromBool(focused(d, b)) });
            try command(d, a, b, 'q');
            b_live = false;
            try b.destroy();
            a_live = false;
            try a.destroy();
            live = false;
            try d.destroy();
            if (tracker.live != 0 or tracker.allocations != tracker.frees or domain.count != 0) return error.OwnershipLeak;
            try h.stage("released", &tracker, 0);
            if (try h.readByte() != 'x') return error.Command;
        }
    };
}
