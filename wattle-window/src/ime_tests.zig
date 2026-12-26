//! Real socketpair tests. Decode peer requests, then send compositor events.
//! Exact same transcript on raw and libwayland; local handles are NOT wire IDs.
const std = @import("std");
const linux = std.os.linux;
const client = @import("client");
const wire = @import("wire");
const wl = @import("protocols").wl;
const zwp = @import("protocols").zwp;
const xdg = @import("protocols").xdg;
const ti = zwp.TextInputV3;
const ime = @import("ime.zig");
const proof = @import("socket-proof");
const testing = std.testing;
const lib = @import("ime-options").lib;
const endian = @import("builtin").cpu.arch.endian();
const input = @import("input.zig");
const window = @import("window.zig").InputModel(client, @import("input-abi"));
const Display = window.Display;
const Surface = window.Surface;

const Peer = struct {
    domain: client.Domain = client.Domain.init(1),
    owner: client.Owner = .{},
    display: ?*Display = null,
    registry_id: wire.ObjectId = .null,
    compositor_id: wire.ObjectId = .null,
    manager_id: wire.ObjectId = .null,
    wm_id: wire.ObjectId = .null,
    clipboard: bool = false,
    pointer_requested: bool = false,
    extended_keyboard: bool = false,
    pointer_id: wire.ObjectId = .null,
    activation_requested: bool = false,
    activation_advertised: bool = false,
    activation_id: wire.ObjectId = .null,
    transport_limits: wire.Session.Limits = .{},
    seat_id: wire.ObjectId = .null,
    keyboard_id: wire.ObjectId = .null,
    conn: *client.Connection = undefined,
    ime_owner: ime.TextInputSession(client) = .{},
    fd: wire.Fd = -1,
    surface: wl.Surface = undefined,
    surface_id: wire.ObjectId = .null,
    text_id: wire.ObjectId = .null,
    outgoing: [32768]u8 = undefined,
    bytes: usize = 0,
    offset: usize = 0,

    fn init(p: *Peer) !void {
        const sockets = try proof.sockets();
        p.fd = sockets[1];
        errdefer proof.close(p.fd);
        var fd = sockets[0];
        defer if (fd >= 0) {
            proof.close(fd);
        };
        p.conn = try p.owner.adopt(&p.domain, testing.allocator, &fd, .{});
        errdefer p.owner.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        const req = p.conn.requests();
        const reg = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
        const comp = try reg.bind(req, 1, wl.Compositor, 4);
        const seat = try reg.bind(req, 2, wl.Seat, 7);
        const manager = try reg.bind(req, 3, zwp.TextInputManagerV3, 1);
        p.surface = try comp.createSurface(req);
        try p.ime_owner.attach(p.conn, manager, seat, &p.ime_owner, @TypeOf(p.ime_owner).onTextInput);
        try p.flush();
        // Known constructors, but extract actual IDs from received wire.
        const registry = try p.next();
        try testing.expectEqual(wire.ObjectId.display, registry.header.object);
        try testing.expectEqual(@as(u16, 1), registry.header.opcode);
        try testing.expectEqual(@as(usize, 4), registry.payload.len);
        const registry_id: wire.ObjectId = @fromBackingInt(word(registry.payload));
        for ([_]u32{ 1, 2, 3 }) |global_name| {
            const bind = try p.next();
            try testing.expectEqual(registry_id, bind.header.object);
            try testing.expectEqual(@as(u16, 0), bind.header.opcode);
            try testing.expect(bind.payload.len >= 16);
            try testing.expectEqual(global_name, word(bind.payload));
        }
        const surface = try p.next();
        try testing.expectEqual(@as(u16, 0), surface.header.opcode);
        p.surface_id = @fromBackingInt(word(surface.payload));
        const input_request = try p.next();
        try testing.expectEqual(@as(u16, 1), input_request.header.opcode);
        p.text_id = @fromBackingInt(word(input_request.payload));
        try testing.expectEqual(p.bytes, p.offset);
    }

    fn initDisplay(p: *Peer, requested: bool, advertised: bool) !void {
        const sockets = try proof.sockets();
        p.fd = sockets[1];
        errdefer proof.close(p.fd);
        var fd = sockets[0];
        defer if (fd >= 0) {
            proof.close(fd);
        };
        const d = try Display.adopt(testing.allocator, &p.domain, &fd, .{
            .surfaces = 3,
            .buffers_per_surface = 2,
            .max_side = 128,
            .max_buffer_bytes = 4096,
            .mapped_bytes = 4096,
            .seat_name = "seat0",
            .compose_locale = "C.UTF-8",
            .ime = requested,
            .activation = p.activation_requested,
            .clipboard = p.clipboard,
            .extended_keyboard = p.extended_keyboard,
            .transport = p.transport_limits,
        });
        p.display = d;
        p.conn = d.conn;
        errdefer d.destroy() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        try p.flush();
        const registry = try p.next();
        try testing.expectEqual(wire.ObjectId.display, registry.header.object);
        try testing.expectEqual(@as(u16, 1), registry.header.opcode);
        p.registry_id = @fromBackingInt(word(registry.payload));
        const cb = try p.next();
        try testing.expectEqual(wire.ObjectId.display, cb.header.object);
        try testing.expectEqual(@as(u16, 0), cb.header.opcode);
        const first: wire.ObjectId = @fromBackingInt(word(cb.payload));
        try p.global(1, "wl_compositor", 6);
        try p.global(2, "wl_shm", 1);
        try p.global(3, "xdg_wm_base", 1);
        try p.global(4, "zwlr_layer_shell_v1", 1);
        if (p.clipboard) try p.global(9, "wl_data_device_manager", 3);
        if (advertised) try p.global(5, "zwp_text_input_manager_v3", 2);
        if (p.activation_advertised) try p.global(8, "xdg_activation_v1", 1);
        try p.fence(first);
        try p.flush();
        var shm_id: wire.ObjectId = .null;
        var second: wire.ObjectId = .null;
        while (p.offset < p.bytes) {
            const r = try p.next();
            if (r.header.object == p.registry_id and r.header.opcode == 0) {
                const id: wire.ObjectId = @fromBackingInt(word(r.payload[r.payload.len - 4 ..]));
                switch (word(r.payload)) {
                    1 => p.compositor_id = id,
                    2 => shm_id = id,
                    3 => p.wm_id = id,
                    5 => {
                        try testing.expectEqual(@as(u32, 1), word(r.payload[r.payload.len - 8 ..]));
                        p.manager_id = id;
                    },
                    8 => {
                        try testing.expectEqual(@as(u32, 1), word(r.payload[r.payload.len - 8 ..]));
                        p.activation_id = id;
                    },
                    else => {},
                }
            } else if (r.header.object == .display and r.header.opcode == 0) {
                second = @fromBackingInt(word(r.payload));
            } else return error.UnexpectedDiscoveryRequest;
        }
        try testing.expect(p.compositor_id != .null and shm_id != .null and second != .null);
        try testing.expect((p.manager_id != .null) == (requested and advertised));
        try p.event(shm_id, &wl.Shm.interface, 0, &.{.{ .uint = 1 }});
        try p.fence(second);
        try testing.expect(d.ready());
        try testing.expect(d.input.text_input == null);
        try testing.expectEqual(p.activation_requested and p.activation_advertised, d.activationAvailable());
    }

    fn global(p: *Peer, name: u32, iface: [:0]const u8, version: u32) !void {
        try p.event(p.registry_id, &wl.Registry.interface, 0, &.{ .{ .uint = name }, .{ .string = iface }, .{ .uint = version } });
    }

    fn fence(p: *Peer, cb: wire.ObjectId) !void {
        try p.event(cb, &wl.Callback.interface, 0, &.{.{ .uint = 9 }});
        try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(cb) }});
    }

    fn addSeat(p: *Peer, global_name: u32, name: [:0]const u8) !void {
        try p.global(global_name, "wl_seat", 8);
        try p.flush();
        const bind = try p.next();
        try testing.expectEqual(p.registry_id, bind.header.object);
        try testing.expectEqual(global_name, word(bind.payload));
        const id: wire.ObjectId = @fromBackingInt(word(bind.payload[bind.payload.len - 4 ..]));
        try p.event(id, &wl.Seat.interface, 0, &.{.{ .uint = if (p.pointer_requested) 3 else 2 }});
        try p.event(id, &wl.Seat.interface, 1, &.{.{ .string = name }});
        try p.flush();
        if (std.mem.eql(u8, name, "seat0")) {
            p.seat_id = id;
            try p.readDevices();
            try testing.expect(p.keyboard_id != .null);
        } else try testing.expectEqual(@as(usize, 0), p.bytes);
    }

    fn readDevices(p: *Peer) !void {
        while (p.offset < p.bytes) {
            const r = try p.next();
            if (r.header.object == p.seat_id and r.header.opcode == 0) {
                p.pointer_id = @fromBackingInt(word(r.payload));
            } else if (r.header.object == p.seat_id and r.header.opcode == 1) {
                p.keyboard_id = @fromBackingInt(word(r.payload));
            } else if (r.header.object == p.manager_id and r.header.opcode == 1) {
                p.text_id = @fromBackingInt(word(r.payload));
                try testing.expectEqual(p.seat_id, @as(wire.ObjectId, @fromBackingInt(word(r.payload[4..]))));
            } else return error.UnexpectedDeviceRequest;
        }
    }

    fn lateManager(p: *Peer) !void {
        try p.global(5, "zwp_text_input_manager_v3", 2);
        try p.flush();
        const bind = try p.next();
        try testing.expectEqual(p.registry_id, bind.header.object);
        try testing.expectEqual(@as(u32, 5), word(bind.payload));
        try testing.expectEqual(@as(u32, 1), word(bind.payload[bind.payload.len - 8 ..]));
        p.manager_id = @fromBackingInt(word(bind.payload[bind.payload.len - 4 ..]));
        try p.readDevices();
    }

    const TestSurface = struct { surface: *Surface, wire_id: wire.ObjectId, xdg_id: wire.ObjectId, top_id: wire.ObjectId };

    fn top(p: *Peer) !TestSurface {
        return p.makeSurface(.{ .toplevel = .{ .title = "ime", .app_id = "ime-test" } });
    }

    fn makeSurface(p: *Peer, role: window.Role) !TestSurface {
        const s = try Surface.create(p.display.?, .{ .width = 16, .height = 16 }, role);
        try p.flush();
        var id: wire.ObjectId = .null;
        var xs: wire.ObjectId = .null;
        var top_id: wire.ObjectId = .null;
        while (p.offset < p.bytes) {
            const r = try p.next();
            if (r.header.object == p.compositor_id and r.header.opcode == 0) id = @fromBackingInt(word(r.payload));
            if (r.header.object == p.wm_id and r.header.opcode == 2) xs = @fromBackingInt(word(r.payload));
            if (xs != .null and r.header.object == xs and r.header.opcode == 1) top_id = @fromBackingInt(word(r.payload));
        }
        try testing.expect(id != .null);
        if (role == .toplevel) try testing.expect(xs != .null and top_id != .null);
        return .{ .surface = s, .wire_id = id, .xdg_id = xs, .top_id = top_id };
    }

    fn configureTop(p: *Peer, role: TestSurface, states: []const u32) !void {
        try p.event(role.top_id, &xdg.Toplevel.interface, 0, &.{ .{ .int = 16 }, .{ .int = 16 }, .{ .array = std.mem.sliceAsBytes(states) } });
    }

    fn ackTop(p: *Peer, role: TestSurface, serial: u32) !void {
        try p.event(role.xdg_id, &xdg.Surface.interface, 0, &.{.{ .uint = serial }});
        try p.flush();
        const ack = try p.next();
        try testing.expectEqual(role.xdg_id, ack.header.object);
        try testing.expectEqual(@as(u16, 4), ack.header.opcode);
        try testing.expectEqual(serial, word(ack.payload));
        try testing.expectEqual(p.bytes, p.offset);
    }

    fn pointerEnter(p: *Peer, surface: TestSurface, serial: u32) !void {
        try p.event(p.pointer_id, &wl.Pointer.interface, 0, &.{ .{ .uint = serial }, .{ .object = surface.wire_id }, .{ .fixed = @fromBackingInt(@intCast(256)) }, .{ .fixed = @fromBackingInt(@intCast(256)) } });
        try p.pointerFrame();
    }

    fn pointerButton(p: *Peer, serial: u32, button: u32, pressed: bool) !void {
        try p.event(p.pointer_id, &wl.Pointer.interface, 3, &.{ .{ .uint = serial }, .{ .uint = 1 }, .{ .uint = button }, .{ .uint = @intFromBool(pressed) } });
    }

    fn pointerFrame(p: *Peer) !void {
        try p.event(p.pointer_id, &wl.Pointer.interface, 5, &.{});
    }

    fn drainInput(p: *Peer, surface: TestSurface) void {
        while (p.display.?.input.popFor(surface.surface.surface)) |_| {}
    }

    fn deliveredPress(p: *Peer, surface: TestSurface) !input.Event {
        while (p.display.?.input.popFor(surface.surface.surface)) |fact| {
            if (fact.toplevelTrigger() != null) return fact;
        }
        return error.MissingPress;
    }

    fn topRequest(p: *Peer, surface: TestSurface, opcode: u16, words: []const u32) !void {
        const req = try p.next();
        try testing.expectEqual(surface.top_id, req.header.object);
        try testing.expectEqual(opcode, req.header.opcode);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(words), req.payload);
    }

    fn consumeRequests(p: *Peer) !void {
        try p.flush();
        try p.consumeRemaining();
    }

    fn consumeRemaining(p: *Peer) !void {
        // These turns deliberately do not interpret unrelated role/device
        // requests, but every captured frame must be structurally complete.
        while (p.offset < p.bytes) {
            const r = try p.next();
            try testing.expect(r.header.object != .null);
            try testing.expectEqual(@as(usize, r.header.size - 8), r.payload.len);
        }
        try testing.expectEqual(p.bytes, p.offset);
    }

    fn activationRequest(p: *Peer, origin: ?wire.ObjectId) !wire.ObjectId {
        try p.flush();
        const create = try p.next();
        try testing.expectEqual(p.activation_id, create.header.object);
        try testing.expectEqual(@as(u16, 1), create.header.opcode);
        const token: wire.ObjectId = @fromBackingInt(word(create.payload));
        if (origin) |surface| {
            const serial = try p.next();
            try testing.expectEqual(token, serial.header.object);
            try testing.expectEqual(@as(u16, 0), serial.header.opcode);
            try testing.expectEqual(@as(u32, 3), word(serial.payload));
            try testing.expectEqual(@backingInt(p.seat_id), word(serial.payload[4..]));
            const source = try p.next();
            try testing.expectEqual(token, source.header.object);
            try testing.expectEqual(@as(u16, 2), source.header.opcode);
            try testing.expectEqual(@backingInt(surface), word(source.payload));
        }
        const commit = try p.next();
        try testing.expectEqual(token, commit.header.object);
        try testing.expectEqual(@as(u16, 3), commit.header.opcode);
        try testing.expectEqual(p.bytes, p.offset);
        return token;
    }

    fn activationDone(p: *Peer, token: wire.ObjectId, value: [:0]const u8, target: ?wire.ObjectId) !void {
        try p.event(token, &xdg.ActivationTokenV1.interface, 0, &.{.{ .string = value }});
        try p.flush();
        if (target) |surface| {
            const activate = try p.next();
            try testing.expectEqual(p.activation_id, activate.header.object);
            try testing.expectEqual(@as(u16, 2), activate.header.opcode);
            const len = word(activate.payload);
            try testing.expectEqual(value.len + 1, len);
            try testing.expectEqualSlices(u8, value, activate.payload[4..][0..value.len]);
            try testing.expectEqual(@as(u8, 0), activate.payload[4 + value.len]);
            try testing.expectEqual(@backingInt(surface), word(activate.payload[4 + std.mem.alignForward(usize, len, 4) ..]));
        }
        const destroy = try p.next();
        try testing.expectEqual(token, destroy.header.object);
        try testing.expectEqual(@as(u16, 4), destroy.header.opcode);
        try testing.expectEqual(p.bytes, p.offset);
    }

    fn keyEvent(p: *Peer, code: u32, pressed: bool) !void {
        try p.event(p.keyboard_id, &wl.Keyboard.interface, 3, &.{ .{ .uint = 3 }, .{ .uint = 4 }, .{ .uint = code }, .{ .uint = @intFromBool(pressed) } });
    }

    fn keyEnter(p: *Peer, surface_id: wire.ObjectId) !void {
        try p.event(p.keyboard_id, &wl.Keyboard.interface, 1, &.{ .{ .uint = 2 }, .{ .object = surface_id }, .{ .array = &.{} } });
    }

    fn keymap(p: *Peer) !void {
        try p.loadKeymap(input_keymap);
    }

    fn loadKeymap(p: *Peer, bytes: []const u8) !void {
        const rc = linux.memfd_create("ime-keymap-test", linux.MFD.CLOEXEC);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: wire.Fd = @intCast(rc);
        defer proof.close(fd);
        try testing.expectEqual(bytes.len, linux.write(fd, bytes.ptr, bytes.len));
        const words = [_]u32{ @backingInt(p.keyboard_id), 16 << 16, 1, @intCast(bytes.len) };
        try proof.sendFragment(p.fd, std.mem.asBytes(&words), &.{fd});
        try p.advance();
        try p.event(p.keyboard_id, &wl.Keyboard.interface, 5, &.{ .{ .int = 25 }, .{ .int = 400 } });
    }

    fn masks(p: *Peer, depressed: u32, latched: u32, locked: u32, group: u32) !void {
        try p.event(p.keyboard_id, &wl.Keyboard.interface, 4, &.{ .{ .uint = 5 }, .{ .uint = depressed }, .{ .uint = latched }, .{ .uint = locked }, .{ .uint = group } });
    }

    fn deinit(p: *Peer) void {
        if (p.display) |d| {
            for (d.surfaces) |slot| if (slot) |s| s.destroy() catch |err| std.debug.panic("fixture destroy: {t}", .{err});
            d.destroy() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        } else p.owner.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        p.domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        proof.close(p.fd);
    }

    fn flush(p: *Peer) !void {
        try testing.expectEqual(p.offset, p.bytes);
        p.bytes = 0;
        p.offset = 0;
        for (0..16) |_| {
            const progress = try p.conn.flushSome();
            var fds: usize = 0;
            while (true) {
                if (p.bytes == p.outgoing.len) return error.FixtureCapacity;
                const count = try proof.drainPeer(p.fd, p.outgoing[p.bytes..], &fds);
                if (count == 0) break;
                p.bytes += count;
            }
            try testing.expectEqual(@as(usize, 0), fds);
            if (progress == .idle) return;
        }
        return error.FixtureFlush;
    }

    fn next(p: *Peer) !struct { header: wire.wire.Header, payload: []const u8 } {
        if (p.bytes - p.offset < 8) return error.MissingRequest;
        const header = wire.wire.Header.decode(p.outgoing[p.offset..][0..8]);
        if (header.size < 8 or header.size % 4 != 0 or header.size > p.bytes - p.offset or header.object == .null) return error.BadRequest;
        const payload = p.outgoing[p.offset + 8 ..][0 .. header.size - 8];
        p.offset += header.size;
        return .{ .header = header, .payload = payload };
    }

    fn request(p: *Peer, opcode: u16) ![]const u8 {
        const r = try p.next();
        try testing.expectEqual(p.text_id, r.header.object);
        try testing.expectEqual(opcode, r.header.opcode);
        return r.payload;
    }

    fn event(p: *Peer, id: wire.ObjectId, iface: *const wire.Interface, opcode: u16, args: []const wire.Arg) !void {
        var bytes: [wire.wire.max_message_size]u8 = undefined;
        const n = try wire.wire.encodedSize(iface.events[opcode].args, args);
        wire.wire.encode(bytes[0..n], id, opcode, args);
        try proof.sendFragment(p.fd, bytes[0..n], &.{});
        try p.advance();
    }

    fn advance(p: *Peer) !void {
        if (p.display) |d| {
            var ready = try d.interest();
            ready.poll.revents = linux.POLL.IN;
            try d.advance(ready);
        } else {
            var ready = try p.owner.interest();
            ready.poll.revents = linux.POLL.IN;
            if (comptime lib) {
                try p.owner.advance(ready);
            } else {
                const turn = try p.owner.advance(ready);
                try testing.expect(turn.received == .transferred);
                try testing.expect(turn.received.transferred.bytes > 0);
            }
        }
    }

    fn textEvent(p: *Peer, opcode: u16, args: []const wire.Arg) !void {
        try p.event(p.text_id, &ti.interface, opcode, args);
    }

    fn enter(p: *Peer) !ime.Focus {
        try p.textEvent(0, &.{.{ .object = p.surface_id }});
        const e = p.ime_owner.pop() orelse return error.MissingEnter;
        try testing.expect(e == .enter);
        try testing.expectEqual(p.surface, e.enter.surface);
        return e.enter;
    }

    fn done(p: *Peer, serial: u32) !void {
        try p.textEvent(5, &.{.{ .uint = serial }});
    }

    fn batch(p: *Peer) !ime.Transaction {
        const e = p.ime_owner.pop() orelse return error.MissingBatch;
        try testing.expect(e == .transaction);
        return e.transaction;
    }
};

