//! Actual wire/SCM_RIGHTS consumer proof. The peer's behavior is controlled;
//! no physical desktop, compositor privilege or generated clipboard bytes.
const std = @import("std");
const linux = std.os.linux;
const t = std.testing;
const api = @import("window");
const Window = api.Window;
const Display = Window.Display;
const Surface = Window.Surface;
const wire = api.wire;
const wl = api.protocols.wl;
const proof = @import("socket-proof");
const platform = @import("wattle_platform");
const payloads = @import("clipboard_payloads.zig");
const clipboard = platform.clipboard;
const is_primary = @import("selection-options").primary;
const zwp = api.protocols.zwp;
const Clipboard = if (is_primary) clipboard.PrimaryOwner(api) else clipboard.Owner(api);
const Manager = if (is_primary) zwp.PrimarySelectionDeviceManagerV1 else wl.DataDeviceManager;
const Device = if (is_primary) zwp.PrimarySelectionDeviceV1 else wl.DataDevice;
const Offer = if (is_primary) zwp.PrimarySelectionOfferV1 else wl.DataOffer;
const Source = if (is_primary) zwp.PrimarySelectionSourceV1 else wl.DataSource;
const manager_version: u32 = if (is_primary) 1 else 3;
const unavailable = if (is_primary) error.PrimarySelectionUnavailable else error.ClipboardUnavailable;
const selection_event: u16 = if (is_primary) 1 else 5;
const selection_request: u16 = if (is_primary) 0 else 1;
const destroy_request: u16 = if (is_primary) 1 else 2;
const receive_request: u16 = if (is_primary) 0 else 1;
const send_event: u16 = if (is_primary) 0 else 1;
const cancel_event: u16 = if (is_primary) 1 else 2;
const endian = @import("builtin").cpu.arch.endian();
const is_c = @hasDecl(api.client.Connection, "WsiHandles");
const input_keymap = "xkb_keymap { xkb_keycodes { minimum=8; maximum=255; <AC01>=38; <AC02>=39; <TAB>=23; <LFSH>=50; <LCTL>=37; }; xkb_types { type \"ONE_LEVEL\" { modifiers=None; level_name[Level1]=\"Any\"; }; type \"TWO_LEVEL\" { modifiers=Shift; map[Shift]=Level2; level_name[Level1]=\"Base\"; level_name[Level2]=\"Shift\"; }; }; xkb_compatibility {}; xkb_symbols { key <AC01> { type=\"TWO_LEVEL\", [ a, A ] }; key <AC02> { type=\"ONE_LEVEL\", [ dead_acute ] }; key <TAB> { type=\"ONE_LEVEL\", [ Tab ] }; key <LFSH> { type=\"ONE_LEVEL\", [ Shift_L ] }; key <LCTL> { type=\"ONE_LEVEL\", [ Control_L ] }; modifier_map Shift { <LFSH> }; modifier_map Control { <LCTL> }; }; };\x00";

fn closeClipboard(clip: *Clipboard) void {
    switch (clip.close() catch |err| std.debug.panic("fixture clipboard retirement: {t}", .{err})) {
        .retired, .connection_failed => {},
    }
}

fn cancelRead(clip: *Clipboard, id: clipboard.ReadId) void {
    clip.cancel(id) catch |err| switch (err) {
        error.StaleRead => {},
        else => std.debug.panic("fixture read retirement: {t}", .{err}),
    };
}

const Peer = struct {
    domain: api.Domain = .init(1),
    display: *Display = undefined,
    fd: wire.Fd = -1,
    bytes: [8192]u8 = undefined,
    length: usize = 0,
    offset: usize = 0,
    registry: wire.ObjectId = .null,
    compositor: wire.ObjectId = .null,
    surface_ids: [2]wire.ObjectId = @splat(.null),
    manager: wire.ObjectId = .null,
    both: bool = false,
    sibling_manager: wire.ObjectId = .null,
    seat: wire.ObjectId = .null,
    keyboard: wire.ObjectId = .null,
    device: wire.ObjectId = .null,

    fn init(p: *Peer, enabled: bool, version: u32) !void {
        const pair = try proof.sockets();
        p.fd = pair[1];
        errdefer proof.close(p.fd);
        var fd = pair[0];
        defer if (fd >= 0) proof.close(fd);
        p.display = try Display.adopt(t.allocator, &p.domain, &fd, .{
            .surfaces = 2,
            .buffers_per_surface = 2,
            .max_side = 128,
            .max_buffer_bytes = 4096,
            .mapped_bytes = 4096,
            .seat_name = "seat0",
            .clipboard = (enabled and !is_primary) or p.both,
            .primary_selection = (enabled and is_primary) or p.both,
            .transport = .{ .incoming_bytes = 4096, .outgoing_bytes = 4096 },
        });
        errdefer p.display.destroy() catch |err| std.debug.panic("fixture display: {t}", .{err});
        try p.flushMetadata();
        const registry = try p.next();
        try t.expectEqual(wire.ObjectId.display, registry.header.object);
        try t.expectEqual(@as(u16, 1), registry.header.opcode);
        p.registry = @fromBackingInt(word(registry.payload));
        const first_sync = try p.next();
        try t.expectEqual(wire.ObjectId.display, first_sync.header.object);
        try t.expectEqual(@as(u16, 0), first_sync.header.opcode);
        try t.expectEqual(p.length, p.offset);
        try p.global(1, "wl_compositor", 6);
        try p.global(2, "wl_shm", 1);
        try p.global(3, "xdg_wm_base", 1);
        if (version != 0) try p.global(4, Manager.interface.name, if (is_primary) 1 else version);
        if (p.both) try p.global(7, if (is_primary) wl.DataDeviceManager.interface.name else zwp.PrimarySelectionDeviceManagerV1.interface.name, if (is_primary) 3 else 1);
        try p.fence(@fromBackingInt(word(first_sync.payload)));
        try p.flushMetadata();
        var shm: wire.ObjectId = .null;
        var second_sync: wire.ObjectId = .null;
        while (p.offset < p.length) {
            const r = try p.next();
            if (r.header.object == p.registry and r.header.opcode == 0) {
                const id: wire.ObjectId = @fromBackingInt(word(r.payload[r.payload.len - 4 ..]));
                switch (word(r.payload)) {
                    1 => p.compositor = id,
                    2 => shm = id,
                    4 => {
                        try t.expectEqual(manager_version, word(r.payload[r.payload.len - 8 ..]));
                        p.manager = id;
                    },
                    7 => p.sibling_manager = id,
                    else => {},
                }
            } else if (r.header.object == .display and r.header.opcode == 0) {
                second_sync = @fromBackingInt(word(r.payload));
            } else return error.UnexpectedDiscoveryRequest;
        }
        try t.expect(shm != .null and second_sync != .null);
        try t.expectEqual(enabled and version != 0 and (is_primary or version >= 3), p.manager != .null);
        try t.expectEqual(p.both, p.sibling_manager != .null);
        try p.event(shm, &wl.Shm.interface, 0, &.{.{ .uint = 1 }});
        try p.fence(second_sync);
        try t.expect(p.display.ready());
        try p.addSeat(5, "other");
        try p.addSeat(6, "seat0");
    }

    fn deinit(p: *Peer) void {
        for (p.display.surfaces) |slot| if (slot) |s| s.destroy() catch |err| std.debug.panic("fixture surface: {t}", .{err});
        p.display.destroy() catch |err| std.debug.panic("fixture display: {t}", .{err});
        p.domain.deinit() catch |err| std.debug.panic("fixture domain: {t}", .{err});
        proof.close(p.fd);
    }

    fn event(p: *Peer, object: wire.ObjectId, iface: *const wire.Interface, opcode: u16, args: []const wire.Arg) !void {
        var bytes: [wire.wire.max_message_size]u8 = undefined;
        const size = try wire.wire.encodedSize(iface.events[opcode].args, args);
        wire.wire.encode(bytes[0..size], object, opcode, args);
        try proof.sendFragment(p.fd, bytes[0..size], &.{});
        var ready = try p.display.interest();
        ready.poll.revents = linux.POLL.IN;
        p.display.advance(ready) catch |err| return p.display.conn.failure() orelse err;
    }

    fn eventFd(p: *Peer, object: wire.ObjectId, iface: *const wire.Interface, opcode: u16, args: []const wire.Arg, fd: wire.Fd) !void {
        var bytes: [wire.wire.max_message_size]u8 = undefined;
        const size = try wire.wire.encodedSize(iface.events[opcode].args, args);
        wire.wire.encode(bytes[0..size], object, opcode, args);
        try proof.sendFragment(p.fd, bytes[0..size], &.{fd});
        var ready = try p.display.interest();
        ready.poll.revents = linux.POLL.IN;
        p.display.advance(ready) catch |err| return p.display.conn.failure() orelse err;
    }

    fn keymap(p: *Peer) !void {
        const result = linux.memfd_create("clipboard-keymap", linux.MFD.CLOEXEC);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(result));
        const fd: wire.Fd = @intCast(result);
        defer proof.close(fd);
        try t.expectEqual(input_keymap.len, linux.write(fd, input_keymap.ptr, input_keymap.len));
        try p.eventFd(p.keyboard, &wl.Keyboard.interface, 0, &.{ .{ .uint = 1 }, .{ .fd = fd }, .{ .uint = input_keymap.len } }, fd);
    }

    fn key(p: *Peer, serial: u32, pressed: bool) !void {
        try p.event(p.keyboard, &wl.Keyboard.interface, 3, &.{ .{ .uint = serial }, .{ .uint = serial }, .{ .uint = 30 }, .{ .uint = @intFromBool(pressed) } });
    }

    fn deliveredTrigger(p: *Peer, surface: *Surface) !Window.DataTrigger {
        while (p.display.input.popFor(surface.surface)) |fact| {
            if (fact.dataTrigger()) |trigger| return trigger;
        }
        return error.MissingTrigger;
    }

    fn pointer(p: *Peer) !wire.ObjectId {
        try p.event(p.seat, &wl.Seat.interface, 0, &.{.{ .uint = 3 }});
        try p.flushMetadata();
        const get = try p.next();
        try t.expectEqual(p.seat, get.header.object);
        try t.expectEqual(@as(u16, 0), get.header.opcode);
        try t.expectEqual(p.length, p.offset);
        return @fromBackingInt(word(get.payload));
    }

    fn pointerEnter(p: *Peer, pointer_id: wire.ObjectId, surface: *Surface, serial: u32) !void {
        try p.event(pointer_id, &wl.Pointer.interface, 0, &.{
            .{ .uint = serial }, .{ .object = p.surface_ids[surface.index] }, .{ .fixed = .fromInt(3) }, .{ .fixed = .fromInt(5) },
        });
        try p.event(pointer_id, &wl.Pointer.interface, 5, &.{});
    }

    fn button(p: *Peer, pointer_id: wire.ObjectId, serial: u32, code: u32, pressed: bool) !void {
        try p.event(pointer_id, &wl.Pointer.interface, 3, &.{ .{ .uint = serial }, .{ .uint = serial }, .{ .uint = code }, .{ .uint = @intFromBool(pressed) } });
        try p.event(pointer_id, &wl.Pointer.interface, 5, &.{});
    }

    fn deliveredDrag(p: *Peer, surface: *Surface) !Window.DragTrigger {
        while (p.display.input.popFor(surface.surface)) |fact| {
            if (fact.dragTrigger()) |trigger| return trigger;
        }
        return error.MissingDragTrigger;
    }

    fn startedDrag(p: *Peer, origin: *Surface, serial: u32, representations: []const clipboard.Representation) !wire.ObjectId {
        try p.flushMetadata();
        const create = try p.next();
        try t.expectEqual(p.manager, create.header.object);
        try t.expectEqual(@as(u16, 0), create.header.opcode);
        const id: wire.ObjectId = @fromBackingInt(word(create.payload));
        for (representations) |representation| {
            const offer = try p.next();
            try t.expectEqual(id, offer.header.object);
            try t.expectEqual(@as(u16, 0), offer.header.opcode);
            try t.expectEqual(representation.mime.len + 1, word(offer.payload));
            try t.expectEqualSlices(u8, representation.mime, offer.payload[4..][0..representation.mime.len]);
        }
        const actions = try p.next();
        try t.expectEqual(id, actions.header.object);
        try t.expectEqual(@as(u16, 2), actions.header.opcode);
        try t.expectEqual(@as(u32, 1), word(actions.payload));
        const start = try p.next();
        try t.expectEqual(p.device, start.header.object);
        try t.expectEqual(@as(u16, 0), start.header.opcode);
        try t.expectEqual(@as(usize, 16), start.payload.len);
        try t.expectEqual(@backingInt(id), word(start.payload));
        try t.expectEqual(@backingInt(p.surface_ids[origin.index]), word(start.payload[4..]));
        try t.expectEqual(@as(u32, 0), word(start.payload[8..])); // No icon.
        try t.expectEqual(serial, word(start.payload[12..]));
        try t.expectEqual(p.length, p.offset);
        return id;
    }

    fn sourceDestroy(p: *Peer, source: wire.ObjectId) !void {
        try p.flushMetadata();
        const destroy = try p.next();
        try t.expectEqual(source, destroy.header.object);
        try t.expectEqual(@as(u16, 1), destroy.header.opcode);
        try t.expectEqual(p.length, p.offset);
    }

    fn published(p: *Peer, serial: u32, representations: []const clipboard.Representation) !wire.ObjectId {
        try p.flushMetadata();
        const create = try p.next();
        try t.expectEqual(p.manager, create.header.object);
        try t.expectEqual(@as(u16, 0), create.header.opcode);
        const id: wire.ObjectId = @fromBackingInt(word(create.payload));
        for (representations) |representation| {
            const offer = try p.next();
            try t.expectEqual(id, offer.header.object);
            try t.expectEqual(@as(u16, 0), offer.header.opcode);
            try t.expectEqual(representation.mime.len + 1, word(offer.payload));
            try t.expectEqualSlices(u8, representation.mime, offer.payload[4..][0..representation.mime.len]);
            try t.expectEqual(@as(u8, 0), offer.payload[4 + representation.mime.len]);
        }
        const selection = try p.next();
        try t.expectEqual(p.device, selection.header.object);
        try t.expectEqual(selection_request, selection.header.opcode);
        try t.expectEqual(@backingInt(id), word(selection.payload));
        try t.expectEqual(serial, word(selection.payload[4..]));
        try t.expectEqual(p.length, p.offset);
        return id;
    }

    fn sendRequest(p: *Peer, source: wire.ObjectId, mime: [:0]const u8) !wire.Fd {
        var pipe: [2]wire.Fd = undefined;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })));
        errdefer proof.close(pipe[0]);
        defer proof.close(pipe[1]);
        try p.eventFd(source, &Source.interface, send_event, &.{ .{ .string = mime }, .{ .fd = pipe[1] } }, pipe[1]);
        return pipe[0];
    }

    fn cancelSource(p: *Peer, source: wire.ObjectId) !void {
        try p.event(source, &Source.interface, cancel_event, &.{});
        try p.flushMetadata();
        const destroy = try p.next();
        try t.expectEqual(source, destroy.header.object);
        try t.expectEqual(@as(u16, 1), destroy.header.opcode);
        try t.expectEqual(p.length, p.offset);
    }

    fn global(p: *Peer, number: u32, name: [:0]const u8, version: u32) !void {
        try p.event(p.registry, &wl.Registry.interface, 0, &.{ .{ .uint = number }, .{ .string = name }, .{ .uint = version } });
    }

    fn remove(p: *Peer, number: u32) !void {
        try p.event(p.registry, &wl.Registry.interface, 1, &.{.{ .uint = number }});
    }

    fn fence(p: *Peer, cb: wire.ObjectId) !void {
        try p.event(cb, &wl.Callback.interface, 0, &.{.{ .uint = 9 }});
        try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(cb) }});
    }

    fn addSeat(p: *Peer, number: u32, name: [:0]const u8) !void {
        try p.global(number, "wl_seat", 8);
        try p.flushMetadata();
        const bind = try p.next();
        try t.expectEqual(p.registry, bind.header.object);
        try t.expectEqual(number, word(bind.payload));
        const id: wire.ObjectId = @fromBackingInt(word(bind.payload[bind.payload.len - 4 ..]));
        try t.expectEqual(p.length, p.offset);
        try p.event(id, &wl.Seat.interface, 0, &.{.{ .uint = 2 }});
        try p.event(id, &wl.Seat.interface, 1, &.{.{ .string = name }});
        try p.flushMetadata();
        if (std.mem.eql(u8, name, "seat0")) {
            const get = try p.next();
            try t.expectEqual(id, get.header.object);
            try t.expectEqual(@as(u16, 1), get.header.opcode);
            p.seat = id;
            p.keyboard = @fromBackingInt(word(get.payload));
        }
        try t.expectEqual(p.length, p.offset);
    }

    fn top(p: *Peer) !*Surface {
        const s = try Surface.create(p.display, .{ .width = 16, .height = 16 }, .{ .toplevel = .{ .title = "clipboard", .app_id = "fixture" } });
        try p.flushMetadata();
        var id: wire.ObjectId = .null;
        while (p.offset < p.length) {
            const r = try p.next();
            if (r.header.object == p.compositor and r.header.opcode == 0)
                id = @fromBackingInt(word(r.payload));
        }
        try t.expect(id != .null);
        p.surface_ids[s.index] = id;
        return s;
    }

    fn focus(p: *Peer, surface: *Surface, serial: u32) !void {
        try p.event(p.keyboard, &wl.Keyboard.interface, 1, &.{ .{ .uint = serial }, .{ .object = p.surface_ids[surface.index] }, .{ .array = &.{} } });
    }

    fn unfocus(p: *Peer, surface: *Surface, serial: u32) !void {
        try p.event(p.keyboard, &wl.Keyboard.interface, 2, &.{ .{ .uint = serial }, .{ .object = p.surface_ids[surface.index] } });
    }

    fn attach(p: *Peer, allocator: std.mem.Allocator, limits: clipboard.Limits) !*Clipboard {
        const clip = try Clipboard.open(allocator, p.display, limits);
        errdefer closeClipboard(clip);
        try p.flushMetadata();
        const get = try p.next();
        try t.expectEqual(p.manager, get.header.object);
        try t.expectEqual(@as(u16, 1), get.header.opcode);
        try t.expectEqual(@as(usize, 8), get.payload.len);
        p.device = @fromBackingInt(word(get.payload));
        try t.expectEqual(p.seat, @as(wire.ObjectId, @fromBackingInt(word(get.payload[4..]))));
        try t.expectEqual(p.length, p.offset);
        return clip;
    }

    fn introduce(p: *Peer, id: wire.ObjectId, names: []const [:0]const u8) !void {
        try p.event(p.device, &Device.interface, 0, &.{.{ .new_id = id }});
        for (names) |name| try p.event(id, &Offer.interface, 0, &.{.{ .string = name }});
    }

    fn select(p: *Peer, id: wire.ObjectId) !void {
        try p.event(p.device, &Device.interface, selection_event, &.{.{ .object = id }});
    }

    fn enterDrag(p: *Peer, surface: wire.ObjectId, id: wire.ObjectId, names: []const [:0]const u8, actions: u32) !void {
        try p.introduce(id, names);
        try p.event(id, &wl.DataOffer.interface, 1, &.{.{ .uint = actions }});
        try p.event(p.device, &wl.DataDevice.interface, 1, &.{
            .{ .uint = 91 }, .{ .object = surface }, .{ .fixed = .fromInt(3) }, .{ .fixed = .fromInt(5) }, .{ .object = id },
        });
        try p.flushMetadata();
        const reject = try p.next();
        try t.expectEqual(id, reject.header.object);
        try t.expectEqual(@as(u16, 0), reject.header.opcode);
        try t.expectEqual(@as(u32, 91), word(reject.payload));
        try t.expectEqual(@as(u32, 0), word(reject.payload[4..]));
        try t.expectEqual(p.length, p.offset);
    }

    fn dragChoice(p: *Peer, id: wire.ObjectId, mime: ?[]const u8) !void {
        try p.flushMetadata();
        const accept = try p.next();
        try t.expectEqual(id, accept.header.object);
        try t.expectEqual(@as(u16, 0), accept.header.opcode);
        try t.expectEqual(@as(u32, 91), word(accept.payload));
        if (mime) |name| {
            try t.expectEqual(name.len + 1, word(accept.payload[4..]));
            try t.expectEqualSlices(u8, name, accept.payload[8..][0..name.len]);
        } else try t.expectEqual(@as(u32, 0), word(accept.payload[4..]));
        const actions = try p.next();
        try t.expectEqual(id, actions.header.object);
        try t.expectEqual(@as(u16, 4), actions.header.opcode);
        const mask: u32 = if (mime != null) 1 else 0;
        try t.expectEqual(mask, word(actions.payload));
        try t.expectEqual(mask, word(actions.payload[4..]));
        try t.expectEqual(p.length, p.offset);
    }

    fn dragAction(p: *Peer, id: wire.ObjectId, action: u32) !void {
        try p.event(id, &wl.DataOffer.interface, 2, &.{.{ .uint = action }});
    }

    fn dropEvent(p: *Peer) !void {
        try p.event(p.device, &wl.DataDevice.interface, 4, &.{});
        try p.event(p.device, &wl.DataDevice.interface, 2, &.{});
    }

    fn dragDestroy(p: *Peer, id: wire.ObjectId, finished: bool) !void {
        try p.flushMetadata();
        if (finished) {
            const finish = try p.next();
            try t.expectEqual(id, finish.header.object);
            try t.expectEqual(@as(u16, 3), finish.header.opcode);
        }
        const destroy = try p.next();
        try t.expectEqual(id, destroy.header.object);
        try t.expectEqual(@as(u16, 2), destroy.header.opcode);
        try t.expectEqual(p.length, p.offset);
    }

    fn pending(p: *Peer) struct { bytes: usize, fds: usize } {
        if (comptime is_c) {
            const counts = p.display.conn.testPendingCounts();
            return .{ .bytes = counts.bytes, .fds = counts.fds };
        } else {
            const queued = p.display.conn.testSession().pending();
            return .{ .bytes = queued.bytes.len, .fds = queued.fds.len };
        }
    }

    fn flush(p: *Peer, fds: []wire.Fd, used: *usize) !void {
        // Both transports use actual wire bytes and SCM_RIGHTS from the
        // peer socket. C's conservative accepted-request counters are
        // not a raw queue view; never treat local handle IDs as wire IDs.
        const expected = p.pending();
        const before = used.*;
        p.length = 0;
        p.offset = 0;
        for (0..16) |_| {
            const progress = try p.display.flushSome();
            while (true) {
                if (p.length == p.bytes.len) return error.FixtureCapacity;
                const n = try proof.receiveFragment(p.fd, p.bytes[p.length..], fds, used);
                if (n == 0) break;
                p.length += n;
            }
            if (progress == .idle) {
                try t.expectEqual(expected.bytes, p.length);
                try t.expectEqual(expected.fds, used.* - before);
                return;
            }
        }
        return error.FixtureFlush;
    }

    // C retains a released parent until its additional ordered sync.
    // Decode the actual request, never inspect the opaque proxy table.
    fn retirementFence(p: *Peer) !?wire.ObjectId {
        if (comptime !is_c) return null;
        const r = try p.next();
        try t.expectEqual(wire.ObjectId.display, r.header.object);
        try t.expectEqual(@as(u16, 0), r.header.opcode);
        return @fromBackingInt(word(r.payload));
    }

    fn finishRetirement(p: *Peer, device: wire.ObjectId) !void {
        const fence_id = try p.retirementFence();
        try t.expectEqual(p.length, p.offset);
        if (fence_id) |cb| {
            try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(device) }});
            try p.fence(cb);
        }
    }

    fn flushMetadata(p: *Peer) !void {
        var used: usize = 0;
        try p.flush(&.{}, &used);
        try t.expectEqual(@as(usize, 0), used);
    }

    const Request = struct { header: wire.wire.Header, payload: []const u8 };

    fn next(p: *Peer) !Request {
        if (p.length - p.offset < 8) return error.MissingRequest;
        const h = wire.wire.Header.decode(p.bytes[p.offset..][0..8]);
        if (h.size < 8 or h.size > p.length - p.offset) return error.InvalidRequest;
        const payload = p.bytes[p.offset + 8 .. p.offset + h.size];
        p.offset += h.size;
        return .{ .header = h, .payload = payload };
    }

    fn receiveFd(p: *Peer, offer: wire.ObjectId, mime: []const u8) !wire.Fd {
        var fds: [1]wire.Fd = undefined;
        var count: usize = 0;
        errdefer for (fds[0..count]) |fd| proof.close(fd);
        try p.flush(&fds, &count);
        try t.expectEqual(@as(usize, 1), count);
        const r = try p.next();
        try t.expectEqual(offer, r.header.object);
        try t.expectEqual(receive_request, r.header.opcode);
        const length = word(r.payload);
        try t.expectEqual(mime.len + 1, length);
        try t.expectEqualSlices(u8, mime, r.payload[4..][0..mime.len]);
        try t.expectEqual(@as(u8, 0), r.payload[4 + mime.len]);
        try t.expectEqual(p.length, p.offset);
        const fd = fds[0];
        const flags: linux.O = @bitCast(@as(u32, @truncate(linux.fcntl(fd, linux.F.GETFL, 0))));
        try t.expect(!flags.NONBLOCK and flags.ACCMODE == .WRONLY);
        return fd;
    }
};

