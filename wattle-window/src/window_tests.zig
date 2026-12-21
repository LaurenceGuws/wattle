//! Wayland CPU role owner. No product policy, renderer,
//! background thread, blocking dispatch or implicit repaint scheduling.
const std = @import("std");
const linux = std.os.linux;
const client = @import("client");
const protocol = @import("wire");
const protocols = @import("protocols");
const wl = protocols.wl;
const xdg = protocols.xdg;
const zwlr = protocols.zwlr;
const wp = protocols.wp;
const geometry = @import("geometry.zig");
const window = @import("window.zig").Model(client);
const Extent = window.Extent;
const Limits = window.Limits;
const Display = window.Display;
const Surface = window.Surface;
const Draw = window.Draw;
const Frame = window.Frame;
const scale_unit = geometry.scale_unit;
test {
    try std.testing.expectEqual(@as(u32, 120), geometry.scale_unit);
}

const testing = std.testing;
const test_limits: Limits = .{
    .surfaces = 2,
    .buffers_per_surface = 2,
    .max_side = 128,
    .max_buffer_bytes = 4096,
    .mapped_bytes = 4096,
};
const TestPeer = struct {
    domain: client.Domain = client.Domain.init(1),
    display: *Display = undefined,
    fd: protocol.Fd = -1,

    fn init(f: *TestPeer, limits: Limits) !void {
        var pair: [2]protocol.Fd = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
        errdefer @import("resources").closeOwned(pair[1]);
        f.fd = pair[1];
        var source = pair[0];
        defer if (source >= 0) {
            @import("resources").closeOwned(source);
        };
        f.display = try Display.adopt(testing.allocator, &f.domain, &source, limits);
    }

    fn deinit(f: *TestPeer) void {
        for (f.display.surfaces) |slot| if (slot) |s| {
            s.destroy() catch |err| std.debug.panic("fixture surface cleanup: {t}", .{err});
        };
        f.display.destroy() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        f.domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        @import("resources").closeOwned(f.fd);
    }

    fn event(f: *TestPeer, object: protocol.ObjectId, iface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg) !void {
        var bytes: [protocol.wire.max_message_size]u8 = undefined;
        const size = try protocol.wire.encodedSize(iface.events[opcode].args, args);
        protocol.wire.encode(bytes[0..size], object, opcode, args);
        try @import("socket-proof").sendFragment(f.fd, bytes[0..size], &.{});
        var ready = try f.display.interest();
        ready.poll.revents = linux.POLL.IN;
        try f.display.advance(ready);
    }

    fn eventFd(f: *TestPeer, object: protocol.ObjectId, iface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg, fd: protocol.Fd) !void {
        var bytes: [protocol.wire.max_message_size]u8 = undefined;
        const size = try protocol.wire.encodedSize(iface.events[opcode].args, args);
        protocol.wire.encode(bytes[0..size], object, opcode, args);
        try @import("socket-proof").sendFragment(f.fd, bytes[0..size], &.{fd});
        var ready = try f.display.interest();
        ready.poll.revents = linux.POLL.IN;
        try f.display.advance(ready);
    }

    fn global(f: *TestPeer, name: u32, iface: [:0]const u8, version: u32) !void {
        try f.event(@fromBackingInt(2), &wl.Registry.interface, 0, &.{ .{ .uint = name }, .{ .string = iface }, .{ .uint = version } });
    }

    fn fence(f: *TestPeer) !void {
        const cb = f.display.sync.?;
        try f.event(cb.id, &wl.Callback.interface, 0, &.{.{ .uint = 1 }});
        try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(cb.id) }});
    }

    fn discover(f: *TestPeer, fractional: bool) !void {
        return f.discoverVersion(fractional, 1);
    }

    fn discoverVersion(f: *TestPeer, fractional: bool, wm_version: u32) !void {
        const d = f.display;
        try testing.expect(!d.ready());
        try f.global(1, "wl_compositor", 6);
        try f.global(2, "wl_shm", 1);
        try f.global(3, "xdg_wm_base", wm_version);
        try f.global(4, "zwlr_layer_shell_v1", 1);
        try f.global(5, "wp_viewporter", 1);
        if (fractional) try f.global(6, "wp_fractional_scale_manager_v1", 1);
        try f.global(7, "wl_output", 4);
        try f.fence();
        try testing.expect(!d.ready());
        try testing.expectEqual(@as(u64, 1), d.syncs);
        try f.event(d.shm.?.id, &wl.Shm.interface, 0, &.{.{ .uint = 1 }});
        const output = d.outputs[0].?.object;
        try f.event(output.id, &wl.Output.interface, 4, &.{.{ .string = "test-output" }});
        try f.event(output.id, &wl.Output.interface, 3, &.{.{ .int = 1 }});
        try f.event(output.id, &wl.Output.interface, 2, &.{});
        try f.fence();
        try testing.expect(d.ready());
        try testing.expectEqual(@as(u64, 2), d.syncs);
    }

    fn top(f: *TestPeer) !*Surface {
        return Surface.create(f.display, .{ .width = 16, .height = 16 }, .{ .toplevel = .{ .title = "test", .app_id = "test" } });
    }

    fn layer(f: *TestPeer) !*Surface {
        return Surface.create(f.display, .{ .width = 8, .height = 8 }, .{ .layer = .{
            .output = f.display.outputNamed("test-output") orelse return error.MissingOutput,
            .namespace = "test",
            .level = .overlay,
            .anchor = .{ .top = true, .right = true },
            .exclusive_zone = -1,
            .keyboard = .none,
            .margin = .{ 1, 1, 0, 0 },
        } });
    }

    fn topConfigure(f: *TestPeer, s: *Surface, w: i32, h: i32) !void {
        try f.event(s.toplevel.?.id, &xdg.Toplevel.interface, 0, &.{ .{ .int = w }, .{ .int = h }, .{ .array = &.{} } });
    }

    fn topAck(f: *TestPeer, s: *Surface, serial: u32) !void {
        try f.event(s.xdg_surface.?.id, &xdg.Surface.interface, 0, &.{.{ .uint = serial }});
    }

    fn scale(f: *TestPeer, s: *Surface, value: u32) !void {
        try f.event(s.fractional.?.id, &wp.FractionalScaleV1.interface, 0, &.{.{ .uint = value }});
    }

    fn frame(f: *TestPeer, s: *Surface) !void {
        const cb = s.callback.?;
        try f.event(cb.id, &wl.Callback.interface, 0, &.{.{ .uint = 42 }});
        try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(cb.id) }});
    }

    fn release(f: *TestPeer, object: wl.Buffer) !void {
        try f.event(object.id, &wl.Buffer.interface, 0, &.{});
    }
};

fn requestCount(d: *Display, object: protocol.ObjectId, opcode: u16) usize {
    const bytes = d.conn.testSession().pending().bytes;
    var count: usize = 0;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const header = protocol.wire.Header.decode(bytes[offset..][0..8]);
        std.debug.assert(header.size >= 8 and header.size <= bytes.len - offset);
        if (header.object == object and header.opcode == opcode) count += 1;
        offset += header.size;
    }
    return count;
}

fn requestOffset(d: *Display, object: protocol.ObjectId, opcode: u16) !usize {
    const bytes = d.conn.testSession().pending().bytes;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const header = protocol.wire.Header.decode(bytes[offset..][0..8]);
        if (header.object == object and header.opcode == opcode) return offset;
        offset += header.size;
    }
    return error.MissingWireRequest;
}

fn popupConfigure(f: *TestPeer, popup: *Surface, width: i32, height: i32) !void {
    try f.event(popup.popup.?.id, &xdg.Popup.interface, 0, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = width }, .{ .int = height } });
}