fn word(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], endian);
}
const state: ime.Context = .{
    .surrounding = .{ .text = "aé水", .cursor = 3, .anchor = 3 },
    .content = .{ .hint = .{ .completion = true }, .purpose = .normal },
    .rectangle = .{ .x = 20, .y = 30, .width = 4, .height = 18 },
    .cause = .other,
};

fn expectContext(p: *Peer, enable: bool) !void {
    if (enable) try testing.expectEqual(@as(usize, 0), (try p.request(1)).len);
    const argspec = ti.interface.requests[3].args;
    var args: [3]wire.Arg = undefined;
    try wire.wire.decodeArgs(try p.request(3), argspec, &.{}, &args);
    try testing.expectEqualStrings(state.surrounding.?.text, args[0].string.?);
    try testing.expectEqual(state.surrounding.?.cursor, args[1].int);
    try testing.expectEqual(state.surrounding.?.anchor, args[2].int);
    try testing.expectEqual(@as(u32, 1), word(try p.request(4)));
    const content = try p.request(5);
    try testing.expectEqual(@as(u32, 1), word(content));
    try testing.expectEqual(@as(u32, 0), word(content[4..]));
    const rect = try p.request(6);
    for ([_]u32{ 20, 30, 4, 18 }, 0..) |v, i| try testing.expectEqual(v, word(rect[i * 4 ..]));
    try testing.expectEqual(@as(usize, 0), (try p.request(7)).len);
    try testing.expectEqual(p.bytes, p.offset);
}

