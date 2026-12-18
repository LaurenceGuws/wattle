//! Independent actual socket peer for immutable role and SCM_RIGHTS lifetime.
const std = @import("std");
const linux = std.os.linux;
const client = @import("client");
const wire = @import("wire");
const protocols = @import("protocols");
const wl = protocols.wl;
const wp = protocols.wp;
const zwlr = protocols.zwlr;
const LayerSurface = @import("layer_surface.zig").LayerSurface(client);
const StaticBuffer = @import("static_buffer.zig").StaticBuffer(client);
const geometry = @import("geometry.zig");
const proof = @import("socket-proof");
const t = std.testing;
const endian = @import("builtin").cpu.arch.endian();
const is_c = @hasDecl(client.Owner, "leaseStats");

const Peer = struct {
    domain: client.Domain = client.Domain.init(1),
    owner: client.Owner = .{},
    conn: *client.Connection = undefined,
    fd: wire.Fd = -1,
    bytes: [16384]u8 = undefined,
    length: usize = 0,
    offset: usize = 0,
    // Hold server-side copies beyond replacement, without sending release.
    backing: [256]wire.Fd = undefined,
    count: usize = 0,
    comp: wl.Compositor = undefined,
    shm: wl.Shm = undefined,
    shell: zwlr.LayerShellV1 = undefined,
    viewporter: wp.Viewporter = undefined,
    output: wl.Output = undefined,
    comp_id: u32 = 0,
    shm_id: u32 = 0,
    shell_id: u32 = 0,
    viewporter_id: u32 = 0,
    output_id: u32 = 0,

    fn init(p: *Peer) !void {
        const pair = try proof.sockets();
        p.fd = pair[1];
        errdefer proof.close(p.fd);
        errdefer for (p.backing[0..p.count]) |fd| proof.close(fd);
        var source = pair[0];
        defer if (source >= 0) proof.close(source);
        p.conn = try p.owner.adopt(&p.domain, t.allocator, &source, .{});
        errdefer p.owner.close() catch |err| std.debug.panic("immutable peer owner rollback: {t}", .{err});
        const req = p.conn.requests();
        const registry = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
        try p.flush();
        const registry_id = try word(try p.request(1, 1), 0);
        try p.end();
        const names = [_][]const u8{ "wl_compositor", "wl_shm", "zwlr_layer_shell_v1", "wp_viewporter", "wl_output" };
        const versions = [_]u32{ 4, 1, 1, 1, 4 };
        for (names, versions, 1..) |name, version, global| {
            var storage: [64:0]u8 = @splat(0);
            @memcpy(storage[0..name.len], name);
            try p.event(registry_id, &wl.Registry.interface, 0, &.{ .{ .uint = @intCast(global) }, .{ .string = storage[0..name.len :0] }, .{ .uint = version } });
        }
        p.comp = try registry.bind(req, 1, wl.Compositor, 4);
        p.shm = try registry.bind(req, 2, wl.Shm, 1);
        p.shell = try registry.bind(req, 3, zwlr.LayerShellV1, 1);
        p.viewporter = try registry.bind(req, 4, wp.Viewporter, 1);
        p.output = try registry.bind(req, 5, wl.Output, 4);
        try p.flush();
        var ids: [5]u32 = undefined;
        for (names, versions, 1..) |name, version, global| {
            const body = try p.request(registry_id, 0);
            try t.expectEqual(@as(u32, @intCast(global)), try word(body, 0));
            try t.expectEqual(@as(u32, @intCast(name.len + 1)), try word(body, 1));
            try t.expectEqualStrings(name, body[8..][0..name.len]);
            try t.expectEqual(@as(u8, 0), body[8 + name.len]);
            try t.expectEqual(version, try word(body, body.len / 4 - 2));
            ids[global - 1] = try word(body, body.len / 4 - 1);
        }
        p.comp_id = ids[0];
        p.shm_id = ids[1];
        p.shell_id = ids[2];
        p.viewporter_id = ids[3];
        p.output_id = ids[4];
        try p.end();
    }

    fn deinit(p: *Peer) void {
        for (p.backing[0..p.count]) |fd| proof.close(fd);
        p.owner.close() catch |err| std.debug.panic("immutable peer owner retirement: {t}", .{err});
        p.domain.deinit() catch |err| std.debug.panic("immutable peer domain retirement: {t}", .{err});
        proof.close(p.fd);
    }

    fn receive(p: *Peer) !usize {
        if (p.length == p.bytes.len) return error.FixtureCapacity;
        var control: [@sizeOf(linux.cmsghdr) + 256 * @sizeOf(wire.Fd)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov = [_]std.posix.iovec{.{ .base = p.bytes[p.length..].ptr, .len = p.bytes.len - p.length }};
        var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const rc = linux.recvmsg(p.fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .AGAIN => return 0,
            .SUCCESS => {},
            else => return error.FixtureReceive,
        }
        try t.expect(msg.controllen <= control.len);
        var offset: usize = 0;
        while (offset + @sizeOf(linux.cmsghdr) <= msg.controllen) {
            const header = std.mem.bytesToValue(linux.cmsghdr, control[offset..][0..@sizeOf(linux.cmsghdr)]);
            try t.expect(header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS);
            try t.expect(header.len >= @sizeOf(linux.cmsghdr) and header.len <= msg.controllen - offset);
            const payload = control[offset + @sizeOf(linux.cmsghdr) .. offset + header.len];
            try t.expect(payload.len % @sizeOf(wire.Fd) == 0);
            var i: usize = 0;
            while (i < payload.len) : (i += @sizeOf(wire.Fd)) {
                const fd = std.mem.readInt(wire.Fd, payload[i..][0..@sizeOf(wire.Fd)], endian);
                if (p.count == p.backing.len) {
                    proof.close(fd);
                    continue;
                }
                p.backing[p.count] = fd;
                p.count += 1;
            }
            offset += std.mem.alignForward(usize, header.len, @alignOf(linux.cmsghdr));
        }
        try t.expect(msg.flags & linux.MSG.CTRUNC == 0);
        try t.expect(p.count < p.backing.len);
        p.length += rc;
        return rc;
    }

    fn flush(p: *Peer) !void {
        try p.end();
        p.length = 0;
        p.offset = 0;
        for (0..16) |_| {
            const progress = try p.conn.flushSome();
            while ((try p.receive()) != 0) {}
            if (progress == .idle) return;
        }
        return error.FixtureFlush;
    }

    fn request(p: *Peer, object: u32, opcode: u16) ![]const u8 {
        if (p.length - p.offset < 8) return error.MissingRequest;
        const header = wire.wire.Header.decode(p.bytes[p.offset..][0..8]);
        if (header.size < 8 or header.size % 4 != 0 or header.size > p.length - p.offset) return error.BadRequest;
        try t.expectEqual(object, @backingInt(header.object));
        try t.expectEqual(opcode, header.opcode);
        const start = p.offset + 8;
        p.offset += header.size;
        return p.bytes[start..p.offset];
    }

    fn end(p: *Peer) !void {
        try t.expectEqual(p.length, p.offset);
    }

    fn event(p: *Peer, object: u32, iface: *const wire.Interface, opcode: u16, args: []const wire.Arg) !void {
        var bytes: [wire.wire.max_message_size]u8 = undefined;
        const n = try wire.wire.encodedSize(iface.events[opcode].args, args);
        wire.wire.encode(bytes[0..n], @fromBackingInt(object), opcode, args);
        try proof.sendFragment(p.fd, bytes[0..n], &.{});
        var interest = try p.owner.interest();
        interest.poll.revents = linux.POLL.IN;
        if (comptime is_c) try p.owner.advance(interest) else {
            const turn = try p.owner.advance(interest);
            try t.expectEqual(n, turn.received.transferred.bytes);
        }
    }

    fn createLayer(p: *Peer, layer: *LayerSurface) !struct { surface: u32, role: u32, viewport: u32 } {
        layer.* = try LayerSurface.create(p.conn, p.comp, p.shell, p.viewporter, p.output, .background, "immutable-test");
        try p.conn.setListener(layer.role, layer, configure);
        try p.flush();
        const surface = try word(try p.request(p.comp_id, 0), 0);
        const region = try word(try p.request(p.comp_id, 1), 0);
        try t.expectEqual(region, try word(try p.request(surface, 5), 0));
        try t.expectEqual(@as(usize, 0), (try p.request(region, 0)).len);
        const create = try p.request(p.shell_id, 0);
        const role = try word(create, 0);
        try t.expectEqual(surface, try word(create, 1));
        try t.expectEqual(p.output_id, try word(create, 2));
        try t.expectEqual(@as(u32, 0), try word(create, 3));
        const size = try p.request(role, 0);
        try t.expectEqual(@as(u32, 0), try word(size, 0));
        try t.expectEqual(@as(u32, 0), try word(size, 1));
        try t.expectEqual(@as(u32, 15), try word(try p.request(role, 1), 0));
        try t.expectEqual(std.math.maxInt(u32), try word(try p.request(role, 2), 0));
        try t.expectEqual(@as(u32, 0), try word(try p.request(role, 4), 0));
        const view = try p.request(p.viewporter_id, 1);
        const viewport = try word(view, 0);
        try t.expectEqual(surface, try word(view, 1));
        try t.expectEqual(@as(usize, 0), (try p.request(surface, 6)).len);
        try p.end(); // no initial attach or frame callback
        return .{ .surface = surface, .role = role, .viewport = viewport };
    }

    fn prepare(p: *Peer, value: u8) !struct { buffer: StaticBuffer, id: u32 } {
        const extent: geometry.Extent = .{ .width = 4, .height = 2 };
        const pixels: [32]u8 = @splat(value);
        const old_count = p.count;
        const buffer = try StaticBuffer.prepare(p.conn, p.shm, t.io, extent, 4096, &pixels);
        try p.flush();
        try t.expectEqual(old_count + 1, p.count);
        const pool_request = try p.request(p.shm_id, 0);
        const pool = try word(pool_request, 0);
        try t.expectEqual(@as(u32, pixels.len), try word(pool_request, 1));
        const create = try p.request(pool, 0);
        const id = try word(create, 0);
        for ([_]u32{ 0, 4, 2, 16, 1 }, 1..) |expected, index| try t.expectEqual(expected, try word(create, index));
        try t.expectEqual(@as(usize, 0), (try p.request(pool, 1)).len);
        try p.end();
        try expectBacking(p.backing[old_count], value);
        return .{ .buffer = buffer, .id = id };
    }
};

fn word(bytes: []const u8, index: usize) !u32 {
    if (index >= bytes.len / 4) return error.TruncatedWord;
    return std.mem.readInt(u32, bytes[index * 4 ..][0..4], endian);
}
fn configure(layer: *LayerSurface, conn: *client.Connection, role: zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event) !void {
    switch (event) {
        .configure => |g| try layer.acknowledge(conn, role, g.serial, g.width, g.height),
        .closed => return error.UnexpectedClose,
    }
}
fn expectBacking(fd: wire.Fd, value: u8) !void {
    var pixels: [32]u8 = undefined;
    try t.expectEqual(pixels.len, linux.pread(fd, &pixels, pixels.len, 0));
    try t.expectEqualSlices(u8, &(@as([32]u8, @splat(value))), &pixels);
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(flags));
    try t.expect(flags & linux.FD_CLOEXEC != 0);
    try t.expectEqual(@as(usize, linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL), linux.fcntl(fd, linux.F.GET_SEALS, 0));
}
fn expectCommit(p: *Peer, surface: u32, viewport: u32, id: u32) !void {
    const dest = try p.request(viewport, 2);
    try t.expectEqual(@as(u32, 3), try word(dest, 0));
    try t.expectEqual(@as(u32, 2), try word(dest, 1));
    const attach = try p.request(surface, 1);
    try t.expectEqual(id, try word(attach, 0));
    try t.expectEqual(@as(u32, 0), try word(attach, 1));
    try t.expectEqual(@as(u32, 0), try word(attach, 2));
    const damage = try p.request(surface, 9);
    try t.expectEqual(@as(u32, std.math.maxInt(i32)), try word(damage, 2));
    try t.expectEqual(@as(u32, std.math.maxInt(i32)), try word(damage, 3));
    try t.expectEqual(@as(usize, 0), (try p.request(surface, 6)).len);
}

