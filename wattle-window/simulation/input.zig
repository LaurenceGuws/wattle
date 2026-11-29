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
        const input = api.input;
        const wait = client.wait;

        fn repeatPolicy(key: input.Key) bool {
            // This canary exercises the caller's explicit text-only policy.
            return key.text_len != 0 and !key.modifiers.control and !key.modifiers.alt and !key.modifiers.logo;
        }

        fn pump(d: *window.Display, deadline: u64, control: bool, repeating: bool) !?u8 {
            const due = if (repeating) d.repeatDeadline() else null;
            const limit = if (due) |at| @min(at, deadline) else deadline;
            const result = try reactor.turn(api, api, d, null, limit, if (control) 0 else -1, due != null and due.? <= deadline);
            switch (result) {
                .timeout => {
                    const now = try wait.nowNs();
                    if (due != null and now >= due.? and due.? <= deadline) {
                        const generated = try d.advanceRepeat(now, repeatPolicy);
                        if (generated and !d.input.hasFor(d.input.keyboard_focus.?)) return error.MissingRepeat;
                        return null;
                    }
                    return error.Timeout;
                },
                .control => return try h.readByte(),
                .interrupted, .progress => return null,
            }
        }

        fn fence(d: *window.Display) !void {
            try d.barrier();
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (d.sync != null) if (try pump(d, deadline, false, false) != null) return error.UnexpectedControl;
        }
        fn paint(_: void, frame: window.Frame) !void {
            @memset(frame.pixels, 0x002244aa);
        }
        fn command(d: *window.Display, expected: u8) !void {
            const deadline = (try wait.nowNs()) + 15 * std.time.ns_per_s;
            while (true) if (try pump(d, deadline, true, false)) |ch| {
                if (ch != expected) return error.Command;
                return;
            };
        }
        /// Execute the selected finite private scenario.
        pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
            if (args.len > 1 or (args.len == 1 and !std.mem.eql(u8, args[0], "compose"))) return error.InvalidArgument;
            const compose = args.len == 1;
            var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
            var domain = client.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            try h.stage("cold", &tracker, 0);
            if (try h.readByte() != 's') return error.Command;
            const d = try window.Display.open(tracker.allocator(), &domain, init.environ_map, .{
                .surfaces = 2,
                .seat_name = "seat0",
                .compose_locale = if (compose) "C.UTF-8" else null,
                .buffers_per_surface = 2,
                .max_side = 4096,
                .max_buffer_bytes = 16 * 1024 * 1024,
                .mapped_bytes = 32 * 1024 * 1024,
            });
            var alive = true;
            defer if (alive) d.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (!d.ready()) if (try pump(d, deadline, false, false) != null) return error.UnexpectedControl;
            const s = try window.Surface.create(d, .{ .width = 640, .height = 480 }, .{ .toplevel = .{ .title = "Input boundary probe", .app_id = "wattle-input-probe" } });
            var surface_live = true;
            defer if (surface_live) s.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const p = &d.input;
            const map_deadline = (try wait.nowNs()) + 5 * std.time.ns_per_s;
            while (true) {
                if (try s.draw({}, paint) == .closed) return error.UnexpectedClose;
                if (p.map_count > 0 and p.pointer != null and p.keyboard != null and s.logical != null and s.logical.?.width == 1280 and s.logical.?.height == 720 and s.callback == null and !s.dirty and s.releases == s.presents) break;
                if (try pump(d, map_deadline, false, false) != null) return error.UnexpectedControl;
            }
            try h.record("ready {d} {d} {d} {d}\n", .{ p.map_count, p.map_bytes, p.selected.?.stamp, s.surface.stamp });
            try command(d, 'k');
            try fence(d);
            var kp: u32 = 0;
            var kr: u32 = 0;
            var bp: u32 = 0;
            var br: u32 = 0;
            var last_key: u32 = 0;
            var last_symbol: u32 = 0;
            var last_button: u32 = 0;
            var frames: u32 = 0;
            while (p.popFor(s.surface)) |event| switch (event.value) {
                .key => |key| {
                    if (key.pressed) {
                        kp += 1;
                        last_key = key.code;
                        last_symbol = key.symbol;
                    } else kr += 1;
                },
                .button => |button| {
                    if (button.pressed) {
                        bp += 1;
                        last_button = button.code;
                    } else br += 1;
                },
                .pointer_frame => frames += 1,
                else => {},
            };
            if (p.keyboard_focus == null or p.keyboard_focus.?.stamp != s.surface.stamp or p.pointer_focus == null or p.pointer_focus.?.stamp != s.surface.stamp or kp != 1 or kr != 1 or bp != 1 or br != 1 or last_key != 15 or last_symbol != 0xff09 or last_button != 272 or p.keys.count() != 0 or p.buttons.count() != 0 or frames == 0) return error.InputMismatch;
            try h.record("input {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{ kp, kr, last_key, last_symbol, bp, br, last_button, @backingInt(p.point.x), @backingInt(p.point.y) });
            try h.record("frames {d}\n", .{frames});
            if ((p.compose != null) != compose) return error.ComposePreparation;
            try h.record("composition {d}\n", .{@intFromBool(p.compose != null)});
            // Existing private actor holds a real 'a' key. Caller drains it and
            // explicitly arms this occurrence. The actual compositor supplied
            // repeat_info; no test changes the receiver's rate or clock.
            try command(d, 't');
            try fence(d);
            const pressed = p.popFor(s.surface) orelse return error.MissingPress;
            if (pressed.value != .key or !pressed.value.key.pressed or pressed.value.key.repeated or
                pressed.value.key.code != 30 or !std.mem.eql(u8, pressed.value.key.utf8(), "a") or
                !repeatPolicy(pressed.value.key) or p.count != 0) return error.RepeatPress;
            const armed_at = try wait.nowNs();
            if (!try d.armRepeat(pressed, armed_at, 100)) return error.RepeatArm;
            const first = d.repeatDeadline() orelse return error.RepeatDeadline;
            if (first - armed_at != @as(u64, @intCast(p.repeat_delay)) * std.time.ns_per_ms) return error.RepeatDelay;
            try h.record("armed {d} {d} {d}\n", .{ p.repeat_rate, p.repeat_delay, first - armed_at });
            const repeat_limit = armed_at + 4 * std.time.ns_per_s;
            var repeats: usize = 0;
            while (repeats < 3) {
                if (try pump(d, repeat_limit, false, true) != null) return error.UnexpectedControl;
                while (p.popFor(s.surface)) |event| {
                    if (event.value != .key or !event.value.key.repeated or !event.value.key.pressed or
                        event.value.key.code != 30 or event.value.key.serial != null or event.value.key.time != null or
                        !std.mem.eql(u8, event.value.key.utf8(), "a")) return error.RepeatEvent;
                    repeats += 1;
                    try h.record("repeat {d} {d}\n", .{ repeats, (try wait.nowNs()) - armed_at });
                }
            }
            const overdue = d.repeatDeadline() orelse return error.RepeatDeadline;
            // Test-only controller gate. It deliberately withholds the next
            // reactor turn until the real release is in the socket and the
            // repeat deadline is overdue. No runtime timer/thread is added.
            if (try h.readByte() != 'u') return error.Command;
            if (try wait.nowNs() < overdue) return error.DeadlineNotMatured;
            if (try pump(d, (try wait.nowNs()) + std.time.ns_per_s, false, true) != null) return error.UnexpectedControl;
            try fence(d);
            const released = p.popFor(s.surface) orelse return error.MissingRelease;
            if (released.value != .key or released.value.key.pressed or released.value.key.repeated or
                released.value.key.code != 30 or p.count != 0 or p.keys.count() != 0 or d.repeatDeadline() != null or
                try d.advanceRepeat(try wait.nowNs(), repeatPolicy)) return error.ReleasePriority;
            try h.record("repeat-retired {d}\n", .{repeats});
            // Real capability loss and reacquisition while another repeat is
            // armed. The isolated input actor (not this receiver) owns devices.
            try command(d, 'c');
            try fence(d);
            const before_loss = p.popFor(s.surface) orelse return error.MissingPress;
            if (before_loss.value != .key or !before_loss.value.key.pressed or before_loss.value.key.code != 30 or p.count != 0)
                return error.CapabilityPress;
            if (!try d.armRepeat(before_loss, try wait.nowNs(), 100)) return error.RepeatArm;
            const old_keyboard = p.keyboard.?;
            const old_pointer = p.pointer.?;
            const seat = p.selected.?;
            const maps_before = p.map_count;
            try h.record("cap-armed {d} {d} {d}\n", .{ old_keyboard.stamp, old_pointer.stamp, seat.stamp });
            try command(d, 'v');
            const loss_limit = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (p.keyboard != null or p.pointer != null) if (try pump(d, loss_limit, false, false) != null) return error.UnexpectedControl;
            try fence(d);
            if (p.state != null or p.keyboard_focus != null or p.pointer_focus != null or p.keys.count() != 0 or p.buttons.count() != 0 or
                p.selected == null or p.selected.?.stamp != seat.stamp or d.repeatDeadline() != null or
                try d.advanceRepeat((try wait.nowNs()) + std.time.ns_per_s, repeatPolicy)) return error.CapabilityLoss;
            var keyboard_leaves: usize = 0;
            var pointer_leaves: usize = 0;
            while (p.popFor(s.surface)) |event| switch (event.value) {
                .keyboard_leave => keyboard_leaves += 1,
                .pointer_leave => pointer_leaves += 1,
                .key => |key| if (key.repeated) return error.RepeatedAfterLoss,
                else => {},
            };
            if (keyboard_leaves != 1 or pointer_leaves != 1) return error.CapabilityLeave;
            try h.record("cap-lost {d} {d}\n", .{ keyboard_leaves, pointer_leaves });
            try command(d, 'w');
            const reopen_limit = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (p.keyboard == null or p.pointer == null or p.state == null) if (try pump(d, reopen_limit, false, false) != null) return error.UnexpectedControl;
            try fence(d);
            if (p.keyboard.?.stamp == old_keyboard.stamp or p.pointer.?.stamp == old_pointer.stamp or
                p.selected.?.stamp != seat.stamp or p.map_count <= maps_before or
                try d.armRepeat(before_loss, try wait.nowNs(), 100) or d.repeatDeadline() != null)
                return error.CapabilityReacquire;
            try h.record("cap-reopened {d} {d} {d} {d}\n", .{ p.keyboard.?.stamp, p.pointer.?.stamp, p.selected.?.stamp, p.map_count });
            try command(d, 'z');
            try fence(d);
            var recovered_keys: usize = 0;
            while (p.popFor(s.surface)) |event| {
                if (event.value == .key) {
                    if (event.value.key.code != 30 or event.value.key.repeated or event.value.key.pressed != (recovered_keys == 0))
                        return error.CapabilityInput;
                    recovered_keys += 1;
                }
            }
            if (recovered_keys != 2 or p.keys.count() != 0 or d.repeatDeadline() != null or p.keyboard_focus == null or p.keyboard_focus.?.stamp != s.surface.stamp)
                return error.CapabilityInput;
            try h.record("cap-input {d}\n", .{recovered_keys});
            try command(d, 'a');
            const layer = try window.Surface.create(d, .{ .width = 128, .height = 64 }, .{ .layer = .{
                .output = d.outputNamed("HEADLESS-2") orelse return error.MissingOutput,
                .namespace = "input-owner-layer",
                .level = .overlay,
                .anchor = .{ .top = true, .right = true },
                .exclusive_zone = -1,
                .keyboard = .none,
                .margin = .{ 16, 16, 0, 0 },
            } });
            var layer_live = true;
            defer if (layer_live) layer.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const layer_deadline = (try wait.nowNs()) + 5 * std.time.ns_per_s;
            while (true) {
                if (try layer.draw({}, paint) == .closed) return error.UnexpectedClose;
                if (layer.logical != null and !layer.dirty and layer.callback == null and layer.presents > 0 and layer.releases == layer.presents) break;
                if (try pump(d, layer_deadline, false, false) != null) return error.UnexpectedControl;
            }
            try fence(d);
            try h.record("layer {d} {d}\n", .{ layer.surface.stamp, s.surface.stamp });
            try command(d, 'r');
            try fence(d);
            if (p.pointer_focus == null or p.pointer_focus.?.stamp != layer.surface.stamp or p.keyboard_focus == null or p.keyboard_focus.?.stamp != s.surface.stamp) return error.SiblingFocus;
            var layer_buttons: usize = 0;
            var top_keys: usize = 0;
            for (p.queue[0..p.count]) |event| {
                if (event.surface.stamp == layer.surface.stamp and event.value == .button) layer_buttons += 1;
                if (event.surface.stamp == s.surface.stamp and event.value == .key) top_keys += 1;
            }
            if (layer_buttons != 2 or top_keys != 2) return error.SiblingInput;
            const retired = layer.surface;
            layer_live = false;
            try layer.destroy();
            if (p.popFor(retired) != null or p.pointer_focus != null or p.keyboard_focus == null or p.keyboard_focus.?.stamp != s.surface.stamp) return error.RetiredFocus;
            try fence(d);
            var sibling_keys: usize = 0;
            while (p.popFor(s.surface)) |event| {
                if (event.value == .key) {
                    if (event.value.key.code != 15 or event.value.key.pressed != (sibling_keys == 0)) return error.SiblingInput;
                    sibling_keys += 1;
                }
            }
            if (sibling_keys != 2 or p.popFor(retired) != null) return error.SiblingInput;
            try h.record("sibling {d} {d} {d}\n", .{ retired.stamp, s.surface.stamp, sibling_keys });
            try command(d, 'q');
            surface_live = false;
            try s.destroy();
            try fence(d);
            try d.destroy();
            alive = false;
            if (tracker.live != 0 or tracker.allocations != tracker.frees or domain.count != 0) return error.AllocationLeak;
            try h.stage("released", &tracker, 0);
            if (try h.readByte() != 'x') return error.Command;
        }
    };
}