test "layer popup parents before its empty commit; acknowledges and fences the latest reposition" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discoverVersion(true, 3);
    const d = f.display;
    const parent = try f.layer();
    defer if (d.surfaces[0] == parent) parent.destroy() catch |err| std.debug.panic("popup fixture retirement: {t}", .{err});
    const extent: Extent = .{ .width = 8, .height = 6 };
    const placement: window.PopupPlacement = .{ .x = 2, .y = 0, .width = 4, .height = 8, .offset = .{ .x = 3, .y = -4 } };
    const role: window.Role = .{ .layer_popup = .{ .parent = parent, .placement = placement } };
    try testing.expectError(error.InvalidPopupParent, Surface.create(d, extent, role));
    try f.event(parent.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try testing.expectEqual(Draw.presented, try parent.draw(@as(u32, 2), paintSolid));
    const outside: window.Role = .{ .layer_popup = .{ .parent = parent, .placement = .{ .x = 5, .y = 0, .width = 4, .height = 8 } } };
    try testing.expectError(error.InvalidPopupAnchor, Surface.create(d, extent, outside));
    const popup = try Surface.create(d, extent, role);
    defer if (d.surfaces[1] == popup) popup.destroy() catch |err| std.debug.panic("popup fixture retirement: {t}", .{err});
    try testing.expectError(error.PopupChildLive, Surface.create(d, extent, role));
    try testing.expectError(error.PopupChildLive, parent.destroy());

    const create_at = try requestOffset(d, popup.xdg_surface.?.id, 2);
    const parent_at = try requestOffset(d, parent.layer.?.id, 5);
    const commit_at = try requestOffset(d, popup.surface.id, 6);
    try testing.expect(create_at < parent_at and parent_at < commit_at);
    const bytes = d.conn.testSession().pending().bytes;
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bytes[create_at + 12 ..][0..4], @import("builtin").cpu.arch.endian()));
    const endian = @import("builtin").cpu.arch.endian();
    const positioner_id: protocol.ObjectId = @fromBackingInt(std.mem.readInt(u32, bytes[create_at + 16 ..][0..4], endian));
    const offset_at = try requestOffset(d, positioner_id, 6);
    try testing.expect(offset_at < create_at);
    try testing.expectEqual(@as(i32, 3), std.mem.readInt(i32, bytes[offset_at + 8 ..][0..4], endian));
    try testing.expectEqual(@as(i32, -4), std.mem.readInt(i32, bytes[offset_at + 12 ..][0..4], endian));
    try testing.expectEqual(@backingInt(popup.popup.?.id), std.mem.readInt(u32, bytes[parent_at + 8 ..][0..4], @import("builtin").cpu.arch.endian()));
    try testing.expectEqual(@as(usize, 0), requestCount(d, popup.popup.?.id, 1)); // no grab
    try testing.expectEqual(Draw.not_configured, try popup.draw(@as(u32, 3), paintSolid));
    try popupConfigure(&f, popup, 8, 6);
    try testing.expectEqual(Draw.not_configured, try popup.draw(@as(u32, 3), paintSolid));
    try f.topAck(popup, 3);
    try testing.expectError(error.InvalidExtent, popup.setInputRect(0, 0, .{ .width = 8, .height = 7 }));
    try popup.setInputRect(0, 0, .{ .width = 8, .height = 5 });
    try testing.expectEqual(@as(usize, 1), requestCount(d, popup.surface.id, 5));
    try testing.expectEqual(Draw.presented, try popup.draw(@as(u32, 3), paintSolid));
    try f.frame(popup);
    try f.release(popup.buffers[0].object.?);

    try popup.repositionPopup(.{ .width = 7, .height = 5 }, placement);
    try popup.repositionPopup(.{ .width = 6, .height = 4 }, placement);
    try f.event(popup.popup.?.id, &xdg.Popup.interface, 2, &.{.{ .uint = 1 }});
    try popupConfigure(&f, popup, 7, 5);
    try f.topAck(popup, 4);
    try testing.expectEqual(Draw.not_configured, try popup.draw(@as(u32, 4), paintSolid));
    try f.event(popup.popup.?.id, &xdg.Popup.interface, 2, &.{.{ .uint = 2 }});
    try popupConfigure(&f, popup, 6, 4);
    try testing.expectEqual(Draw.not_configured, try popup.draw(@as(u32, 4), paintSolid));
    try f.topAck(popup, 5);
    try testing.expectEqual(Extent{ .width = 6, .height = 4 }, popup.logical.?);
    try testing.expectEqual(Draw.presented, try popup.draw(@as(u32, 4), paintSolid));
    try f.event(popup.popup.?.id, &xdg.Popup.interface, 1, &.{});
    try testing.expect(popup.closed and !parent.closed);
    const popup_id = popup.popup.?.id;
    const shell_id = popup.xdg_surface.?.id;
    try popup.destroy();
    try testing.expect((try requestOffset(d, popup_id, 0)) < (try requestOffset(d, shell_id, 0)));
    try parent.destroy();
    try testing.expectEqual(@as(usize, 0), d.mapped_bytes);
}

test "passive layer popup commits an empty input region before becoming visible" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discoverVersion(true, 3);
    const d = f.display;
    const parent = try f.layer();
    defer parent.destroy() catch |err| std.debug.panic("popup fixture retirement: {t}", .{err});
    try f.event(parent.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try testing.expectEqual(Draw.presented, try parent.draw(@as(u32, 2), paintSolid));
    const popup = try Surface.create(d, .{ .width = 8, .height = 6 }, .{ .layer_popup = .{
        .parent = parent,
        .placement = .{ .x = 2, .y = 0, .width = 4, .height = 8 },
        .pointer_passthrough = true,
    } });
    defer popup.destroy() catch |err| std.debug.panic("popup fixture retirement: {t}", .{err});
    const input = try requestOffset(d, popup.surface.id, 5);
    try testing.expect(input < try requestOffset(d, popup.surface.id, 6));
    const bytes = d.conn.testSession().pending().bytes;
    const region: protocol.ObjectId = @fromBackingInt(std.mem.readInt(u32, bytes[input + 8 ..][0..4], @import("builtin").cpu.arch.endian()));
    try testing.expect(@backingInt(region) != 0);
    try testing.expectEqual(@as(usize, 0), requestCount(d, region, 1)); // empty, not default input
    try testing.expect(input < try requestOffset(d, region, 0));
    try testing.expectEqual(@as(usize, 0), requestCount(d, popup.popup.?.id, 1)); // no grab
}

test "nested popup uses its mapped XDG parent and retires child first" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.surfaces = 3;
    try f.init(limits);
    defer f.deinit();
    try f.discoverVersion(true, 3);
    const d = f.display;
    const layer = try f.layer();
    const extent: Extent = .{ .width = 8, .height = 6 };
    const placement: window.PopupPlacement = .{ .x = 7, .y = 0, .width = 1, .height = 6 };
    try f.event(layer.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try testing.expectEqual(Draw.presented, try layer.draw(@as(u32, 2), paintSolid));
    try testing.expectError(error.InvalidPopupParent, Surface.create(d, extent, .{ .nested_popup = .{ .parent = layer, .placement = placement } }));
    const parent = try Surface.create(d, extent, .{ .layer_popup = .{ .parent = layer, .placement = placement } });
    defer if (d.surfaces[1] == parent) parent.destroy() catch |err| std.debug.panic("parent retirement: {t}", .{err});
    const role: window.Role = .{ .nested_popup = .{ .parent = parent, .placement = placement } };
    try testing.expectError(error.InvalidPopupParent, Surface.create(d, extent, role));
    try popupConfigure(&f, parent, 8, 6);
    try f.topAck(parent, 3);
    try testing.expectEqual(Draw.presented, try parent.draw(@as(u32, 3), paintSolid));
    const child = try Surface.create(d, extent, role);
    defer if (d.surfaces[2] == child) child.destroy() catch |err| std.debug.panic("child retirement: {t}", .{err});
    try testing.expectError(error.PopupChildLive, Surface.create(d, extent, role));
    try testing.expectError(error.PopupChildLive, parent.destroy());
    const create_at = try requestOffset(d, child.xdg_surface.?.id, 2);
    const commit_at = try requestOffset(d, child.surface.id, 6);
    const bytes = d.conn.testSession().pending().bytes;
    try testing.expect(create_at < commit_at);
    try testing.expectEqual(@backingInt(parent.xdg_surface.?.id), std.mem.readInt(u32, bytes[create_at + 12 ..][0..4], @import("builtin").cpu.arch.endian()));
    try testing.expectEqual(@as(usize, 1), requestCount(d, layer.layer.?.id, 5));
    try testing.expectEqual(@as(usize, 0), requestCount(d, child.popup.?.id, 1));
    try popupConfigure(&f, child, 8, 6);
    try f.topAck(child, 4);
    try testing.expectEqual(Draw.presented, try child.draw(@as(u32, 4), paintSolid));
    try f.event(parent.popup.?.id, &xdg.Popup.interface, 1, &.{});
    try testing.expect(child.closed and parent.closed and !layer.closed);
    try child.destroy();
    try parent.destroy();
    try layer.destroy();
    try testing.expectEqual(@as(usize, 0), d.mapped_bytes);
}

test "a popup can share an explicitly enabled parent keyboard lease without grabbing" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discoverVersion(true, 3);
    const d = f.display;
    const extent: Extent = .{ .width = 8, .height = 8 };
    const placement: window.PopupPlacement = .{ .x = 1, .y = 2, .width = 3, .height = 4, .anchor = .top_left, .gravity = .top_right };
    const parent = try Surface.create(d, extent, .{ .layer = .{
        .namespace = "test-popup-keyboard",
        .level = .top,
        .anchor = .{ .bottom = true, .left = true },
        .exclusive_zone = -1,
        .keyboard = .none,
        .keyboard_mutable = true,
        .margin = .{ 0, 0, 0, 0 },
    } });
    defer if (d.surfaces[0] == parent) parent.destroy() catch |err| std.debug.panic("parent fixture retirement: {t}", .{err});
    try f.event(parent.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try testing.expectEqual(Draw.presented, try parent.draw(@as(u32, 2), paintSolid));

    const child_role: window.Role = .{ .layer_popup = .{ .parent = parent, .placement = placement, .keyboard = .parent } };
    const pointer_role: window.Role = .{ .layer_popup = .{ .parent = parent, .placement = placement } };
    const keyboard_opcode = 4;
    const initial = requestCount(d, parent.layer.?.id, keyboard_opcode);
    {
        const popup = try Surface.create(d, extent, pointer_role);
        defer popup.destroy() catch |err| std.debug.panic("pointer popup retirement: {t}", .{err});
        try testing.expectError(error.PopupChildLive, parent.setLayerKeyboard(true));
        try testing.expectEqual(initial, requestCount(d, parent.layer.?.id, keyboard_opcode));
    }
    {
        const popup = try Surface.create(d, extent, child_role);
        defer popup.destroy() catch |err| std.debug.panic("keyboard popup retirement: {t}", .{err});
        try testing.expectEqual(initial, requestCount(d, parent.layer.?.id, keyboard_opcode));
        try parent.setLayerKeyboard(true);
        try parent.setLayerKeyboard(true);
        try testing.expectEqual(initial + 1, requestCount(d, parent.layer.?.id, keyboard_opcode));
        try testing.expectEqual(@as(usize, 0), requestCount(d, popup.popup.?.id, 1));
        try parent.setLayerKeyboard(false);
        try testing.expectEqual(initial + 2, requestCount(d, parent.layer.?.id, keyboard_opcode));
        try testing.expect(!popup.closed);
    }

    try parent.setLayerKeyboard(true);
    try testing.expectError(error.InvalidPopupParent, Surface.create(d, extent, pointer_role));
    {
        const popup = try Surface.create(d, extent, child_role);
        defer popup.destroy() catch |err| std.debug.panic("keyboard popup retirement: {t}", .{err});
        try f.event(popup.popup.?.id, &xdg.Popup.interface, 1, &.{});
        try testing.expect(popup.closed and !parent.closed and parent.layer_keyboard);
        try parent.setLayerKeyboard(false);
        try testing.expect(!parent.layer_keyboard);
    }
}