test "actual staged composition, exact context wire, mismatched done and recovery" {
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init();
        defer p.deinit();
        const focus = try p.enter();
        const f = try p.ime_owner.enable(p.conn, focus, state);
        try p.flush();
        try expectContext(&p, true);
        // Overwrite pending values; no event publication until done.
        try p.textEvent(2, &.{ .{ .string = "x" }, .{ .int = 0 }, .{ .int = 1 } });
        try p.textEvent(2, &.{ .{ .string = "日本" }, .{ .int = 0 }, .{ .int = 6 } });
        try p.textEvent(3, &.{.{ .string = "old" }});
        try p.textEvent(3, &.{.{ .string = "é" }});
        try p.textEvent(4, &.{ .{ .uint = 2 }, .{ .uint = 0 } });
        try testing.expect(p.ime_owner.pop() == null);
        try p.done(0); // Deliberately old serial; edits still delivered.
        const t = try p.batch();
        try testing.expectEqual(f, t.field);
        try testing.expect(!t.matched);
        try testing.expectEqualStrings("日本", t.batch.preedit.text.utf8());
        try testing.expectEqualStrings("é", t.batch.commit.utf8());
        try testing.expectEqual(@as(i32, 6), t.batch.preedit.end);
        try testing.expectEqual(@as(u32, 2), t.batch.before);
        try testing.expect(!try p.ime_owner.update(p.conn, f, state));
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);
        // Matching empty batch explicitly resets to protocol initial values.
        try p.done(1);
        try testing.expect(!try p.ime_owner.update(p.conn, f, state)); // not yet consumed
        const empty = try p.batch();
        try testing.expect(empty.matched and empty.batch.preedit.text.kind == .default and empty.batch.commit.kind == .default);
        try testing.expectEqual(@as(u32, 0), empty.batch.before);
        try testing.expect(try p.ime_owner.update(p.conn, f, state));
        try p.flush();
        try expectContext(&p, false);
        try testing.expectEqual(@as(u32, 2), p.ime_owner.serial);
        try p.textEvent(2, &.{ .{ .string = null }, .{ .int = -1 }, .{ .int = -1 } });
        try p.textEvent(3, &.{.{ .string = "" }});
        try p.done(2);
        const clear = try p.batch();
        try testing.expect(clear.matched and clear.batch.preedit.text.kind == .null and clear.batch.commit.kind == .value);
        try testing.expectEqual(@as(usize, 0), clear.batch.commit.utf8().len);
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

test "same surface field replacement drains real fence and preserves in-flight old edits" {
    var p: Peer = .{};
    try p.init();
    defer p.deinit();
    const focus = try p.enter();
    const old = try p.ime_owner.enable(p.conn, focus, state);
    try p.flush();
    try expectContext(&p, true);
    try p.ime_owner.disable(p.conn, old);
    try testing.expectError(error.ImeTransitionPending, p.ime_owner.enable(p.conn, focus, state));
    try p.flush();
    try testing.expectEqual(@as(usize, 0), (try p.request(2)).len);
    try testing.expectEqual(@as(usize, 0), (try p.request(7)).len);
    const sync = try p.next();
    try testing.expectEqual(wire.ObjectId.display, sync.header.object);
    try testing.expectEqual(@as(u16, 0), sync.header.opcode);
    const callback: wire.ObjectId = @fromBackingInt(word(sync.payload));
    try p.textEvent(3, &.{.{ .string = "old field" }});
    try p.done(1);
    try p.event(callback, &wl.Callback.interface, 0, &.{.{ .uint = 9 }});
    try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(callback) }});
    try testing.expectError(error.ImeTransitionPending, p.ime_owner.enable(p.conn, focus, state));
    const t = try p.batch();
    try testing.expectEqual(old, t.field);
    try testing.expect(!t.matched);
    try testing.expectEqualStrings("old field", t.batch.commit.utf8());
    const fresh = try p.ime_owner.enable(p.conn, focus, state);
    try testing.expect(old.occurrence != fresh.occurrence);
    try testing.expectError(error.ImeField, p.ime_owner.update(p.conn, old, state));
    try p.flush();
    try expectContext(&p, true);
    try p.textEvent(3, &.{.{ .string = "new" }});
    try p.done(3);
    try p.textEvent(1, &.{.{ .object = p.surface_id }});
    // The valid prior batch remains attributed to its old field, followed by leave.
    try testing.expectEqual(fresh, (try p.batch()).field);
    const leave = p.ime_owner.pop().?;
    try testing.expect(leave == .leave);
    try testing.expectEqual(focus, leave.leave);
    const newer = try p.enter();
    try testing.expect(newer.occurrence != focus.occurrence);
    try testing.expectError(error.ImeFocus, p.ime_owner.enable(p.conn, focus, state));
    try p.ime_owner.retire(p.conn);
    try p.flush();
    try testing.expectEqual(@as(usize, 0), (try p.request(0)).len);
    try testing.expectEqual(p.bytes, p.offset);
}

test "validate context before any request and fail closed on malformed inbound UTF8 boundaries" {
    var p: Peer = .{};
    try p.init();
    defer p.deinit();
    const focus = try p.enter();
    var bad = state;
    bad.surrounding.?.cursor = 2;
    try testing.expectError(error.ImeTextBoundary, p.ime_owner.enable(p.conn, focus, bad));
    bad = state;
    bad.content.?.hint.no_emoji = true;
    try testing.expectError(error.ImeContentType, p.ime_owner.enable(p.conn, focus, bad));
    bad = state;
    bad.rectangle.?.height = -1;
    try testing.expectError(error.ImeRectangle, p.ime_owner.enable(p.conn, focus, bad));
    try p.flush();
    try testing.expectEqual(@as(usize, 0), p.bytes);
    try testing.expectEqual(try p.ime_owner.enable(p.conn, focus, state), p.ime_owner.field.?);
    try testing.expectError(if (lib) error.ConnectionFailed else error.ImeTextBoundary, p.textEvent(2, &.{ .{ .string = "é" }, .{ .int = 1 }, .{ .int = 2 } }));
    try testing.expect(p.ime_owner.pop() == null);
    try testing.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.ImeTextBoundary);
}

test "bounded queue refuses whole new batch and serial wrap is explicit" {
    var p: Peer = .{};
    try p.init();
    defer p.deinit();
    const focus = try p.enter();
    // Seed arithmetic only: exercising 2^32 actual commits is not useful.
    p.ime_owner.serial = std.math.maxInt(u32);
    try testing.expectEqual(try p.ime_owner.enable(p.conn, focus, state), p.ime_owner.field.?);
    try testing.expectEqual(@as(u32, 0), p.ime_owner.serial);
    for (0..ime.queue_capacity) |_| try p.done(0);
    try p.textEvent(3, &.{.{ .string = "overflow" }});
    try testing.expectError(if (lib) error.ConnectionFailed else error.ImeQueueFull, p.done(0));
    try testing.expectEqual(ime.queue_capacity, p.ime_owner.count);
    for (0..ime.queue_capacity) |_| {
        const t = try p.batch();
        try testing.expect(t.matched and t.batch.commit.kind == .default);
    }
    try testing.expect(p.ime_owner.pop() == null);
    try testing.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.ImeQueueFull);
}

test "exact 4000-byte admission and oversized context refusal before emission" {
    var p: Peer = .{};
    try p.init();
    defer p.deinit();
    const focus = try p.enter();
    const maximum: [ime.max_text_bytes:0]u8 = @splat('a');
    const excess: [ime.max_text_bytes + 1:0]u8 = @splat('b');
    var input_state: ime.Context = .{ .surrounding = .{ .text = &excess, .cursor = 0, .anchor = 0 } };
    try testing.expectError(error.ImeTextLimit, p.ime_owner.enable(p.conn, focus, input_state));
    try p.flush();
    try testing.expectEqual(@as(usize, 0), p.bytes);
    input_state.surrounding = .{ .text = &maximum, .cursor = ime.max_text_bytes, .anchor = 0 };
    try testing.expectEqual(try p.ime_owner.enable(p.conn, focus, input_state), p.ime_owner.field.?);
    try p.flush();
    try testing.expectEqual(@as(usize, 0), (try p.request(1)).len);
    var args: [3]wire.Arg = undefined;
    try wire.wire.decodeArgs(try p.request(3), ti.interface.requests[3].args, &.{}, &args);
    try testing.expectEqualStrings(&maximum, args[0].string.?);
    try testing.expectEqual(@as(i32, ime.max_text_bytes), args[1].int);
    try testing.expectEqual(@as(u32, 0), word(try p.request(4)));
    try testing.expectEqual(@as(usize, 0), (try p.request(7)).len);
    try testing.expectEqual(p.bytes, p.offset);
    try p.textEvent(2, &.{ .{ .string = &maximum }, .{ .int = ime.max_text_bytes }, .{ .int = ime.max_text_bytes } });
    try p.textEvent(3, &.{.{ .string = &maximum }});
    try p.done(1);
    const t = try p.batch();
    try testing.expectEqualStrings(&maximum, t.batch.preedit.text.utf8());
    try testing.expectEqualStrings(&maximum, t.batch.commit.utf8());
    try testing.expectError(if (lib) error.ConnectionFailed else error.ImeTextLimit, p.textEvent(3, &.{.{ .string = &excess }}));
    try testing.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.ImeTextLimit);
    try testing.expect(p.ime_owner.pop() == null);
}

test "invalid UTF8 is rejected in both directions" {
    var p: Peer = .{};
    try p.init();
    defer p.deinit();
    const focus = try p.enter();
    const invalid: [:0]const u8 = "\xff";
    try testing.expectError(error.ImeTextEncoding, p.ime_owner.enable(p.conn, focus, .{ .surrounding = .{ .text = invalid, .cursor = 0, .anchor = 0 } }));
    try p.flush();
    try testing.expectEqual(@as(usize, 0), p.bytes);
    try testing.expectEqual(try p.ime_owner.enable(p.conn, focus, .{}), p.ime_owner.field.?);
    try testing.expectError(if (lib) error.ConnectionFailed else error.ImeTextEncoding, p.textEvent(3, &.{.{ .string = invalid }}));
    try testing.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.ImeTextEncoding);
}

// Exact accepted self-contained XKB fixture.
const input_keymap = "xkb_keymap { xkb_keycodes { minimum=8; maximum=255; <AC01>=38; <AC02>=39; <TAB>=23; <LFSH>=50; <LCTL>=37; }; xkb_types { type \"ONE_LEVEL\" { modifiers=None; level_name[Level1]=\"Any\"; }; type \"TWO_LEVEL\" { modifiers=Shift; map[Shift]=Level2; level_name[Level1]=\"Base\"; level_name[Level2]=\"Shift\"; }; }; xkb_compatibility {}; xkb_symbols { key <AC01> { type=\"TWO_LEVEL\", [ a, A ] }; key <AC02> { type=\"ONE_LEVEL\", [ dead_acute ] }; key <TAB> { type=\"ONE_LEVEL\", [ Tab ] }; key <LFSH> { type=\"ONE_LEVEL\", [ Shift_L ] }; key <LCTL> { type=\"ONE_LEVEL\", [ Control_L ] }; modifier_map Shift { <LFSH> }; modifier_map Control { <LCTL> }; }; };\x00";

fn takeInput(d: *Display, surface: wl.Surface, tag: std.meta.Tag(@FieldType(input.Event, "value"))) !input.Event {
    const delivery = d.input.popDeliveryFor(surface) orelse return error.MissingDelivery;
    try testing.expect(delivery == .input);
    try testing.expectEqual(tag, std.meta.activeTag(delivery.input.value));
    try testing.expectEqual(surface, delivery.input.surface);
    return delivery.input;
}

fn takeIme(d: *Display, surface: wl.Surface, tag: std.meta.Tag(ime.Event)) !ime.Event {
    const delivery = d.input.popDeliveryFor(surface) orelse return error.MissingImeDelivery;
    try testing.expect(delivery == .ime);
    try testing.expectEqual(tag, std.meta.activeTag(delivery.ime));
    try testing.expectEqual(surface, delivery.ime.surface());
    return delivery.ime;
}