fn word(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], endian);
}

const first: wire.ObjectId = @fromBackingInt(wire.ObjectId.server_start);
const second: wire.ObjectId = @fromBackingInt(wire.ObjectId.server_start + 1);
const third: wire.ObjectId = @fromBackingInt(wire.ObjectId.server_start + 2);

fn bounds(max: usize) platform.transfer.Limits {
    return .{ .deadline_ns = 1000, .idle_ns = 100, .max_bytes = max };
}

test "one selected seat, real offer replacement and independent pipe occurrence" {
    const fd_before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 4);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .readers = 2, .committed_bytes = 12 });
        defer closeClipboard(clip);
        try t.expectError(error.DataDeviceBorrowed, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 12 }));
        try t.expectError(error.DataDeviceBorrowed, p.display.destroy());
        const a = try p.top();
        const b = try p.top();
        try p.introduce(first, &.{ "text/plain;charset=utf-8", "application/octet-stream", "text/plain;charset=utf-8" });
        try p.select(first);
        try t.expectError(error.NotFocused, clip.selection());
        try p.focus(a, 10);
        const offer = (try clip.selection()).?;
        var inventory: clipboard.Inventory = .{};
        try clip.inventory(offer, &inventory);
        try t.expectEqual(@as(u16, 2), inventory.count);
        try t.expectEqualStrings("application/octet-stream", inventory.name(1).?);
        try t.expectEqual(@as(usize, 0), p.pending().bytes);
        try t.expectError(error.MimeUnavailable, clip.receive(offer, "text/html", 0, bounds(6)));
        try t.expectError(error.ReadBudget, clip.receive(offer, "application/octet-stream", 0, bounds(13)));
        const read = try clip.receive(offer, "application/octet-stream", 0, bounds(6));
        defer cancelRead(clip, read);
        try t.expectEqual(@as(usize, 6), clip.committedBytes());
        try t.expectError(error.ReadsLive, clip.close());
        const read_fd = (try clip.interest(read)).poll.fd;
        var writer = try p.receiveFd(first, "application/octet-stream");
        defer if (writer >= 0) proof.close(writer);

        // New selection destroys old protocol offer, not its admitted pipe.
        try p.introduce(second, &.{"text/plain"});
        try p.select(second);
        try p.flushMetadata();
        const destroy = try p.next();
        try t.expectEqual(first, destroy.header.object);
        try t.expectEqual(destroy_request, destroy.header.opcode);
        try t.expectEqual(p.length, p.offset);
        try t.expectError(error.StaleOffer, clip.inventory(offer, &inventory));
        const next = (try clip.selection()).?;
        try t.expect(next.offer != offer.offer);
        const read2 = try clip.receive(next, "text/plain", 0, bounds(6));
        defer cancelRead(clip, read2);
        try t.expectError(error.ReadLimit, clip.receive(next, "text/plain", 0, bounds(0)));
        var writer2 = try p.receiveFd(second, "text/plain");
        defer if (writer2 >= 0) proof.close(writer2);

        // Keyboard focus moves within the same client. No selection event.
        try p.unfocus(a, 11);
        try t.expectError(error.NotFocused, clip.selection());
        try p.focus(b, 12);
        try t.expectError(error.StaleOffer, clip.inventory(next, &inventory));
        const moved = (try clip.selection()).?;
        try t.expectEqual(next.offer, moved.offer);
        try t.expect(moved.focus != next.focus and moved.surface != next.surface);
        // Same surface leave/reenter also invalidates previous authority.
        try p.unfocus(b, 13);
        try p.focus(b, 14);
        try t.expectError(error.StaleOffer, clip.inventory(moved, &inventory));

        if (comptime !is_primary) {
            // An unaccepted drag is not a selection and sends no receive.
            try p.introduce(third, &.{"text/uri-list"});
            try p.event(p.device, &wl.DataDevice.interface, 1, &.{ .{ .uint = 15 }, .{ .object = p.surface_ids[b.index] }, .{ .fixed = .fromInt(1) }, .{ .fixed = .fromInt(2) }, .{ .object = third } });
            try p.flushMetadata();
            const reject = try p.next();
            try t.expectEqual(third, reject.header.object);
            try t.expectEqual(@as(u16, 0), reject.header.opcode);
            try t.expectEqual(@as(u32, 15), word(reject.payload));
            try t.expectEqual(@as(u32, 0), word(reject.payload[4..]));
            try p.event(p.device, &wl.DataDevice.interface, 2, &.{});
            try p.flushMetadata();
            const drag_destroy = try p.next();
            try t.expectEqual(third, drag_destroy.header.object);
            try t.expectEqual(@as(u16, 2), drag_destroy.header.opcode);
            try t.expectEqual(next.offer, (try clip.selection()).?.offer);
        }

        // Server object number reuse must not resurrect an older identity.
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        try p.flushMetadata();
        const again = (try clip.selection()).?;
        try t.expect(again.offer != offer.offer and again.offer != next.offer);
        try t.expectError(error.StaleOffer, clip.receive(offer, "application/octet-stream", 0, bounds(1)));

        const payload = "a\x00\xffb";
        try t.expectEqual(@as(usize, payload.len), linux.write(writer, payload, payload.len));
        proof.close(writer);
        writer = -1;
        var bytes: [8]u8 = undefined;
        try t.expectEqual(platform.transfer.Progress{ .bytes = payload.len }, try clip.step(read, 1, true, &bytes));
        try t.expectEqualSlices(u8, payload, bytes[0..payload.len]);
        try t.expectEqual(platform.transfer.Progress.complete, try clip.step(read, 2, true, &bytes));
        try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(read_fd, linux.F.GETFD, 0)));
        try t.expectEqual(@as(usize, 6), clip.committedBytes());
        try clip.cancel(read2);
        proof.close(writer2);
        writer2 = -1;
        try t.expectEqual(@as(usize, 0), clip.committedBytes());

        const fresh = try clip.receive(again, "text/plain", 3, bounds(4));
        defer cancelRead(clip, fresh);
        try t.expectEqual(read.slot, fresh.slot);
        try t.expect(fresh.serial != read.serial);
        try t.expectError(error.StaleRead, clip.cancel(read));
        try t.expectError(error.StaleRead, clip.interest(read));
        try t.expectError(error.StaleRead, clip.step(read, 4, true, &bytes));
        const fresh_writer = try p.receiveFd(first, "text/plain");
        defer proof.close(fresh_writer);
        try t.expectEqual(@as(usize, 4), linux.write(fresh_writer, "new!", 4));
        try t.expectEqual(platform.transfer.Progress{ .bytes = 4 }, try clip.step(fresh, 4, true, &bytes));
        try t.expectEqualStrings("new!", bytes[0..4]);
        try clip.cancel(fresh);
        try p.select(.null);
        try t.expect((try clip.selection()) == null);
        try p.flushMetadata();
        try t.expect(p.display.conn.failure() == null);
    }
    try t.expectEqual(fd_before, try proof.fdCount());
}

