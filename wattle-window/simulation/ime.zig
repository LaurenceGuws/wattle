//! Actual private compositor IME witness. Editing remains in the controller.
const std = @import("std");
const linux = std.os.linux;

/// Specialize the caller scenario for a selected public API.
pub fn Scenario(comptime api: type) type {
    return struct {
        const client = api.client;
        const window = api.Window;
        const input = api.input;
        const ime = api.ime;
        const h = @import("harness");
        const reactor = @import("reactor.zig");
        const wait = client.wait;
        const Display = window.Display;
        const Surface = window.Surface;

        fn pump(d: *window.Display, until: u64, control: bool) !?u8 {
            return switch (try reactor.turn(api, api, d, null, until, if (control) 0 else -1, false)) {
                .timeout => error.Timeout,
                .control => try h.readByte(),
                .interrupted, .progress => null,
            };
        }

        fn deadline() !u64 {
            return (try wait.nowNs()) + 10 * std.time.ns_per_s;
        }
        fn fence(d: *Display) !void {
            try d.barrier();
            const until = try deadline();
            while (d.sync != null or d.input.imeTransitionPending()) if (try pump(d, until, false) != null) return error.UnexpectedControl;
        }
        fn paint(_: void, frame: window.Frame) !void {
            @memset(frame.pixels, 0x002244aa);
        }

        // Fixed receipt bound, raw UTF8 encoded as hex. No application text model.
        fn hex(bytes: []const u8, storage: []u8) []const u8 {
            if (bytes.len == 0) return "-";
            const digits = "0123456789abcdef";
            for (bytes, 0..) |b, i| {
                storage[i * 2] = digits[b >> 4];
                storage[i * 2 + 1] = digits[b & 15];
            }
            return storage[0 .. bytes.len * 2];
        }
        fn delivery(d: *Display, s: *Surface) !void {
            while (d.input.popDeliveryFor(s.surface)) |event| switch (event) {
                .ime => |value| switch (value) {
                    .enter => |focus| try h.record("enter {d} {d}\n", .{ focus.surface.stamp, focus.occurrence }),
                    .leave => |focus| try h.record("leave {d} {d}\n", .{ focus.surface.stamp, focus.occurrence }),
                    .transaction => |t| {
                        const b = &t.batch;
                        // Current bounded fixture exercises small real provider values.
                        if (b.preedit.text.length > 128 or b.commit.length > 128) return error.FixtureTextLimit;
                        var pre: [256]u8 = undefined;
                        var committed: [256]u8 = undefined;
                        try h.record("batch {d} {d} {d} {d} {d} {s} {s} {d} {d} {s} {s}\n", .{
                            t.field.occurrence,               t.serial,                         @intFromBool(t.matched), b.before,      b.after,
                            @tagName(b.preedit.text.kind),    hex(b.preedit.text.utf8(), &pre), b.preedit.begin,         b.preedit.end, @tagName(b.commit.kind),
                            hex(b.commit.utf8(), &committed),
                        });
                    },
                },
                .input => |e| switch (e.value) {
                    .key => |key| {
                        var text: [128]u8 = undefined;
                        try h.record("key {d} {d} {d} {d} {d} {s}\n", .{ key.code, @intFromBool(key.pressed), @intFromBool(key.repeated), key.ime_field, key.symbol, hex(key.utf8(), &text) });
                    },
                    else => {},
                },
            };
        }
        fn status(d: *Display, s: *Surface) !void {
            try delivery(d, s);
            const owner = d.input.text_input orelse return error.ImeUnavailable;
            try h.record("status {d} {d} {d} {d} {d} {d} {d}\n", .{
                if (owner.focus) |f| f.occurrence else 0,
                if (owner.field) |f| f.occurrence else 0,
                owner.serial,
                @intFromBool(owner.drain != null),
                owner.count,
                d.input.keys.count(),
                @intFromBool(d.repeatDeadline() != null),
            });
        }
        fn context(text: [:0]const u8, cursor: i32, cause: api.protocols.zwp.TextInputV3.ChangeCause) ime.Context {
            return .{
                .surrounding = .{ .text = text, .cursor = cursor, .anchor = cursor },
                .content = .{ .hint = .{ .completion = true }, .purpose = .normal },
                .rectangle = .{ .x = 20, .y = 30, .width = 4, .height = 18 },
                .cause = cause,
            };
        }

        /// Execute the selected finite private scenario.
        pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
            if (args.len != 0) return error.InvalidArgument;
            var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
            var domain = client.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            try h.stage("cold", &tracker, 0);
            if (try h.readByte() != 's') return error.Command;
            const d = try Display.open(tracker.allocator(), &domain, init.environ_map, .{
                .surfaces = 1,
                .seat_name = "seat0",
                .compose_locale = "C.UTF-8",
                .ime = true,
                .buffers_per_surface = 2,
                .max_side = 4096,
                .max_buffer_bytes = 16 * 1024 * 1024,
                .mapped_bytes = 32 * 1024 * 1024,
            });
            var alive = true;
            defer if (alive) d.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const until = try deadline();
            while (!d.ready()) if (try pump(d, until, false) != null) return error.UnexpectedControl;
            const s = try Surface.create(d, .{ .width = 640, .height = 480 }, .{ .toplevel = .{ .title = "IME boundary probe", .app_id = "wattle-ime-probe" } });
            var live = true;
            defer if (live) s.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const map_until = try deadline();
            while (true) {
                if (try s.draw({}, paint) == .closed) return error.UnexpectedClose;
                if (d.input.map_count > 0 and d.input.imeFocus() != null and s.logical != null and s.callback == null and !s.dirty and s.releases == s.presents) break;
                if (try pump(d, map_until, false) != null) return error.UnexpectedControl;
            }
            try fence(d);
            try h.record("ready {d} {d} {d}\n", .{ s.surface.stamp, d.input.text_input.?.object.?.stamp, d.input.map_bytes });
            try status(d, s);
            var last_field: ?ime.Field = null;
            main_loop: while (true) {
                const ch = (try pump(d, try deadline(), true)) orelse continue;
                switch (ch) {
                    'b' => {},
                    'e', 'g' => {
                        const focus = d.input.imeFocus() orelse return error.ImeFocus;
                        last_field = try d.enableIme(focus, context(if (ch == 'e') "aé水" else "bß猫", 3, .other));
                        try h.record("enabled {d} {d}\n", .{ focus.occurrence, last_field.?.occurrence });
                    },
                    // Test controller's independent external editor replacement.
                    'u', 'v' => {
                        const sent = try d.updateIme(last_field orelse return error.ImeField, context(if (ch == 'u') "bß猫" else "aé水", 3, .other));
                        try h.record("updated {d}\n", .{@intFromBool(sent)});
                    },
                    'c' => {
                        // Test controller supplies the actual independent editor
                        // snapshot, not a preselected expected text in this client.
                        const length = try h.readByte();
                        const offset = try h.readByte();
                        var text: [129:0]u8 = @splat(0);
                        if (length > 128 or offset > length) return error.FixtureTextLimit;
                        try h.readAll(text[0..length]);
                        const sent = try d.updateIme(last_field orelse return error.ImeField, context(text[0..length :0], offset, .input_method));
                        try h.record("updated {d}\n", .{@intFromBool(sent)});
                    },
                    'm' => {
                        // Test-only ordering gate: process existing events, then
                        // hold this reactor until the peer has emitted an edit.
                        // Queue the external editor's replacement context before
                        // dispatching the older done from the real compositor.
                        try fence(d);
                        try status(d, s);
                        try h.record("paused\n", .{});
                        if (try h.readByte() != 'v') return error.Command;
                        const sent = try d.updateIme(last_field orelse return error.ImeField, context("aé水", 3, .other));
                        try h.record("updated {d}\n", .{@intFromBool(sent)});
                    },
                    'd' => {
                        try d.disableIme(last_field orelse return error.ImeField);
                    },
                    'x' => {
                        const field = last_field orelse return error.ImeField;
                        if (d.updateIme(field, context("aé水", 3, .other))) |_| return error.StaleFieldAccepted else |err| try h.record("refused {t}\n", .{err});
                    },
                    'q' => break :main_loop,
                    else => return error.Command,
                }
                try fence(d);
                try status(d, s);
            }
            live = false;
            try s.destroy();
            try fence(d);
            if (@hasDecl(client.Owner, "leaseStats")) {
                const stats = try d.owner.leaseStats();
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