test "immutable layer exact wire and server-owned backing survive replacement without release" {
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init();
        defer p.deinit();
        var layer: LayerSurface = undefined;
        const ids = try p.createLayer(&layer);
        const logical: geometry.Extent = .{ .width = 3, .height = 2 };
        const first = try p.prepare(0x11);
        var candidate: ?StaticBuffer = first.buffer;
        try t.expectError(error.ImmutableConfigure, layer.publish(p.conn, &candidate, logical));
        try t.expect(candidate != null and layer.buffer == null);
        try p.flush();
        try p.end();
        try p.event(ids.role, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 7 }, .{ .uint = 3 }, .{ .uint = 2 } });
        try p.flush();
        try t.expectEqual(@as(u32, 7), try word(try p.request(ids.role, 6), 0));
        try p.end();
        try layer.publish(p.conn, &candidate, logical);
        try t.expect(candidate == null);
        try p.flush();
        try expectCommit(&p, ids.surface, ids.viewport, first.id);
        try p.end();
        const second = try p.prepare(0x22);
        candidate = second.buffer;
        try layer.publish(p.conn, &candidate, logical);
        try t.expect(candidate == null and first.id != second.id);
        try p.flush();
        try expectCommit(&p, ids.surface, ids.viewport, second.id);
        try t.expectEqual(@as(usize, 0), (try p.request(first.id, 0)).len);
        try p.end();
        // No release from peer, yet both exact backing contents remain
        // independent. Late release/delete_id of the first proxy is legal.
        try expectBacking(p.backing[0], 0x11);
        try expectBacking(p.backing[1], 0x22);
        try p.event(first.id, &wl.Buffer.interface, 0, &.{});
        try p.event(1, &wl.Display.interface, 1, &.{.{ .uint = first.id }});
        try p.event(ids.role, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 8 }, .{ .uint = 0 }, .{ .uint = 2 } });
        try p.flush();
        try t.expectEqual(@as(u32, 8), try word(try p.request(ids.role, 6), 0));
        try p.end();
        const third = try p.prepare(0x33);
        candidate = third.buffer;
        try t.expectError(error.ImmutableConfigure, layer.publish(p.conn, &candidate, logical));
        try t.expectEqual(second.buffer.object, layer.buffer.?.object);
        try candidate.?.destroy(p.conn);
        candidate = null;
        try p.flush();
        try t.expectEqual(@as(usize, 0), (try p.request(third.id, 0)).len);
        try p.end();
        try t.expectError(error.ImmutableLength, StaticBuffer.prepare(p.conn, p.shm, t.io, .{ .width = 4, .height = 2 }, 4096, "short"));
        try p.flush();
        try p.end();
        try t.expectEqual(@as(usize, 3), p.count);
        try layer.destroy(p.conn);
        try p.flush();
        try t.expectEqual(@as(usize, 0), (try p.request(second.id, 0)).len);
        try t.expectEqual(@as(usize, 0), (try p.request(ids.viewport, 0)).len);
        try t.expectEqual(@as(usize, 0), (try p.request(ids.role, 7)).len);
        try t.expectEqual(@as(usize, 0), (try p.request(ids.surface, 0)).len);
        if (comptime is_c) {
            const fence_id = try word(try p.request(1, 0), 0);
            try p.event(1, &wl.Display.interface, 1, &.{.{ .uint = ids.surface }});
            try p.event(fence_id, &wl.Callback.interface, 0, &.{.{ .uint = 9 }});
            try p.event(1, &wl.Display.interface, 1, &.{.{ .uint = fence_id }});
        }
        try p.end();
        try expectBacking(p.backing[0], 0x11);
        try expectBacking(p.backing[1], 0x22);
        try expectBacking(p.backing[2], 0x33);
        try t.expect(p.conn.failure() == null);
        if (comptime is_c) {
            const stats = try p.owner.leaseStats();
            try t.expectEqual(stats.prepared, stats.completed + stats.cancelled);
        }
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "Zig transport partial immutable pool request failure preserves exact cause and retires moved descriptor" {
    if (comptime is_c) return error.SkipZigTest;
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init();
        defer p.deinit();
        const raw = p.conn.testSession();
        try t.expectEqual(@as(usize, 0), raw.queuedBytes());
        raw.limits.outgoing_bytes = 16;
        const pixels: [32]u8 = @splat(0x55);
        try t.expectError(error.CapacityExceeded, StaticBuffer.prepare(p.conn, p.shm, t.io, .{ .width = 4, .height = 2 }, 4096, &pixels));
        try t.expectEqual(@as(usize, 1), raw.pending().fds.len);
        try t.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.CapacityExceeded);
        try t.expectError(error.ConnectionFailed, p.conn.flushSome());
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "Zig transport partial immutable publication poisons without consuming the uncommitted candidate" {
    if (comptime is_c) return error.SkipZigTest;
    const before = try proof.fdCount();
    {
        var p: Peer = .{};
        try p.init();
        defer p.deinit();
        var layer: LayerSurface = undefined;
        const ids = try p.createLayer(&layer);
        try p.event(ids.role, &zwlr.LayerSurfaceV1.interface, 0, &.{ .{ .uint = 7 }, .{ .uint = 3 }, .{ .uint = 2 } });
        try p.flush();
        try t.expectEqual(@as(u32, 7), try word(try p.request(ids.role, 6), 0));
        try p.end();
        const first = try p.prepare(0x11);
        var candidate: ?StaticBuffer = first.buffer;
        const logical: geometry.Extent = .{ .width = 3, .height = 2 };
        try layer.publish(p.conn, &candidate, logical);
        try p.flush();
        try expectCommit(&p, ids.surface, ids.viewport, first.id);
        try p.end();
        const second = try p.prepare(0x22);
        candidate = second.buffer;
        const raw = p.conn.testSession();
        // set_destination (16 bytes) fits, the attach (20) cannot.
        raw.limits.outgoing_bytes = 16;
        try t.expectError(error.CapacityExceeded, layer.publish(p.conn, &candidate, logical));
        try t.expectEqual(second.buffer.object, candidate.?.object);
        try t.expectEqual(first.buffer.object, layer.buffer.?.object);
        try t.expectEqual(@as(usize, 16), raw.queuedBytes());
        try t.expect((p.conn.failure() orelse return error.ExpectedFailure) == error.CapacityExceeded);
        try t.expectError(error.ConnectionFailed, p.conn.flushSome());
        try expectBacking(p.backing[0], 0x11);
        try expectBacking(p.backing[1], 0x22);
    }
    try t.expectEqual(before, try proof.fdCount());
}