test "clipboard discovery is opt-in and selected manager retirement invalidates the lease" {
    const fd_before = try proof.fdCount();
    {
        for (if (is_primary) [_]u32{ 0, 4 } else [_]u32{ 0, 2, 4 }) |version| {
            var p: Peer = .{};
            try p.init(version != 4, version);
            defer p.deinit();
            try t.expectError(unavailable, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 1 }));
        }
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8 });
        var closed = false;
        defer if (!closed) {
            closeClipboard(clip);
        };
        const s = try p.top();
        try p.focus(s, 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const offer = (try clip.selection()).?;
        try p.remove(4);
        try t.expectError(error.StaleDataDevice, clip.receive(offer, "text/plain", 0, bounds(1)));
        try t.expectError(error.DataDeviceBorrowed, p.display.destroy());
        try t.expectEqual(clipboard.Retirement.retired, try clip.close());
        closed = true;
        try p.flushMetadata();
        const destroy = try p.next();
        try t.expectEqual(first, destroy.header.object);
        try t.expectEqual(destroy_request, destroy.header.opcode);
        const release = try p.next();
        try t.expectEqual(p.device, release.header.object);
        try t.expectEqual(destroy_request, release.header.opcode);
        try p.finishRetirement(p.device);
        try p.global(7, Manager.interface.name, manager_version);
        try p.flushMetadata();
        try t.expectEqual(@as(usize, 0), p.length);
        try t.expectError(unavailable, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 1 }));
    }
    try t.expectEqual(fd_before, try proof.fdCount());
}

test "bounded metadata is lazy, complete, and retired under pressure" {
    const fd_before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        const clip = try p.attach(account.allocator(), .{ .readers = 2, .committed_bytes = 12 });
        var closed = false;
        defer if (!closed) {
            closeClipboard(clip);
        };
        const idle = clip.metadataBytes();
        try t.expectEqual(@as(usize, 1), account.allocations);
        try t.expectEqual(idle, account.allocated_bytes);
        const s = try p.top();
        try p.focus(s, 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const initial = (try clip.selection()).?;
        const live = clip.metadataBytes();
        try t.expectEqual(@as(usize, 2), account.allocations);
        try t.expectEqual(live, account.allocated_bytes - account.freed_bytes);
        var snapshot: clipboard.Inventory = .{};
        try clip.inventory(initial, &snapshot);

        if (comptime is_c) {
            // C exposes only NUL-terminated strings, not original
            // encoded lengths. Empty names are invalid on both paths;
            // malformed embedded-NUL wire rejection is Zig transport only.
            try p.introduce(second, &.{""});
        } else {
            try p.introduce(second, &.{});
            var malformed: [16]u8 = undefined;
            (wire.wire.Header{ .object = second, .opcode = 0, .size = 16 }).encode(malformed[0..8]);
            std.mem.writeInt(u32, malformed[8..12], 4, endian);
            @memcpy(malformed[12..16], &[_]u8{ 'a', 0, 'b', 0 });
            try proof.sendFragment(p.fd, &malformed, &.{});
            var malformed_ready = try p.display.interest();
            malformed_ready.poll.revents = linux.POLL.IN;
            try p.display.advance(malformed_ready);
        }
        try p.select(second);
        try t.expectError(error.MimeLimit, clip.selection());
        try t.expectError(error.MimeLimit, clip.receive(initial, "text/plain", 0, bounds(1)));
        try p.flushMetadata();
        try t.expectEqual(live, clip.metadataBytes());
        try t.expectEqualStrings("text/plain", snapshot.name(0).?);

        // Two individually admissible strings exceed the total metadata
        // capacity. No partial list may be published.
        var large: [3000:0]u8 = @splat('a');
        var large2: [2000:0]u8 = @splat('b');
        try p.introduce(first, &.{ &large, &large2 });
        try p.select(first);
        try t.expectError(error.MimeLimit, clip.selection());
        try p.flushMetadata();

        try p.introduce(second, &.{"application/octet-stream"});
        try p.select(second);
        try p.flushMetadata();
        const offer = (try clip.selection()).?;
        try clip.inventory(offer, &snapshot);
        try t.expectEqual(@as(u16, 1), snapshot.count);
        try t.expectEqualStrings("application/octet-stream", snapshot.name(0).?);

        // Fill the exact transport queue: receive must not retain either
        // pipe end or a byte-cap commitment on atomic queue refusal.
        const fd_count = try proof.fdCount();
        const alloc_count = account.allocations;
        for (0..170) |_| try s.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
        try p.display.barrier();
        try t.expectEqual(@as(usize, 4092), p.pending().bytes);
        try t.expectError(error.CapacityExceeded, clip.receive(offer, "application/octet-stream", 0, bounds(6)));
        try t.expectEqual(@as(usize, 0), clip.committedBytes());
        try t.expectEqual(fd_count, try proof.fdCount());
        try t.expectEqual(alloc_count, account.allocations);
        try t.expectEqual(@as(usize, 4092), p.pending().bytes);
        try t.expectEqual(@as(usize, 0), p.pending().fds);
        try p.flushMetadata();
        while (p.offset < p.length) {
            const request = try p.next();
            if (request.header.object == .display and request.header.opcode == 0)
                try p.fence(@fromBackingInt(word(request.payload)));
        }
        const read = try clip.receive(offer, "application/octet-stream", 0, bounds(6));
        defer if (!closed) cancelRead(clip, read);
        var writer = try p.receiveFd(second, "application/octet-stream");
        defer if (writer >= 0) proof.close(writer);
        try t.expectEqual(alloc_count, account.allocations);
        try t.expectEqual(platform.transfer.Progress.idle, try clip.step(read, 1, false, &.{}));
        try t.expectError(error.Timeout, clip.step(read, 100, false, &.{}));
        try t.expectEqual(@as(usize, 0), clip.committedBytes());
        try t.expectError(error.StaleRead, clip.cancel(read));
        proof.close(writer);
        writer = -1;

        try p.select(.null);
        try p.flushMetadata();
        try t.expectEqual(idle, clip.metadataBytes());
        try t.expectEqual(idle, account.allocated_bytes - account.freed_bytes);
        std.debug.print("Clipboard owner metadata: idle {d} B, selected {d} B, offer {d} B; read admission zero owner allocations\n", .{ idle, live, live - idle });
        try t.expectEqual(clipboard.Retirement.retired, try clip.close());
        closed = true;
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
        try t.expectEqual(account.allocations, account.deallocations);
    }
    try t.expectEqual(fd_before, try proof.fdCount());
}

test "selected seat replacement does not retarget the attached owner" {
    const fd_before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8 });
        var closed = false;
        defer if (!closed) {
            closeClipboard(clip);
        };
        const s = try p.top();
        try p.focus(s, 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const offer = (try clip.selection()).?;
        const old_device = p.device;
        const read = try clip.receive(offer, "text/plain", 0, bounds(8));
        defer if (!closed) cancelRead(clip, read);
        var writer = try p.receiveFd(first, "text/plain");
        defer if (writer >= 0) proof.close(writer);
        try p.remove(6);
        try p.flushMetadata();
        try t.expectError(error.StaleDataDevice, clip.selection());
        try p.addSeat(8, "seat0");
        try p.focus(s, 2);
        try t.expectError(error.StaleDataDevice, clip.selection());
        try t.expectError(error.DataDeviceBorrowed, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 8 }));

        // The already delivered pipe is independent of the removed seat.
        try t.expectEqual(@as(usize, 3), linux.write(writer, "old", 3));
        proof.close(writer);
        writer = -1;
        var bytes: [8]u8 = undefined;
        try t.expectEqual(platform.transfer.Progress{ .bytes = 3 }, try clip.step(read, 1, true, &bytes));
        try t.expectEqualStrings("old", bytes[0..3]);
        try t.expectEqual(platform.transfer.Progress.complete, try clip.step(read, 2, true, &bytes));
        try t.expectEqual(clipboard.Retirement.retired, try clip.close());
        closed = true;
        try p.flushMetadata();
        const destroy = try p.next();
        try t.expectEqual(first, destroy.header.object);
        try t.expectEqual(destroy_request, destroy.header.opcode);
        const release = try p.next();
        try t.expectEqual(old_device, release.header.object);
        try t.expectEqual(destroy_request, release.header.opcode);
        try p.finishRetirement(old_device);
        // Explicitly attach a new owner to the new seat occurrence.
        const replacement = try p.attach(t.allocator, .{ .committed_bytes = 8 });
        defer closeClipboard(replacement);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const fresh = (try replacement.selection()).?;
        try t.expect(fresh.device != offer.device);
        try t.expectError(error.StaleOffer, replacement.receive(offer, "text/plain", 0, bounds(1)));
        try t.expectError(error.StaleRead, replacement.cancel(read));
    }
    try t.expectEqual(fd_before, try proof.fdCount());
}

test "constructor and asynchronous metadata allocation refusal retain exact authority" {
    const fd_before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        try t.expectError(error.OutOfMemory, Clipboard.open(failing.allocator(), p.display, .{ .committed_bytes = 8 }));
        try t.expectEqual(@as(usize, 0), p.pending().bytes);
        // Successful retry proves the failed constructor did not claim
        // the seat. Fail the first asynchronous offer allocation.
        var account = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
        const clip = try p.attach(account.allocator(), .{ .committed_bytes = 8 });
        var closed = false;
        defer if (!closed) {
            closeClipboard(clip);
        };
        try t.expectError(error.OutOfMemory, p.introduce(first, &.{}));
        try t.expect(p.display.conn.failure() != null);
        try t.expectError(error.ConnectionFailed, clip.selection());
        try t.expectError(error.DataDeviceBorrowed, p.display.destroy());
        try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
        closed = true;
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
    }
    try t.expectEqual(fd_before, try proof.fdCount());
}

test "connection loss cannot complete a queued receive as an empty clipboard" {
    const fd_before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8 });
        var closed = false;
        defer if (!closed) {
            closeClipboard(clip);
        };
        const s = try p.top();
        try p.focus(s, 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const offer = (try clip.selection()).?;
        const read = try clip.receive(offer, "text/plain", 0, bounds(8));
        defer if (!closed) cancelRead(clip, read);
        try t.expectEqual(@as(usize, 1), p.pending().fds);
        const fd = (try clip.interest(read)).poll.fd;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(p.fd, linux.SHUT.RDWR)));
        var interest = try p.display.interest();
        interest.poll.revents = linux.POLL.IN | linux.POLL.HUP;
        if (p.display.advance(interest)) |_| return error.ExpectedConnectionFailure else |_| {}
        try t.expect(p.display.conn.failure() != null);
        try t.expectError(error.ConnectionFailed, clip.step(read, 1, true, &.{}));
        try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
        try t.expectEqual(@as(usize, 0), clip.committedBytes());
        try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
        closed = true;
    }
    try t.expectEqual(fd_before, try proof.fdCount());
}