fn textEnter(p: *Peer, id: wire.ObjectId, s: wl.Surface) !ime.Focus {
    try p.textEvent(0, &.{.{ .object = id }});
    return (try takeIme(p.display.?, s, .enter)).enter;
}

fn keyPair(p: *Peer, s: wl.Surface, code: u32) !input.Event {
    try p.keyEvent(code, true);
    const press = try takeInput(p.display.?, s, .key);
    try testing.expect(press.value.key.pressed);
    try p.keyEvent(code, false);
    const release = try takeInput(p.display.?, s, .key);
    try testing.expect(!release.value.key.pressed);
    return press;
}

fn noRepeat(_: input.Key) bool {
    return false;
}

test "integrated optional late manager, XKB composition, raw key ordering and repeat cancellation" {
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.initDisplay(true, false);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "other-seat");
        try testing.expect(d.input.selected == null and d.input.text_input == null);
        try p.addSeat(21, "seat0");
        try testing.expect(d.input.text_input == null and d.input.imeFocus() == null);
        try p.lateManager();
        try testing.expect(p.text_id != .null and d.input.text_input.?.object != null);
        const s = try p.top();
        try p.keymap();
        try p.keyEnter(s.wire_id);
        try testing.expectEqual(@as(u32, 2), (try takeInput(d, s.surface.surface, .keyboard_enter)).value.keyboard_enter);
        const dead = try keyPair(&p, s.surface.surface, 31);
        try testing.expect(dead.value.key.compose_consumed and dead.value.key.text_len == 0);
        const focus = try textEnter(&p, s.wire_id, s.surface.surface);
        const field = try d.enableIme(focus, state);
        try p.flush();
        try expectContext(&p, true);
        // Text-input focus clears prior local dead-key state. A forwarded
        // ordinary key is still translated and retains exact field context.
        try p.keyEvent(30, true);
        const press = try takeInput(d, s.surface.surface, .key);
        try testing.expectEqualStrings("a", press.value.key.utf8());
        try testing.expectEqual(field.occurrence, press.value.key.ime_field);
        try testing.expect(try d.armRepeat(press, 100, 100));
        try testing.expect(d.repeatDeadline() != null);
        try p.textEvent(2, &.{ .{ .string = "日" }, .{ .int = 0 }, .{ .int = 3 } });
        try p.textEvent(3, &.{.{ .string = "é" }});
        try testing.expect(d.input.popDeliveryFor(s.surface.surface) == null);
        try p.done(1);
        try p.keyEvent(30, false);
        try testing.expect(d.input.popFor(s.surface.surface) == null);
        const batch = (try takeIme(d, s.surface.surface, .transaction)).transaction;
        try testing.expectEqual(field, batch.field);
        try testing.expect(batch.matched);
        try testing.expectEqualStrings("日", batch.batch.preedit.text.utf8());
        try testing.expectEqualStrings("é", batch.batch.commit.utf8());
        const release = try takeInput(d, s.surface.surface, .key);
        try testing.expect(!release.value.key.pressed and release.value.key.ime_field == field.occurrence);
        try testing.expect(d.repeatDeadline() == null and !try d.armRepeat(press, 100, 100));
        try testing.expect(!try d.advanceRepeat(std.math.maxInt(u64), noRepeat));
        // Enable is not proof of a provider grab; actual local compose
        // still handles keys delivered through wl_keyboard.
        try testing.expect((try keyPair(&p, s.surface.surface, 31)).value.key.compose_consumed);
        const composed = try keyPair(&p, s.surface.surface, 30);
        try testing.expectEqualStrings("á", composed.value.key.utf8());
        try testing.expect(composed.value.key.compose_consumed and composed.value.key.ime_field == field.occurrence);
        const text_object = d.input.text_input.?.object.?;
        const old_keyboard = d.input.keyboard.?;
        try p.event(p.seat_id, &wl.Seat.interface, 0, &.{.{ .uint = 0 }});
        try testing.expectEqual(s.surface.surface, (try takeInput(d, s.surface.surface, .keyboard_leave)).surface);
        try testing.expect(d.input.keyboard == null and d.input.state == null);
        try testing.expectEqual(text_object, d.input.text_input.?.object.?);
        try testing.expectEqual(field, d.input.text_input.?.field.?);
        try p.consumeRequests();
        try p.event(p.seat_id, &wl.Seat.interface, 0, &.{.{ .uint = 2 }});
        try p.flush();
        try p.readDevices();
        try testing.expect(d.input.keyboard.?.stamp != old_keyboard.stamp);
        try testing.expectEqual(text_object, d.input.text_input.?.object.?);
        try p.keymap();
        try p.keyEnter(s.wire_id);
        try testing.expectEqual(@as(u32, 2), (try takeInput(d, s.surface.surface, .keyboard_enter)).value.keyboard_enter);
        const recovered = try keyPair(&p, s.surface.surface, 30);
        try testing.expectEqualStrings("a", recovered.value.key.utf8());
        try testing.expectEqual(field.occurrence, recovered.value.key.ime_field);
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

test "integrated surface retirement purges only its queued IME facts and ignores zombie focus references" {
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.initDisplay(true, true);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "seat0");
        const a = try p.top();
        const b = try p.top();
        const non_editor = try p.makeSurface(.{ .layer = .{
            .namespace = "ime-ineligible",
            .level = .overlay,
            .anchor = .{},
            .exclusive_zone = -1,
            .keyboard = .none,
            .margin = .{ 0, 0, 0, 0 },
        } });
        try p.textEvent(0, &.{.{ .object = non_editor.wire_id }});
        try testing.expect(d.input.imeFocus() == null and d.input.popDeliveryFor(non_editor.surface.surface) == null);
        try p.textEvent(1, &.{.{ .object = non_editor.wire_id }});
        try non_editor.surface.destroy();
        try p.consumeRequests();
        const a_surface = a.surface.surface;
        const a_focus = try textEnter(&p, a.wire_id, a_surface);
        try testing.expectEqual(try d.enableIme(a_focus, state), d.input.text_input.?.field.?);
        try p.consumeRequests();
        try p.textEvent(3, &.{.{ .string = "old" }});
        try p.done(1);
        try p.textEvent(1, &.{.{ .object = a.wire_id }});
        try p.textEvent(0, &.{.{ .object = b.wire_id }});
        try testing.expectEqual(@as(usize, 3), d.input.text_input.?.count);
        try a.surface.destroy();
        try p.consumeRequests();
        try testing.expect(d.input.popDeliveryFor(a_surface) == null);
        try testing.expectEqual(@as(usize, 1), d.input.text_input.?.count);
        const b_focus = (try takeIme(d, b.surface.surface, .enter)).enter;
        try testing.expectError(error.ImeFocus, d.enableIme(a_focus, state));
        const field = try d.enableIme(b_focus, state);
        try p.consumeRequests();
        // Old surface still exists as a wire tombstone, not a usable target.
        try p.textEvent(1, &.{.{ .object = a.wire_id }});
        try p.textEvent(0, &.{.{ .object = a.wire_id }});
        try testing.expectEqual(b_focus, d.input.imeFocus().?);
        try testing.expectEqual(field, d.input.text_input.?.field.?);
        try testing.expectEqual(@as(usize, 0), d.input.text_input.?.count);
        try p.textEvent(3, &.{.{ .string = "new" }});
        try p.done(2);
        try p.textEvent(2, &.{ .{ .string = "日" }, .{ .int = 0 }, .{ .int = 3 } });
        const b_surface = b.surface.surface;
        try b.surface.destroy();
        try testing.expect(d.input.popDeliveryFor(b_surface) == null and d.input.imeFocus() == null);
        try testing.expect(d.input.imeTransitionPending());
        try p.flush();
        try testing.expectEqual(@as(usize, 0), (try p.request(2)).len);
        try testing.expectEqual(@as(usize, 0), (try p.request(7)).len);
        const sync = try p.next();
        try testing.expectEqual(wire.ObjectId.display, sync.header.object);
        try testing.expectEqual(@as(u16, 0), sync.header.opcode);
        const cb: wire.ObjectId = @fromBackingInt(word(sync.payload));
        try p.consumeRemaining();
        try p.done(2);
        try p.textEvent(1, &.{.{ .object = b.wire_id }});
        try p.fence(cb);
        try testing.expect(!d.input.imeTransitionPending());
        try testing.expect(d.input.text_input.?.count == 0 and d.input.text_input.?.field == null);
        // Actual NULL on a nonnullable wire argument is not a zombie.
        const words = [_]u32{ @backingInt(p.text_id), 12 << 16, 0 };
        try proof.sendFragment(p.fd, std.mem.asBytes(&words), &.{});
        try testing.expectError(if (lib) error.LibwaylandError else error.NullArgument, p.advance());
        try testing.expect(d.conn.failure() != null);
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

test "integrated seat removal retires outstanding fence and new seat gets fresh object and field" {
    const baseline = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.initDisplay(true, true);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "seat0");
        const s = try p.top();
        const focus = try textEnter(&p, s.wire_id, s.surface.surface);
        const field = try d.enableIme(focus, state);
        const old_text = d.input.text_input.?.object.?;
        const old_seat = d.input.selected.?;
        const old_wire = p.text_id;
        try p.consumeRequests();
        try d.disableIme(field);
        try p.flush();
        try testing.expectEqual(@as(usize, 0), (try p.request(2)).len);
        try testing.expectEqual(@as(usize, 0), (try p.request(7)).len);
        const sync = try p.next();
        const cb: wire.ObjectId = @fromBackingInt(word(sync.payload));
        try p.textEvent(3, &.{.{ .string = "last" }});
        try p.done(1);
        try p.event(p.registry_id, &wl.Registry.interface, 1, &.{.{ .uint = 20 }});
        try testing.expect(d.input.selected == null and d.input.text_input.?.object == null);
        try testing.expect(!d.input.imeTransitionPending());
        const last = (try takeIme(d, s.surface.surface, .transaction)).transaction;
        try testing.expectEqual(field, last.field);
        try testing.expect(!last.matched);
        try testing.expectEqualStrings("last", last.batch.commit.utf8());
        const leave = (try takeIme(d, s.surface.surface, .leave)).leave;
        try testing.expectEqual(focus, leave);
        try p.flush();
        try testing.expectEqual(@as(usize, 0), (try p.request(0)).len);
        try p.consumeRemaining();
        try p.fence(cb); // old callback is now a zombie
        try p.textEvent(3, &.{.{ .string = "stale" }});
        try p.done(2);
        try p.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(old_wire) }});
        try p.addSeat(21, "seat0");
        try testing.expect(d.input.selected.?.stamp != old_seat.stamp);
        try testing.expect(d.input.text_input.?.object.?.stamp != old_text.stamp);
        try testing.expectEqual(@as(u32, 0), d.input.text_input.?.serial);
        const fresh = try textEnter(&p, s.wire_id, s.surface.surface);
        try testing.expect(fresh.occurrence != focus.occurrence);
        const next_field = try d.enableIme(fresh, state);
        try testing.expect(next_field.occurrence != field.occurrence);
        try testing.expectError(error.ImeFocus, d.updateIme(field, state));
        try p.consumeRequests();
        try p.textEvent(3, &.{.{ .string = "fresh" }});
        try p.done(1);
        const t = (try takeIme(d, s.surface.surface, .transaction)).transaction;
        try testing.expect(t.matched and t.field.occurrence == next_field.occurrence);
        try testing.expectEqualStrings("fresh", t.batch.commit.utf8());
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