test "XDG v1 popup maps but refuses reposition without mutating its state" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(false);
    const d = f.display;
    const parent = try f.layer();
    defer if (d.surfaces[0] == parent) parent.destroy() catch |err| std.debug.panic("popup fixture retirement: {t}", .{err});
    try f.event(parent.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try testing.expectEqual(Draw.presented, try parent.draw(@as(u32, 2), paintSolid));
    const placement: window.PopupPlacement = .{ .x = 0, .y = 0, .width = 8, .height = 8 };
    const extent: Extent = .{ .width = 8, .height = 6 };
    const popup = try Surface.create(d, extent, .{ .layer_popup = .{ .parent = parent, .placement = placement } });
    defer if (d.surfaces[1] == popup) popup.destroy() catch |err| std.debug.panic("popup fixture retirement: {t}", .{err});
    try popupConfigure(&f, popup, 8, 6);
    try f.topAck(popup, 3);
    try testing.expectEqual(Draw.presented, try popup.draw(@as(u32, 3), paintSolid));
    try testing.expectError(error.PopupRepositionUnavailable, popup.repositionPopup(extent, placement));
    try testing.expectEqual(extent, popup.logical.?);
    try f.event(parent.layer.?.id, &zwlr.LayerSurfaceV1.interface, 1, &.{});
    try testing.expect(parent.closed and popup.closed);
    try popup.destroy();
    try parent.destroy();
}

fn paintSolid(color: u32, frame: Frame) !void {
    @memset(frame.pixels, color);
}

test "real socket discovery and XDG configure are separate fences; no attach before configure" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try testing.expectError(error.NotReady, f.top());
    try f.discover(true);
    const s = try f.top();
    const d = f.display;
    try testing.expectError(error.SurfacesLive, d.destroy());
    try testing.expectEqual(@as(usize, 1), requestCount(d, s.surface.id, 6)); // empty commit
    try testing.expectEqual(@as(usize, 0), requestCount(d, s.surface.id, 1)); // attach
    try testing.expectEqual(Draw.not_configured, try s.draw(@as(u32, 7), paintSolid));
    try f.topConfigure(s, 24, 16);
    try testing.expectEqual(Draw.not_configured, try s.draw(@as(u32, 7), paintSolid));
    try testing.expectEqual(@as(usize, 0), d.mapped_bytes);
    try f.topAck(s, 77);
    try testing.expectEqual(Extent{ .width = 24, .height = 16 }, s.logical.?);
    try testing.expectEqual(@as(usize, 1), requestCount(d, s.xdg_surface.?.id, 4)); // ack_configure
    const other = try f.layer();
    try testing.expectError(error.SurfaceLimit, f.top());
    try other.destroy();
    try s.destroy();
}

test "paint failure and reentrant operations preserve uncommitted buffer and exact role" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const s = try f.top();
    try f.topConfigure(s, 0, 0);
    try f.topAck(s, 1);
    const Painter = struct {
        fn paint(surface: *Surface, frame: Frame) !void {
            try testing.expectEqual(Extent{ .width = 16, .height = 16 }, frame.logical);
            try testing.expectError(error.Reentrant, surface.destroy());
            try testing.expectError(error.Reentrant, surface.display.destroy());
            try testing.expectError(error.Reentrant, surface.display.interest());
            @memset(frame.pixels, 123);
            return error.PaintFailed;
        }
    };
    try testing.expectError(error.PaintFailed, s.draw(s, Painter.paint));
    try testing.expectEqual(@as(usize, 1), requestCount(f.display, s.surface.id, 6));
    try testing.expectEqual(@as(usize, 0), requestCount(f.display, s.surface.id, 1));
    try testing.expectEqual(@as(usize, 1024), f.display.mapped_bytes);
    try testing.expect(s.dirty and s.callback == null and !s.buffers[0].busy);
    const object = s.buffers[0].object.?;
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 99), paintSolid));
    try testing.expectEqual(object.stamp, s.buffers[0].object.?.stamp);
    try testing.expectEqual(@as(usize, 1024), f.display.mapped_bytes);
    try testing.expect(s.buffers[0].busy);
}

test "frame and release are distinct, stale mappings count against slot and byte budgets" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const s = try f.top();
    try testing.expect(!s.canDraw());
    try f.topConfigure(s, 16, 16);
    try f.topAck(s, 1);
    try testing.expect(s.canDraw());
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 11), paintSolid));
    const first = s.buffers[0].object.?;
    s.invalidate();
    try testing.expect(!s.canDraw());
    try testing.expectEqual(Draw.frame_pending, try s.draw(@as(u32, 22), paintSolid));
    try f.frame(s);
    try f.scale(s, 180);
    try testing.expect(s.canDraw());
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 22), paintSolid));
    const second = s.buffers[1].object.?;
    try testing.expectEqual(@as(usize, 3328), f.display.mapped_bytes);
    try testing.expect(s.buffers[0].busy and s.buffers[1].busy);
    try testing.expectEqual(@as(u32, 11), std.mem.bytesAsSlice(u32, s.buffers[0].memory.?)[0]);
    try f.frame(s);
    try f.scale(s, 120);
    try testing.expect(!s.canDraw());
    try testing.expectEqual(Draw.buffers_busy, try s.draw(@as(u32, 33), paintSolid));
    try f.release(first);
    try f.topConfigure(s, 32, 32);
    try f.topAck(s, 2);
    try testing.expect(!s.canDraw());
    try testing.expectEqual(Draw.budget_busy, try s.draw(@as(u32, 33), paintSolid));
    try testing.expectEqual(@as(usize, 2304), f.display.mapped_bytes);
    try testing.expect(s.buffers[1].busy);
    try testing.expectEqual(@as(u32, 22), std.mem.bytesAsSlice(u32, s.buffers[1].memory.?)[0]);
    try f.release(second);
    try testing.expect(s.canDraw());
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 33), paintSolid));
    try testing.expectEqual(@as(usize, 4096), f.display.mapped_bytes);
    // A release alone must not authorize another frame.
    try f.release(s.buffers[0].object.?);
    s.invalidate();
    try testing.expect(!s.canDraw());
    try testing.expectEqual(Draw.frame_pending, try s.draw(@as(u32, 44), paintSolid));
    try f.frame(s);
    try testing.expect(s.canDraw());
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 44), paintSolid));
    try testing.expectEqual(@as(usize, 4096), f.display.peak_mapped_bytes);
}

test "retired busy layer has no callbacks into freed context and preserves sibling" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const top = try f.top();
    const layer = try f.layer();
    try f.topConfigure(top, 16, 16);
    try f.topAck(top, 1);
    try f.event(layer.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try testing.expectEqual(Draw.presented, try top.draw(@as(u32, 1), paintSolid));
    try testing.expectEqual(Draw.presented, try layer.draw(@as(u32, 2), paintSolid));
    const cb = layer.callback.?;
    const buffer = layer.buffers[0].object.?;
    try layer.destroy();
    try testing.expectEqual(@as(usize, 1024), f.display.mapped_bytes);
    try f.event(cb.id, &wl.Callback.interface, 0, &.{.{ .uint = 3 }});
    try f.release(buffer);
    try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(cb.id) }});
    try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(buffer.id) }});
    try testing.expect(f.display.ready());
    try f.frame(top);
    try f.release(top.buffers[0].object.?);
    top.invalidate();
    try testing.expectEqual(Draw.presented, try top.draw(@as(u32, 3), paintSolid));
}

test "one shell role per output plus three transients fits the caller bound" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.surfaces = window.output_capacity + 3;
    try f.init(limits);
    defer f.deinit();
    try f.discover(false);
    for (0..limits.surfaces) |_| {
        const layer = try f.layer();
        try testing.expect(!layer.closed);
    }
    try testing.expectError(error.SurfaceLimit, f.layer());
}