test "different displays cannot exchange offer or read occurrences" {
    const before = try proof.fdCount();
    {
        var a: Peer = .{};
        try a.init(true, 3);
        defer a.deinit();
        var b: Peer = .{};
        try b.init(true, 3);
        defer b.deinit();
        const one = try a.attach(t.allocator, .{ .committed_bytes = 4 });
        defer closeClipboard(one);
        const two = try b.attach(t.allocator, .{ .committed_bytes = 4 });
        defer closeClipboard(two);
        try a.focus(try a.top(), 1);
        try b.focus(try b.top(), 1);
        try a.introduce(first, &.{"text/plain"});
        try a.select(first);
        try b.introduce(first, &.{"text/plain"});
        try b.select(first);
        const a_offer = (try one.selection()).?;
        const b_offer = (try two.selection()).?;
        try t.expect(a_offer.device != b_offer.device);
        try t.expectError(error.StaleOffer, one.receive(b_offer, "text/plain", 0, bounds(4)));
        try t.expectError(error.StaleOffer, two.receive(a_offer, "text/plain", 0, bounds(4)));
        const ar = try one.receive(a_offer, "text/plain", 0, bounds(4));
        defer cancelRead(one, ar);
        const br = try two.receive(b_offer, "text/plain", 0, bounds(4));
        defer cancelRead(two, br);
        try t.expectEqual(ar.slot, br.slot);
        try t.expectEqual(ar.serial, br.serial);
        try t.expectError(error.StaleRead, one.cancel(br));
        try t.expectError(error.StaleRead, two.cancel(ar));
        try t.expectEqual(@as(usize, 4), one.committedBytes());
        try t.expectEqual(@as(usize, 4), two.committedBytes());
        const af = try a.receiveFd(first, "text/plain");
        defer proof.close(af);
        const bf = try b.receiveFd(first, "text/plain");
        defer proof.close(bf);
        try one.cancel(ar);
        try two.cancel(br);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "partial clipboard wire retirement poisons before freeing callback state" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        const clip = try p.attach(account.allocator(), .{ .committed_bytes = 4 });
        var closed = false;
        defer if (!closed) {
            closeClipboard(clip);
        };
        const s = try p.top();
        try p.focus(s, 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        // 4056 bytes of damage plus two 16-byte offset requests:
        // one offer destructor fits, the subsequent device.release does not.
        for (0..169) |_| try s.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
        try s.surface.offset(p.display.conn.requests(), 0, 0);
        try s.surface.offset(p.display.conn.requests(), 0, 0);
        try t.expectEqual(@as(usize, 4088), p.pending().bytes);
        try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
        closed = true;
        try t.expect(p.display.conn.failure() != null);
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
        try t.expectEqual(@as(usize, 4096), p.pending().bytes);
        if (comptime !is_c) {
            const queued = p.display.conn.testSession().pending().bytes;
            const final = wire.wire.Header.decode(queued[4088..4096]);
            try t.expectEqual(first, final.object);
            try t.expectEqual(destroy_request, final.opcode);
        }
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "late server offers on a released device get exact independent destructors" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 4 });
        const old = p.device;
        try t.expectEqual(clipboard.Retirement.retired, try clip.close());
        try p.flushMetadata();
        const release = try p.next();
        try t.expectEqual(old, release.header.object);
        try t.expectEqual(destroy_request, release.header.opcode);
        const retirement_fence = try p.retirementFence();
        // Already in-flight events may arrive after the client queues
        // release. The owner allocation is gone; independently created
        // server offers still need a real destructor.
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        if (comptime is_c) {
            try t.expectEqual(@as(usize, 0), p.pending().bytes);
            try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(old) }});
            try p.fence(retirement_fence.?);
        }
        try p.flushMetadata();
        const destroy = try p.next();
        try t.expectEqual(first, destroy.header.object);
        try t.expectEqual(destroy_request, destroy.header.opcode);
        try t.expectEqual(p.length, p.offset);
        if (comptime !is_c)
            try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(old) }});
        const replacement = try p.attach(t.allocator, .{ .committed_bytes = 4 });
        defer closeClipboard(replacement);
        try p.focus(try p.top(), 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const offer = (try replacement.selection()).?;
        var inventory: clipboard.Inventory = .{};
        try replacement.inventory(offer, &inventory);
        try t.expectEqualStrings("text/plain", inventory.name(0).?);
        try t.expectEqual(@as(usize, 0), p.pending().bytes);
        try t.expect(p.display.conn.failure() == null);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "late independent offer destructor refusal is terminal and locally clean" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 4 });
        try t.expectEqual(clipboard.Retirement.retired, try clip.close());
        try p.flushMetadata();
        const release = try p.next();
        try t.expectEqual(p.device, release.header.object);
        try t.expectEqual(destroy_request, release.header.opcode);
        const fence_id = try p.retirementFence();
        const s = try p.top();
        for (0..170) |_| try s.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
        try p.display.barrier();
        try t.expectEqual(@as(usize, 4092), p.pending().bytes);
        if (comptime is_c) {
            try p.introduce(first, &.{});
            try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(p.device) }});
            try t.expectError(error.CapacityExceeded, p.fence(fence_id.?));
        } else try t.expectError(error.CapacityExceeded, p.introduce(first, &.{}));
        try t.expect(p.display.conn.failure() != null);
        try t.expectEqual(@as(usize, 4092), p.pending().bytes);
    }
    try t.expectEqual(before, try proof.fdCount());
}

const publication_limits: clipboard.PublicationLimits = .{
    .writers = 3,
    .sources = 2,
    .retained_bytes = 32 * 1024 * 1024,
    .total_ns = 30 * std.time.ns_per_s,
    .idle_ns = 5 * std.time.ns_per_s,
};
const one_representation = [_]clipboard.Representation{.{ .mime = "text/plain", .blob = 0 }};

fn cancelSend(clip: *Clipboard, id: clipboard.SendId) void {
    clip.cancelSend(id) catch |err| switch (err) {
        error.StaleSend => {},
        else => std.debug.panic("fixture send retirement: {t}", .{err}),
    };
}

fn verifyEof(fd: wire.Fd) !void {
    var scratch: [1]u8 = undefined;
    try t.expectEqual(@as(usize, 0), linux.read(fd, &scratch, scratch.len));
}

// Independent kernel reader verifies original bytes, not a Platform
// receiver that could share the sender's assumptions.
fn drainSend(clip: *Clipboard, id: clipboard.SendId, fd: wire.Fd, expected: []const u8) !void {
    var scratch: [65536]u8 = undefined;
    var received: usize = 0;
    var complete = false;
    for (0..16384) |_| {
        if (!complete) complete = (try clip.stepSend(id, try api.wait.nowNs(), true)) == .complete;
        const n = linux.read(fd, &scratch, scratch.len);
        switch (linux.errno(n)) {
            .AGAIN => {},
            .SUCCESS => {
                if (n == 0) {
                    try t.expect(complete);
                    try t.expectEqual(expected.len, received);
                    return;
                }
                try t.expect(n <= expected.len - received);
                try t.expectEqualSlices(u8, expected[received..][0..n], scratch[0..n]);
                received += n;
            },
            else => return error.ReadFailed,
        }
    }
    return error.IncompleteFixture;
}

