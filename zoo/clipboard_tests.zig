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
const platform = @import("platform");
const clipboard = platform.clipboard;
const Clipboard = clipboard.Owner(api);
const endian = @import("builtin").cpu.arch.endian();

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
    manager: wire.ObjectId = .null,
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
            .clipboard = enabled,
            .transport = .{ .outgoing_bytes = 4096 },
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
        if (version != 0) try p.global(4, "wl_data_device_manager", version);
        try p.fence(@fromBackingInt(word(first_sync.payload)));
        try p.flushMetadata();
        var shm: wire.ObjectId = .null;
        var second_sync: wire.ObjectId = .null;
        while (p.offset < p.length) {
            const r = try p.next();
            if (r.header.object == p.registry and r.header.opcode == 0) {
                const id: wire.ObjectId = @fromBackingInt(word(r.payload[r.payload.len - 4 ..]));
                switch (word(r.payload)) {
                    2 => shm = id,
                    4 => {
                        try t.expectEqual(@as(u32, 3), word(r.payload[r.payload.len - 8 ..]));
                        p.manager = id;
                    },
                    else => {},
                }
            } else if (r.header.object == .display and r.header.opcode == 0) {
                second_sync = @fromBackingInt(word(r.payload));
            } else return error.UnexpectedDiscoveryRequest;
        }
        try t.expect(shm != .null and second_sync != .null);
        try t.expectEqual(enabled and version >= 3, p.manager != .null);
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
        try p.display.advance(ready);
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
        return s;
    }

    fn focus(p: *Peer, surface: *Surface, serial: u32) !void {
        try p.event(p.keyboard, &wl.Keyboard.interface, 1, &.{ .{ .uint = serial }, .{ .object = surface.surface.id }, .{ .array = &.{} } });
    }

    fn unfocus(p: *Peer, surface: *Surface, serial: u32) !void {
        try p.event(p.keyboard, &wl.Keyboard.interface, 2, &.{ .{ .uint = serial }, .{ .object = surface.surface.id } });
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
        try p.event(p.device, &wl.DataDevice.interface, 0, &.{.{ .new_id = id }});
        for (names) |name| try p.event(id, &wl.DataOffer.interface, 0, &.{.{ .string = name }});
    }

    fn select(p: *Peer, id: wire.ObjectId) !void {
        try p.event(p.device, &wl.DataDevice.interface, 5, &.{.{ .object = id }});
    }

    fn flush(p: *Peer, fds: []wire.Fd, used: *usize) !void {
        // Witness actual socket delivery, not merely queued bytes.
        const pending = p.display.conn.testSession().pending();
        var expected: [8192]u8 = undefined;
        try t.expect(pending.bytes.len <= expected.len);
        const size = pending.bytes.len;
        const count = pending.fds.len;
        @memcpy(expected[0..size], pending.bytes);
        const before = used.*;
        var sent = false;
        for (0..16) |_| {
            if (try p.display.flushSome() == .idle) {
                sent = true;
                break;
            }
        }
        try t.expect(sent);
        p.length = 0;
        p.offset = 0;
        for (0..16) |_| {
            if (p.length == size) break;
            const n = try proof.receiveFragment(p.fd, p.bytes[p.length..size], fds, used);
            if (n == 0) return error.MissingRequest;
            p.length += n;
        }
        try t.expectEqualSlices(u8, expected[0..size], p.bytes[0..p.length]);
        try t.expectEqual(count, used.* - before);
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
        try t.expectEqual(@as(u16, 1), r.header.opcode);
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
        try t.expectEqual(@as(usize, 0), p.display.conn.testSession().pending().bytes.len);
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
        try t.expectEqual(@as(u16, 2), destroy.header.opcode);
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

        // An unaccepted drag is not a selection and sends no receive.
        try p.introduce(third, &.{"text/uri-list"});
        try p.event(p.device, &wl.DataDevice.interface, 1, &.{ .{ .uint = 15 }, .{ .object = b.surface.id }, .{ .fixed = .fromInt(1) }, .{ .fixed = .fromInt(2) }, .{ .object = third } });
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
        for ([_]u32{ 0, 2, 4 }) |version| {
            var p: Peer = .{};
            try p.init(version != 4, version);
            defer p.deinit();
            try t.expectError(error.ClipboardUnavailable, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 1 }));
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
        try t.expectEqual(@as(u16, 2), destroy.header.opcode);
        const release = try p.next();
        try t.expectEqual(p.device, release.header.object);
        try t.expectEqual(@as(u16, 2), release.header.opcode);
        try t.expectEqual(p.length, p.offset);
        try p.global(7, "wl_data_device_manager", 4);
        try p.flushMetadata();
        try t.expectEqual(@as(usize, 0), p.length);
        try t.expectError(error.ClipboardUnavailable, Clipboard.open(t.allocator, p.display, .{ .committed_bytes = 1 }));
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

        // Admit no partial inventory after an embedded NUL. The
        // transport decoder preserves the exact length of the string.
        try p.introduce(second, &.{});
        // Deliberately bypass the request encoder, which correctly
        // refuses embedded-NUL strings before producing wire bytes.
        var malformed: [16]u8 = undefined;
        (wire.wire.Header{ .object = second, .opcode = 0, .size = 16 }).encode(malformed[0..8]);
        std.mem.writeInt(u32, malformed[8..12], 4, endian);
        @memcpy(malformed[12..16], &[_]u8{ 'a', 0, 'b', 0 });
        try proof.sendFragment(p.fd, &malformed, &.{});
        var malformed_ready = try p.display.interest();
        malformed_ready.poll.revents = linux.POLL.IN;
        try p.display.advance(malformed_ready);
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
        try t.expectEqual(@as(usize, 4092), p.display.conn.testSession().pending().bytes.len);
        try t.expectError(error.CapacityExceeded, clip.receive(offer, "application/octet-stream", 0, bounds(6)));
        try t.expectEqual(@as(usize, 0), clip.committedBytes());
        try t.expectEqual(fd_count, try proof.fdCount());
        try t.expectEqual(alloc_count, account.allocations);
        try t.expectEqual(@as(usize, 4092), p.display.conn.testSession().pending().bytes.len);
        try t.expectEqual(@as(usize, 0), p.display.conn.testSession().pending().fds.len);
        try p.flushMetadata();
        try p.fence(p.display.sync.?.id);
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
        try t.expectEqual(@as(u16, 2), destroy.header.opcode);
        const release = try p.next();
        try t.expectEqual(old_device, release.header.object);
        try t.expectEqual(@as(u16, 2), release.header.opcode);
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
        try t.expectEqual(@as(usize, 0), p.display.conn.testSession().pending().bytes.len);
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
        try t.expectEqual(@as(usize, 1), p.display.conn.testSession().pending().fds.len);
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
        try t.expectEqual(@as(usize, 4088), p.display.conn.testSession().pending().bytes.len);
        try t.expectEqual(clipboard.Retirement.connection_failed, try clip.close());
        closed = true;
        try t.expect(p.display.conn.failure() != null);
        try t.expectEqual(account.allocated_bytes, account.freed_bytes);
        const queued = p.display.conn.testSession().pending().bytes;
        try t.expectEqual(@as(usize, 4096), queued.len);
        const final = wire.wire.Header.decode(queued[4088..4096]);
        try t.expectEqual(first, final.object);
        try t.expectEqual(@as(u16, 2), final.opcode);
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
        try t.expectEqual(@as(u16, 2), release.header.opcode);
        // Already in-flight events may arrive after the client queues
        // release. The owner allocation is gone; independently created
        // server offers still need a real destructor.
        try p.introduce(first, &.{"text/plain"});
        try p.select(first);
        try p.flushMetadata();
        const destroy = try p.next();
        try t.expectEqual(first, destroy.header.object);
        try t.expectEqual(@as(u16, 2), destroy.header.opcode);
        try t.expectEqual(p.length, p.offset);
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
        try t.expectEqual(@as(usize, 0), p.display.conn.testSession().pending().bytes.len);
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
        const s = try p.top();
        for (0..170) |_| try s.surface.damageBuffer(p.display.conn.requests(), 0, 0, 1, 1);
        try p.display.barrier();
        try t.expectEqual(@as(usize, 4092), p.display.conn.testSession().pending().bytes.len);
        try t.expectError(error.CapacityExceeded, p.introduce(first, &.{}));
        try t.expect(p.display.conn.failure() != null);
        try t.expectEqual(@as(usize, 4092), p.display.conn.testSession().pending().bytes.len);
    }
    try t.expectEqual(before, try proof.fdCount());
}