test "output snapshot commits transformed mode at done and retires the exact occurrence" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(false);
    const object = f.display.outputs[0].?.object;
    const initial = f.display.outputSnapshot()[0].?;
    try testing.expect(initial.pixels == null);
    try f.event(object.id, &wl.Output.interface, 1, &.{ .{ .uint = 1 }, .{ .int = 1920 }, .{ .int = 1080 }, .{ .int = 60000 } });
    try f.event(object.id, &wl.Output.interface, 2, &.{});
    try testing.expect(f.display.outputSnapshot()[0].?.pixels == null);
    for (0..8) |transform| {
        const before = f.display.outputSnapshot()[0].?;
        try f.event(object.id, &wl.Output.interface, 0, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .string = "test" }, .{ .string = "panel" }, .{ .int = @intCast(transform) } });
        try testing.expectEqual(before, f.display.outputSnapshot()[0].?);
        try f.event(object.id, &wl.Output.interface, 2, &.{});
        const after = f.display.outputSnapshot()[0].?;
        try testing.expectEqual(initial.id, after.id);
        try testing.expectEqual(@as(u32, if (transform % 2 == 0) 1920 else 1080), after.pixels.?.width);
        try testing.expectEqual(@as(u32, if (transform % 2 == 0) 1080 else 1920), after.pixels.?.height);
    }
    try f.event(object.id, &wl.Output.interface, 1, &.{ .{ .uint = 0 }, .{ .int = 800 }, .{ .int = 600 }, .{ .int = 60000 } });
    try f.event(object.id, &wl.Output.interface, 2, &.{});
    try testing.expectEqual(@as(u32, 1080), f.display.outputSnapshot()[0].?.pixels.?.width);
    try f.event(@fromBackingInt(2), &wl.Registry.interface, 1, &.{.{ .uint = 7 }});
    try testing.expect(f.display.outputSnapshot()[0] == null);
    try f.global(7, "wl_output", 4);
    try testing.expect(f.display.outputSnapshot()[0] == null);
    const replacement = f.display.outputs[0].?.object;
    try f.event(replacement.id, &wl.Output.interface, 4, &.{.{ .string = "replacement" }});
    try f.event(replacement.id, &wl.Output.interface, 2, &.{});
    try testing.expectEqualStrings("replacement", f.display.outputSnapshot()[0].?.name);
    try testing.expect(f.display.outputSnapshot()[0].?.id != initial.id);
    try testing.expect(f.display.outputSnapshot()[0].?.pixels == null);
}

test "integer output properties commit at done; removed output and late leave preserve role" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(false);
    const s = try f.top();
    try testing.expect(s.viewport == null and s.fractional == null);
    try f.topConfigure(s, 16, 16);
    try f.topAck(s, 1);
    const out = f.display.outputs[0].?.object;
    try f.event(s.surface.id, &wl.Surface.interface, 0, &.{.{ .object = out.id }});
    try f.event(out.id, &wl.Output.interface, 3, &.{.{ .int = 2 }});
    try testing.expectEqual(scale_unit, s.scale);
    try f.event(out.id, &wl.Output.interface, 2, &.{});
    try testing.expectEqual(@as(u32, 240), s.scale);
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 4), paintSolid));
    try testing.expectEqual(@as(i32, 2), s.buffer_scale);
    try f.event(@fromBackingInt(2), &wl.Registry.interface, 1, &.{.{ .uint = 7 }});
    try testing.expectEqual(scale_unit, s.scale);
    try testing.expect(f.display.outputs[0] == null);
    try f.event(s.surface.id, &wl.Surface.interface, 1, &.{.{ .object = out.id }});
    try testing.expect(f.display.ready());
}

test "physical budget refuses drawing without poisoning an acknowledged configure" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const s = try f.top();
    try f.topConfigure(s, 128, 128);
    try f.topAck(s, 9);
    try testing.expectEqual(@as(usize, 1), requestCount(f.display, s.xdg_surface.?.id, 4));
    try testing.expectError(error.BufferBudget, s.draw(@as(u32, 1), paintSolid));
    try testing.expectEqual(@as(usize, 0), f.display.mapped_bytes);
    try testing.expect(f.display.ready());
}

test "partial role construction failure closes callback authority before freeing context" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    // Flush discovery requests before lowering the diagnostic admission
    // limit. Test-only injection; no live owner exposes mutable limits.
    try testing.expect((try f.display.flushSome()) == .transferred);
    const raw = f.display.conn.testSession();
    try testing.expectEqual(@as(usize, 0), raw.queuedBytes());
    raw.limits.outgoing_bytes = 12;
    try testing.expectError(error.CapacityExceeded, f.top());
    try testing.expect(f.display.conn.failure() != null);
    for (f.display.surfaces) |slot| try testing.expect(slot == null);
    try testing.expectError(error.ConnectionFailed, f.display.interest());
}

test "toplevel state is double-buffered with its geometry and malformed arrays refuse" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const s = try f.top();
    const states = [_]u32{ 1, 3, 4 };
    try f.event(s.toplevel.?.id, &xdg.Toplevel.interface, 0, &.{
        .{ .int = 16 }, .{ .int = 16 }, .{ .array = std.mem.asBytes(&states) },
    });
    try testing.expect(!s.toplevel_state.activated and s.logical == null);
    try f.topAck(s, 1);
    try testing.expect(s.toplevel_state.maximized and s.toplevel_state.resizing and s.toplevel_state.activated);
    try testing.expect(!s.toplevel_state.fullscreen);
    try f.topConfigure(s, 0, 0);
    try testing.expect(s.toplevel_state.activated);
    try f.topAck(s, 2);
    try testing.expect(!s.toplevel_state.activated and s.logical.?.width == 16);
    try testing.expectError(error.InvalidToplevelState, f.event(s.toplevel.?.id, &xdg.Toplevel.interface, 0, &.{
        .{ .int = 16 }, .{ .int = 16 }, .{ .array = &.{1} },
    }));
    try testing.expect(!f.display.ready());
}

test "compound SHM request refusal retires local mapping and poisons exact connection" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const s = try f.top();
    try f.topConfigure(s, 16, 16);
    try f.topAck(s, 1);
    try testing.expect((try f.display.flushSome()) == .transferred);
    const raw = f.display.conn.testSession();
    try testing.expectEqual(@as(usize, 0), raw.queuedBytes());
    // create_pool (16 bytes) is admitted, create_buffer (32) is refused.
    raw.limits.outgoing_bytes = 16;
    try testing.expectError(error.CapacityExceeded, s.draw(@as(u32, 1), paintSolid));
    try testing.expect((f.display.conn.failure() orelse return error.ExpectedFailure) == error.CapacityExceeded);
    try testing.expectEqual(@as(usize, 0), f.display.mapped_bytes);
    try testing.expectEqual(@as(u64, 0), s.presents);
    try testing.expectEqual(@as(usize, 1), raw.pending().fds.len);
    try testing.expectError(error.ConnectionFailed, f.display.flushSome());
}

test "compound present refusal cannot publish busy state or retry a prefix" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const s = try f.top();
    try f.topConfigure(s, 16, 16);
    try f.topAck(s, 1);
    const Reject = struct {
        fn paint(_: void, _: Frame) !void {
            return error.PaintFailed;
        }
    };
    try testing.expectError(error.PaintFailed, s.draw({}, Reject.paint));
    try testing.expect((try f.display.flushSome()) == .transferred);
    const raw = f.display.conn.testSession();
    try testing.expectEqual(@as(usize, 0), raw.queuedBytes());
    // viewport destination fits; the following geometry request does not.
    raw.limits.outgoing_bytes = 16;
    try testing.expectError(error.CapacityExceeded, s.draw(@as(u32, 1), paintSolid));
    try testing.expect((f.display.conn.failure() orelse return error.ExpectedFailure) == error.CapacityExceeded);
    try testing.expectEqual(@as(u64, 0), s.presents);
    try testing.expect(!s.buffers[0].busy);
    try testing.expectError(error.ConnectionFailed, s.draw(@as(u32, 2), paintSolid));
}

test "retiring a busy closed layer permits server delete_id without frame done" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const top = try f.top();
    const layer = try f.layer();
    try f.topConfigure(top, 16, 16);
    try f.topAck(top, 1);
    try f.event(layer.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try testing.expectEqual(Draw.presented, try top.draw(@as(u32, 1), paintSolid));
    try testing.expectEqual(Draw.presented, try layer.draw(@as(u32, 2), paintSolid));
    const callback = layer.callback.?;
    const buffer = layer.buffers[0].object.?;
    // Real output destruction can close the layer and release its
    // buffer without completing its queued frame callback.
    try f.event(layer.layer.?.id, &zwlr.LayerSurfaceV1.interface, 1, &.{});
    try f.release(buffer);
    try testing.expect(layer.closed and layer.frames == 0 and layer.callback != null);
    try layer.destroy();
    try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(callback.id) }});
    try testing.expect(f.display.ready());
    try testing.expectEqual(@as(?u32, null), f.display.conn.requests().versionOf(protocol.handle(callback)));
    try f.frame(top);
    try f.release(top.buffers[0].object.?);
    top.invalidate();
    try testing.expectEqual(Draw.presented, try top.draw(@as(u32, 3), paintSolid));
}