test "publication captures exact opaque multi-MIME bytes and retains cancelled sources for concurrent sends" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        const clip = try p.attach(account.allocator(), .{ .committed_bytes = 32, .publication = publication_limits });
        var closed = false;
        defer if (!closed) closeClipboard(clip);
        const idle = clip.metadataBytes();
        try t.expectEqual(idle, account.allocated_bytes - account.freed_bytes);
        const s = try p.top();
        try p.keymap();
        try p.focus(s, 1);
        try p.key(2, true);
        const trigger = try p.deliveredTrigger(s);

        var text = [_]u8{ 'W', 'a', 't', 't', 'l', 'e' };
        const large = try t.allocator.alloc(u8, payloads.large_size);
        defer t.allocator.free(large);
        payloads.fillLarge(large);
        const blobs = payloads.bundle(&text, large);
        const reps = payloads.representations;
        var bytes: usize = 0;
        for (blobs) |blob| bytes += blob.len;
        const allocs = account.allocations;
        try clip.publish(trigger, &blobs, &reps);
        try t.expectEqual(allocs + 3, account.allocations);
        try t.expectEqual(bytes, clip.retainedBytes());
        try t.expectEqual(clip.metadataBytes() + bytes, account.allocated_bytes - account.freed_bytes);
        const source = try p.published(2, &reps);
        // The exact snapshot survives caller mutation.
        @memset(&text, 'x');
        try t.expectError(error.StaleDataTrigger, clip.publish(trigger, &.{"again"}, &one_representation));
        const source_allocs = account.allocations;
        for (reps) |representation| {
            if (representation.blob == 7) continue;
            const fd = try p.sendRequest(source, representation.mime);
            defer proof.close(fd);
            const interest = (try clip.sendInterest(0)).?;
            defer cancelSend(clip, interest.id);
            try drainSend(clip, interest.id, fd, if (representation.blob == 0) "Wattle" else blobs[representation.blob]);
            try t.expect((try clip.sendInterest(0)) == null);
        }
        try t.expectEqual(source_allocs, account.allocations);
        const unknown = try p.sendRequest(source, "application/x-unadvertised");
        defer proof.close(unknown);
        try verifyEof(unknown);
        try t.expectEqual(@as(u64, 1), clip.refusedSends());
        const invalid = try proof.marker(7);
        defer proof.close(invalid);
        const fd_count = try proof.fdCount();
        try p.eventFd(source, &Source.interface, send_event, &.{ .{ .string = "text/html" }, .{ .fd = invalid } }, invalid);
        try t.expectEqual(fd_count, try proof.fdCount());
        try t.expectEqual(@as(u64, 2), clip.refusedSends());

        const a = try p.sendRequest(source, "application/octet-stream");
        defer proof.close(a);
        const ai = (try clip.sendInterest(0)).?;
        defer if (!closed) cancelSend(clip, ai.id);
        const b = try p.sendRequest(source, "application/octet-stream");
        defer proof.close(b);
        const bi = (try clip.sendInterest(1)).?;
        defer if (!closed) cancelSend(clip, bi.id);
        const c = try p.sendRequest(source, "image/png");
        defer proof.close(c);
        const ci = (try clip.sendInterest(2)).?;
        defer if (!closed) cancelSend(clip, ci.id);
        const refused = try p.sendRequest(source, "image/jpeg");
        defer proof.close(refused);
        try verifyEof(refused);
        try t.expectEqual(@as(u64, 3), clip.refusedSends());
        try t.expectEqual(source_allocs, account.allocations);
        try t.expectEqual(bytes, clip.retainedBytes());
        try t.expectError(error.SendsLive, clip.close());

        // Partially write both large receivers; replacement does not
        // free the source or redirect either send.
        try t.expect((try clip.stepSend(ai.id, try api.wait.nowNs(), true)) == .bytes);
        try t.expect((try clip.stepSend(bi.id, try api.wait.nowNs(), true)) == .bytes);
        try p.key(3, false);
        const replace = try p.deliveredTrigger(s);
        try clip.publish(replace, &.{"new"}, &one_representation);
        const replacement = try p.published(3, &one_representation);
        try t.expectEqual(bytes + 3, clip.retainedBytes());
        try p.key(4, true);
        const clear = try p.deliveredTrigger(s);
        try t.expectError(error.SourceLimit, clip.publish(clear, &.{"third"}, &one_representation));
        try p.cancelSource(source);
        try t.expectEqual(bytes + 3, clip.retainedBytes());
        // Late sends on the cancelled protocol object are discarded by
        // the transport, including their SCM_RIGHTS descriptor.
        const late = try p.sendRequest(source, "text/html");
        defer proof.close(late);
        try verifyEof(late);
        // Drain the already written bytes independently, then finish
        // the remaining sender. The read oracle is exact, not a hash
        // match between two implementations sharing the same bug.
        var scratch: [65536]u8 = undefined;
        const n = linux.read(a, &scratch, scratch.len);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(n));
        try t.expect(n > 0 and n < large.len);
        try t.expectEqualSlices(u8, large[0..n], scratch[0..n]);
        try drainSend(clip, ai.id, a, large[n..]);
        try t.expectError(error.StaleSend, clip.cancelSend(ai.id));
        try t.expectEqual(bytes + 3, clip.retainedBytes());
        try clip.cancelSend(bi.id);
        const partial = linux.read(b, &scratch, scratch.len);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(partial));
        try t.expect(partial > 0 and partial < large.len);
        try t.expectEqualSlices(u8, large[0..partial], scratch[0..partial]);
        try verifyEof(b);
        try t.expectEqual(bytes + 3, clip.retainedBytes());
        try drainSend(clip, ci.id, c, blobs[3]);
        try t.expectEqual(@as(usize, 3), clip.retainedBytes());
        try clip.clear(clear);
        try p.flushMetadata();
        const unset = try p.next();
        try t.expectEqual(p.device, unset.header.object);
        try t.expectEqual(selection_request, unset.header.opcode);
        try t.expectEqual(@as(u32, 0), word(unset.payload));
        try t.expectEqual(@as(u32, 4), word(unset.payload[4..]));
        try p.cancelSource(replacement);
        try t.expectEqual(@as(usize, 0), clip.retainedBytes());
        try t.expectEqual(idle, clip.metadataBytes());
        std.debug.print("Clipboard publication: idle={d}B, captured={d}B, representations={d}, no per-send allocations, input event={d}B\n", .{ idle, bytes, reps.len, @sizeOf(api.input.Event) });
        try t.expectEqual(clipboard.Retirement.retired, try clip.close());
        closed = true;
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
        try t.expectEqual(account.allocations, account.deallocations);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "publication requires delivered physical input, not queued, synthetic or foreign authority" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8, .publication = publication_limits });
        defer closeClipboard(clip);
        const s = try p.top();
        const other = try p.top();
        try p.keymap();
        try p.focus(s, 10);
        try p.event(p.keyboard, &wl.Keyboard.interface, 5, &.{ .{ .int = 10 }, .{ .int = 1 } });
        try p.key(11, true);
        // Only the test peer may inspect the actual queued occurrence
        // before application delivery. A real serial is insufficient.
        const queued = p.display.input.queue[p.display.input.count - 1];
        const token = queued.dataTrigger().?;
        try t.expectError(error.StaleDataTrigger, clip.clear(token));
        const delivered = try p.deliveredTrigger(s);
        try t.expectEqual(token, delivered);
        var foreign = delivered;
        foreign.surface = other.surface;
        try t.expectError(error.StaleDataTrigger, clip.clear(foreign));
        var forged = delivered;
        forged.ticket +%= 1;
        try t.expectError(error.StaleDataTrigger, clip.clear(forged));
        try t.expectEqual(@as(usize, 0), p.pending().bytes);
        try clip.clear(delivered);
        try t.expectError(error.StaleDataTrigger, clip.clear(delivered));
        try p.flushMetadata();
        const clear = try p.next();
        try t.expectEqual(@as(u32, 11), word(clear.payload[4..]));

        // A caller-armed software repeat is a genuine input fact for
        // editing, but not compositor authority to publish selection.
        const now = try api.wait.nowNs();
        try t.expect(try p.display.armRepeat(queued, now, 10));
        const allow = struct {
            fn call(_: api.input.Key) bool {
                return true;
            }
        }.call;
        try t.expect(try p.display.advanceRepeat(now + 2 * std.time.ns_per_ms, allow));
        const repeated = p.display.input.popFor(s.surface).?;
        try t.expect(repeated.value == .key and repeated.value.key.repeated);
        try t.expect(repeated.dataTrigger() == null);

        // Focus revocation also excludes real input still in the queue.
        try p.key(12, false);
        const stale = p.display.input.queue[p.display.input.count - 1].dataTrigger().?;
        try p.unfocus(s, 13);
        try p.focus(s, 14);
        const old = try p.deliveredTrigger(s);
        try t.expectEqual(stale, old);
        try t.expectError(error.StaleDataTrigger, clip.clear(old));
        try p.key(15, true);
        const fresh = try p.deliveredTrigger(s);
        try p.key(16, false);
        const next = try p.deliveredTrigger(s);
        try t.expectError(error.StaleDataTrigger, clip.clear(fresh));
        try clip.clear(next);
        try p.flushMetadata();
        const key_clear = try p.next();
        try t.expectEqual(@as(u32, 16), word(key_clear.payload[4..]));

        // Pointer button authority is not published until its frame
        // enters the ordinary delivery queue.
        try p.event(p.seat, &wl.Seat.interface, 0, &.{.{ .uint = 3 }});
        try p.flushMetadata();
        const get = try p.next();
        try t.expectEqual(p.seat, get.header.object);
        try t.expectEqual(@as(u16, 0), get.header.opcode);
        const pointer: wire.ObjectId = @fromBackingInt(word(get.payload));
        try p.event(pointer, &wl.Pointer.interface, 0, &.{ .{ .uint = 17 }, .{ .object = p.surface_ids[s.index] }, .{ .fixed = .fromInt(1) }, .{ .fixed = .fromInt(2) } });
        try p.event(pointer, &wl.Pointer.interface, 3, &.{ .{ .uint = 18 }, .{ .uint = 18 }, .{ .uint = 272 }, .{ .uint = 1 } });
        const pending = p.display.input.pending[p.display.input.pending_count - 1].dataTrigger().?;
        try t.expectError(error.StaleDataTrigger, clip.clear(pending));
        try p.event(pointer, &wl.Pointer.interface, 5, &.{});
        const click = try p.deliveredTrigger(s);
        try t.expectEqual(pending, click);
        try clip.publish(click, &.{"pointer"}, &one_representation);
        const source = try p.published(18, &one_representation);
        try p.cancelSource(source);
        try p.event(pointer, &wl.Pointer.interface, 3, &.{ .{ .uint = 19 }, .{ .uint = 19 }, .{ .uint = 272 }, .{ .uint = 0 } });
        try p.event(pointer, &wl.Pointer.interface, 5, &.{});
        const release = try p.deliveredTrigger(s);
        try p.event(pointer, &wl.Pointer.interface, 1, &.{ .{ .uint = 20 }, .{ .object = p.surface_ids[s.index] } });
        try p.event(pointer, &wl.Pointer.interface, 5, &.{});
        try t.expectError(error.StaleDataTrigger, clip.clear(release));
        try t.expect(p.display.conn.failure() == null);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "publication preflight and allocation refusal preserve previous source and input authority" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        var config = publication_limits;
        config.retained_bytes = 8;
        const clip = try p.attach(account.allocator(), .{ .committed_bytes = 4, .publication = config });
        var closed = false;
        defer if (!closed) closeClipboard(clip);
        const s = try p.top();
        try p.keymap();
        try p.focus(s, 1);
        try p.key(2, true);
        const token = try p.deliveredTrigger(s);
        const idle = clip.metadataBytes();
        try t.expectError(error.InvalidPublication, clip.publish(token, &.{"a"}, &.{
            .{ .mime = "text/plain", .blob = 0 },
            .{ .mime = "text/plain", .blob = 0 },
        }));
        try t.expectError(error.InvalidPublication, clip.publish(token, &.{"a"}, &.{.{ .mime = "text/plain", .blob = 1 }}));
        try t.expectError(error.InvalidPublication, clip.publish(token, &.{ "a", "b" }, &one_representation));
        try t.expectError(error.MimeLimit, clip.publish(token, &.{"a"}, &.{.{ .mime = "a\x00b", .blob = 0 }}));
        try t.expectError(error.SourceBudget, clip.publish(token, &.{"123456789"}, &one_representation));
        for (0..3) |index| {
            account.fail_index = account.alloc_index + index;
            try t.expectError(error.OutOfMemory, clip.publish(token, &.{"old"}, &one_representation));
            try t.expectEqual(idle, account.allocated_bytes - account.freed_bytes);
            try t.expectEqual(@as(usize, 0), clip.retainedBytes());
            try t.expectEqual(@as(usize, 0), p.pending().bytes);
        }
        account.fail_index = std.math.maxInt(usize);
        try clip.publish(token, &.{"old"}, &one_representation);
        const source = try p.published(2, &one_representation);
        try p.key(3, false);
        const next = try p.deliveredTrigger(s);
        try t.expectError(error.SourceBudget, clip.publish(next, &.{"123456"}, &one_representation));
        // All three candidates fit the inventory. Only a 4083-byte name
        // fits a single offer request. Refuse before even allocating a source.
        const exact: [4083:0]u8 = @splat('x');
        const over: [4084:0]u8 = @splat('x');
        account.fail_index = account.alloc_index;
        try t.expectError(error.MimeLimit, clip.publish(next, &.{"bad"}, &.{.{ .mime = &over, .blob = 0 }}));
        try t.expectError(error.MimeLimit, clip.publish(next, &.{"bad"}, &.{
            .{ .mime = "x/a", .blob = 0 },
            .{ .mime = &over, .blob = 0 },
        }));
        try t.expectError(error.OutOfMemory, clip.publish(next, &.{"new"}, &.{.{ .mime = &exact, .blob = 0 }}));
        account.fail_index = std.math.maxInt(usize);
        try t.expect(p.display.conn.failure() == null);
        try t.expectEqual(@as(usize, 3), clip.retainedBytes());
        try t.expectEqual(@as(usize, 0), p.pending().bytes);
        // The existing source still serves the exact original bytes.
        const fd = try p.sendRequest(source, "text/plain");
        defer proof.close(fd);
        const id = (try clip.sendInterest(0)).?.id;
        defer if (!closed) cancelSend(clip, id);
        try drainSend(clip, id, fd, "old");
        try clip.publish(next, &.{"new"}, &one_representation);
        const replacement = try p.published(3, &one_representation);
        try p.cancelSource(source);
        try p.cancelSource(replacement);
        try t.expectEqual(@as(usize, 0), clip.retainedBytes());
        try t.expectEqual(idle, clip.metadataBytes());
        try t.expectEqual(clipboard.Retirement.retired, try clip.close());
        closed = true;
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "source send deadlines, closed peers and stale identities do not affect sibling payload" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 4, .publication = publication_limits });
        defer closeClipboard(clip);
        const s = try p.top();
        try p.keymap();
        try p.focus(s, 1);
        try p.key(2, true);
        // One bounded send step must leave a suffix, even on a large pipe.
        const old = try t.allocator.alloc(u8, platform.transfer.quantum + 1);
        defer t.allocator.free(old);
        @memset(old, 'x');
        try clip.publish(try p.deliveredTrigger(s), &.{old}, &one_representation);
        const source = try p.published(2, &one_representation);
        const broken = try p.sendRequest(source, "text/plain");
        proof.close(broken);
        const broken_id = (try clip.sendInterest(0)).?.id;
        defer cancelSend(clip, broken_id);
        const stalled = try p.sendRequest(source, "text/plain");
        defer proof.close(stalled);
        const slow = (try clip.sendInterest(1)).?.id;
        defer cancelSend(clip, slow);
        const progress = try clip.stepSend(slow, try api.wait.nowNs(), true);
        try t.expect(progress == .bytes and progress.bytes > 0 and progress.bytes < old.len);
        const deadline = (try clip.sendInterest(1)).?.deadline_ns;

        try p.key(3, false);
        try clip.publish(try p.deliveredTrigger(s), &.{"next"}, &one_representation);
        const replacement = try p.published(3, &one_representation);
        try p.cancelSource(source);
        try t.expectError(error.PeerClosed, clip.stepSend(broken_id, try api.wait.nowNs(), true));
        try t.expectEqual(old.len + 4, clip.retainedBytes());

        // Reuse the failed peer's slot while the cancelled source still
        // owes bytes. Neither stale cancellation nor expiry can target it.
        const fresh = try p.sendRequest(replacement, "text/plain");
        defer proof.close(fresh);
        const next = (try clip.sendInterest(0)).?.id;
        defer cancelSend(clip, next);
        try t.expect(broken_id.serial != next.serial);
        try t.expectError(error.StaleSend, clip.cancelSend(broken_id));
        try t.expectError(error.StaleSend, clip.stepSend(broken_id, deadline, true));
        try t.expect((try clip.stepSend(slow, deadline - 1, false)) == .idle);
        try t.expectEqual(old.len + 4, clip.retainedBytes());
        try t.expectError(error.Timeout, clip.stepSend(slow, deadline, false));
        try t.expectEqual(@as(usize, 4), clip.retainedBytes());
        var prefix: [platform.transfer.quantum]u8 = undefined;
        try t.expectEqual(progress.bytes, linux.read(stalled, &prefix, prefix.len));
        try t.expectEqualSlices(u8, old[0..progress.bytes], prefix[0..progress.bytes]);
        try verifyEof(stalled);
        try drainSend(clip, next, fresh, "next");

        const fd = try p.sendRequest(replacement, "text/plain");
        defer proof.close(fd);
        const last = (try clip.sendInterest(0)).?;
        defer cancelSend(clip, last.id);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(p.fd, linux.SHUT.RDWR)));
        var interest = try p.display.interest();
        interest.poll.revents = linux.POLL.IN | linux.POLL.HUP;
        if (p.display.advance(interest)) |_| return error.ExpectedConnectionFailure else |_| {}
        try t.expectError(error.ConnectionFailed, clip.stepSend(last.id, try api.wait.nowNs(), true));
        try verifyEof(fd);
        try t.expectEqual(@as(usize, 4), clip.retainedBytes());
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "partial source publication fails closed without retaining the prepared candidate" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        const clip = try p.attach(account.allocator(), .{ .committed_bytes = 4, .publication = publication_limits });
        var closed = false;
        defer if (!closed) closeClipboard(clip);
        const s = try p.top();
        try p.keymap();
        try p.focus(s, 1);
        try p.key(2, true);
        const trigger = try p.deliveredTrigger(s);
        const idle = clip.metadataBytes();
        // 4056 + create_data_source(12) + offer("text/plain")(24)
        // leaves four bytes: set_selection cannot be queued.
        for (0..169) |_| try s.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
        try t.expectError(error.CapacityExceeded, clip.publish(trigger, &.{"new"}, &one_representation));
        try t.expect(p.display.conn.failure() != null);
        try t.expectEqual(@as(usize, 0), clip.retainedBytes());
        try t.expectEqual(idle, account.allocated_bytes - account.freed_bytes);
        try t.expectEqual(@as(usize, 4092), p.pending().bytes);
        try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
        closed = true;
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "source authorization and send occurrence cannot migrate between displays" {
    const before = try proof.fdCount();
    {
        var a: Peer = .{};
        try a.init(true, 3);
        defer a.deinit();
        var b: Peer = .{};
        try b.init(true, 3);
        defer b.deinit();
        const one = try a.attach(t.allocator, .{ .committed_bytes = 4, .publication = publication_limits });
        defer closeClipboard(one);
        const two = try b.attach(t.allocator, .{ .committed_bytes = 4, .publication = publication_limits });
        defer closeClipboard(two);
        const sa = try a.top();
        const sb = try b.top();
        try a.keymap();
        try b.keymap();
        try a.focus(sa, 1);
        try b.focus(sb, 1);
        try a.key(2, true);
        try b.key(2, true);
        const ta = try a.deliveredTrigger(sa);
        const tb = try b.deliveredTrigger(sb);
        try t.expectEqual(ta.ticket, tb.ticket);
        try t.expect(ta.surface.stamp != tb.surface.stamp);
        try t.expectError(error.StaleDataTrigger, one.publish(tb, &.{"a"}, &one_representation));
        try t.expectError(error.StaleDataTrigger, two.publish(ta, &.{"b"}, &one_representation));
        try one.publish(ta, &.{"a"}, &one_representation);
        try two.publish(tb, &.{"b"}, &one_representation);
        const first_source = try a.published(2, &one_representation);
        const second_source = try b.published(2, &one_representation);
        const first_fd = try a.sendRequest(first_source, "text/plain");
        defer proof.close(first_fd);
        const second_fd = try b.sendRequest(second_source, "text/plain");
        defer proof.close(second_fd);
        const first_send = (try one.sendInterest(0)).?.id;
        defer cancelSend(one, first_send);
        const second_send = (try two.sendInterest(0)).?.id;
        defer cancelSend(two, second_send);
        try t.expectEqual(first_send.serial, second_send.serial);
        try t.expectError(error.StaleSend, one.cancelSend(second_send));
        try t.expectError(error.StaleSend, two.stepSend(first_send, try api.wait.nowNs(), true));
        try drainSend(one, first_send, first_fd, "a");
        try drainSend(two, second_send, second_fd, "b");
        try a.cancelSource(first_source);
        try b.cancelSource(second_source);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "publication is explicit and constructor allocation refusal leaves no lease" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var invalid = publication_limits;
        invalid.writers = 0;
        try t.expectError(error.InvalidLimits, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 4, .publication = invalid }));
        for (0..2) |index| {
            var account = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
            try t.expectError(error.OutOfMemory, Clipboard.open(account.allocator(), p.display, .{ .committed_bytes = 4, .publication = publication_limits }));
            try t.expectEqual(account.allocated_bytes, account.freed_bytes);
            try t.expectEqual(@as(usize, 0), p.pending().bytes);
        }
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 4 });
        defer closeClipboard(clip);
        try t.expectEqual(@as(usize, 0), clip.sendSlots());
        const s = try p.top();
        try p.keymap();
        try p.focus(s, 1);
        try p.key(2, true);
        const trigger = try p.deliveredTrigger(s);
        try t.expectError(error.PublicationDisabled, clip.publish(trigger, &.{"x"}, &one_representation));
        try t.expectError(error.PublicationDisabled, clip.clear(trigger));
        try t.expectError(error.PublicationDisabled, clip.sendInterest(0));
        try t.expectEqual(@as(usize, 0), p.pending().bytes);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "two selection channels share the seat but not offers, read jobs, sources or trigger consumption" {
    // Run once per transport, from the ordinary instantiation. Both
    // channels are real objects on the very same connection.
    if (comptime is_primary) return error.SkipZigTest;
    const before = try proof.fdCount();
    {
        var p: Peer = .{ .both = true };
        try p.init(true, 3);
        defer p.deinit();
        const ordinary = try p.attach(t.allocator, .{ .committed_bytes = 8, .publication = publication_limits });
        var ordinary_closed = false;
        defer if (!ordinary_closed) closeClipboard(ordinary);
        const Primary = clipboard.PrimaryOwner(api);
        const primary = try Primary.open(t.allocator, p.display, .{ .committed_bytes = 8, .publication = publication_limits });
        var primary_closed = false;
        defer if (!primary_closed) {
            switch (primary.close() catch |err| std.debug.panic("primary retirement: {t}", .{err})) {
                .retired, .connection_failed => {},
            }
        };
        try p.flushMetadata();
        const get = try p.next();
        try t.expectEqual(p.sibling_manager, get.header.object);
        try t.expectEqual(@as(u16, 1), get.header.opcode);
        const primary_device: wire.ObjectId = @fromBackingInt(word(get.payload));
        try t.expectEqual(p.seat, @as(wire.ObjectId, @fromBackingInt(word(get.payload[4..]))));
        try t.expectEqual(p.length, p.offset);
        try t.expectError(error.DataDeviceBorrowed, Primary.open(t.allocator, p.display, .{ .committed_bytes = 8 }));
        const surface = try p.top();
        try p.keymap();
        try p.focus(surface, 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const co = (try ordinary.selection()).?;
        try p.event(primary_device, &zwp.PrimarySelectionDeviceV1.interface, 0, &.{.{ .new_id = second }});
        try p.event(second, &zwp.PrimarySelectionOfferV1.interface, 0, &.{.{ .string = "text/plain" }});
        try p.event(primary_device, &zwp.PrimarySelectionDeviceV1.interface, 1, &.{.{ .object = second }});
        const po = (try primary.selection()).?;
        try t.expect(co.device != po.device and co.offer != po.offer);
        try t.expectError(error.StaleOffer, ordinary.receive(po, "text/plain", 0, bounds(4)));
        try t.expectError(error.StaleOffer, primary.receive(co, "text/plain", 0, bounds(4)));
        const read = try ordinary.receive(co, "text/plain", 0, bounds(4));
        defer if (!ordinary_closed) cancelRead(ordinary, read);
        var writer = try p.receiveFd(first, "text/plain");
        defer if (writer >= 0) proof.close(writer);
        const pr = try primary.receive(po, "text/plain", 0, bounds(4));
        var primary_read_live = true;
        defer if (primary_read_live) primary.cancel(pr) catch |err| std.debug.panic("primary read retirement: {t}", .{err});
        var fds: [1]wire.Fd = undefined;
        var count: usize = 0;
        try p.flush(&fds, &count);
        try t.expectEqual(@as(usize, 1), count);
        var primary_writer = fds[0];
        defer if (primary_writer >= 0) proof.close(primary_writer);
        const request = try p.next();
        try t.expectEqual(second, request.header.object);
        try t.expectEqual(@as(u16, 0), request.header.opcode);
        try t.expectEqualStrings("text/plain", request.payload[4..14]);
        try t.expectEqual(p.length, p.offset);
        try t.expectError(error.StaleRead, primary.cancel(read));
        try t.expectError(error.StaleRead, ordinary.cancel(pr));

        // Same real gesture permits one explicit call per channel.
        try p.key(2, true);
        const trigger = try p.deliveredTrigger(surface);
        try ordinary.publish(trigger, &.{"core"}, &one_representation);
        const source = try p.published(2, &one_representation);
        try t.expectError(error.StaleDataTrigger, ordinary.clear(trigger));
        try primary.publish(trigger, &.{"prim"}, &one_representation);
        try t.expectError(error.StaleDataTrigger, primary.clear(trigger));
        try p.flushMetadata();
        const create = try p.next();
        try t.expectEqual(p.sibling_manager, create.header.object);
        try t.expectEqual(@as(u16, 0), create.header.opcode);
        const ps: wire.ObjectId = @fromBackingInt(word(create.payload));
        const advertised = try p.next();
        try t.expectEqual(ps, advertised.header.object);
        try t.expectEqual(@as(u16, 0), advertised.header.opcode);
        const selection = try p.next();
        try t.expectEqual(primary_device, selection.header.object);
        try t.expectEqual(@as(u16, 0), selection.header.opcode);
        try t.expectEqual(@backingInt(ps), word(selection.payload));
        try t.expectEqual(@as(u32, 2), word(selection.payload[4..]));
        try t.expectEqual(p.length, p.offset);

        // Primary withdrawal cannot clear the ordinary clipboard or cancel a clipboard send.
        const clipboard_fd = try p.sendRequest(source, "text/plain");
        defer proof.close(clipboard_fd);
        const clipboard_send = (try ordinary.sendInterest(0)).?.id;
        defer if (!ordinary_closed) cancelSend(ordinary, clipboard_send);
        var pipe: [2]wire.Fd = undefined;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })));
        defer proof.close(pipe[0]);
        {
            defer proof.close(pipe[1]);
            try p.eventFd(ps, &zwp.PrimarySelectionSourceV1.interface, 0, &.{ .{ .string = "text/plain" }, .{ .fd = pipe[1] } }, pipe[1]);
        }
        const primary_send = (try primary.sendInterest(0)).?.id;
        var primary_send_live = true;
        defer if (primary_send_live) primary.cancelSend(primary_send) catch |err| std.debug.panic("primary send retirement: {t}", .{err});
        try t.expectError(error.StaleSend, ordinary.cancelSend(primary_send));
        try t.expectError(error.StaleSend, primary.cancelSend(clipboard_send));
        try p.event(primary_device, &zwp.PrimarySelectionDeviceV1.interface, 1, &.{.{ .object = .null }});
        try p.event(ps, &zwp.PrimarySelectionSourceV1.interface, 1, &.{});
        try p.flushMetadata();
        const destroy_offer = try p.next();
        try t.expectEqual(second, destroy_offer.header.object);
        try t.expectEqual(@as(u16, 1), destroy_offer.header.opcode);
        const destroy_source = try p.next();
        try t.expectEqual(ps, destroy_source.header.object);
        try t.expectEqual(@as(u16, 1), destroy_source.header.opcode);
        try t.expectEqual(p.length, p.offset);
        try t.expect((try primary.selection()) == null);
        try t.expectEqual(co, (try ordinary.selection()).?);
        try t.expectEqual(@as(usize, 4), primary.retainedBytes());

        try t.expectEqual(@as(usize, 4), linux.write(writer, "core", 4));
        proof.close(writer);
        writer = -1;
        try t.expectEqual(@as(usize, 4), linux.write(primary_writer, "prim", 4));
        proof.close(primary_writer);
        primary_writer = -1;
        var bytes: [8]u8 = undefined;
        try t.expectEqual(platform.transfer.Progress{ .bytes = 4 }, try primary.step(pr, 1, true, &bytes));
        try t.expectEqualStrings("prim", bytes[0..4]);
        try t.expectEqual(platform.transfer.Progress.complete, try primary.step(pr, 2, true, &bytes));
        primary_read_live = false;
        try t.expectEqual(platform.transfer.Progress{ .bytes = 4 }, try ordinary.step(read, 1, true, &bytes));
        try t.expectEqualStrings("core", bytes[0..4]);
        try t.expectEqual(platform.transfer.Progress.complete, try ordinary.step(read, 2, true, &bytes));

        const progress = try primary.stepSend(primary_send, try api.wait.nowNs(), true);
        primary_send_live = progress != .complete;
        try t.expectEqual(platform.transfer.Progress.complete, progress);
        try t.expectEqual(@as(usize, 4), linux.read(pipe[0], &bytes, bytes.len));
        try t.expectEqualStrings("prim", bytes[0..4]);
        try verifyEof(pipe[0]);
        try t.expectEqual(@as(usize, 0), primary.retainedBytes());
        try drainSend(ordinary, clipboard_send, clipboard_fd, "core");

        // Global removal revokes the removed channel, not the sibling's
        // delivered publication authority or existing source.
        try p.key(3, false);
        const next = try p.deliveredTrigger(surface);
        try p.remove(7);
        try t.expectError(error.StaleDataDevice, primary.clear(next));
        try ordinary.clear(next);
        try p.flushMetadata();
        const cleared = try p.next();
        try t.expectEqual(p.device, cleared.header.object);
        try t.expectEqual(@as(u16, 1), cleared.header.opcode);
        try t.expectEqual(@as(u32, 0), word(cleared.payload));
        try t.expectEqual(@as(u32, 3), word(cleared.payload[4..]));
        try t.expectEqual(p.length, p.offset);
        try t.expectEqual(clipboard.Retirement.retired, try primary.close());
        primary_closed = true;
        try t.expectError(error.DataDeviceBorrowed, p.display.destroy());
        try p.flushMetadata();
        const release = try p.next();
        try t.expectEqual(primary_device, release.header.object);
        try t.expectEqual(@as(u16, 1), release.header.opcode);
        try p.finishRetirement(primary_device);
        try t.expectEqual(co, (try ordinary.selection()).?);
        try p.cancelSource(source);
        try t.expectEqual(clipboard.Retirement.retired, try ordinary.close());
        ordinary_closed = true;
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "copy drop requires exact hover consent, selected action, real drop, EOF and explicit finish" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        const clip = try p.attach(account.allocator(), .{ .readers = 2, .committed_bytes = 12, .accept_drops = true });
        defer closeClipboard(clip);
        const idle = clip.metadataBytes();
        const keyboard = try p.top();
        const target = try p.top();
        try p.focus(keyboard, 1);
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        const ordinary = (try clip.selection()).?;
        try p.enterDrag(p.surface_ids[target.index], second, &.{ "text/plain", "application/octet-stream" }, 3);
        const hover = (try clip.dragHover()).?;
        try t.expectEqual(target.surface.stamp, hover.id.surface);
        try t.expect(hover.copy_offered and hover.action == .none);
        try t.expectEqual(@as(i32, 768), hover.x_256);
        try t.expectEqual(@as(i32, 1280), hover.y_256);
        var inventory: clipboard.Inventory = .{};
        try clip.dragInventory(hover.id, &inventory);
        try t.expectEqual(@as(u16, 2), inventory.count);
        try t.expectEqualStrings("application/octet-stream", inventory.name(1).?);
        try t.expectError(error.StaleDrop, clip.receiveDrop(hover.id, 0, bounds(4)));
        try t.expectError(error.MimeUnavailable, clip.chooseDrag(hover, "text/html"));
        try p.event(p.device, &wl.DataDevice.interface, 3, &.{ .{ .uint = 92 }, .{ .fixed = .fromInt(-1) }, .{ .fixed = .fromInt(7) } });
        const moved = (try clip.dragHover()).?;
        try t.expectEqual(@as(i32, -256), moved.x_256);
        try t.expectEqual(@as(i32, 1792), moved.y_256);
        try t.expectError(error.StaleDrag, clip.chooseDrag(hover, "text/plain"));
        try clip.chooseDrag(moved, "application/octet-stream");
        try p.dragChoice(second, "application/octet-stream");
        try p.dragAction(second, 1);
        try t.expectEqual(clipboard.DragAction.copy, (try clip.dragHover()).?.action);
        try t.expect((try clip.pendingDrop()) == null);
        try p.dropEvent();
        try t.expect((try clip.dragHover()) == null);
        const drop = (try clip.pendingDrop()).?;
        try t.expectEqual(moved.id, drop.id);
        try t.expectEqual(clipboard.DropPhase.awaiting_read, drop.phase);
        try t.expectEqual(ordinary, (try clip.selection()).?);
        try t.expectError(error.StaleDrag, clip.chooseDrag(moved, "text/plain"));
        try t.expectError(error.DropNotComplete, clip.finishDrop(drop.id));

        const read = try clip.receive(ordinary, "text/plain", 0, bounds(4));
        defer cancelRead(clip, read);
        var clipboard_writer = try p.receiveFd(first, "text/plain");
        defer if (clipboard_writer >= 0) proof.close(clipboard_writer);
        try t.expectError(error.ReadBudget, clip.receiveDrop(drop.id, 0, bounds(9)));
        const allocs = account.allocations;
        const drag_read = try clip.receiveDrop(drop.id, 0, bounds(8));
        defer cancelRead(clip, drag_read);
        var drag_writer = try p.receiveFd(second, "application/octet-stream");
        defer if (drag_writer >= 0) proof.close(drag_writer);
        try t.expectEqual(allocs, account.allocations);
        try t.expectEqual(@as(usize, 12), clip.committedBytes());
        try t.expectError(error.DropReadState, clip.receiveDrop(drop.id, 0, bounds(0)));
        try t.expectError(error.DropNotComplete, clip.finishDrop(drop.id));
        const payload = "a\x00\xffb";
        try t.expectEqual(@as(usize, 4), linux.write(drag_writer, payload, payload.len));
        proof.close(drag_writer);
        drag_writer = -1;
        var bytes: [8]u8 = undefined;
        try t.expectEqual(platform.transfer.Progress{ .bytes = 4 }, try clip.step(drag_read, 1, true, &bytes));
        try t.expectEqualSlices(u8, payload, bytes[0..4]);
        try t.expectError(error.DropNotComplete, clip.finishDrop(drop.id));
        try t.expectEqual(platform.transfer.Progress.complete, try clip.step(drag_read, 2, true, &bytes));
        try t.expectEqual(clipboard.DropPhase.ready, (try clip.pendingDrop()).?.phase);
        try t.expectEqual(@as(usize, 0), p.pending().bytes);
        try clip.finishDrop(drop.id);
        try p.dragDestroy(second, true);
        try t.expectError(error.StaleDrop, clip.finishDrop(drop.id));
        try t.expect((try clip.pendingDrop()) == null);
        try t.expectEqual(@as(usize, 4), clip.committedBytes());
        try t.expectEqual(@as(usize, 4), linux.write(clipboard_writer, "core", 4));
        proof.close(clipboard_writer);
        clipboard_writer = -1;
        try t.expectEqual(platform.transfer.Progress{ .bytes = 4 }, try clip.step(read, 3, true, &bytes));
        try t.expectEqualStrings("core", bytes[0..4]);
        try t.expectEqual(platform.transfer.Progress.complete, try clip.step(read, 4, true, &bytes));
        try p.select(.null);
        try p.flushMetadata();
        try t.expectEqual(idle, clip.metadataBytes());
        try t.expectEqual(idle, account.allocated_bytes - account.freed_bytes);
        std.debug.print("Copy-drop owner: idle={d}B, exact drag/core bytes, zero read-admission allocations\n", .{idle});
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "drag rejection, cancellation, next hover and dead target cannot finish a drop" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8, .accept_drops = true });
        defer closeClipboard(clip);
        const target = try p.top();
        const id = p.surface_ids[target.index];
        // No keyboard focus: drag authority still follows enter.
        try t.expectError(error.NotFocused, clip.selection());
        try p.enterDrag(id, first, &.{"text/plain"}, 2);
        var hover = (try clip.dragHover()).?;
        try t.expectError(error.CopyUnavailable, clip.chooseDrag(hover, "text/plain"));
        try p.dragAction(first, 2);
        try p.dropEvent();
        try p.dragDestroy(first, false);
        try t.expect((try clip.pendingDrop()) == null);
        for ([_]u32{ 0, 2, 4 }) |action| {
            try p.enterDrag(id, first, &.{"text/plain"}, 7);
            hover = (try clip.dragHover()).?;
            try clip.chooseDrag(hover, "text/plain");
            try p.dragChoice(first, "text/plain");
            try p.dragAction(first, action);
            try p.dropEvent();
            try p.dragDestroy(first, false);
            try t.expect((try clip.pendingDrop()) == null);
        }
        try p.enterDrag(id, first, &.{"text/plain"}, 1);
        hover = (try clip.dragHover()).?;
        try clip.chooseDrag(hover, "text/plain");
        try p.dragChoice(first, "text/plain");
        try p.dragAction(first, 1);
        // Explicit rejection after negotiation must clear actions too.
        try clip.chooseDrag((try clip.dragHover()).?, null);
        try p.dragChoice(first, null);
        try p.dropEvent();
        try p.dragDestroy(first, false);
        try t.expect((try clip.pendingDrop()) == null);
        try p.enterDrag(id, first, &.{"text/plain"}, 1);
        hover = (try clip.dragHover()).?;
        try clip.chooseDrag(hover, "text/plain");
        try p.dragChoice(first, "text/plain");
        try p.dragAction(first, 1);
        try p.dropEvent();
        const drop = (try clip.pendingDrop()).?;
        try p.enterDrag(id, second, &.{"text/plain"}, 1);
        const later = (try clip.dragHover()).?;
        try t.expectError(error.DropPending, clip.chooseDrag(later, "text/plain"));
        try p.event(p.device, &wl.DataDevice.interface, 2, &.{});
        try p.dragDestroy(second, false);
        try t.expectEqual(drop.id, (try clip.pendingDrop()).?.id);
        const read = try clip.receiveDrop(drop.id, 0, bounds(8));
        defer cancelRead(clip, read);
        const writer = try p.receiveFd(first, "text/plain");
        defer proof.close(writer);
        var bytes: [8]u8 = undefined;
        try t.expectError(error.Timeout, clip.step(read, 100, false, &bytes));
        try t.expectEqual(clipboard.DropPhase.failed, (try clip.pendingDrop()).?.phase);
        try t.expectError(error.DropNotComplete, clip.finishDrop(drop.id));
        try t.expectError(error.DropReadState, clip.receiveDrop(drop.id, 101, bounds(8)));
        try clip.discardDrop(drop.id);
        try p.dragDestroy(first, false);

        // Destroy target with a live hover; its exact stamp cannot
        // authorize another operation or turn a later drop into data.
        try p.enterDrag(id, first, &.{"text/plain"}, 1);
        hover = (try clip.dragHover()).?;
        try clip.chooseDrag(hover, "text/plain");
        try p.dragChoice(first, "text/plain");
        try p.dragAction(first, 1);
        try target.destroy();
        try p.flushMetadata();
        try t.expect((try clip.dragHover()) == null);
        try t.expectError(error.StaleDrag, clip.chooseDrag(hover, "text/plain"));
        try p.dropEvent();
        try p.dragDestroy(first, false);
        try t.expect((try clip.pendingDrop()) == null);
        // A new in-flight enter may still name the retired surface.
        // Both transports must refuse it without creating hover authority.
        try p.enterDrag(id, first, &.{"text/plain"}, 1);
        try t.expect((try clip.dragHover()) == null);
        try p.event(p.device, &wl.DataDevice.interface, 2, &.{});
        try p.dragDestroy(first, false);
        try t.expect(p.display.conn.failure() == null);
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "drop opt-in and partial wire negotiation fail closed" {
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        if (comptime is_primary) {
            try t.expectError(error.DragDisabled, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 8, .accept_drops = true }));
        } else {
            var account = t.FailingAllocator.init(t.allocator, .{});
            const clip = try p.attach(account.allocator(), .{ .committed_bytes = 8, .accept_drops = true });
            var closed = false;
            defer if (!closed) closeClipboard(clip);
            const target = try p.top();
            try p.enterDrag(p.surface_ids[target.index], first, &.{"text/plain"}, 1);
            const hover = (try clip.dragHover()).?;
            // 4056 damage bytes + 12 sync bytes leave space for accept
            // but not set_actions. Partial negotiation is terminal.
            for (0..169) |_| try target.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
            try p.display.barrier();
            try t.expectEqual(@as(usize, 4068), p.pending().bytes);
            try t.expectError(error.CapacityExceeded, clip.chooseDrag(hover, "text/plain"));
            try t.expect(p.display.conn.failure() != null);
            try t.expectEqual(@as(usize, 4096), p.pending().bytes);
            try t.expectEqual(@as(usize, 0), clip.committedBytes());
            try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
            closed = true;
            try t.expectEqual(account.allocated_bytes, account.freed_bytes);
        }
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "drop discard preserves a live read on queue refusal and finish suffix failure is terminal" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    {
        for ([_]bool{ false, true }) |finish| {
            var p: Peer = .{};
            try p.init(true, 3);
            defer p.deinit();
            var account = t.FailingAllocator.init(t.allocator, .{});
            const clip = try p.attach(account.allocator(), .{ .committed_bytes = 8, .accept_drops = true });
            var closed = false;
            defer if (!closed) closeClipboard(clip);
            const target = try p.top();
            try p.enterDrag(p.surface_ids[target.index], first, &.{"text/plain"}, 1);
            try clip.chooseDrag((try clip.dragHover()).?, "text/plain");
            try p.dragChoice(first, "text/plain");
            try p.dragAction(first, 1);
            try p.dropEvent();
            const drop = (try clip.pendingDrop()).?;
            const read = try clip.receiveDrop(drop.id, 0, bounds(8));
            var read_live = true;
            defer if (read_live and !closed) cancelRead(clip, read);
            var writer = try p.receiveFd(first, "text/plain");
            defer if (writer >= 0) proof.close(writer);
            if (finish) {
                try t.expectEqual(@as(usize, 4), linux.write(writer, "copy", 4));
                proof.close(writer);
                writer = -1;
                var bytes: [8]u8 = undefined;
                try t.expectEqual(platform.transfer.Progress{ .bytes = 4 }, try clip.step(read, 1, true, &bytes));
                try t.expectEqualStrings("copy", bytes[0..4]);
                try t.expectEqual(platform.transfer.Progress.complete, try clip.step(read, 2, true, &bytes));
                read_live = false;
            }
            // 4088 permits finish but not its destructor. 4096
            // permits neither an eight-byte discard nor a finish.
            for (0..169) |_| try target.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
            try target.surface.offset(p.display.conn.requests(), 0, 0);
            if (finish) {
                try target.surface.offset(p.display.conn.requests(), 0, 0);
                try t.expectEqual(@as(usize, 4088), p.pending().bytes);
                try t.expectError(error.CapacityExceeded, clip.finishDrop(drop.id));
                try t.expect(p.display.conn.failure() != null);
                try t.expectEqual(@as(usize, 4096), p.pending().bytes);
                try clip.discardDrop(drop.id);
                try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
            } else {
                try target.surface.offset(p.display.conn.requests(), 0, 0);
                // Full queue; a final sync cannot fit. Fill the remaining
                // eight bytes using an actual zero-argument request.
                try target.surface.commit(p.display.conn.requests());
                try t.expectEqual(@as(usize, 4096), p.pending().bytes);
                const interest = try clip.interest(read);
                try t.expectError(error.CapacityExceeded, clip.discardDrop(drop.id));
                try t.expectEqual(interest.poll.fd, (try clip.interest(read)).poll.fd);
                try t.expectEqual(clipboard.DropPhase.reading, (try clip.pendingDrop()).?.phase);
                try t.expectEqual(@as(usize, 8), clip.committedBytes());
                try p.flushMetadata();
                try clip.discardDrop(drop.id);
                read_live = false;
                try p.dragDestroy(first, false);
                try t.expectError(error.StaleRead, clip.interest(read));
                try t.expectEqual(@as(usize, 0), clip.committedBytes());
                try t.expectEqual(clipboard.Retirement.retired, try clip.close());
            }
            closed = true;
            try t.expectEqual(account.allocated_bytes, account.freed_bytes);
        }
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "drop completion refuses a retired target and invalid action bits" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8, .accept_drops = true });
        defer closeClipboard(clip);
        const target = try p.top();
        try p.enterDrag(p.surface_ids[target.index], first, &.{"text/plain"}, 1);
        try clip.chooseDrag((try clip.dragHover()).?, "text/plain");
        try p.dragChoice(first, "text/plain");
        try p.dragAction(first, 1);
        try p.dropEvent();
        const drop = (try clip.pendingDrop()).?;
        const read = try clip.receiveDrop(drop.id, 0, bounds(8));
        defer cancelRead(clip, read);
        const writer = try p.receiveFd(first, "text/plain");
        try t.expectEqual(@as(usize, 4), linux.write(writer, "copy", 4));
        proof.close(writer);
        var bytes: [8]u8 = undefined;
        try t.expectEqual(platform.transfer.Progress{ .bytes = 4 }, try clip.step(read, 1, true, &bytes));
        try t.expectEqualStrings("copy", bytes[0..4]);
        try t.expectEqual(platform.transfer.Progress.complete, try clip.step(read, 2, true, &bytes));
        try target.destroy();
        try p.flushMetadata();
        try t.expectError(error.StaleDrop, clip.finishDrop(drop.id));
        try clip.discardDrop(drop.id);
        try p.dragDestroy(first, false);
        const replacement = try p.top();
        try p.enterDrag(p.surface_ids[replacement.index], first, &.{"text/plain"}, 3);
        // A selected action must be none or one known bit, never a mask.
        try t.expectError(error.InvalidDragAction, p.dragAction(first, 3));
        try t.expect(p.display.conn.failure() != null);
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "outgoing copy drag requires exact delivered active first press, independent of selection focus" {
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        if (comptime is_primary) {
            try t.expectError(error.DragDisabled, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 8, .publication = publication_limits, .start_drags = true }));
        } else {
            try t.expectError(error.PublicationDisabled, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 8, .start_drags = true }));
            var account = t.FailingAllocator.init(t.allocator, .{});
            var config = publication_limits;
            config.retained_bytes = 8;
            const clip = try p.attach(account.allocator(), .{ .committed_bytes = 8, .publication = config, .start_drags = true });
            defer closeClipboard(clip);
            const idle = clip.metadataBytes();
            const origin = try p.top();
            const sibling = try p.top();
            const ptr = try p.pointer();
            try p.pointerEnter(ptr, origin, 1);
            try t.expectError(error.NotFocused, clip.selection());
            try p.event(ptr, &wl.Pointer.interface, 3, &.{ .{ .uint = 2 }, .{ .uint = 2 }, .{ .uint = 272 }, .{ .uint = 1 } });
            const unframed = p.display.input.pending[p.display.input.pending_count - 1].dragTrigger().?;
            try t.expectError(error.StaleDragTrigger, clip.startDrag(unframed, &.{"drag"}, &one_representation));
            try p.event(ptr, &wl.Pointer.interface, 5, &.{});
            try t.expectError(error.StaleDragTrigger, clip.startDrag(unframed, &.{"drag"}, &one_representation));
            const trigger = try p.deliveredDrag(origin);
            try t.expectEqual(unframed, trigger);
            var wrong = trigger;
            wrong.surface = sibling.surface;
            try t.expectError(error.StaleDragTrigger, clip.startDrag(wrong, &.{"drag"}, &one_representation));
            wrong = trigger;
            wrong.ticket += 1;
            try t.expectError(error.StaleDragTrigger, clip.startDrag(wrong, &.{"drag"}, &one_representation));
            try t.expectError(error.SourceBudget, clip.startDrag(trigger, &.{"123456789"}, &one_representation));
            for (0..3) |i| {
                account.fail_index = account.alloc_index + i;
                try t.expectError(error.OutOfMemory, clip.startDrag(trigger, &.{"drag"}, &one_representation));
                try t.expectEqual(idle, account.allocated_bytes - account.freed_bytes);
                try t.expectEqual(@as(usize, 0), p.pending().bytes);
            }
            account.fail_index = std.math.maxInt(usize);
            try p.button(ptr, 3, 272, false);
            try t.expectError(error.StaleDragTrigger, clip.startDrag(trigger, &.{"drag"}, &one_representation));
            try p.button(ptr, 4, 272, true);
            const chord = try p.deliveredDrag(origin);
            try p.button(ptr, 5, 273, true);
            try t.expectError(error.StaleDragTrigger, clip.startDrag(chord, &.{"drag"}, &one_representation));
            try p.button(ptr, 6, 273, false);
            try t.expectError(error.StaleDragTrigger, clip.startDrag(chord, &.{"drag"}, &one_representation));
            try p.button(ptr, 7, 272, false);
            try p.button(ptr, 8, 272, true);
            const left = try p.deliveredDrag(origin);
            try p.event(ptr, &wl.Pointer.interface, 1, &.{ .{ .uint = 9 }, .{ .object = p.surface_ids[origin.index] } });
            try p.event(ptr, &wl.Pointer.interface, 5, &.{});
            try p.pointerEnter(ptr, origin, 10);
            try t.expectError(error.StaleDragTrigger, clip.startDrag(left, &.{"drag"}, &one_representation));
            try p.button(ptr, 11, 272, true);
            const actual = try p.deliveredDrag(origin);
            const id = try clip.startDrag(actual, &.{"drag"}, &one_representation);
            const source = try p.startedDrag(origin, 11, &one_representation);
            try t.expectError(error.StaleDragTrigger, clip.startDrag(actual, &.{"again"}, &one_representation));
            try t.expectEqual(id, (try clip.dragSource()).?.id);
            try t.expectEqual(origin.surface.stamp, (try clip.dragSource()).?.origin);
            try t.expectEqual(clipboard.DragSourcePhase.queued, (try clip.dragSource()).?.phase);
            try p.cancelSource(source);
            try t.expectEqual(clipboard.DragSourcePhase.cancelled, (try clip.dragSource()).?.phase);
            try t.expectEqual(idle, clip.metadataBytes());
            std.debug.print("Copy-source owner: idle={d}B, input event={d}B\n", .{ idle, @sizeOf(api.input.Event) });
        }
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "outgoing copy source retains immutable representations and exact sends through terminal notification" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        const clip = try p.attach(account.allocator(), .{ .committed_bytes = 8, .publication = publication_limits, .start_drags = true });
        defer closeClipboard(clip);
        const origin = try p.top();
        try p.keymap();
        try p.focus(origin, 1);
        try p.key(2, true);
        try clip.publish(try p.deliveredTrigger(origin), &.{"clipboard"}, &one_representation);
        const selection = try p.published(2, &one_representation);
        const ptr = try p.pointer();
        try p.pointerEnter(ptr, origin, 3);
        try p.button(ptr, 4, 272, true);
        var data = [_]u8{ 0, 255, 128, 1 };
        const representations = [_]clipboard.Representation{
            .{ .mime = "application/octet-stream", .blob = 0 },
            .{ .mime = "application/x-wattle-alias", .blob = 0 },
            .{ .mime = "text/plain", .blob = 1 },
        };
        const start_allocs = account.allocations;
        const id = try clip.startDrag(try p.deliveredDrag(origin), &.{ &data, "drag" }, &representations);
        try t.expectEqual(start_allocs + 3, account.allocations);
        const source = try p.startedDrag(origin, 4, &representations);
        try p.event(source, &wl.DataSource.interface, 0, &.{.{ .string = "" }});
        try t.expect((try clip.dragSource()).?.target_mime_index == null);
        @memset(&data, 0);
        try t.expectEqual(@as(usize, 17), clip.retainedBytes());
        try p.event(source, &wl.DataSource.interface, 0, &.{.{ .string = "application/x-wattle-alias" }});
        try p.event(source, &wl.DataSource.interface, 5, &.{.{ .uint = 1 }});
        var view = (try clip.dragSource()).?;
        try t.expectEqual(@as(?u16, 1), view.target_mime_index);
        try t.expectEqual(clipboard.DragAction.copy, view.action);
        const allocs = account.allocations;
        const fd = try p.sendRequest(source, "application/x-wattle-alias");
        defer proof.close(fd);
        const send = (try clip.sendInterest(0)).?.id;
        defer cancelSend(clip, send);
        try t.expectEqual(@as(u8, 1), (try clip.dragSource()).?.pending_sends);
        try drainSend(clip, send, fd, &.{ 0, 255, 128, 1 });
        try t.expectEqual(@as(u64, 1), (try clip.dragSource()).?.completed_sends);
        const missing = try p.sendRequest(source, "application/x-unadvertised");
        defer proof.close(missing);
        try verifyEof(missing);
        try t.expectEqual(@as(u64, 1), (try clip.dragSource()).?.failed_sends);
        try t.expectEqual(allocs, account.allocations);
        const remaining = try p.sendRequest(source, "text/plain");
        defer proof.close(remaining);
        const second_send = (try clip.sendInterest(0)).?.id;
        defer cancelSend(clip, second_send);
        // Physical drop alone is not terminal. Retain captured bytes
        // even if the compositor confirms completion before local drain.
        try p.event(source, &wl.DataSource.interface, 3, &.{});
        try t.expectEqual(clipboard.DragSourcePhase.dropped, (try clip.dragSource()).?.phase);
        try t.expectEqual(@as(usize, 17), clip.retainedBytes());
        try p.event(source, &wl.DataSource.interface, 4, &.{});
        try p.sourceDestroy(source);
        view = (try clip.dragSource()).?;
        try t.expectEqual(clipboard.DragSourcePhase.finished, view.phase);
        try t.expectEqual(@as(u8, 1), view.pending_sends);
        try t.expectEqual(id, view.id);
        try p.button(ptr, 5, 272, false);
        try p.button(ptr, 6, 272, true);
        const next = try p.deliveredDrag(origin);
        try t.expectError(error.DragSourceBusy, clip.startDrag(next, &.{"new"}, &one_representation));
        try drainSend(clip, second_send, remaining, "drag");
        view = (try clip.dragSource()).?;
        try t.expectEqual(@as(u8, 0), view.pending_sends);
        try t.expectEqual(@as(u64, 2), view.completed_sends);
        try t.expectEqual(@as(u64, 1), view.failed_sends);
        try t.expectEqual(@as(usize, 9), clip.retainedBytes());
        const replacement = try clip.startDrag(next, &.{"new"}, &one_representation);
        const new_source = try p.startedDrag(origin, 6, &one_representation);
        try t.expect(id.source != replacement.source);
        try t.expectError(error.StaleDragSource, clip.cancelDrag(id));
        const a = try p.sendRequest(selection, "text/plain");
        defer proof.close(a);
        const clipboard_send = (try clip.sendInterest(0)).?.id;
        defer cancelSend(clip, clipboard_send);
        const b = try p.sendRequest(new_source, "text/plain");
        defer proof.close(b);
        const drag_send = (try clip.sendInterest(1)).?.id;
        defer cancelSend(clip, drag_send);
        try clip.cancelDrag(replacement);
        try p.sourceDestroy(new_source);
        try verifyEof(b);
        try t.expectError(error.StaleSend, clip.cancelSend(drag_send));
        view = (try clip.dragSource()).?;
        try t.expectEqual(clipboard.DragSourcePhase.aborted, view.phase);
        try t.expectEqual(@as(u64, 1), view.failed_sends);
        try t.expectEqual(@as(u8, 0), view.pending_sends);
        try t.expectEqual(@as(usize, 9), clip.retainedBytes());
        try drainSend(clip, clipboard_send, a, "clipboard");
        try p.cancelSource(selection);
        try t.expectEqual(@as(usize, 0), clip.retainedBytes());
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "outgoing drag rejects invalid source events and a partial start prefix is terminal" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    for ([_]u8{ 0, 1, 2, 3, 4 }) |mode| {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        var account = t.FailingAllocator.init(t.allocator, .{});
        const clip = try p.attach(account.allocator(), .{ .committed_bytes = 8, .publication = publication_limits, .start_drags = true });
        var closed = false;
        defer if (!closed) closeClipboard(clip);
        const origin = try p.top();
        const ptr = try p.pointer();
        try p.pointerEnter(ptr, origin, 1);
        try p.button(ptr, 2, 272, true);
        const token = try p.deliveredDrag(origin);
        const idle = clip.metadataBytes();
        if (mode == 2) {
            // 4032 + create(12) + offer(24) + actions(12) = 4080.
            // start_drag(24) cannot fit; never retry the prefix.
            for (0..168) |_| try origin.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
            try t.expectError(error.CapacityExceeded, clip.startDrag(token, &.{"drag"}, &one_representation));
            try t.expectEqual(@as(usize, 4080), p.pending().bytes);
            try t.expectEqual(idle, account.allocated_bytes - account.freed_bytes);
            try t.expect((try clip.dragSource()) == null);
        } else {
            const id = try clip.startDrag(token, &.{"drag"}, &one_representation);
            const source = try p.startedDrag(origin, 2, &one_representation);
            switch (mode) {
                0 => try t.expectError(error.DragSourceState, p.event(source, &wl.DataSource.interface, 4, &.{})),
                1 => try t.expectError(error.InvalidDragAction, p.event(source, &wl.DataSource.interface, 5, &.{.{ .uint = 2 }})),
                3 => try t.expectError(error.InvalidDragMime, p.event(source, &wl.DataSource.interface, 0, &.{.{ .string = "not/offered" }})),
                4 => {
                    try p.event(source, &wl.DataSource.interface, 3, &.{});
                    try t.expectError(error.DragSourceState, p.event(source, &wl.DataSource.interface, 3, &.{}));
                },
                else => return error.InvalidFixtureMode,
            }
            try t.expectEqual(clipboard.DragSourcePhase.connection_failed, (try clip.dragSource()).?.phase);
            try clip.cancelDrag(id);
            try t.expectEqual(@as(usize, 0), clip.retainedBytes());
        }
        try t.expect(p.display.conn.failure() != null);
        try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
        closed = true;
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "outgoing drag authority retires with pointer, manager or exact owner lease" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const origin = try p.top();
        const ptr = try p.pointer();
        try p.pointerEnter(ptr, origin, 1);
        const disabled = try p.attach(t.allocator, .{ .committed_bytes = 8, .publication = publication_limits });
        var disabled_closed = false;
        defer if (!disabled_closed) closeClipboard(disabled);
        try p.button(ptr, 2, 272, true);
        const old = try p.deliveredDrag(origin);
        try t.expectError(error.DragDisabled, disabled.startDrag(old, &.{"drag"}, &one_representation));
        try t.expectEqual(clipboard.Retirement.retired, try disabled.close());
        disabled_closed = true;
        try p.flushMetadata();
        const release = try p.next();
        try t.expectEqual(p.device, release.header.object);
        try t.expectEqual(@as(u16, 2), release.header.opcode);
        try p.finishRetirement(p.device);
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8, .publication = publication_limits, .start_drags = true });
        defer closeClipboard(clip);
        try t.expectError(error.StaleDragTrigger, clip.startDrag(old, &.{"drag"}, &one_representation));
        try p.button(ptr, 3, 272, false);
        try p.button(ptr, 4, 272, true);
        const retired_pointer = try p.deliveredDrag(origin);
        try p.event(p.seat, &wl.Seat.interface, 0, &.{.{ .uint = 2 }});
        try p.flushMetadata();
        const retired = try p.next();
        try t.expectEqual(ptr, retired.header.object);
        try t.expectEqual(@as(u16, 1), retired.header.opcode);
        try t.expectEqual(p.length, p.offset);
        try t.expectError(error.StaleDragTrigger, clip.startDrag(retired_pointer, &.{"drag"}, &one_representation));
        const fresh_pointer = try p.pointer();
        try p.pointerEnter(fresh_pointer, origin, 5);
        try p.button(fresh_pointer, 6, 300, true);
        try p.button(fresh_pointer, 7, 300, false);
        try p.button(fresh_pointer, 8, 272, true);
        while (p.display.input.popFor(origin.surface)) |fact| try t.expect(fact.dragTrigger() == null);
        try p.button(fresh_pointer, 9, 272, false);
        try p.event(fresh_pointer, &wl.Pointer.interface, 1, &.{ .{ .uint = 10 }, .{ .object = p.surface_ids[origin.index] } });
        try p.event(fresh_pointer, &wl.Pointer.interface, 5, &.{});
        try p.pointerEnter(fresh_pointer, origin, 11);
        try p.button(fresh_pointer, 12, 272, true);
        const withdrawn = try p.deliveredDrag(origin);
        try p.remove(4);
        try t.expectError(error.StaleDataDevice, clip.startDrag(withdrawn, &.{"drag"}, &one_representation));
        try t.expect(p.display.conn.failure() == null);
    }
    try t.expectEqual(baseline, try proof.fdCount());
}

