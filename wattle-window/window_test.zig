//! Experimental native CPU role owner. No product policy, renderer,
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
        try testing.expectEqual(size, linux.write(f.fd, &bytes, size));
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
        const d = f.display;
        try testing.expect(!d.ready());
        try f.global(1, "wl_compositor", 6);
        try f.global(2, "wl_shm", 1);
        try f.global(3, "xdg_wm_base", 1);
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

test "oversize configure refuses before ack and poisons without new mapping" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const s = try f.top();
    try f.topConfigure(s, 128, 128);
    try testing.expectError(error.BufferBudget, f.topAck(s, 9));
    try testing.expectEqual(@as(usize, 0), requestCount(f.display, s.xdg_surface.?.id, 4));
    try testing.expectEqual(@as(usize, 0), f.display.mapped_bytes);
    try testing.expect(!f.display.ready());
    try testing.expectError(error.ConnectionFailed, s.draw(@as(u32, 1), paintSolid));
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