test "4K fractional layer survives an oversized integer scale on a shared display" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.max_side = 8192;
    limits.max_buffer_bytes = 40 * 1024 * 1024;
    limits.mapped_bytes = 96 * 1024 * 1024;
    try f.init(limits);
    defer f.deinit();
    try f.discover(true);
    const sibling = try f.layer();
    const selector = try f.layer();
    const role = &zwlr.LayerSurfaceV1.interface;
    try f.event(sibling.layer.?.id, role, 0, &.{ .{ .uint = 1 }, .{ .uint = 8 }, .{ .uint = 8 } });
    try f.event(selector.layer.?.id, role, 0, &.{ .{ .uint = 2 }, .{ .uint = 2560 }, .{ .uint = 1440 } });
    try f.event(selector.surface.id, &wl.Surface.interface, 2, &.{.{ .int = 2 }});
    try testing.expectError(error.BufferBudget, selector.draw(@as(u32, 1), paintSolid));
    try testing.expectEqual(@as(usize, 0), f.display.mapped_bytes);
    try testing.expectEqual(Draw.presented, try sibling.draw(@as(u32, 2), paintSolid));
    try f.scale(selector, 180);
    try testing.expectEqual(Draw.presented, try selector.draw(@as(u32, 3), paintSolid));
    try testing.expectEqual(Extent{ .width = 3840, .height = 2160 }, selector.last_layout.?.extent);
    try testing.expectEqual(@as(usize, 33_177_600), selector.last_layout.?.bytes);
    try testing.expect(f.display.ready());
}

test "explicit layer viewport presents the exact 4K raster without fractional feedback" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.max_side = 8192;
    limits.max_buffer_bytes = 40 * 1024 * 1024;
    limits.mapped_bytes = 96 * 1024 * 1024;
    try f.init(limits);
    defer f.deinit();
    try f.discover(false);
    const exact: Extent = .{ .width = 3840, .height = 2160 };
    const selector = try Surface.create(f.display, .{ .width = 2560, .height = 1440 }, .{ .layer = .{
        .namespace = "exact-raster",
        .level = .overlay,
        .anchor = .{},
        .exclusive_zone = -1,
        .keyboard = .exclusive,
        .margin = .{ 0, 0, 0, 0 },
        .raster_extent = exact,
    } });
    try f.event(selector.surface.id, &wl.Surface.interface, 2, &.{.{ .int = 2 }});
    try f.event(selector.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 1 }, .{ .uint = 2560 }, .{ .uint = 1440 } });
    try testing.expectEqual(@as(u32, 180), selector.scale);
    try testing.expectEqual(Draw.presented, try selector.draw(@as(u32, 1), paintSolid));
    try testing.expectEqual(exact, selector.last_layout.?.extent);
    try testing.expectEqual(@as(i32, 1), selector.buffer_scale);
    try testing.expect(selector.viewport != null and selector.fractional == null);
}

test "three held fractional layer buffers retain independent shape and sibling storage" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.buffers_per_surface = 3;
    limits.max_buffer_bytes = 32768;
    limits.mapped_bytes = 131072;
    try f.init(limits);
    defer f.deinit();
    try f.discover(true);
    const picker = try Surface.create(f.display, .{ .width = 63, .height = 31 }, .{ .layer = .{
        .namespace = "fractional-picker",
        .level = .overlay,
        .anchor = .{},
        .exclusive_zone = -1,
        .keyboard = .exclusive,
        .margin = .{ 0, 0, 0, 0 },
    } });
    const banner = try f.layer();
    try f.scale(picker, 150);
    try f.scale(banner, 210);
    try testing.expectEqual(Draw.not_configured, try picker.draw(@as(u32, 1), paintSolid));
    try f.event(picker.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 1 }, .{ .uint = 0 }, .{ .uint = 0 } });
    try f.event(banner.layer.?.id, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 0 }, .{ .uint = 0 } });
    try testing.expectEqual(Extent{ .width = 63, .height = 31 }, picker.logical.?);
    try testing.expectEqual(Draw.presented, try picker.draw(@as(u32, 0x111111), paintSolid));
    try testing.expectEqual(Extent{ .width = 79, .height = 39 }, picker.last_layout.?.extent);
    const first = picker.buffers[0].object.?;
    try testing.expectEqual(Draw.presented, try banner.draw(@as(u32, 0xabcdef), paintSolid));
    try testing.expectEqual(Extent{ .width = 14, .height = 14 }, banner.last_layout.?.extent);
    try f.event(picker.surface.id, &wl.Surface.interface, 2, &.{.{ .int = 2 }});
    try testing.expectEqual(@as(u32, 150), picker.scale);
    try f.scale(picker, 180);
    try testing.expectEqual(Draw.frame_pending, try picker.draw(@as(u32, 2), paintSolid));
    try f.frame(picker);
    try testing.expectEqual(Draw.presented, try picker.draw(@as(u32, 0x222222), paintSolid));
    try testing.expectEqual(Extent{ .width = 95, .height = 47 }, picker.last_layout.?.extent);
    try f.scale(picker, 210);
    try f.frame(picker);
    try testing.expectEqual(Draw.presented, try picker.draw(@as(u32, 0x333333), paintSolid));
    try testing.expectEqual(Extent{ .width = 110, .height = 54 }, picker.last_layout.?.extent);
    try f.scale(picker, 240);
    try f.frame(picker);
    try testing.expect(!picker.canDraw());
    try testing.expectEqual(Draw.buffers_busy, try picker.draw(@as(u32, 4), paintSolid));
    for (picker.buffers[0..3], [_]u32{ 0x111111, 0x222222, 0x333333 }) |buffer, color| {
        try testing.expect(buffer.busy);
        try testing.expectEqual(color, std.mem.bytesAsSlice(u32, buffer.memory.?)[0]);
    }
    try f.scale(picker, 120);
    try f.release(first);
    try testing.expect(picker.canDraw());
    try testing.expectEqual(Draw.presented, try picker.draw(@as(u32, 5), paintSolid));
    try testing.expectEqual(Extent{ .width = 63, .height = 31 }, picker.last_layout.?.extent);
    try testing.expectEqual(@as(u32, 0xabcdef), std.mem.bytesAsSlice(u32, banner.buffers[0].memory.?)[0]);
    try testing.expectEqual(@as(u32, 210), banner.scale);
}

test "invalid fractional scale and duplicate output fail closed before further allocation" {
    {
        var f: TestPeer = .{};
        try f.init(test_limits);
        defer f.deinit();
        try f.discover(true);
        const s = try f.top();
        try f.topConfigure(s, 16, 16);
        try f.topAck(s, 1);
        try testing.expectError(error.InvalidScale, f.scale(s, 0));
        try testing.expectEqual(@as(usize, 0), f.display.mapped_bytes);
        try testing.expect((f.display.conn.failure() orelse return error.ExpectedFailure) == error.InvalidScale);
    }
    {
        var f: TestPeer = .{};
        try f.init(test_limits);
        defer f.deinit();
        try f.discover(true);
        const first = f.display.outputs[0].?.object;
        try testing.expectError(error.DuplicateOutput, f.global(7, "wl_output", 4));
        try testing.expectEqual(first, f.display.outputs[0].?.object);
        try testing.expect(f.display.outputs[1] == null);
    }
}

test "multiple entered outputs, replacement occurrence and integer preferred scale" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.max_buffer_bytes = 65536;
    limits.mapped_bytes = 131072;
    try f.init(limits);
    defer f.deinit();
    try f.discover(false);
    const s = try f.top();
    try f.topConfigure(s, 16, 16);
    try f.topAck(s, 1);
    const left = f.display.outputs[0].?.object;
    try f.global(8, "wl_output", 4);
    const right = f.display.outputs[1].?.object;
    try f.event(s.surface.id, &wl.Surface.interface, 0, &.{.{ .object = left.id }});
    try f.event(left.id, &wl.Output.interface, 3, &.{.{ .int = 2 }});
    try testing.expectEqual(scale_unit, s.scale);
    try f.event(left.id, &wl.Output.interface, 2, &.{});
    try testing.expectEqual(@as(u32, 240), s.scale);
    try f.event(right.id, &wl.Output.interface, 3, &.{.{ .int = 3 }});
    try f.event(right.id, &wl.Output.interface, 2, &.{});
    try testing.expectEqual(@as(u32, 240), s.scale);
    try f.event(s.surface.id, &wl.Surface.interface, 0, &.{.{ .object = right.id }});
    try testing.expectEqual(@as(u32, 360), s.scale);
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 7), paintSolid));
    try testing.expectEqual(Extent{ .width = 48, .height = 48 }, s.last_layout.?.extent);
    const first = s.buffers[0].object.?;
    try f.event(s.surface.id, &wl.Surface.interface, 1, &.{.{ .object = right.id }});
    try testing.expectEqual(@as(u32, 240), s.scale);
    try f.frame(s);
    try f.release(first);
    try testing.expectEqual(Draw.presented, try s.draw(@as(u32, 8), paintSolid));
    try testing.expectEqual(Extent{ .width = 32, .height = 32 }, s.last_layout.?.extent);
    try f.event(@fromBackingInt(2), &wl.Registry.interface, 1, &.{.{ .uint = 7 }});
    try testing.expectEqual(scale_unit, s.scale);
    try testing.expectEqual(@as(usize, 1), requestCount(f.display, left.id, 0));
    try f.global(9, "wl_output", 4);
    const replacement = f.display.outputs[0].?.object;
    try testing.expect(replacement.stamp != left.stamp);
    try f.event(replacement.id, &wl.Output.interface, 3, &.{.{ .int = 3 }});
    try f.event(replacement.id, &wl.Output.interface, 2, &.{});
    try testing.expectEqual(scale_unit, s.scale);
    try f.event(s.surface.id, &wl.Surface.interface, 1, &.{.{ .object = left.id }});
    try f.event(s.surface.id, &wl.Surface.interface, 0, &.{.{ .object = replacement.id }});
    try testing.expectEqual(@as(u32, 360), s.scale);
    try f.event(s.surface.id, &wl.Surface.interface, 2, &.{.{ .int = 2 }});
    try testing.expectEqual(@as(u32, 240), s.scale);
    try f.event(replacement.id, &wl.Output.interface, 3, &.{.{ .int = 4 }});
    try f.event(replacement.id, &wl.Output.interface, 2, &.{});
    try testing.expectEqual(@as(u32, 240), s.scale);
}