test "integrated disabled storage absent and bound manager removal explicit" {
    {
        var p: Peer = .{};
        try p.initDisplay(false, true);
        defer p.deinit();
        try p.addSeat(20, "seat0");
        try testing.expect(p.display.?.input.text_input == null and p.display.?.input.ime_manager == null and p.text_id == .null);
        try p.event(p.registry_id, &wl.Registry.interface, 1, &.{.{ .uint = 5 }});
        try testing.expect(p.conn.failure() == null);
    }
    {
        var p: Peer = .{};
        try p.initDisplay(true, true);
        defer p.deinit();
        try p.addSeat(20, "seat0");
        try testing.expectError(if (lib) error.ConnectionFailed else error.ImeManagerRemoved, p.event(p.registry_id, &wl.Registry.interface, 1, &.{.{ .uint = 5 }}));
        try testing.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.ImeManagerRemoved);
    }
}

test "integrated ordinary and IME capacity refusals do not orphan either queue" {
    {
        var p: Peer = .{};
        try p.initDisplay(true, true);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "seat0");
        const s = try p.top();
        const focus = try textEnter(&p, s.wire_id, s.surface.surface);
        try testing.expectEqual(try d.enableIme(focus, state), d.input.text_input.?.field.?);
        try p.consumeRequests();
        try p.keymap();
        try p.keyEnter(s.wire_id);
        try testing.expectEqual(@as(u32, 2), (try takeInput(d, s.surface.surface, .keyboard_enter)).value.keyboard_enter);
        for (0..input.max_events / 2) |_| {
            try p.keyEvent(30, true);
            try p.keyEvent(30, false);
        }
        try p.textEvent(3, &.{.{ .string = "overflow" }});
        try testing.expectError(if (lib) error.ConnectionFailed else error.InputOverflow, p.done(1));
        try testing.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.InputOverflow);
        try testing.expectEqual(@as(usize, 0), d.input.text_input.?.count);
        try testing.expectEqual(input.max_events, d.input.count);
        for (0..input.max_events) |i| {
            const e = try takeInput(d, s.surface.surface, .key);
            try testing.expectEqual(i % 2 == 0, e.value.key.pressed);
        }
        try testing.expect(d.input.popDeliveryFor(s.surface.surface) == null);
    }
    {
        var p: Peer = .{};
        try p.initDisplay(true, true);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "seat0");
        const s = try p.top();
        const focus = try textEnter(&p, s.wire_id, s.surface.surface);
        try testing.expectEqual(try d.enableIme(focus, state), d.input.text_input.?.field.?);
        try p.consumeRequests();
        for (0..ime.queue_capacity) |_| try p.done(1);
        try p.textEvent(3, &.{.{ .string = "overflow" }});
        try testing.expectError(if (lib) error.ConnectionFailed else error.ImeQueueFull, p.done(1));
        try testing.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.ImeQueueFull);
        try testing.expectEqual(ime.queue_capacity, d.input.count);
        try testing.expectEqual(ime.queue_capacity, d.input.text_input.?.count);
        for (0..ime.queue_capacity) |_| {
            const e = (try takeIme(d, s.surface.surface, .transaction)).transaction;
            try testing.expect(e.matched and e.batch.commit.kind == .default);
        }
        try testing.expect(d.input.popDeliveryFor(s.surface.surface) == null and d.input.text_input.?.count == 0);
    }
    std.debug.print("bounded input owner {d} bytes, input event {d}, optional IME owner {d}, delivery {d}\n", .{ @sizeOf(window.InputOwner), @sizeOf(input.Event), @sizeOf(ime.TextInputSession(client)), @sizeOf(input.Delivery) });
}

test "integrated display constructor allocation refusals retire exact socket and domain" {
    const before = try proof.fdCount();
    var completed = false;
    var failed_after_transfer: usize = 0;
    for (0..64) |index| {
        const pair = try proof.sockets();
        defer @import("resources").closeOwned(pair[1]);
        var source = pair[0];
        defer if (source >= 0) @import("resources").closeOwned(source);
        var domain = client.Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("constructor test domain retirement: {t}", .{err});
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        const result = Display.adopt(failing.allocator(), &domain, &source, .{
            .surfaces = 1,
            .buffers_per_surface = 2,
            .max_side = 128,
            .max_buffer_bytes = 4096,
            .mapped_bytes = 8192,
            .seat_name = "seat0",
            .compose_locale = "C.UTF-8",
            .ime = true,
            .activation = true,
        });
        if (result) |display| {
            try testing.expectEqual(@as(wire.Fd, -1), source);
            try testing.expectEqual(@as(usize, 1), domain.count);
            try display.destroy();
            try testing.expectEqual(@as(usize, 0), domain.count);
            try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(pair[0], linux.F.GETFD, 0)));
            completed = true;
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 0), domain.count);
            if (source < 0) {
                failed_after_transfer += 1;
                try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(pair[0], linux.F.GETFD, 0)));
            } else {
                try testing.expectEqual(pair[0], source);
                try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(source, linux.F.GETFD, 0)));
            }
        }
    }
    try testing.expect(completed and failed_after_transfer > 0);
    try testing.expectEqual(before, try proof.fdCount());
}

