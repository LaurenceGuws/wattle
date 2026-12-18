//! Exercise an actual layer-shell child using only the reusable Window API.
const std = @import("std");
const h = @import("harness");
const reactor = @import("reactor.zig");

/// Specialize the finite popup witness for one input-enabled transport.
pub fn Scenario(comptime api: type) type {
    return struct {
        const Window = api.Window;

        fn awaitDraw(d: *Window.Display, surface: *Window.Surface, color: u32) !void {
            const deadline = (try api.wait.nowNs()) + 4 * std.time.ns_per_s;
            while (true) {
                switch (try surface.draw(color, paint)) {
                    .presented => return,
                    .closed => return error.PopupClosed,
                    else => try pump(d, deadline),
                }
            }
        }

        fn paint(color: u32, frame: Window.Frame) !void {
            @memset(frame.pixels, color);
        }

        fn pump(d: *Window.Display, deadline: u64) !void {
            switch (try reactor.turn(api, api, d, null, deadline, -1, false)) {
                .timeout => return error.PopupTimeout,
                .control => return error.UnexpectedControl,
                .interrupted, .progress => {},
            }
        }

        fn awaitClick(d: *Window.Display, popup: *Window.Surface) !void {
            const deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
            var pressed = false;
            while (true) {
                while (d.input.popFor(popup.surface)) |event| switch (event.value) {
                    .button => |button| {
                        if (button.code != 272 or button.pressed == pressed) return error.PopupUnexpectedButton;
                        pressed = button.pressed;
                        if (!pressed) return;
                    },
                    .keyboard_enter, .key => return error.PopupReceivedKeyboard,
                    else => {},
                };
                try pump(d, deadline);
            }
        }

        /// Draw the parent, map an ungrabbed popup, click, resize, and retire it.
        pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
            if (args.len != 0) return error.InvalidArgument;
            var domain = api.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("popup domain retirement: {t}", .{err});
            const d = try Window.Display.open(init.gpa, &domain, init.environ_map, .{
                .surfaces = 2,
                .buffers_per_surface = 2,
                .max_side = 1024,
                .max_buffer_bytes = 4 * 1024 * 1024,
                .mapped_bytes = 8 * 1024 * 1024,
                .seat_name = "seat0",
            });
            defer d.destroy() catch |err| std.debug.panic("popup display retirement: {t}", .{err});
            const deadline = (try api.wait.nowNs()) + 4 * std.time.ns_per_s;
            while (!d.ready()) try pump(d, deadline);
            const parent = try Window.Surface.create(d, .{ .width = 160, .height = 32 }, .{ .layer = .{
                .output = d.outputNamed("HEADLESS-2") orelse return error.MissingOutput,
                .namespace = "wattle-popup-panel",
                .level = .top,
                .anchor = .{ .top = true, .left = true },
                .exclusive_zone = -1,
                .keyboard = .none,
                .margin = .{ 12, 0, 0, 12 },
            } });
            defer parent.destroy() catch |err| std.debug.panic("popup parent retirement: {t}", .{err});
            try awaitDraw(d, parent, 0x00168043);
            const placement: Window.PopupPlacement = .{ .x = 36, .y = 0, .width = 32, .height = 32 };
            const popup = try Window.Surface.create(d, .{ .width = 96, .height = 48 }, .{ .layer_popup = .{ .parent = parent, .placement = placement } });
            var live = true;
            defer if (live) popup.destroy() catch |err| std.debug.panic("popup retirement: {t}", .{err});
            try awaitDraw(d, popup, 0x00952b79);
            try h.record("popup-open\n", .{});
            try awaitClick(d, popup);
            try popup.repositionPopup(.{ .width = 120, .height = 64 }, placement);
            try awaitDraw(d, popup, 0x00266eae);
            const expected: Window.Extent = .{ .width = 120, .height = 64 };
            if (!std.meta.eql(popup.logical.?, expected)) return error.PopupWrongExtent;
            try h.record("popup-resized\n", .{});
            try awaitClick(d, popup);
            try popup.destroy();
            live = false;
            try d.barrier();
            const retirement_deadline = (try api.wait.nowNs()) + 4 * std.time.ns_per_s;
            while (d.sync != null) try pump(d, retirement_deadline);
            if (parent.closed or d.mapped_bytes == 0) return error.PopupParentLost;
            try h.record("popup-retired\n", .{});
            if (try h.readByte() != 'q') return error.UnexpectedControl;
        }
    };
}