const DmaPeer = struct {
    const feedback = protocols.zwp.LinuxDmabufFeedbackV1.interface;
    const params = protocols.zwp.LinuxBufferParamsV1.interface;
    const endian = @import("builtin").cpu.arch.endian();

    fn table(f: *TestPeer, object: protocol.ObjectId, modifiers: []const u64) !void {
        // An actual immutable protocol table, transmitted by SCM_RIGHTS.
        var bytes: [64]u8 = @splat(0);
        try testing.expect(modifiers.len > 0 and modifiers.len <= 4);
        for (modifiers, 0..) |modifier, i| {
            std.mem.writeInt(u32, bytes[i * 16 ..][0..4], 0x34325258, endian);
            std.mem.writeInt(u64, bytes[i * 16 + 8 ..][0..8], modifier, endian);
        }
        const result = linux.memfd_create("fixture-feedback", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(result));
        const fd: protocol.Fd = @intCast(result);
        defer @import("socket-proof").close(fd);
        const size = modifiers.len * 16;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(fd, @intCast(size))));
        try testing.expectEqual(size, linux.pwrite(fd, &bytes, size, 0));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_WRITE | linux.F.SEAL_SEAL)));
        try f.eventFd(object, &feedback, 1, &.{ .{ .fd = fd }, .{ .uint = @intCast(size) } }, fd);
    }

    fn batch(f: *TestPeer, object: protocol.ObjectId, number: u64, indices: []const u16) !void {
        var device: [8]u8 = undefined;
        std.mem.writeInt(u64, &device, number, endian);
        try f.event(object, &feedback, 2, &.{.{ .array = &device }});
        try f.event(object, &feedback, 4, &.{.{ .array = &device }});
        try f.event(object, &feedback, 6, &.{.{ .uint = 0 }});
        try f.event(object, &feedback, 5, &.{.{ .array = std.mem.sliceAsBytes(indices) }});
        try f.event(object, &feedback, 3, &.{});
    }

    fn done(f: *TestPeer, object: protocol.ObjectId) !void {
        try f.event(object, &feedback, 0, &.{});
    }

    // Drain an exact bounded request batch over the actual socket.
    // The independent fixture never treats queued bytes as sent bytes.
    fn flush(f: *TestPeer, expected: []const u8, fds: []protocol.Fd, used: *usize) !void {
        const proof = @import("socket-proof");
        var bytes: [4096]u8 = undefined;
        try testing.expect(expected.len <= bytes.len);
        var sent = false;
        for (0..16) |_| {
            if (try f.display.flushSome() == .idle) {
                sent = true;
                break;
            }
        }
        try testing.expect(sent);
        var length: usize = 0;
        for (0..16) |_| {
            if (length == expected.len) break;
            const n = try proof.receiveFragment(f.fd, bytes[length..expected.len], fds, used);
            if (n == 0) return error.MissingFixtureRequest;
            length += n;
        }
        try testing.expectEqualSlices(u8, expected, bytes[0..length]);
    }

    // Discard the known fixture setup/retirement request prefix. No
    // ancillary fd is admitted here, and the byte count is exact.
    fn flushMetadata(f: *TestPeer) !void {
        const pending = f.display.conn.testSession().pending();
        var expected: [4096]u8 = undefined;
        try testing.expect(pending.bytes.len <= expected.len and pending.fds.len == 0);
        const size = pending.bytes.len;
        @memcpy(expected[0..size], pending.bytes);
        var used: usize = 0;
        try flush(f, expected[0..size], &.{}, &used);
        try testing.expectEqual(@as(usize, 0), used);
    }

    const PeerTimeline = struct {
        node: @import("drm_sync.zig").Device,
        handle: u32,

        fn close(self: PeerTimeline) void {
            self.node.destroy(self.handle) catch |err| std.debug.panic("peer timeline retirement: {t}", .{err});
            self.node.close();
        }
    };

    fn receiveImport(f: *TestPeer, s: *Surface, id: window.DmaBufId, plane: window.DmaBufPlane, node: [:0]const u8) !PeerTimeline {
        const proof = @import("socket-proof");
        const d = f.display;
        const slot = s.dma.?.slots[id.slot].?;
        const p = @backingInt(slot.params.?.id);
        // Independent request encoding: import_timeline, create_params,
        // add one plane, create (not create_immed). FDs occupy no wire words.
        const expected = [_]u32{
            @backingInt(d.dma.?.manager.?.id), 12 << 16 | 2,        @backingInt(slot.timeline.id),
            @backingInt(d.dma.?.factory.?.id), 12 << 16 | 1,        p,
            p,                                 28 << 16 | 1,        0,
            plane.offset,                      plane.stride,        @truncate(plane.modifier >> 32),
            @truncate(plane.modifier),         p,                   24 << 16 | 2,
            plane.extent.width,                plane.extent.height, 0x34325258,
            0,
        };
        var received: [2]protocol.Fd = undefined;
        var count: usize = 0;
        defer for (received[0..count]) |fd| proof.close(fd);
        try flush(f, std.mem.sliceAsBytes(&expected), &received, &count);
        try testing.expectEqual(@as(usize, 2), count);
        try proof.expectMarker(received[1], 0x5a);
        // Independently open the same explicit node and import the actual
        // received timeline descriptor. A memfd or arbitrary integer
        // cannot satisfy this kernel operation.
        const drm = @import("drm_sync.zig");
        const peer = try drm.Device.open(node, .transfer);
        errdefer peer.close();
        const Handle = extern struct { handle: u32 = 0, flags: u32 = 0, fd: i32, pad: u32 = 0, point: u64 = 0 };
        var imported: Handle = .{ .fd = received[0] };
        try testing.expectEqual(@as(usize, 24), @sizeOf(Handle));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ioctl(peer.fd, 0xc01864c2, @intFromPtr(&imported))));
        try testing.expect(imported.handle != 0);
        errdefer peer.destroy(imported.handle) catch |err| std.debug.panic("peer timeline rollback: {t}", .{err});
        try testing.expect(!try peer.ready(imported.handle, 1, 0));
        return .{ .node = peer, .handle = imported.handle };
    }

    fn discover(f: *TestPeer) !window.DmaBufDevice {
        const d = f.display;
        try f.global(1, "wl_compositor", 6);
        try f.global(2, "wl_shm", 1);
        try f.global(3, "xdg_wm_base", 1);
        try f.global(4, "zwp_linux_dmabuf_v1", 4);
        try f.global(5, "wp_linux_drm_syncobj_manager_v1", 1);
        try f.fence();
        try f.event(d.shm.?.id, &wl.Shm.interface, 0, &.{.{ .uint = 1 }});
        const identity = try d.dmabufNode();
        const object = d.dma.?.feedback.object.?.id;
        try table(f, object, &.{ 0, 7 });
        try batch(f, object, identity.number, &.{ 0, 1 });
        try testing.expect(!d.ready());
        try done(f, object);
        try f.fence();
        try testing.expect(d.ready());
        return .{ .render = identity.number, .primary = null };
    }
};

test "direct DMA-BUF keeps logical configure distinct from fractional export extent" {
    if (comptime !@hasDecl(protocols.zwp, "LinuxDmabufV1")) return error.SkipZigTest;
    const node = testing.environ.getPosix("WATTLE_TEST_DRM_NODE") orelse return error.SkipZigTest;
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.dmabuf = .{ .render_node = node, .max_import_bytes = 8192 };
    try f.init(limits);
    defer f.deinit();
    // zig-audit: acknowledge discard
    // reason: Discovery admits the real node; this test creates no exports.
    _ = try DmaPeer.discover(&f);
    try f.global(6, "wp_viewporter", 1);
    try f.global(7, "wp_fractional_scale_manager_v1", 1);
    const s = try Surface.createDmaBuf(f.display, .{ .width = 15, .height = 13 }, .{
        .toplevel = .{ .title = "Fractional DMA-BUF", .app_id = "fixture" },
    });
    defer if (s.dma != null) s.retireDmaBuf() catch |err| std.debug.panic("fractional role retirement: {t}", .{err});
    try testing.expectError(error.NotReady, s.dmabufLayout());
    try f.topConfigure(s, 15, 13);
    try f.topAck(s, 3);
    try testing.expectEqual(Extent{ .width = 15, .height = 13 }, (try s.dmabufLayout()).extent);
    try f.scale(s, 180);
    try testing.expectEqual(Extent{ .width = 15, .height = 13 }, s.logical.?);
    try testing.expectEqual(Extent{ .width = 23, .height = 20 }, (try s.dmabufLayout()).extent);
    try f.scale(s, 210);
    try testing.expectEqual(Extent{ .width = 26, .height = 23 }, (try s.dmabufLayout()).extent);
    try f.scale(s, 240);
    try testing.expectEqual(Extent{ .width = 30, .height = 26 }, (try s.dmabufLayout()).extent);
}