test "attention is optional serial-free coalesced and never reports focus success" {
    const before = try proof.fdCount();
    {
        for ([_]bool{ false, true }) |enabled| {
            var p: Peer = .{ .activation_requested = enabled, .activation_advertised = !enabled };
            try p.initDisplay(false, false);
            defer p.deinit();
            const d = p.display.?;
            const target = try p.top();
            try testing.expect(!d.activationAvailable());
            try testing.expectError(error.ActivationUnavailable, d.requestAttention(target.surface.surface));
        }
        var p: Peer = .{ .activation_requested = true, .activation_advertised = true };
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "seat0");
        const origin = try p.top();
        const target = try p.top();
        try p.keyEnter(origin.wire_id);
        const id = try d.requestAttention(target.surface.surface);
        const token = try p.activationRequest(null);
        try testing.expectEqual(id, try d.requestAttention(target.surface.surface));
        try testing.expectEqual(window.ActivationPhase.pending, d.activationStatus().?.phase);
        try testing.expect(d.activationDeadline() != null);
        try testing.expectError(error.ActivationPending, d.requestAttention(origin.surface.surface));
        try p.activationDone(token, "opaque-fixture-token", target.wire_id);
        try testing.expectEqual(window.ActivationPhase.submitted, d.activationStatus().?.phase);
        try testing.expect(d.activationDeadline() == null);
        try testing.expectEqual(origin.surface.surface, d.input.keyboard_focus.?);
        try testing.expectError(error.StaleActivation, d.cancelActivation(id));

        const focused = try d.requestAttention(origin.surface.surface);
        try testing.expectEqual(window.ActivationPhase.suppressed, d.activationStatus().?.phase);
        try testing.expect(id.sequence != focused.sequence);
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);

        // Focus can change while a token is outstanding. Consume only
        // the token destructor, not a request to activate the new focus.
        const next = try d.requestAttention(target.surface.surface);
        const next_token = try p.activationRequest(null);
        try p.event(p.keyboard_id, &wl.Keyboard.interface, 2, &.{ .{ .uint = 10 }, .{ .object = origin.wire_id } });
        try p.keyEnter(target.wire_id);
        try p.activationDone(next_token, "unused-token", null);
        try testing.expectEqual(next, d.activationStatus().?.id);
        try testing.expectEqual(window.ActivationPhase.suppressed, d.activationStatus().?.phase);

        // Empty and excessive token values are not activated.
        const oversized: [513:0]u8 = @splat('x');
        for ([_][:0]const u8{ "", &oversized }) |value| {
            const refused = try d.requestAttention(origin.surface.surface);
            const pending = try p.activationRequest(null);
            try p.activationDone(pending, value, null);
            try testing.expectEqual(refused, d.activationStatus().?.id);
            try testing.expectEqual(window.ActivationPhase.refused_token, d.activationStatus().?.phase);
        }
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "activation uses exact delivered recent press and rechecks origin at completion" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{ .activation_requested = true, .activation_advertised = true };
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "seat0");
        const origin = try p.top();
        const target = try p.top();
        try p.keymap();
        try p.keyEnter(origin.wire_id);
        const entered = try takeInput(d, origin.surface.surface, .keyboard_enter);
        try testing.expect(entered.activationTrigger() == null);
        try p.keyEvent(30, true);
        const queued = d.input.queue[d.input.count - 1].activationTrigger().?;
        try testing.expectError(error.StaleActivationTrigger, d.requestActivation(target.surface.surface, queued));
        const delivered = try takeInput(d, origin.surface.surface, .key);
        const trigger = delivered.activationTrigger().?;
        try testing.expectEqual(queued, trigger);
        const press = d.input.activation_press.?;
        try testing.expectError(error.StaleActivationTrigger, d.input.checkActivation(trigger, press.received_ns + 5 * std.time.ns_per_s));
        var forged = trigger;
        forged.ticket += 1;
        try testing.expectError(error.StaleActivationTrigger, d.requestActivation(target.surface.surface, forged));
        const id = try d.requestActivation(target.surface.surface, trigger);
        const token = try p.activationRequest(origin.wire_id);
        try testing.expectError(error.StaleActivationTrigger, d.requestActivation(target.surface.surface, trigger));
        try p.keyEvent(30, false);
        const release = try takeInput(d, origin.surface.surface, .key);
        try testing.expect(release.activationTrigger() == null);
        try p.activationDone(token, "valid-for-fixture", target.wire_id);
        try testing.expectEqual(id, d.activationStatus().?.id);
        try testing.expectEqual(window.ActivationPhase.submitted, d.activationStatus().?.phase);

        try p.keyEvent(30, true);
        const new_press = try takeInput(d, origin.surface.surface, .key);
        const stale = try d.requestActivation(target.surface.surface, new_press.activationTrigger().?);
        const stale_token = try p.activationRequest(origin.wire_id);
        // Re-entering the same source surface changes its focus occurrence.
        try p.event(p.keyboard_id, &wl.Keyboard.interface, 2, &.{ .{ .uint = 12 }, .{ .object = origin.wire_id } });
        try p.keyEnter(origin.wire_id);
        try p.activationDone(stale_token, "old-focus-token", null);
        try testing.expectEqual(stale, d.activationStatus().?.id);
        try testing.expectEqual(window.ActivationPhase.stale_origin, d.activationStatus().?.phase);
        try testing.expect(d.conn.failure() == null);
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "pending activation expires cancels and retires with target or manager" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{ .activation_requested = true, .activation_advertised = true };
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        const target = try p.top();
        const id = try d.requestAttention(target.surface.surface);
        const token = try p.activationRequest(null);
        // Exercise the actual five-second monotonic deadline without
        // spinning, using the caller's own absolute wait.
        const deadline = d.activationDeadline().?;
        var fds: [0]linux.pollfd = .{};
        while (try client.wait.until(&fds, deadline) == .interrupted) {}
        try d.serviceActivation();
        try testing.expectEqual(window.ActivationPhase.expired, d.activationStatus().?.phase);
        try p.flush();
        const destroy = try p.next();
        try testing.expectEqual(token, destroy.header.object);
        try testing.expectEqual(@as(u16, 4), destroy.header.opcode);
        try testing.expectEqual(p.bytes, p.offset);
        try p.event(token, &xdg.ActivationTokenV1.interface, 0, &.{.{ .string = "late-token" }});
        try testing.expectEqual(window.ActivationPhase.expired, d.activationStatus().?.phase);
        const next = try d.requestAttention(target.surface.surface);
        const pending = try p.activationRequest(null);
        try testing.expectError(error.StaleActivation, d.cancelActivation(id));
        try d.cancelActivation(next);
        try p.flush();
        const cancelled = try p.next();
        try testing.expectEqual(pending, cancelled.header.object);
        try testing.expectEqual(@as(u16, 4), cancelled.header.opcode);
        try testing.expectEqual(p.bytes, p.offset);
        try p.event(pending, &xdg.ActivationTokenV1.interface, 0, &.{.{ .string = "late-cancelled" }});
        try testing.expectEqual(window.ActivationPhase.cancelled, d.activationStatus().?.phase);
        const third = try d.requestAttention(target.surface.surface);
        const retired = try p.activationRequest(null);
        const old_surface = target.surface.surface;
        try target.surface.destroy();
        try p.consumeRequests();
        try p.event(retired, &xdg.ActivationTokenV1.interface, 0, &.{.{ .string = "retired-target" }});
        try testing.expectEqual(third, d.activationStatus().?.id);
        try testing.expectEqual(window.ActivationPhase.cancelled, d.activationStatus().?.phase);
        try testing.expectError(error.InvalidActivationTarget, d.requestAttention(old_surface));
        const replacement = try p.top();
        const fourth = try d.requestAttention(replacement.surface.surface);
        const removed = try p.activationRequest(null);
        try p.event(p.registry_id, &wl.Registry.interface, 1, &.{.{ .uint = 8 }});
        try p.flush();
        const token_destroy = try p.next();
        try testing.expectEqual(removed, token_destroy.header.object);
        try testing.expectEqual(@as(u16, 4), token_destroy.header.opcode);
        const manager_destroy = try p.next();
        try testing.expectEqual(p.activation_id, manager_destroy.header.object);
        try testing.expectEqual(@as(u16, 0), manager_destroy.header.opcode);
        try testing.expectEqual(p.bytes, p.offset);
        try testing.expectEqual(fourth, d.activationStatus().?.id);
        try testing.expectEqual(window.ActivationPhase.cancelled, d.activationStatus().?.phase);
        try p.global(9, "xdg_activation_v1", 1);
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);
        try testing.expect(!d.activationAvailable());
        try testing.expectError(error.ActivationUnavailable, d.requestAttention(replacement.surface.surface));
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "attention queue refusal preserves preflight and partial requests poison" {
    const before = try proof.fdCount();
    for ([_]bool{ false, true }) |completion| {
        var p: Peer = .{ .activation_requested = true, .activation_advertised = true, .transport_limits = .{ .incoming_bytes = 4096, .outgoing_bytes = 4096 } };
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        const target = try p.top();
        if (completion) {
            const id = try d.requestAttention(target.surface.surface);
            const token = try p.activationRequest(null);
            // 4072 bytes leave room for activate("x")(20), but
            // not the subsequent eight-byte token destructor.
            for (0..169) |_| try target.surface.surface.damageBuffer(d.conn.requests(), 0, 0, 1, 1);
            try target.surface.surface.offset(d.conn.requests(), 0, 0);
            try testing.expectError(if (lib) error.ConnectionFailed else error.CapacityExceeded, p.event(token, &xdg.ActivationTokenV1.interface, 0, &.{.{ .string = "x" }}));
            try testing.expectEqual(id, d.activationStatus().?.id);
            try testing.expectEqual(window.ActivationPhase.connection_failed, d.activationStatus().?.phase);
            try testing.expect(d.activationDeadline() == null);
        } else {
            // 4080 permits the token constructor but not commit.
            // First test a full-queue constructor refusal, then the
            // partial compound admission after flushing it.
            for (0..170) |_| try target.surface.surface.damageBuffer(d.conn.requests(), 0, 0, 1, 1);
            try target.surface.surface.offset(d.conn.requests(), 0, 0);
            try testing.expectError(error.CapacityExceeded, d.requestAttention(target.surface.surface));
            try testing.expect(d.activationStatus() == null and d.conn.failure() == null);
            try p.consumeRequests();
            for (0..170) |_| try target.surface.surface.damageBuffer(d.conn.requests(), 0, 0, 1, 1);
            try testing.expectError(error.CapacityExceeded, d.requestAttention(target.surface.surface));
            try testing.expect(d.activationStatus() == null);
        }
        try testing.expect(d.conn.failure() != null);
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "toplevel lifecycle emits exact XDG v1 requests and observed state stays configure-owned" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        const large: [window.max_title_bytes + 1:0]u8 = @splat('x');
        const initial = d.conn.failure();
        try testing.expectError(error.TitleLimit, Surface.create(d, .{ .width = 16, .height = 16 }, .{ .toplevel = .{ .title = &large, .app_id = "invalid" } }));
        try testing.expectError(error.InvalidTitle, Surface.create(d, .{ .width = 16, .height = 16 }, .{ .toplevel = .{ .title = "bad\x00title", .app_id = "invalid" } }));
        try testing.expectEqual(initial, d.conn.failure());
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);
        const top = try p.top();
        const s = top.surface;
        try testing.expectError(error.InvalidTitle, s.setTitle("\xff"));
        try testing.expectError(error.InvalidTitle, s.setTitle("bad\x00title"));
        try testing.expectError(error.TitleLimit, s.setTitle(&large));
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);
        try s.setTitle("Howl λ");
        try s.setMaximized(true);
        try s.setFullscreen(true);
        try s.minimize();
        try testing.expectEqual(window.ToplevelState{}, s.toplevel_state);
        try p.flush();
        const title = try p.next();
        try testing.expectEqual(top.top_id, title.header.object);
        try testing.expectEqual(@as(u16, 2), title.header.opcode);
        try testing.expectEqual(@as(u32, "Howl λ".len + 1), word(title.payload));
        try testing.expectEqualStrings("Howl λ\x00", title.payload[4..][0.."Howl λ\x00".len]);
        try p.topRequest(top, 9, &.{});
        try p.topRequest(top, 11, &.{0});
        try p.topRequest(top, 13, &.{});
        try testing.expectEqual(p.bytes, p.offset);
        try p.configureTop(top, &.{ 1, 2, 4 });
        try testing.expectEqual(window.ToplevelState{}, s.toplevel_state);
        try p.ackTop(top, 20);
        try testing.expect(s.toplevel_state.maximized and s.toplevel_state.fullscreen and s.toplevel_state.activated);
        try s.setFullscreen(false);
        try s.setMaximized(false);
        try testing.expect(s.toplevel_state.maximized and s.toplevel_state.fullscreen);
        try p.flush();
        try p.topRequest(top, 12, &.{});
        try p.topRequest(top, 10, &.{});
        try testing.expectEqual(p.bytes, p.offset);
        try p.configureTop(top, &.{3});
        try testing.expect(!s.toplevel_state.resizing);
        try p.ackTop(top, 21);
        try testing.expect(!s.toplevel_state.maximized and !s.toplevel_state.fullscreen and s.toplevel_state.resizing);
        const layer = try p.makeSurface(.{ .layer = .{ .namespace = "test", .level = .overlay, .anchor = .{}, .exclusive_zone = 0, .keyboard = .none, .margin = @splat(0) } });
        try testing.expectError(error.RoleUnavailable, layer.surface.setTitle("not a top"));
        try testing.expectError(error.RoleUnavailable, layer.surface.setMaximized(true));
        try testing.expectError(error.RoleUnavailable, layer.surface.setFullscreen(true));
        try testing.expectError(error.RoleUnavailable, layer.surface.minimize());
        try p.event(top.top_id, &xdg.Toplevel.interface, 1, &.{});
        try testing.expect(s.closed);
        try testing.expectError(error.SurfaceClosed, s.setTitle("closed"));
        try testing.expectError(error.SurfaceClosed, s.setMaximized(true));
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "toplevel move and resize consume one delivered active pointer grab, without clipboard or keyboard focus" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{ .pointer_requested = true };
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        try p.addSeat(20, "seat0");
        const a = try p.top();
        const b = try p.top();
        try testing.expectError(error.NotConfigured, a.surface.requestMove(.{ .surface = a.surface.surface, .ticket = 1 }));
        try p.configureTop(a, &.{});
        try p.ackTop(a, 10);
        try p.configureTop(b, &.{});
        try p.ackTop(b, 11);
        try testing.expect(d.input.keyboard_focus == null);
        try p.pointerEnter(a, 20);
        p.drainInput(a);
        try p.pointerButton(21, 272, true);
        const staged = d.input.pending[d.input.pending_count - 1].toplevelTrigger().?;
        try testing.expectError(error.StaleToplevelTrigger, a.surface.requestMove(staged));
        try p.pointerFrame();
        try testing.expectError(error.StaleToplevelTrigger, a.surface.requestMove(staged));
        const fact = try p.deliveredPress(a);
        const trigger = fact.toplevelTrigger().?;
        try testing.expectEqual(staged, trigger);
        try testing.expect(fact.dragTrigger() == null);
        try testing.expectError(error.StaleToplevelTrigger, b.surface.requestMove(trigger));
        try testing.expectError(error.StaleToplevelTrigger, a.surface.requestMove(.{ .surface = a.surface.surface, .ticket = trigger.ticket + 1 }));
        try testing.expectError(error.InvalidResizeEdge, a.surface.requestResize(trigger, .none));
        try testing.expectError(error.InvalidResizeEdge, a.surface.requestResize(trigger, @fromBackingInt(@intCast(3))));
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);
        try a.surface.requestMove(trigger);
        try testing.expectError(error.StaleToplevelTrigger, a.surface.requestResize(trigger, .right));
        try p.flush();
        try p.topRequest(a, 5, &.{ @backingInt(p.seat_id), 21 });
        try testing.expectEqual(p.bytes, p.offset);
        try p.pointerButton(22, 272, false);
        try p.pointerFrame();
        p.drainInput(a);
        for ([_]window.ResizeEdge{ .top, .bottom, .left, .top_left, .bottom_left, .right, .top_right, .bottom_right }, 0..) |edge, i| {
            const serial: u32 = @intCast(30 + i * 2);
            try p.pointerButton(serial, 272, true);
            try p.pointerFrame();
            const next = (try p.deliveredPress(a)).toplevelTrigger().?;
            try a.surface.requestResize(next, edge);
            try p.flush();
            try p.topRequest(a, 6, &.{ @backingInt(p.seat_id), serial, @backingInt(edge) });
            try testing.expectEqual(p.bytes, p.offset);
            try p.pointerButton(serial + 1, 272, false);
            try p.pointerFrame();
            p.drainInput(a);
        }
        // Release before delivery revokes the queued candidate.
        try p.pointerButton(50, 272, true);
        try p.pointerFrame();
        try p.pointerButton(51, 272, false);
        try p.pointerFrame();
        const released = (try p.deliveredPress(a)).toplevelTrigger().?;
        try testing.expectError(error.StaleToplevelTrigger, a.surface.requestMove(released));
        p.drainInput(a);
        try p.pointerButton(52, 272, true);
        try p.pointerFrame();
        const chord = (try p.deliveredPress(a)).toplevelTrigger().?;
        try p.pointerButton(53, 273, true);
        try p.pointerFrame();
        try p.pointerButton(54, 273, false);
        try p.pointerFrame();
        try testing.expectError(error.StaleToplevelTrigger, a.surface.requestMove(chord));
        try p.pointerButton(55, 272, false);
        try p.pointerFrame();
        p.drainInput(a);
        try p.pointerButton(56, 272, true);
        try p.pointerFrame();
        const stale = (try p.deliveredPress(a)).toplevelTrigger().?;
        try p.pointerEnter(b, 57);
        try testing.expectError(error.StaleToplevelTrigger, a.surface.requestMove(stale));
        try testing.expectError(error.StaleToplevelTrigger, b.surface.requestMove(stale));
        p.drainInput(b);
        try p.pointerButton(58, 300, true);
        try p.pointerButton(59, 300, false);
        try p.pointerButton(60, 272, true);
        try p.pointerFrame();
        while (d.input.popFor(b.surface.surface)) |event| try testing.expect(event.toplevelTrigger() == null);
        try p.pointerEnter(b, 61);
        p.drainInput(b);
        try p.pointerButton(62, 272, true);
        try p.pointerFrame();
        const retired = (try p.deliveredPress(b)).toplevelTrigger().?;
        const old_pointer = p.pointer_id;
        try p.event(p.seat_id, &wl.Seat.interface, 0, &.{.{ .uint = 2 }});
        try testing.expectError(error.StaleToplevelTrigger, b.surface.requestMove(retired));
        try p.flush();
        const release = try p.next();
        try testing.expectEqual(old_pointer, release.header.object);
        try testing.expectEqual(@as(u16, 1), release.header.opcode);
        try p.consumeRemaining();
        // The pointer's ordered destruction fence may be pending on
        // the C transport; the old grab is invalid immediately.
        try p.event(b.top_id, &xdg.Toplevel.interface, 1, &.{});
        try testing.expectError(error.SurfaceClosed, b.surface.requestMove(retired));
        try p.flush();
        try testing.expectEqual(@as(usize, 0), p.bytes);
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "toplevel and drag share grab consumption but clipboard lease changes do not revoke chrome" {
    var p: Peer = .{ .clipboard = true, .pointer_requested = true };
    try p.initDisplay(false, false);
    defer p.deinit();
    const d = p.display.?;
    try p.addSeat(20, "seat0");
    const a = try p.top();
    try p.configureTop(a, &.{});
    try p.ackTop(a, 10);
    const lease = try d.claimDataDevice(.clipboard);
    try p.pointerEnter(a, 20);
    p.drainInput(a);
    try p.pointerButton(21, 272, true);
    try p.pointerFrame();
    const first = try p.deliveredPress(a);
    try a.surface.requestMove(first.toplevelTrigger().?);
    try testing.expectError(error.StaleDragTrigger, d.checkDragTrigger(lease, first.dragTrigger().?));
    try p.flush();
    try p.topRequest(a, 5, &.{ @backingInt(p.seat_id), 21 });
    try testing.expectEqual(p.bytes, p.offset);
    try p.pointerButton(22, 272, false);
    try p.pointerFrame();
    p.drainInput(a);
    try p.pointerButton(23, 272, true);
    try p.pointerFrame();
    const second = try p.deliveredPress(a);
    try testing.expectEqual(@as(u32, 23), try d.takeDragSerial(lease, second.dragTrigger().?));
    try testing.expectError(error.StaleToplevelTrigger, a.surface.requestMove(second.toplevelTrigger().?));
    try p.pointerButton(24, 272, false);
    try p.pointerFrame();
    p.drainInput(a);
    try p.pointerButton(25, 272, true);
    try p.pointerFrame();
    const third = try p.deliveredPress(a);
    try d.releaseDataDevice(.clipboard, lease);
    const replacement = try d.claimDataDevice(.clipboard);
    try testing.expectError(error.StaleDragTrigger, d.checkDragTrigger(replacement, third.dragTrigger().?));
    try a.surface.requestMove(third.toplevelTrigger().?);
    try p.flush();
    try p.topRequest(a, 5, &.{ @backingInt(p.seat_id), 25 });
    try testing.expectEqual(p.bytes, p.offset);
    try d.releaseDataDevice(.clipboard, replacement);
}