test "remote drag cancellation retains admitted sends; local abort queue refusal is atomic" {
    if (comptime is_primary) return error.SkipZigTest;
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init(true, 3);
        defer p.deinit();
        const clip = try p.attach(t.allocator, .{ .committed_bytes = 8, .publication = publication_limits, .start_drags = true });
        defer closeClipboard(clip);
        const origin = try p.top();
        const ptr = try p.pointer();
        try p.pointerEnter(ptr, origin, 1);
        try p.button(ptr, 2, 272, true);
        const id = try clip.startDrag(try p.deliveredDrag(origin), &.{"drag"}, &one_representation);
        const source = try p.startedDrag(origin, 2, &one_representation);
        const fd = try p.sendRequest(source, "text/plain");
        defer proof.close(fd);
        const send = (try clip.sendInterest(0)).?.id;
        defer cancelSend(clip, send);
        try p.event(source, &wl.DataSource.interface, 3, &.{});
        try p.cancelSource(source);
        // Observed KWin late terminal event after cancellation and
        // destructor: the retired source must never report success.
        try p.event(source, &wl.DataSource.interface, 4, &.{});
        const view = (try clip.dragSource()).?;
        try t.expectEqual(id, view.id);
        try t.expectEqual(clipboard.DragSourcePhase.cancelled, view.phase);
        try t.expectEqual(@as(u8, 1), view.pending_sends);
        try t.expectEqual(@as(usize, 4), clip.retainedBytes());
        const late = try p.sendRequest(source, "text/plain");
        defer proof.close(late);
        try verifyEof(late);
        try p.button(ptr, 3, 272, false);
        try p.button(ptr, 4, 272, true);
        const next = try p.deliveredDrag(origin);
        try t.expectError(error.DragSourceBusy, clip.startDrag(next, &.{"new"}, &one_representation));
        try drainSend(clip, send, fd, "drag");
        try t.expectEqual(@as(u64, 1), (try clip.dragSource()).?.completed_sends);
        try t.expectEqual(@as(usize, 0), clip.retainedBytes());
        const replacement = try clip.startDrag(next, &.{"new"}, &one_representation);
        const new_source = try p.startedDrag(origin, 4, &one_representation);
        const new_fd = try p.sendRequest(new_source, "text/plain");
        defer proof.close(new_fd);
        const job = (try clip.sendInterest(0)).?;
        defer cancelSend(clip, job.id);
        for (0..169) |_| try origin.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
        try origin.surface.offset(p.display.conn.requests(), 0, 0);
        try origin.surface.offset(p.display.conn.requests(), 0, 0);
        try origin.surface.commit(p.display.conn.requests());
        try t.expectEqual(@as(usize, 4096), p.pending().bytes);
        try t.expectError(error.CapacityExceeded, clip.cancelDrag(replacement));
        try t.expectEqual(job.id, (try clip.sendInterest(0)).?.id);
        try t.expectEqual(job.poll.fd, (try clip.sendInterest(0)).?.poll.fd);
        try t.expectEqual(clipboard.DragSourcePhase.queued, (try clip.dragSource()).?.phase);
        try t.expectEqual(@as(usize, 3), clip.retainedBytes());
        try p.flushMetadata();
        try clip.cancelDrag(replacement);
        try p.sourceDestroy(new_source);
        try verifyEof(new_fd);
        try t.expectEqual(clipboard.DragSourcePhase.aborted, (try clip.dragSource()).?.phase);
        try t.expectEqual(@as(usize, 0), clip.retainedBytes());
    }
    try t.expectEqual(baseline, try proof.fdCount());
}