test "wire feedback replacement and async import refusal retain exact ownership" {
    if (comptime !@hasDecl(protocols.zwp, "LinuxDmabufV1")) return error.SkipZigTest;
    // The caller explicitly admits the real DRM node. Ordinary CPU-only
    // tests neither search for nor open a GPU node.
    const node = testing.environ.getPosix("WATTLE_TEST_DRM_NODE") orelse return error.SkipZigTest;
    const proof = @import("socket-proof");
    const before = try proof.fdCount();
    {
        var f: TestPeer = .{};
        var limits = test_limits;
        limits.dmabuf = .{ .render_node = node, .max_import_bytes = 8192 };
        limits.transport.outgoing_bytes = 4096;
        try f.init(limits);
        defer f.deinit();
        const device = try DmaPeer.discover(&f);
        const d = f.display;
        const s = try Surface.createDmaBuf(d, .{ .width = 16, .height = 16 }, .{ .toplevel = .{ .title = "DMA-BUF refusal", .app_id = "fixture" } });
        // On an assertion failure, preserve the terminal rule: this test
        // never publishes an image, so every local import can retire.
        defer if (s.dma) |role| {
            d.terminateDmaBuf() catch |err| std.debug.panic("fixture terminal: {t}", .{err});
            for (role.slots) |slot| if (slot) |entry| {
                s.destroyDmaBuf(entry.id) catch |err| std.debug.panic("fixture import retirement: {t}", .{err});
            };
            s.retireDmaBuf() catch |err| std.debug.panic("fixture role retirement: {t}", .{err});
        };
        const surface_feedback = s.dma.?.feedback.object.?.id;
        const default_feedback = d.dma.?.feedback.object.?.id;
        try testing.expectError(error.FeedbackPending, s.dmabufOffer(device));
        try DmaPeer.table(&f, surface_feedback, &.{ 0, 7 });
        try DmaPeer.batch(&f, surface_feedback, device.render, &.{ 0, 1 });
        try testing.expectError(error.FeedbackPending, s.dmabufOffer(device));
        try DmaPeer.done(&f, surface_feedback);
        try f.topConfigure(s, 16, 16);
        try f.topAck(s, 1);
        const first = try s.dmabufOffer(device);
        var modifiers: [4]u64 = undefined;
        try testing.expectEqualSlices(u64, &.{ 0, 7 }, try s.dmabufModifiers(first, &modifiers));
        // A new table and tranche are visible only at done. The old
        // generation retains its copied pairs even across table replacement.
        try DmaPeer.table(&f, surface_feedback, &.{ 7, 9 });
        try DmaPeer.batch(&f, surface_feedback, device.render, &.{ 0, 1 });
        try testing.expectEqual(first, try s.dmabufOffer(device));
        try testing.expectEqualSlices(u64, &.{ 0, 7 }, try s.dmabufModifiers(first, &modifiers));
        try DmaPeer.done(&f, surface_feedback);
        const second = try s.dmabufOffer(device);
        try testing.expectEqual(first.default_generation, second.default_generation);
        try testing.expectEqual(first.surface_generation + 1, second.surface_generation);
        try testing.expectError(error.StaleFeedback, s.dmabufModifiers(first, &modifiers));
        try testing.expectEqualSlices(u64, &.{7}, try s.dmabufModifiers(second, &modifiers));
        // Reuse the default format table. Withdraw modifier7 from its
        // tranche without changing the surface's independent generation.
        try DmaPeer.batch(&f, default_feedback, device.render, &.{0});
        try testing.expectEqual(second, try s.dmabufOffer(device));
        try DmaPeer.done(&f, default_feedback);
        const third = try s.dmabufOffer(device);
        try testing.expectEqual(second.default_generation + 1, third.default_generation);
        try testing.expectEqual(second.surface_generation, third.surface_generation);
        try testing.expectEqualSlices(u64, &.{}, try s.dmabufModifiers(third, &modifiers));
        try testing.expectError(error.StaleFeedback, s.dmabufModifiers(second, &modifiers));
        // Admit a new matching batch with the existing surface table.
        try DmaPeer.table(&f, default_feedback, &.{7});
        try DmaPeer.batch(&f, default_feedback, device.render, &.{0});
        try DmaPeer.done(&f, default_feedback);
        const current = try s.dmabufOffer(device);
        try testing.expectEqualSlices(u64, &.{7}, try s.dmabufModifiers(current, &modifiers));

        // Intentionally non-DMA-BUF memory: the independent test peer
        // rejects this import. No renderer or real compositor admission
        // is inferred from the client's checked descriptor extent.
        const fd = try proof.marker(0x5a);
        defer proof.close(fd);
        const plane: window.DmaBufPlane = .{
            .source = .{ .owner_identity = 13, .slot = 0, .generation = 1 },
            .extent = .{ .width = 16, .height = 16 },
            .modifier = 7,
            .stride = 64,
            .offset = 0,
            .fd_bytes = 4096,
            .fd = fd,
        };
        const queued = d.conn.testSession().pending().bytes.len;
        try testing.expectError(error.StaleFeedback, s.importDmaBuf(third, plane));
        var unavailable = plane;
        unavailable.modifier = 0;
        try testing.expectError(error.ModifierUnavailable, s.importDmaBuf(current, unavailable));
        try testing.expectEqual(queued, d.conn.testSession().pending().bytes.len);
        try testing.expectEqual(@as(u64, 0), d.dmabufImportedBytes());
        try DmaPeer.flushMetadata(&f);
        const id = try s.importDmaBuf(current, plane);
        try testing.expectEqual(window.DmaBufStatus.creating, try s.dmabufStatus(id));
        try testing.expectEqual(@as(u64, 4096), d.dmabufImportedBytes());
        try testing.expectError(error.DuplicateBuffer, s.importDmaBuf(current, plane));
        try testing.expectError(error.BufferBusy, s.destroyDmaBuf(id));
        const create_params = s.dma.?.slots[id.slot].?.params.?.id;
        try testing.expectEqual(@as(usize, 1), requestCount(d, create_params, 2)); // async create
        try testing.expectError(error.InvalidBuffer, s.presentDmaBuf(current, id, .{ .source = plane.source, .serial = 1 }, -1));
        (try DmaPeer.receiveImport(&f, s, id, plane, node)).close();
        // Withdraw the pending import's modifier. Its descriptor
        // commitment and creation occurrence must survive the update.
        try DmaPeer.batch(&f, surface_feedback, device.render, &.{1});
        try DmaPeer.done(&f, surface_feedback);
        const withdrawn = try s.dmabufOffer(device);
        try testing.expectEqualSlices(u64, &.{}, try s.dmabufModifiers(withdrawn, &modifiers));
        try testing.expectEqual(window.DmaBufStatus.creating, try s.dmabufStatus(id));
        try testing.expectEqual(@as(u64, 4096), d.dmabufImportedBytes());
        try testing.expectError(error.StaleFeedback, s.presentDmaBuf(current, id, .{ .source = plane.source, .serial = 1 }, -1));
        try f.event(create_params, &DmaPeer.params, 1, &.{});
        try testing.expectEqual(window.DmaBufStatus.failed, try s.dmabufStatus(id));
        try testing.expectEqual(@as(usize, 1), requestCount(d, create_params, 0)); // params.destroy
        try testing.expectError(error.DuplicateBuffer, s.importDmaBuf(withdrawn, plane));
        try testing.expectError(error.InvalidBuffer, s.presentDmaBuf(withdrawn, id, .{ .source = plane.source, .serial = 1 }, -1));
        try testing.expect(s.callback == null and s.presents == 0);
        try testing.expectEqual(@as(u64, 4096), d.dmabufImportedBytes());
        try s.destroyDmaBuf(id);
        try testing.expectError(error.StaleBuffer, s.dmabufStatus(id));
        try testing.expectEqual(@as(u64, 0), d.dmabufImportedBytes());
        try DmaPeer.batch(&f, surface_feedback, device.render, &.{0});
        try DmaPeer.done(&f, surface_feedback);
        const restored = try s.dmabufOffer(device);
        try DmaPeer.flushMetadata(&f);
        const retry = try s.importDmaBuf(restored, plane);
        try testing.expectEqual(id.slot, retry.slot);
        try testing.expect(retry.serial > id.serial);
        const retry_params = s.dma.?.slots[retry.slot].?.params.?.id;
        (try DmaPeer.receiveImport(&f, s, retry, plane, node)).close();
        try f.event(retry_params, &DmaPeer.params, 1, &.{});
        try s.destroyDmaBuf(retry);
        try proof.expectMarker(fd, 0x5a);
        try testing.expect(d.conn.failure() == null);
        try DmaPeer.flushMetadata(&f);

        // Genuine callback retirement refusal, with no partial request
        // published. Fill the bounded queue to leave four bytes, while
        // the incoming failed event needs an eight-byte destroy request.
        const blocked = try s.importDmaBuf(restored, plane);
        const blocked_params = s.dma.?.slots[blocked.slot].?.params.?.id;
        (try DmaPeer.receiveImport(&f, s, blocked, plane, node)).close();
        for (0..170) |_| try s.surface.damageBuffer(d.conn.requests(), 0, 0, 1, 1);
        try d.barrier();
        try testing.expectEqual(@as(usize, 4092), d.conn.testSession().pending().bytes.len);
        try testing.expectError(error.CapacityExceeded, f.event(blocked_params, &DmaPeer.params, 1, &.{}));
        try testing.expect(d.conn.failure() != null);
        try testing.expectEqual(window.DmaBufStatus.creating, try s.dmabufStatus(blocked));
        try testing.expectEqual(@as(u64, 4096), d.dmabufImportedBytes());
        try testing.expectError(error.ConnectionFailed, s.destroyDmaBuf(blocked));
        try d.terminateDmaBuf();
        try s.destroyDmaBuf(blocked);
        try testing.expectError(error.StaleBuffer, s.dmabufStatus(blocked));
        try s.retireDmaBuf();
        try testing.expectEqual(@as(u64, 0), d.dmabufImportedBytes());
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "terminal wire loss cannot invent a compositor release" {
    if (comptime !@hasDecl(protocols.zwp, "LinuxDmabufV1")) return error.SkipZigTest;
    const node = testing.environ.getPosix("WATTLE_TEST_DRM_NODE") orelse return error.SkipZigTest;
    const proof = @import("socket-proof");
    const before = try proof.fdCount();
    {
        var f: TestPeer = .{};
        var limits = test_limits;
        limits.dmabuf = .{ .render_node = node, .max_import_bytes = 8192 };
        try f.init(limits);
        defer f.deinit();
        const device = try DmaPeer.discover(&f);
        const d = f.display;
        const s = try Surface.createDmaBuf(d, .{ .width = 16, .height = 16 }, .{ .toplevel = .{ .title = "Terminal hold", .app_id = "fixture" } });
        // This is a controlled protocol peer, not a GPU image import.
        // Keep the independently imported kernel timeline past disconnect.
        var peer: ?DmaPeer.PeerTimeline = null;
        defer {
            // On an assertion failure, only the test peer may settle its
            // own simulated release; never teach the client to invent one.
            if (s.dma) |role| {
                d.terminateDmaBuf() catch |err| std.debug.panic("fixture terminal: {t}", .{err});
                for (role.slots) |slot| if (slot) |entry| {
                    if (entry.last_write != null) {
                        const timeline = peer.?;
                        timeline.node.importSyncFile(timeline.handle, entry.release_point, -1) catch |err| std.debug.panic("peer release cleanup: {t}", .{err});
                    }
                    s.destroyDmaBuf(entry.id) catch |err| std.debug.panic("fixture import retirement: {t}", .{err});
                };
                s.retireDmaBuf() catch |err| std.debug.panic("fixture role retirement: {t}", .{err});
            }
            if (peer) |timeline| timeline.close();
        }
        const object = s.dma.?.feedback.object.?.id;
        try DmaPeer.table(&f, object, &.{0});
        try DmaPeer.batch(&f, object, device.render, &.{0});
        try DmaPeer.done(&f, object);
        try f.topConfigure(s, 16, 16);
        try f.topAck(s, 1);
        const offer = try s.dmabufOffer(device);
        try DmaPeer.flushMetadata(&f);
        const fd = try proof.marker(0x5a);
        defer proof.close(fd);
        const plane: window.DmaBufPlane = .{
            .source = .{ .owner_identity = 17, .slot = 0, .generation = 1 },
            .extent = .{ .width = 16, .height = 16 },
            .modifier = 0,
            .stride = 64,
            .offset = 0,
            .fd_bytes = 4096,
            .fd = fd,
        };
        const id = try s.importDmaBuf(offer, plane);
        const params = s.dma.?.slots[id.slot].?.params.?.id;
        peer = try DmaPeer.receiveImport(&f, s, id, plane, node);
        const buffer: protocol.ObjectId = @fromBackingInt(protocol.ObjectId.server_start);
        try f.event(params, &DmaPeer.params, 0, &.{.{ .new_id = buffer }});
        try testing.expectEqual(window.DmaBufStatus.ready, try s.dmabufStatus(id));
        // A synthetic already-completed producer and a controlled peer's
        // accepted buffer exercise the real window/DRM release contract.
        const xdg_id = s.xdg_surface.?.id;
        try s.presentDmaBuf(offer, id, .{ .source = plane.source, .serial = 1 }, -1);
        try testing.expectEqual(@as(usize, 1), requestCount(d, xdg_id, 3));
        try DmaPeer.flushMetadata(&f);
        try f.frame(s);
        try peer.?.node.importSyncFile(peer.?.handle, 2, -1);
        try s.presentDmaBuf(offer, id, .{ .source = plane.source, .serial = 2 }, -1);
        try testing.expectEqual(@as(usize, 0), requestCount(d, xdg_id, 3));
        try DmaPeer.flushMetadata(&f);
        try f.frame(s);
        try peer.?.node.importSyncFile(peer.?.handle, 4, -1);

        // Change the logical geometry while retaining the same physical buffer.
        try f.event(s.surface.id, &wl.Surface.interface, 2, &.{.{ .int = 2 }});
        try f.topConfigure(s, 8, 8);
        try f.topAck(s, 2);
        const write: window.DmaBufWrite = .{ .source = plane.source, .serial = 3 };
        try s.presentDmaBuf(offer, id, write, -1);
        try testing.expectEqual(@as(usize, 1), requestCount(d, xdg_id, 3));
        const offset = try requestOffset(d, xdg_id, 3);
        const bytes = d.conn.testSession().pending().bytes;
        try testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, bytes[offset + 16 ..][0..4], @import("builtin").cpu.arch.endian()));
        try testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, bytes[offset + 20 ..][0..4], @import("builtin").cpu.arch.endian()));
        try DmaPeer.flushMetadata(&f);
        try testing.expect(try peer.?.node.ready(peer.?.handle, 5, 0));
        try testing.expect(!try peer.?.node.ready(peer.?.handle, 6, 0));
        const token = (try s.dmabufReleaseInterest(id)) orelse return error.MissingInterest;
        try testing.expectEqual(@as(u64, 6), token.point);
        try testing.expect(!try s.dmabufObserveRelease(token));
        // The peer ceases wire communication but retains its kernel
        // reference. Real socket EOF poisons transport, not the timeline.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(f.fd, linux.SHUT.RDWR)));
        var ready = try d.interest();
        ready.poll.revents = linux.POLL.IN | linux.POLL.HUP;
        if (d.advance(ready)) |_| return error.ExpectedConnectionFailure else |_| {}
        try testing.expect(d.conn.failure() != null);
        try d.terminateDmaBuf();
        try testing.expect(!try s.dmabufObserveRelease(token));
        try testing.expectError(error.BufferBusy, s.dmabufRelease(id, try client.wait.nowNs()));
        try testing.expectError(error.BufferBusy, s.destroyDmaBuf(id));
        try testing.expectError(error.BuffersLive, s.retireDmaBuf());
        try testing.expectError(error.SurfacesLive, d.destroy());
        try testing.expectEqual(@as(u64, 4096), d.dmabufImportedBytes());
        // Only the independent simulated compositor signals its exact
        // release. The client must observe the real eventfd and point.
        try peer.?.node.importSyncFile(peer.?.handle, token.point, -1);
        var poll: [1]linux.pollfd = .{.{ .fd = token.fd, .events = linux.POLL.IN, .revents = 0 }};
        try testing.expect((try client.wait.until(&poll, (try client.wait.nowNs()) + std.time.ns_per_s)) == .ready);
        try testing.expect(poll[0].revents & linux.POLL.IN != 0);
        try testing.expect(try s.dmabufObserveRelease(token));
        const release = (try s.dmabufRelease(id, try client.wait.nowNs())) orelse return error.MissingRelease;
        defer if (release.fd >= 0) proof.close(release.fd);
        try testing.expectEqual(write, release.write);
        try s.destroyDmaBuf(id);
        try testing.expectError(error.StaleBuffer, s.dmabufObserveRelease(token));
        try s.retireDmaBuf();
        try testing.expectEqual(@as(u64, 0), d.dmabufImportedBytes());
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "CPU-only toplevel owns title and state requests without pointer authority" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(false);
    const s = try f.top();
    const trigger: window.ToplevelTrigger = .{ .surface = s.surface, .ticket = 1 };
    try testing.expectError(error.BackendUnavailable, s.requestMove(trigger));
    try testing.expectError(error.BackendUnavailable, s.requestResize(trigger, .bottom_right));
    try testing.expectEqual(@as(usize, 0), requestCount(f.display, s.toplevel.?.id, 5));
    try testing.expectEqual(@as(usize, 0), requestCount(f.display, s.toplevel.?.id, 6));
    try s.setTitle("CPU-only");
    try s.setMaximized(true);
    try s.setFullscreen(true);
    try s.minimize();
    try testing.expectEqual(@as(usize, 2), requestCount(f.display, s.toplevel.?.id, 2));
    try testing.expectEqual(@as(usize, 1), requestCount(f.display, s.toplevel.?.id, 9));
    try testing.expectEqual(@as(usize, 1), requestCount(f.display, s.toplevel.?.id, 11));
    try testing.expectEqual(@as(usize, 1), requestCount(f.display, s.toplevel.?.id, 13));
    try testing.expectEqual(window.ToplevelState{}, s.toplevel_state);
}