test "bounded outgoing request refusal preserves the exact unconsumed toplevel grab" {
    var p: Peer = .{ .pointer_requested = true, .transport_limits = .{ .incoming_bytes = 4096, .outgoing_bytes = 4096 } };
    try p.initDisplay(false, false);
    defer p.deinit();
    const a = try p.top();
    try p.configureTop(a, &.{});
    try p.ackTop(a, 10);
    try p.addSeat(20, "seat0");
    try p.pointerEnter(a, 20);
    p.drainInput(a);
    try p.pointerButton(21, 272, true);
    try p.pointerFrame();
    const trigger = (try p.deliveredPress(a)).toplevelTrigger().?;
    // Maximum admitted title occupies the complete 4096-byte queue.
    const title: [window.max_title_bytes:0]u8 = @splat('x');
    try a.surface.setTitle(&title);
    try testing.expectError(error.CapacityExceeded, a.surface.requestMove(trigger));
    try p.flush();
    const request = try p.next();
    try testing.expectEqual(@as(u16, 2), request.header.opcode);
    try testing.expectEqual(@as(u16, 4096), request.header.size);
    try testing.expectEqual(p.bytes, p.offset);
    try a.surface.requestMove(trigger);
    try p.flush();
    try p.topRequest(a, 5, &.{ @backingInt(p.seat_id), 21 });
    try testing.expectEqual(p.bytes, p.offset);
}

// Small self-contained XKB fixture, no installed ruleset or locale
// assumptions beyond the existing explicit C.UTF-8 compose test.
const identity_keymap =
    \\xkb_keymap {
    \\ xkb_keycodes { minimum=8; maximum=255; <AC01>=38; <AC02>=39; <AE01>=10; <LFSH>=50; <RTSH>=62; <LCTL>=37; <RALT>=108; <CAPS>=66; <NMLK>=77; <KP1>=87; <FK13>=191; };
    \\ xkb_types {
    \\   type "ONE_LEVEL" { modifiers=None; level_name[Level1]="Any"; };
    \\   type "TWO_LEVEL" { modifiers=Shift; map[Shift]=Level2; level_name[Level1]="Base"; level_name[Level2]="Shift"; };
    \\   type "FOUR" { modifiers=Shift+Lock+Mod5; map[Shift]=Level2; map[Lock]=Level2; map[Shift+Lock]=Level1; map[Mod5]=Level3; map[Shift+Mod5]=Level4; map[Lock+Mod5]=Level4; map[Shift+Lock+Mod5]=Level3; level_name[Level1]="Base"; level_name[Level2]="Shift"; level_name[Level3]="Third"; level_name[Level4]="Fourth"; };
    \\   type "KEYPAD" { modifiers=Mod2; map[Mod2]=Level2; level_name[Level1]="Base"; level_name[Level2]="Numeric"; };
    \\ };
    \\ xkb_compatibility {};
    \\ xkb_symbols {
    \\   key <AC01> { type[Group1]="FOUR", symbols[Group1]=[ a,A,adiaeresis,Adiaeresis ], type[Group2]="FOUR", symbols[Group2]=[ Cyrillic_ef,Cyrillic_EF,Cyrillic_ya,Cyrillic_YA ] };
    \\   key <AC02> { type="ONE_LEVEL", [ dead_acute ] };
    \\   key <AE01> { type[Group1]="TWO_LEVEL", symbols[Group1]=[ ampersand,1 ], type[Group2]="TWO_LEVEL", symbols[Group2]=[ 1,exclam ] };
    \\   key <LFSH> { type="ONE_LEVEL", [ Shift_L ] };
    \\   key <RTSH> { type="ONE_LEVEL", [ Shift_R ] };
    \\   key <LCTL> { type="ONE_LEVEL", [ Control_L ] };
    \\   key <RALT> { type="ONE_LEVEL", [ ISO_Level3_Shift ] };
    \\   key <CAPS> { type="ONE_LEVEL", [ Caps_Lock ] };
    \\   key <NMLK> { type="ONE_LEVEL", [ Num_Lock ] };
    \\   key <KP1> { type="KEYPAD", [ KP_End,KP_1 ] };
    \\   key <FK13> { type="ONE_LEVEL", [ F13 ] };
    \\   modifier_map Shift { <LFSH>,<RTSH> }; modifier_map Control { <LCTL> }; modifier_map Mod5 { <RALT> }; modifier_map Lock { <CAPS> }; modifier_map Mod2 { <NMLK> };
    \\ };
    \\};
++ "\x00";

fn expectIdentity(key: input.Key, current: ?u21, primary: ?u21, shifted: ?u21, bytes: []const u8) !void {
    try testing.expectEqual(input.LayoutIdentity{ .current = current, .primary = primary, .shifted = shifted }, key.layout.?);
    try testing.expectEqualStrings(bytes, key.utf8());
}

test "optional extended XKB identities preserve active group level selectors and exact text independently" {
    const before = try proof.fdCount();
    for ([_]bool{ false, true }) |enabled| {
        var p: Peer = .{ .extended_keyboard = enabled };
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        const top = try p.top();
        try p.addSeat(20, "seat0");
        try p.loadKeymap(identity_keymap);
        try testing.expect((d.input.identity_state != null) == enabled);
        try p.keyEnter(top.wire_id);
        try testing.expectEqual(@as(u32, 2), (try takeInput(d, top.surface.surface, .keyboard_enter)).value.keyboard_enter);
        try p.masks(0, 0, 0, 0);
        if (enabled) {
            const mask = (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers;
            try testing.expectEqual(input.Modifiers{ .sources = .{} }, mask);
        }
        try p.keyEvent(30, true);
        const plain = (try takeInput(d, top.surface.surface, .key)).value.key;
        try testing.expectEqualStrings("a", plain.utf8());
        if (!enabled) {
            try testing.expect(plain.layout == null);
            try p.keyEvent(30, false);
            try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
            try p.masks(1, 0, 0, 0);
            try testing.expect(d.input.popFor(top.surface.surface) == null);
            continue;
        }
        try expectIdentity(plain, 'a', 'a', 'A', "a");
        try p.keyEvent(30, false);
        try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
        const cases = [_]struct { depressed: u32, latched: u32 = 0, locked: u32 = 0, group: u32 = 0, code: u32 = 30, current: ?u21, primary: ?u21, shifted: ?u21, text: []const u8 }{
            .{ .depressed = 1, .current = 'A', .primary = 'a', .shifted = 'A', .text = "A" },
            .{ .depressed = 0, .locked = 2, .current = 'A', .primary = 'a', .shifted = 'A', .text = "A" },
            .{ .depressed = 5, .locked = 16, .current = 'A', .primary = 'a', .shifted = 'A', .text = "" },
            .{ .depressed = 128, .current = 0xe4, .primary = 0xe4, .shifted = 0xc4, .text = "ä" },
            .{ .depressed = 129, .current = 0xc4, .primary = 0xe4, .shifted = 0xc4, .text = "Ä" },
            .{ .depressed = 0, .latched = 128, .current = 0xe4, .primary = 0xe4, .shifted = 0xc4, .text = "ä" },
            .{ .depressed = 0, .locked = 128, .group = 1, .current = 0x44f, .primary = 0x44f, .shifted = 0x42f, .text = "я" },
            .{ .depressed = 1, .group = 1, .current = 0x424, .primary = 0x444, .shifted = 0x424, .text = "Ф" },
            .{ .depressed = 0, .code = 2, .current = '&', .primary = '&', .shifted = '1', .text = "&" },
        };
        for (cases) |case| {
            try p.masks(case.depressed, case.latched, case.locked, case.group);
            const mask = (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers;
            try testing.expectEqual(case.depressed & 1 != 0, mask.shift);
            try testing.expectEqual(case.depressed & 4 != 0, mask.control);
            try testing.expectEqual(case.locked & 2 != 0, mask.caps_lock);
            try testing.expectEqual(case.locked & 16 != 0, mask.num_lock);
            try p.keyEvent(case.code, true);
            const key = (try takeInput(d, top.surface.surface, .key)).value.key;
            try testing.expectEqual(mask, key.modifiers);
            try expectIdentity(key, case.current, case.primary, case.shifted, case.text);
            try p.keyEvent(case.code, false);
            const release = (try takeInput(d, top.surface.surface, .key)).value.key;
            try testing.expect(!release.pressed);
            try expectIdentity(release, case.current, case.primary, case.shifted, "");
        }
        try p.masks(0, 0, 16, 0);
        try testing.expectEqual(input.Modifiers{ .num_lock = true, .sources = .{} }, (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers);
        try p.keyEvent(79, true);
        const kp = (try takeInput(d, top.surface.surface, .key)).value.key;
        try testing.expectEqual(@as(u32, 0xffb1), kp.symbol); // KP_1, not ordinary '1'
        try expectIdentity(kp, '1', null, null, "1");
        try testing.expect(kp.modifiers.num_lock);
        try p.keyEvent(79, false);
        try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
        try p.masks(0, 0, 0, 0);
        try testing.expectEqual(input.Modifiers{ .sources = .{} }, (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers);
        try p.keyEvent(79, true);
        const nav = (try takeInput(d, top.surface.surface, .key)).value.key;
        try testing.expectEqual(@as(u32, 0xff9c), nav.symbol); // KP_End
        try expectIdentity(nav, null, null, null, "");
        try p.keyEvent(79, false);
        try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
        try p.keyEvent(183, true);
        const function = (try takeInput(d, top.surface.surface, .key)).value.key;
        try testing.expectEqual(@as(u32, 0xffca), function.symbol); // F13
        try expectIdentity(function, null, null, null, "");
        try p.keyEvent(183, false);
        try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
        // Compose text is a separate fact from the physical identity.
        try p.keyEvent(31, true);
        const dead = (try takeInput(d, top.surface.surface, .key)).value.key;
        try testing.expect(dead.compose_consumed);
        try expectIdentity(dead, null, null, null, "");
        try p.keyEvent(31, false);
        try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
        try p.keyEvent(30, true);
        const composed = (try takeInput(d, top.surface.surface, .key)).value.key;
        try testing.expect(composed.compose_consumed);
        try expectIdentity(composed, 'a', 'a', 'A', "á");
        try p.keyEvent(30, false);
        try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
        // Replace the map while preserving exact previous delivered facts.
        const previous_count = d.input.map_count;
        try p.keymap();
        try testing.expectEqual(previous_count + 1, d.input.map_count);
        try testing.expect(d.input.identity_state != null);
        try p.event(p.seat_id, &wl.Seat.interface, 0, &.{.{ .uint = 0 }});
        try testing.expect(d.input.identity_state == null and d.input.state == null);
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "extended modifier events preserve wire order and framed pointer facts retain reception masks" {
    var p: Peer = .{ .extended_keyboard = true, .pointer_requested = true };
    try p.initDisplay(false, false);
    defer p.deinit();
    const d = p.display.?;
    const top = try p.top();
    try p.addSeat(20, "seat0");
    try p.loadKeymap(identity_keymap);
    try p.keyEnter(top.wire_id);
    try testing.expectEqual(@as(u32, 2), (try takeInput(d, top.surface.surface, .keyboard_enter)).value.keyboard_enter);
    try p.pointerEnter(top, 20);
    p.drainInput(top);
    try p.keyEvent(42, true);
    try p.masks(1, 0, 2, 0);
    // Both events were received before delivery; the physical key
    // keeps the earlier state, followed by the real updated masks.
    const shift = (try takeInput(d, top.surface.surface, .key)).value.key;
    try testing.expectEqual(@as(u32, 0xffe1), shift.symbol);
    try testing.expect(!shift.modifiers.shift and !shift.modifiers.caps_lock);
    const changed = try takeInput(d, top.surface.surface, .modifiers);
    try testing.expect(changed.value.modifiers.shift and changed.value.modifiers.caps_lock);
    try testing.expect(changed.activationTrigger() == null and changed.dataTrigger() == null and changed.toplevelTrigger() == null);
    try p.event(p.pointer_id, &wl.Pointer.interface, 2, &.{ .{ .uint = 1 }, .{ .fixed = .fromInt(2) }, .{ .fixed = .fromInt(2) } });
    try p.masks(0, 0, 16, 0);
    try p.event(p.pointer_id, &wl.Pointer.interface, 2, &.{ .{ .uint = 2 }, .{ .fixed = .fromInt(3) }, .{ .fixed = .fromInt(3) } });
    try p.pointerButton(22, 272, true);
    try p.pointerFrame();
    try p.masks(4, 0, 0, 0);
    const first = (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers;
    try testing.expect(first.num_lock and !first.shift);
    const old_motion = try takeInput(d, top.surface.surface, .motion);
    try testing.expect(old_motion.pointer_modifiers.shift and old_motion.pointer_modifiers.caps_lock);
    const next_motion = try takeInput(d, top.surface.surface, .motion);
    try testing.expect(next_motion.pointer_modifiers.num_lock and !next_motion.pointer_modifiers.control);
    const button = try takeInput(d, top.surface.surface, .button);
    try testing.expectEqual(next_motion.pointer_modifiers, button.pointer_modifiers);
    try testing.expect((try takeInput(d, top.surface.surface, .pointer_frame)).toplevelTrigger() == null);
    const latest = (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers;
    try testing.expect(latest.control and !latest.num_lock);
    try testing.expect(d.input.popFor(top.surface.surface) == null);
    // A caller-armed repeat uses current XKB masks but no new wire serial.
    try p.keyEvent(30, true);
    const press = try takeInput(d, top.surface.surface, .key);
    try testing.expect(try d.armRepeat(press, 100, 100));
    const deadline = d.repeatDeadline().?;
    try p.masks(1, 0, 0, 1);
    try testing.expectEqual(input.Modifiers{ .shift = true, .sources = .{ .depressed = .{ .shift = true } } }, (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers);
    const Allow = struct {
        fn yes(_: input.Key) bool {
            return true;
        }
    };
    try testing.expect(try d.advanceRepeat(deadline, Allow.yes));
    const repeated = (try takeInput(d, top.surface.surface, .key)).value.key;
    try testing.expect(repeated.repeated and repeated.serial == null and repeated.modifiers.shift);
    try expectIdentity(repeated, 0x424, 0x444, 0x424, "Ф");
    try p.keyEvent(30, false);
    try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
    try testing.expect(d.repeatDeadline() == null);
}

test "extended input preserves component masks and publishes inherited release without a fabricated key" {
    var p: Peer = .{ .extended_keyboard = true, .pointer_requested = true };
    try p.initDisplay(false, false);
    defer p.deinit();
    const d = p.display.?;
    const top = try p.top();
    try p.addSeat(20, "seat0");
    try p.loadKeymap(identity_keymap);
    try p.event(p.keyboard_id, &wl.Keyboard.interface, 1, &.{ .{ .uint = 2 }, .{ .object = top.wire_id }, .{ .array = std.mem.sliceAsBytes(&[_]u32{42}) } });
    try testing.expectEqual(@as(u32, 2), (try takeInput(d, top.surface.surface, .keyboard_enter)).value.keyboard_enter);
    try p.masks(1, 1 | 4, 1 | 2 | 64, 0);
    const first = (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers;
    try testing.expect(first.shift and first.control and first.logo and first.caps_lock);
    try testing.expectEqual(input.ModifierSources{
        .depressed = .{ .shift = true },
        .latched = .{ .shift = true, .control = true },
        .locked = .{ .shift = true, .logo = true },
        .inherited_down = 1,
    }, first.sources.?);
    try p.keyEvent(54, true);
    const right = (try takeInput(d, top.surface.surface, .key)).value.key;
    try testing.expectEqual(first, right.modifiers);
    // Same aggregate and depressed bits after inherited left release:
    // no key/serial/activation is fabricated, but provenance changes.
    try p.keyEvent(42, false);
    const retired = try takeInput(d, top.surface.surface, .inherited_release);
    try testing.expect(retired.dataTrigger() == null and retired.activationTrigger() == null and retired.toplevelTrigger() == null);
    var now = first;
    now.sources.?.inherited_down = 0;
    try testing.expectEqual(now, retired.value.inherited_release);
    try p.masks(1, 0, 0, 0);
    const new = (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers;
    try testing.expectEqual(input.ModifierSources{ .depressed = .{ .shift = true } }, new.sources.?);
    try p.keyEvent(54, false);
    try testing.expect(!(try takeInput(d, top.surface.surface, .key)).value.key.pressed);
    try p.masks(0, 0, 0, 0);
    try testing.expectEqual(input.Modifiers{ .sources = .{} }, (try takeInput(d, top.surface.surface, .modifiers)).value.modifiers);
    try testing.expect(d.input.popFor(top.surface.surface) == null);
}

test "focused keymap replacement orders a retirement boundary and never replays old held keys" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{ .extended_keyboard = true };
        try p.initDisplay(false, false);
        defer p.deinit();
        const d = p.display.?;
        const a = try p.top();
        const b = try p.top();
        try p.addSeat(20, "seat0");
        try p.loadKeymap(identity_keymap);
        try p.keyEnter(a.wire_id);
        try testing.expectEqual(@as(u32, 2), (try takeInput(d, a.surface.surface, .keyboard_enter)).value.keyboard_enter);
        try p.masks(0, 0, 0, 0);
        try testing.expectEqual(input.Modifiers{ .sources = .{} }, (try takeInput(d, a.surface.surface, .modifiers)).value.modifiers);
        try p.keyEvent(30, true);
        const delivered = try takeInput(d, a.surface.surface, .key);
        try testing.expect(try d.armRepeat(delivered, 100, 100));
        try p.keyEvent(42, true);
        try p.masks(1, 0, 0, 0);
        // All earlier old-map events remain ordered ahead of the boundary.
        try p.keymap();
        try testing.expectEqual(@as(u32, 0xffe1), (try takeInput(d, a.surface.surface, .key)).value.key.symbol);
        try testing.expect((try takeInput(d, a.surface.surface, .modifiers)).value.modifiers.shift);
        const boundary = try takeInput(d, a.surface.surface, .keyboard_map);
        try testing.expectEqual(@as(u64, 2), boundary.value.keyboard_map.generation);
        try testing.expectEqual(@as(u16, 2), boundary.value.keyboard_map.modifiers.sources.?.inherited_down);
        try testing.expect(boundary.activationTrigger() == null and boundary.dataTrigger() == null);
        try testing.expect(d.repeatDeadline() == null);
        try testing.expect(!try d.armRepeat(delivered, 101, 100));
        try p.keyEvent(30, false);
        try testing.expectEqual(@as(u16, 1), (try takeInput(d, a.surface.surface, .inherited_release)).value.inherited_release.sources.?.inherited_down);
        try p.keyEvent(42, false);
        try testing.expectEqual(@as(u16, 0), (try takeInput(d, a.surface.surface, .inherited_release)).value.inherited_release.sources.?.inherited_down);
        try p.masks(0, 0, 0, 0);
        try testing.expectEqual(input.Modifiers{ .sources = .{} }, (try takeInput(d, a.surface.surface, .modifiers)).value.modifiers);
        try p.keyEvent(30, true);
        try testing.expect((try takeInput(d, a.surface.surface, .key)).value.key.pressed);
        try p.keyEnter(b.wire_id);
        try testing.expect((try takeInput(d, a.surface.surface, .keyboard_leave)).dataTrigger() == null);
        try testing.expect((try takeInput(d, b.surface.surface, .keyboard_enter)).dataTrigger() == null);
        try p.masks(0, 0, 0, 0);
        try testing.expectEqual(input.Modifiers{ .sources = .{} }, (try takeInput(d, b.surface.surface, .modifiers)).value.modifiers);
        try p.event(p.seat_id, &wl.Seat.interface, 0, &.{.{ .uint = 0 }});
        try testing.expect((try takeInput(d, b.surface.surface, .keyboard_leave)).dataTrigger() == null);
        try testing.expect(d.input.identity_state == null and d.input.state == null);
    }
    try testing.expectEqual(before, try proof.fdCount());
}
