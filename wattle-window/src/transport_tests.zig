//! Actual Linux socketpair tests for nonblocking transport and FD ownership.
//! No compositor or external process is required.
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const protocol = @import("wire");
const Conn = @import("client").Connection;
const Fixture = @import("client").TestOwner;
const wl = @import("protocols").wl;
const Fd = protocol.Fd;

const proof = @import("socket-proof");
const sockets = proof.sockets;
const marker = proof.marker;
const expectMarker = proof.expectMarker;
const fdCount = proof.fdCount;
const sendFragment = proof.sendFragment;

const drainPeer = proof.drainPeer;

test {
    testing.refAllDecls(@import("wayland_wire.zig"));
    testing.refAllDecls(@import("wayland_client_test.zig"));
}

test "kernel backpressure transfers exact bytes and 64 independently owned descriptor copies once" {
    const before = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
        const conn = fixture.conn;
        defer fixture.deinit();
        const snd: c_int = 2048;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setsockopt(conn.testSession().fd_ops.?.protected_fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&snd).ptr, @sizeOf(c_int))));
        const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
        const compositor = try registry.bind(conn.requests(), 1, wl.Compositor, 4);
        const shm = try registry.bind(conn.requests(), 2, wl.Shm, 1);
        const region = try compositor.createRegion(conn.requests());
        var borrowed: [64]Fd = @splat(-1);
        defer for (borrowed) |fd| {
            if (fd >= 0) proof.close(fd);
        };
        for (&borrowed, 0..) |*fd, i| {
            fd.* = try marker(@intCast(i));
            for (0..32) |_| try region.add(conn.requests(), 0, 0, 64, 32);
            const pool = try shm.createPool(conn.requests(), .{ .duplicate = fd.* }, 4096);
            try pool.destroy(conn.requests());
        }
        try region.destroy(conn.requests());
        const expected = try testing.allocator.dupe(u8, conn.testSession().out.items);
        defer testing.allocator.free(expected);
        const received = try testing.allocator.alloc(u8, expected.len);
        defer testing.allocator.free(received);
        var send_count: usize = 0;
        var sent_fds: usize = 0;
        var partial_count: usize = 0;
        var blocked_count: usize = 0;
        // No peer reads: observe actual short write and EAGAIN.
        for (0..128) |_| {
            const pending = conn.testSession().pending();
            const pending_bytes = pending.bytes.len;
            const pending_fds = pending.fds.len;
            switch (try conn.flushSome()) {
                .transferred => |n| {
                    try testing.expect(n.bytes > 0 and n.bytes <= pending_bytes);
                    try testing.expectEqual(pending_fds, n.fds);
                    partial_count += @intFromBool(n.bytes < pending_bytes);
                    send_count += n.bytes;
                    sent_fds += n.fds;
                },
                .blocked => {
                    try testing.expectEqual(pending_bytes, conn.testSession().pending().bytes.len);
                    try testing.expectEqual(pending_fds, conn.testSession().pending().fds.len);
                    blocked_count += 1;
                    break;
                },
                else => return error.NoBackpressure,
            }
        }
        try testing.expect(partial_count > 0 and blocked_count > 0);
        try testing.expect((try conn.pollInterest()).events & linux.POLL.OUT != 0);
        var read_count: usize = 0;
        var fd_index: usize = 0;
        for (0..8192) |_| {
            if (read_count < received.len) read_count += try drainPeer(pair[1], received[read_count..][0..@min(257, received.len - read_count)], &fd_index);
            const pending_bytes = conn.testSession().pending().bytes.len;
            switch (try conn.flushSome()) {
                .transferred => |n| {
                    partial_count += @intFromBool(n.bytes < pending_bytes);
                    send_count += n.bytes;
                    sent_fds += n.fds;
                },
                .blocked => blocked_count += 1,
                .idle, .interrupted => {},
            }
            if (read_count == expected.len and conn.testSession().pending().bytes.len == 0) break;
        }
        try testing.expectEqual(expected.len, send_count);
        try testing.expectEqual(expected.len, read_count);
        try testing.expectEqualSlices(u8, expected, received);
        try testing.expectEqual(@as(usize, 64), sent_fds);
        try testing.expectEqual(@as(usize, 64), fd_index);
        try testing.expectEqual(@as(usize, 0), conn.testSession().pending().fds.len);
        try testing.expect((try conn.pollInterest()).events & linux.POLL.OUT == 0);
        for (borrowed, 0..) |fd, i| try expectMarker(fd, @intCast(i));
        std.debug.print("backpressure: bytes={d} fds={d} short_sends={d} blocked={d}\n", .{ send_count, sent_fds, partial_count, blocked_count });
    }
    try testing.expectEqual(before, try fdCount());
}

const Listener = struct {
    count: usize = 0,
    fn keymap(self: *Listener, conn: *Conn, _: wl.Keyboard, event: wl.Keyboard.Event) !void {
        const k = switch (event) {
            .keymap => |k| k,
            else => return error.Event,
        };
        defer proof.close(k.fd);
        try expectMarker(k.fd, 93);
        try testing.expectEqual(@as(u32, 4096), k.size);
        try testing.expectError(error.Reentrant, conn.readSome());
        try testing.expectError(error.Reentrant, conn.dispatchPending());
        self.count += 1;
    }
};

test "fragmented actual receive holds descriptors until complete event; callback cannot reenter" {
    const before = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
        const conn = fixture.conn;
        defer fixture.deinit();
        const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
        const seat = try registry.bind(conn.requests(), 1, wl.Seat, 7);
        const keyboard = try seat.getKeyboard(conn.requests());
        var listener: Listener = .{};
        try conn.setListener(keyboard, &listener, Listener.keymap);
        const fd = try marker(93);
        defer proof.close(fd);
        const args: []const protocol.Arg = &.{ .{ .uint = @backingInt(wl.Keyboard.KeymapFormat.xkb_v1) }, .{ .fd = fd }, .{ .uint = 4096 } };
        var buf: [64]u8 = undefined;
        const size = try protocol.wire.encodedSize(wl.Keyboard.interface.events[0].args, args);
        protocol.wire.encode(buf[0..size], keyboard.id, 0, args);
        try testing.expect(try conn.readSome() == .blocked);
        try sendFragment(pair[1], buf[0..1], &.{fd});
        const no_read = try conn.advance(0);
        try testing.expect(no_read.received == .idle and no_read.events == 0);
        const first = try conn.advance(linux.POLL.IN);
        try testing.expectEqual(@as(usize, 1), first.received.transferred.bytes);
        try testing.expectEqual(@as(usize, 1), first.received.transferred.fds);
        try testing.expectEqual(@as(usize, 0), first.events);
        try testing.expectEqual(@as(usize, 1), conn.testSession().unreadFds().len);
        for (1..size) |i| {
            try sendFragment(pair[1], buf[i..][0..1], &.{});
            const step = try conn.advance(linux.POLL.IN);
            try testing.expectEqual(@as(usize, @intFromBool(i == size - 1)), step.events);
        }
        try testing.expectEqual(@as(usize, 1), listener.count);
        try testing.expectEqual(@as(usize, 0), conn.testSession().unreadFds().len);
        try testing.expect(try conn.readSome() == .blocked);
    }
    try testing.expectEqual(before, try fdCount());
}

test "incoming FD admission and kernel truncation fail closed without leaks" {
    const baseline = try fdCount();
    for ([_]usize{ 3, 40 }) |n| {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFdWithLimits(testing.allocator, testing.io, pair[0], .{ .incoming_fds = if (n == 3) 2 else 64 });
        const conn = fixture.conn;
        var alive = true;
        defer if (alive) fixture.deinit();
        const fd = try marker(9);
        defer proof.close(fd);
        const fds: [40]Fd = @splat(fd);
        const before = try fdCount();
        try sendFragment(pair[1], &.{0}, fds[0..n]);
        const expected = if (n == 3) error.CapacityExceeded else error.FileDescriptorsTruncated;
        try testing.expectError(expected, conn.readSome());
        try testing.expect((conn.failure() orelse return error.ExpectedFailure) == expected);
        const admitted: usize = if (n == 3) 2 else 28;
        try testing.expectEqual(admitted, conn.testSession().unreadFds().len);
        try testing.expectEqual(before + admitted, try fdCount());
        try testing.expectError(error.ConnectionFailed, conn.flushSome());
        try testing.expectError(error.ConnectionFailed, conn.readSome());
        try testing.expectError(error.SessionFailed, (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).sync(conn.requests()));
        fixture.deinit();
        alive = false;
        try testing.expectEqual(before - 1, try fdCount());
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "receive allocation failure closes unadmitted descriptors and retains admitted ones" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        const fixture = try Fixture.fromFd(failing.allocator(), testing.io, pair[0]);
        const conn = fixture.conn;
        var alive = true;
        defer if (alive) fixture.deinit();
        try testing.expect((try conn.testSession().readable(4096)).len >= 4096);
        try conn.testSession().in_fds.ensureTotalCapacityPrecise(failing.allocator(), 1);
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        const fd = try marker(2);
        defer proof.close(fd);
        const before = try fdCount();
        try sendFragment(pair[1], &.{0}, &.{ fd, fd, fd });
        try testing.expectError(error.OutOfMemory, conn.readSome());
        try testing.expectEqual(@as(usize, 1), conn.testSession().unreadFds().len);
        try testing.expectEqual(before + 1, try fdCount());
        fixture.deinit();
        alive = false;
        try testing.expectEqual(before - 1, try fdCount());
    }
    try testing.expectEqual(baseline, try fdCount());
}

fn nowNs() !u64 {
    var ts: linux.timespec = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.clock_gettime(.MONOTONIC, &ts)));
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

test "external cancellation needs no read lease and bounded wait poisons only on deadline" {
    const pair = try sockets();
    defer proof.close(pair[1]);
    const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
    const conn = fixture.conn;
    defer fixture.deinit();
    var pipe: [2]Fd = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer proof.close(pipe[0]);
    defer proof.close(pipe[1]);
    try testing.expectEqual(@as(usize, 1), linux.write(pipe[1], "x", 1));
    var fds = [_]linux.pollfd{ try conn.pollInterest(), .{ .fd = pipe[0], .events = linux.POLL.IN, .revents = 0 } };
    try testing.expectEqual(@as(usize, 1), linux.poll(&fds, fds.len, 0));
    try testing.expectEqual(@as(i16, 0), fds[0].revents);
    try testing.expect(fds[1].revents & linux.POLL.IN != 0);
    try testing.expect(conn.failure() == null);
    try testing.expect(try conn.readSome() == .blocked);
    const start = try nowNs();
    try testing.expectError(error.Timeout, conn.dispatchUntil(start + 20 * std.time.ns_per_ms));
    const elapsed = (try nowNs()) - start;
    try testing.expect(elapsed >= 20 * std.time.ns_per_ms and elapsed < 500 * std.time.ns_per_ms);
    try testing.expect((conn.failure() orelse return error.ExpectedFailure) == error.Timeout);
    try testing.expectError(error.SessionFailed, (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).sync(conn.requests()));
}

test "peer EOF poisons transport and prevents queued owned FD transmission" {
    const pair = try sockets();
    const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
    const conn = fixture.conn;
    defer fixture.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
    const shm = try registry.bind(conn.requests(), 1, wl.Shm, 1);
    const fd = try marker(7);
    defer proof.close(fd);
    {
        const pool = try shm.createPool(conn.requests(), .{ .duplicate = fd }, 4096);
        try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(pool)));
    }
    proof.close(pair[1]);
    try testing.expectError(error.ConnectionClosed, conn.readSome());
    try testing.expectError(error.ConnectionFailed, conn.flushSome());
    try testing.expectEqual(@as(usize, 1), conn.testSession().pending().fds.len);
    try testing.expect(conn.testSession().pending().fds[0] != fd);
    try expectMarker(fd, 7);
}

test "incoming byte limit is enforced on real socket and invalid admission consumes socket" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFdWithLimits(testing.allocator, testing.io, pair[0], .{ .incoming_bytes = 8 });
        const conn = fixture.conn;
        defer fixture.deinit();
        // Complete header for a 12-byte delete_id event, incomplete payload.
        const words = [_]u32{ 1, 12 << 16 | 1 };
        try sendFragment(pair[1], std.mem.asBytes(&words), &.{});
        try testing.expectEqual(@as(usize, 8), (try conn.readSome()).transferred.bytes);
        try testing.expectEqual(@as(usize, 0), try conn.dispatchPending());
        try testing.expect(conn.testSession().in.capacity <= 8);
        try testing.expectError(error.CapacityExceeded, conn.readSome());
        try testing.expectError(error.ConnectionFailed, conn.readSome());
    }
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        try testing.expectError(error.InvalidLimits, Fixture.fromFdWithLimits(testing.allocator, testing.io, pair[0], .{ .incoming_bytes = 7 }));
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(pair[0], linux.F.GETFD, 0)));
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "send to a closed peer retains caller-owned descriptor and poisons connection" {
    const pair = try sockets();
    const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
    const conn = fixture.conn;
    defer fixture.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
    const shm = try registry.bind(conn.requests(), 1, wl.Shm, 1);
    const fd = try marker(8);
    defer proof.close(fd);
    {
        const pool = try shm.createPool(conn.requests(), .{ .duplicate = fd }, 4096);
        try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(pool)));
    }
    proof.close(pair[1]);
    const before = conn.testSession().queuedBytes();
    try testing.expectError(error.ConnectionClosed, conn.flushSome());
    try testing.expectEqual(before, conn.testSession().queuedBytes());
    try testing.expectEqual(@as(usize, 1), conn.testSession().pending().fds.len);
    try testing.expect(conn.testSession().pending().fds[0] != fd);
    try testing.expectError(error.ConnectionFailed, conn.flushSome());
    try expectMarker(fd, 8);
}

test "R4 stale listener registration and retirement cannot affect replacement callback" {
    const pair = try sockets();
    defer proof.close(pair[1]);
    const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
    const conn = fixture.conn;
    defer fixture.deinit();
    const display: wl.Display = .{ .id = .display, .stamp = conn.requests().display().stamp };
    const Count = struct {
        n: usize = 0,
        fn done(self: *@This(), _: *Conn, _: wl.Callback, _: wl.Callback.Event) void {
            self.n += 1;
        }
    };
    var count: Count = .{};
    const old = try display.sync(conn.requests());
    try conn.setListener(old, &count, Count.done);
    const done = [_]u32{ @backingInt(old.id), 12 << 16, 1 };
    const retired = [_]u32{ 1, 12 << 16 | 1, @backingInt(old.id) };
    try sendFragment(pair[1], std.mem.asBytes(&done), &.{});
    try sendFragment(pair[1], std.mem.asBytes(&retired), &.{});
    try testing.expect((try conn.readSome()) == .transferred);
    try testing.expectEqual(@as(usize, 1), try conn.dispatchPending());
    try testing.expectEqual(@as(usize, 1), count.n);
    const fresh = try display.sync(conn.requests());
    try testing.expectEqual(old.id, fresh.id);
    try conn.setListener(fresh, &count, Count.done);
    try testing.expectError(error.InvalidObject, conn.setListener(old, &count, Count.done));
    try testing.expectError(error.InvalidObject, conn.clearListener(old));
    try sendFragment(pair[1], std.mem.asBytes(&done), &.{});
    try testing.expect((try conn.readSome()) == .transferred);
    try testing.expectEqual(@as(usize, 1), try conn.dispatchPending());
    try testing.expectEqual(@as(usize, 2), count.n);
}

test "R4 unknown receiver with actual descriptor cannot contaminate subsequent event" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
        const conn = fixture.conn;
        defer fixture.deinit();
        const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
        const seat = try registry.bind(conn.requests(), 1, wl.Seat, 7);
        const keyboard = try seat.getKeyboard(conn.requests());
        var listener: Listener = .{};
        try conn.setListener(keyboard, &listener, Listener.keymap);
        const bad = try marker(11);
        defer proof.close(bad);
        const good = try marker(93);
        defer proof.close(good);
        const unknown = [_]u32{ 99, 8 << 16 };
        const event_words = [_]u32{ @backingInt(keyboard.id), 16 << 16, 1, 4096 };
        try sendFragment(pair[1], std.mem.asBytes(&unknown), &.{bad});
        try sendFragment(pair[1], std.mem.asBytes(&event_words), &.{good});
        try testing.expect((try conn.readSome()) == .transferred);
        try testing.expectError(error.InvalidMessage, conn.dispatchPending());
        try testing.expectEqual(@as(usize, 0), listener.count);
        try testing.expectError(error.ConnectionFailed, conn.readSome());
        try testing.expectError(error.ConnectionFailed, conn.dispatchPending());
        try expectMarker(bad, 11);
        try expectMarker(good, 93);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 transferred non-socket descriptor must be refused and retired" {
    const fd = try marker(17);
    var accepted = false;
    defer if (!accepted and linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) != .BADF) {
        proof.close(fd);
    };
    const result = Fixture.fromFd(testing.allocator, testing.io, fd);
    if (result) |value| {
        value.deinit();
        accepted = true;
        return error.AcceptedNonSocket;
    } else |_| {}
    try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
}

test "R4 adopted socket must be close-on-exec" {
    var pair: [2]Fd = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair)));
    defer proof.close(pair[1]);
    const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
    const conn = fixture.conn;
    defer fixture.deinit();
    const flags = linux.fcntl(conn.testSession().fd_ops.?.protected_fd, linux.F.GETFD, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(flags));
    try testing.expect(flags & linux.FD_CLOEXEC != 0);
}

test "R4 inherited descriptor authority is consumed from environment map" {
    const pair = try sockets();
    defer proof.close(pair[1]);
    var environ = std.process.Environ.Map.init(testing.allocator);
    defer environ.deinit();
    var buf: [32]u8 = undefined;
    try environ.put("WAYLAND_SOCKET", try std.fmt.bufPrint(&buf, "{d}", .{pair[0]}));
    const fixture = try Fixture.connect(testing.allocator, testing.io, &environ);
    defer fixture.deinit();
    try testing.expect(environ.get("WAYLAND_SOCKET") == null);
}

test "R4 adoption rejects unconnected datagram and foreign socket types without leaks" {
    const before = try fdCount();
    for ([_]struct { domain: u32, kind: u32, expected: Conn.ConnectError }{
        .{ .domain = linux.AF.UNIX, .kind = linux.SOCK.STREAM, .expected = error.NotConnected },
        .{ .domain = linux.AF.UNIX, .kind = linux.SOCK.DGRAM, .expected = error.InvalidSocket },
        .{ .domain = linux.AF.INET, .kind = linux.SOCK.STREAM, .expected = error.InvalidSocket },
    }) |item| {
        const rc = linux.socket(item.domain, item.kind | linux.SOCK.CLOEXEC, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: Fd = @intCast(rc);
        try testing.expectError(item.expected, Fixture.fromFd(testing.allocator, testing.io, fd));
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    }
    try testing.expectEqual(before, try fdCount());
}

test "R4 adopted blocking file description is not changed" {
    const pair = try sockets();
    defer proof.close(pair[1]);
    const dup = linux.fcntl(pair[0], linux.F.DUPFD_CLOEXEC, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(dup));
    const alias: Fd = @intCast(dup);
    defer proof.close(alias);
    const original = linux.fcntl(alias, linux.F.GETFL, 0);
    const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
    const conn = fixture.conn;
    defer fixture.deinit();
    try testing.expectEqual(original, linux.fcntl(alias, linux.F.GETFL, 0));
    try testing.expect(try conn.readSome() == .blocked);
    try testing.expectEqual(original, linux.fcntl(alias, linux.F.GETFL, 0));
}

test "R4 invalid inherited authority does not silently fall back" {
    var environ = std.process.Environ.Map.init(testing.allocator);
    defer environ.deinit();
    try environ.put("WAYLAND_DISPLAY", "/proc/self/no-such-wayland");
    for ([_][]const u8{ "", "-1", "+1", "1_0", "2147483648", "not-fd" }) |value| {
        try environ.put("WAYLAND_SOCKET", value);
        try testing.expectError(error.InvalidWaylandSocket, Fixture.connect(testing.allocator, testing.io, &environ));
        try testing.expect(environ.get("WAYLAND_SOCKET") == null);
    }
    try testing.expectError(error.FileNotFound, Fixture.connect(testing.allocator, testing.io, &environ));
}

fn listenPath(path: []const u8) !Fd {
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    try testing.expect(path.len < address.path.len);
    @memcpy(address.path[0..path.len], path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: Fd = @intCast(rc);
    errdefer proof.close(fd);
    // zig-audit: acknowledge ptr_cast
    // reason: Linux bind accepts a generic sockaddr pointer; address is the concrete Unix sockaddr and length is its exact admitted extent.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&address), @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1))));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(fd, 0)));
    return fd;
}

const wait = @import("client").wait;

// Test-only caller startup policy. No retry policy inside Connection.
fn startupUntil(path: []const u8, cancel_fd: Fd, deadline: u64, attempts: *usize) !*Fixture {
    while (true) {
        if (try wait.nowNs() >= deadline) return error.Timeout;
        var interest = [_]linux.pollfd{.{ .fd = cancel_fd, .events = linux.POLL.IN, .revents = 0 }};
        switch (linux.errno(linux.poll(&interest, 1, 0))) {
            .SUCCESS => if (interest[0].revents != 0) return error.Cancelled,
            .INTR => continue,
            else => return error.Unexpected,
        }
        attempts.* += 1;
        return Fixture.connectToPath(testing.allocator, testing.io, path) catch |err| switch (err) {
            error.ConnectWouldBlock, error.ConnectInterrupted => {
                const retry_at = @min(deadline, (try wait.nowNs()) + 5 * std.time.ns_per_ms);
                while (true) {
                    switch (try wait.until(&interest, retry_at)) {
                        .ready => return error.Cancelled,
                        .interrupted => continue,
                        .timeout => break,
                    }
                }
                continue;
            },
            else => return err,
        };
    }
}

test "R4 saturated Unix listen queue is retryable with bounded caller deadline and cancellation" {
    const baseline = try fdCount();
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [108]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/wayland", .{tmp.sub_path});
        const server = try listenPath(path);
        defer proof.close(server);
        const first_owner = try Fixture.connectToPath(testing.allocator, testing.io, path);
        defer first_owner.deinit();
        const first = first_owner.conn;
        const flags = linux.fcntl(first.testSession().fd_ops.?.protected_fd, linux.F.GETFL, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(flags));
        try testing.expect(flags & (1 << @bitOffsetOf(linux.O, "NONBLOCK")) != 0);
        try testing.expect(linux.fcntl(first.testSession().fd_ops.?.protected_fd, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0);
        const before = try fdCount();
        try testing.expectError(error.ConnectWouldBlock, Fixture.connectToPath(testing.allocator, testing.io, path));
        try testing.expectEqual(before, try fdCount());
        var pipe: [2]Fd = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })));
        defer proof.close(pipe[0]);
        defer proof.close(pipe[1]);
        var attempts: usize = 0;
        const start = try wait.nowNs();
        try testing.expectError(error.Timeout, startupUntil(path, pipe[0], start + 30 * std.time.ns_per_ms, &attempts));
        const elapsed = (try wait.nowNs()) - start;
        try testing.expect(elapsed >= 30 * std.time.ns_per_ms and elapsed < 500 * std.time.ns_per_ms);
        try testing.expect(attempts > 0 and attempts <= 7);
        const timed_attempts = attempts;
        try testing.expectEqual(@as(usize, 1), linux.write(pipe[1], "x", 1));
        try testing.expectError(error.Cancelled, startupUntil(path, pipe[0], (try wait.nowNs()) + std.time.ns_per_s, &attempts));
        try testing.expectEqual(timed_attempts, attempts);
        var value: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), linux.read(pipe[0], &value, 1));
        const accepted_raw = linux.accept4(server, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(accepted_raw));
        const accepted: Fd = @intCast(accepted_raw);
        defer proof.close(accepted);
        const second = try startupUntil(path, pipe[0], (try wait.nowNs()) + std.time.ns_per_s, &attempts);
        defer second.deinit();
        const second_raw = linux.accept4(server, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(second_raw));
        proof.close(@intCast(second_raw));
        std.debug.print("Unix backlog: EAGAIN; {d} attempts in {d}us; cancel before retry; recovered after accept\n", .{ timed_attempts, elapsed / std.time.ns_per_us });
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 path limits and listening socket adoption refuse without leaks" {
    const before = try fdCount();
    try testing.expectError(error.InvalidPath, Fixture.connectToPath(testing.allocator, testing.io, ""));
    try testing.expectError(error.InvalidPath, Fixture.connectToPath(testing.allocator, testing.io, "abc\x00def"));
    const oversized: [108]u8 = @splat('x');
    try testing.expectError(error.NameTooLong, Fixture.connectToPath(testing.allocator, testing.io, &oversized));
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [108]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/wayland", .{tmp.sub_path});
        const server = try listenPath(path);
        try testing.expectError(error.NotConnected, Fixture.fromFd(testing.allocator, testing.io, server));
        try testing.expectError(error.ConnectionRefused, Fixture.connectToPath(testing.allocator, testing.io, path));
    }
    try testing.expectEqual(before, try fdCount());
}

const Signals = proof.Signals;

test "R4 actual EINTR preserves absolute deadline and caller-owned cancellation interests" {
    const pair = try sockets();
    defer proof.close(pair[1]);
    const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
    const conn = fixture.conn;
    defer fixture.deinit();
    const action: linux.Sigaction = .{ .handler = .{ .handler = Signals.handler }, .mask = linux.sigemptyset(), .flags = 0 };
    var previous: linux.Sigaction = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.USR1, &action, &previous)));
    defer {
        const result = linux.errno(linux.sigaction(.USR1, &previous, null));
        if (result != .SUCCESS) std.debug.panic("fixture signal handler restoration: {t}", .{result});
    }
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .USR1);
    var old_mask: linux.sigset_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.UNBLOCK, &mask, &old_mask)));
    defer {
        const result = linux.errno(linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null));
        if (result != .SUCCESS) std.debug.panic("fixture signal mask restoration: {t}", .{result});
    }
    @atomicStore(u32, &Signals.received, 0, .monotonic);
    const timer = try Signals.timer();
    defer Signals.stopTimer(timer);
    var pipe: [2]Fd = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer proof.close(pipe[0]);
    defer proof.close(pipe[1]);
    var interest = [_]linux.pollfd{ try conn.pollInterest(), .{ .fd = pipe[0], .events = linux.POLL.IN, .revents = 0 } };
    const start = try wait.nowNs();
    const deadline = start + 50 * std.time.ns_per_ms;
    var interrupted: usize = 0;
    while (true) {
        switch (try wait.until(&interest, deadline)) {
            .timeout => break,
            .interrupted => {
                interrupted += 1;
                try testing.expectEqual(@as(i16, 0), interest[0].revents);
                try testing.expectEqual(@as(i16, 0), interest[1].revents);
            },
            .ready => return error.UnexpectedReadiness,
        }
    }
    const elapsed = (try wait.nowNs()) - start;
    try testing.expect(interrupted > 0 and @atomicLoad(u32, &Signals.received, .monotonic) >= interrupted);
    try testing.expect(elapsed >= 50 * std.time.ns_per_ms and elapsed < 500 * std.time.ns_per_ms);
    try testing.expect(conn.failure() == null);
    try testing.expectEqual(@as(usize, 1), linux.write(pipe[1], "c", 1));
    const cancel_deadline = (try wait.nowNs()) + 500 * std.time.ns_per_ms;
    while (true) switch (try wait.until(&interest, cancel_deadline)) {
        .ready => break,
        .interrupted => continue,
        .timeout => return error.CancelNotReady,
    };
    try testing.expect(interest[1].revents & linux.POLL.IN != 0 and interest[0].revents == 0);
    try testing.expectEqual(@as(usize, 0), (try conn.advance(0)).events);
    try testing.expect(conn.failure() == null);
    std.debug.print("actual EINTR: {d} interrupted waits, {d}us total for 50ms deadline, cancel ready\n", .{ interrupted, elapsed / std.time.ns_per_us });
}

test "R4 duplicated descriptor survives caller close and exact numeric reuse before send" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
        const conn = fixture.conn;
        defer fixture.deinit();
        const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
        const shm = try registry.bind(conn.requests(), 1, wl.Shm, 1);
        const original = try marker(0);
        defer proof.close(original);
        const replacement = try marker(93);
        defer proof.close(replacement);
        {
            const pool = try shm.createPool(conn.requests(), .{ .duplicate = original }, 4096);
            try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(pool)));
        }
        const owned = conn.testSession().pending().fds[0];
        try testing.expect(owned != original);
        try expectMarker(owned, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.dup3(replacement, original, linux.SOCK.CLOEXEC)));
        try expectMarker(original, 93);
        try expectMarker(owned, 0);
        const expected = try testing.allocator.dupe(u8, conn.testSession().pending().bytes);
        defer testing.allocator.free(expected);
        const received = try testing.allocator.alloc(u8, expected.len);
        defer testing.allocator.free(received);
        try conn.flush();
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(owned, linux.F.GETFD, 0)));
        var offset: usize = 0;
        var index: usize = 0;
        for (0..100) |_| {
            if (offset == received.len) break;
            offset += try drainPeer(pair[1], received[offset..], &index);
        }
        try testing.expectEqual(expected.len, offset);
        try testing.expectEqualSlices(u8, expected, received);
        try testing.expectEqual(@as(usize, 1), index);
        try expectMarker(original, 93);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 moved descriptor retires on positive short send; blocked and abandoned owners close once" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
        const conn = fixture.conn;
        var alive = true;
        defer if (alive) fixture.deinit();
        const snd: c_int = 2048;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setsockopt(conn.testSession().fd_ops.?.protected_fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&snd).ptr, @sizeOf(c_int))));
        const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
        const compositor = try registry.bind(conn.requests(), 1, wl.Compositor, 4);
        const shm = try registry.bind(conn.requests(), 2, wl.Shm, 1);
        const region = try compositor.createRegion(conn.requests());
        var first = try marker(0);
        defer if (first >= 0) {
            proof.close(first);
        };
        const first_number = first;
        for (0..1800) |_| try region.add(conn.requests(), 0, 0, 1, 1);
        {
            const pool = try shm.createPool(conn.requests(), .{ .move = &first }, 4096);
            try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(pool)));
        }
        try testing.expectEqual(@as(Fd, -1), first);
        try expectMarker(first_number, 0);
        const size = conn.testSession().queuedBytes();
        const progress = try conn.flushSome();
        try testing.expect(progress == .transferred);
        try testing.expect(progress.transferred.bytes < size);
        try testing.expectEqual(@as(usize, 1), progress.transferred.fds);
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(first_number, linux.F.GETFD, 0)));
        var sent = progress.transferred.bytes;
        for (0..64) |_| {
            const next = try conn.flushSome();
            if (next == .blocked) break;
            try testing.expect(next == .transferred);
            sent += next.transferred.bytes;
        }
        try testing.expect(conn.testSession().queuedBytes() > 0);
        var second = try marker(1);
        defer if (second >= 0) {
            proof.close(second);
        };
        const second_number = second;
        const retained = try marker(2);
        defer proof.close(retained);
        {
            const pool = try shm.createPool(conn.requests(), .{ .move = &second }, 4096);
            try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(pool)));
        }
        {
            const pool = try shm.createPool(conn.requests(), .{ .duplicate = retained }, 4096);
            try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(pool)));
        }
        const copies = try testing.allocator.dupe(Fd, conn.testSession().pending().fds);
        defer testing.allocator.free(copies);
        try testing.expectEqual(@as(usize, 2), copies.len);
        try testing.expectEqual(second_number, copies[0]);
        try testing.expect(copies[1] != retained);
        try testing.expectEqual(@as(Fd, -1), second);
        try testing.expect(try conn.flushSome() == .blocked);
        try expectMarker(copies[0], 1);
        try expectMarker(copies[1], 2);
        fixture.deinit();
        alive = false;
        for (copies) |fd| try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
        try expectMarker(retained, 2);
        var buffer: [4096]u8 = undefined;
        var received: usize = 0;
        var index: usize = 0;
        for (0..64) |_| {
            if (received == sent) break;
            received += try drainPeer(pair[1], buffer[0..@min(buffer.len, sent - received)], &index);
        }
        try testing.expectEqual(sent, received);
        try testing.expectEqual(@as(usize, 1), index);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 move rejection leaves source and constructor unchanged, live queue refuses fixture and aliases" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFdWithLimits(testing.allocator, testing.io, pair[0], .{ .outgoing_fds = 1 });
        const conn = fixture.conn;
        defer fixture.deinit();
        const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
        const shm = try registry.bind(conn.requests(), 1, wl.Shm, 1);
        var pipe: [2]Fd = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{})));
        defer proof.close(pipe[0]);
        defer if (pipe[1] >= 0) {
            proof.close(pipe[1]);
        };
        const before = conn.testSession().queuedBytes();
        const source = pipe[1];
        try testing.expectError(error.DescriptorNotCloexec, shm.createPool(conn.requests(), .{ .move = &pipe[1] }, 4096));
        try testing.expectEqual(source, pipe[1]);
        try testing.expectEqual(before, conn.testSession().queuedBytes());
        try testing.expectError(error.DescriptorPolicy, shm.createPool(conn.requests(), .{ .fixture = source }, 4096));
        var socket_alias = conn.testSession().fd_ops.?.protected_fd;
        try testing.expectError(error.DescriptorAliased, shm.createPool(conn.requests(), .{ .move = &socket_alias }, 4096));
        try testing.expectEqual(conn.testSession().fd_ops.?.protected_fd, socket_alias);
        var valid = try marker(0);
        defer if (valid >= 0) {
            proof.close(valid);
        };
        const number = valid;
        {
            const pool = try shm.createPool(conn.requests(), .{ .move = &valid }, 4096);
            try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(pool)));
        }
        try testing.expectEqual(@as(Fd, -1), valid);
        var other = try marker(1);
        defer if (other >= 0) {
            proof.close(other);
        };
        const other_number = other;
        const queued = conn.testSession().queuedBytes();
        try testing.expectError(error.CapacityExceeded, shm.createPool(conn.requests(), .{ .move = &other }, 4096));
        try testing.expectEqual(other_number, other);
        try testing.expectEqual(queued, conn.testSession().queuedBytes());
        try expectMarker(number, 0);
        try expectMarker(other, 1);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 multiple descriptor arguments cannot use a number opened by an earlier duplicate" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        const fixture = try Fixture.fromFd(testing.allocator, testing.io, pair[0]);
        const conn = fixture.conn;
        defer fixture.deinit();
        const registry = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).getRegistry(conn.requests());
        const Multi = struct {
            id: protocol.ObjectId,
            stamp: u64,
            /// Test-only two-FD signature used to exercise atomic descriptor admission.
            pub const interface: protocol.Interface = .{
                .name = "multi-fd-probe",
                .version = 1,
                .requests = &.{.{ .name = "send", .args = &.{ .{ .kind = .fd }, .{ .kind = .fd } } }},
                .events = &.{},
            };
        };
        const target = try registry.bind(conn.requests(), 1, Multi, 1);
        const source = try marker(0);
        defer proof.close(source);
        const rc = linux.fcntl(source, linux.F.DUPFD_CLOEXEC, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const missing: Fd = @intCast(rc);
        proof.close(missing);
        const bytes = conn.testSession().queuedBytes();
        const fds = try fdCount();
        try testing.expectError(error.InvalidDescriptor, conn.testSession().requestKnown(protocol.handle(target), &Multi.interface, 0, &.{
            .{ .fd = .{ .duplicate = source } }, .{ .fd = .{ .duplicate = missing } },
        }));
        try testing.expectEqual(bytes, conn.testSession().queuedBytes());
        try testing.expectEqual(@as(usize, 0), conn.testSession().pending().fds.len);
        try testing.expectEqual(fds, try fdCount());
        try expectMarker(source, 0);
    }
    try testing.expectEqual(baseline, try fdCount());
}

const Domain = @import("client").Domain;
const Owner = @import("client").Owner;

test "R4 opaque borrow and copied owner/domain reject without touching canonical resources" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var domain = Domain.init(2);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var original: Owner = .{};
        defer original.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var source = pair[0];
        const conn = try original.adopt(&domain, testing.allocator, &source, .{});
        try testing.expectEqual(@as(Fd, -1), source);
        try testing.expect(@typeInfo(Conn) == .@"opaque");
        try testing.expect(@typeInfo(protocol.Requests) == .@"opaque");
        var copied = original;
        var copied_domain = domain;
        try testing.expectError(error.InvalidOwner, copied.borrow());
        try testing.expectError(error.InvalidOwner, copied.close());
        try testing.expectError(error.InvalidDomain, copied_domain.deinit());
        try testing.expectError(error.DomainBusy, domain.deinit());
        try testing.expectEqual(conn, try original.borrow());
        try testing.expectEqual(pair[0], (try conn.pollInterest()).fd);
        try original.close();
        try original.close();
        try testing.expectError(error.NoConnection, original.borrow());
        // Copy is rejected before it can follow its now-expired pointer.
        try testing.expectError(error.InvalidOwner, copied.close());
        try testing.expectError(error.InvalidOwner, copied.borrow());
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(pair[0], linux.F.GETFD, 0)));
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 same socket number and distinct dup alias cannot acquire second domain owner" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var domain = Domain.init(2);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var original: Owner = .{};
        defer original.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var second: Owner = .{};
        defer second.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var source = pair[0];
        const conn = try original.adopt(&domain, testing.allocator, &source, .{});
        var same_number = pair[0];
        try testing.expectError(error.DuplicateSocket, second.adopt(&domain, testing.allocator, &same_number, .{}));
        try testing.expectEqual(@as(Fd, -1), same_number);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(pair[0], linux.F.GETFD, 0)));
        const rc = linux.fcntl(pair[0], linux.F.DUPFD_CLOEXEC, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const number: Fd = @intCast(rc);
        var alias = number;
        try testing.expectError(error.DuplicateSocket, second.adopt(&domain, testing.allocator, &alias, .{}));
        try testing.expectEqual(@as(Fd, -1), alias);
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(number, linux.F.GETFD, 0)));
        try testing.expectEqual(@as(usize, 1), domain.count);
        try testing.expectEqual(pair[0], (try conn.pollInterest()).fd);
        try testing.expect(try conn.readSome() == .blocked);
        try testing.expectError(error.NoConnection, second.borrow());
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 reentrant close and roundtrip refuse before mutation" {
    const pair = try sockets();
    defer proof.close(pair[1]);
    var domain = Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    var owner: Owner = .{};
    defer owner.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    var source = pair[0];
    const conn = try owner.adopt(&domain, testing.allocator, &source, .{});
    const display: wl.Display = .{ .id = .display, .stamp = conn.requests().display().stamp };
    const callback = try display.sync(conn.requests());
    const Probe = struct {
        n: usize = 0,
        owner: *Owner,
        fn done(self: *@This(), c: *Conn, _: wl.Callback, _: wl.Callback.Event) !void {
            const bytes = c.testSession().queuedBytes();
            try testing.expectError(error.Reentrant, self.owner.close());
            try testing.expectError(error.Reentrant, c.roundtrip());
            try testing.expectError(error.Reentrant, c.flush());
            try testing.expectError(error.Reentrant, c.flushSome());
            try testing.expectError(error.Reentrant, c.read());
            try testing.expectError(error.Reentrant, c.dispatch());
            try testing.expectEqual(bytes, c.testSession().queuedBytes());
            try testing.expectEqual(c, try self.owner.borrow());
            self.n += 1;
        }
    };
    var probe: Probe = .{ .owner = &owner };
    try conn.setListener(callback, &probe, Probe.done);
    const words = [_]u32{ @backingInt(callback.id), 12 << 16, 1 };
    try sendFragment(pair[1], std.mem.asBytes(&words), &.{});
    try testing.expect((try conn.readSome()) == .transferred);
    try testing.expectEqual(@as(usize, 1), try conn.dispatchPending());
    try testing.expectEqual(@as(usize, 1), probe.n);
    try owner.close();
    try testing.expectEqual(@as(usize, 0), domain.count);
}

test "R4 domain capacity owner busy and OOM preserve exact adoption authority" {
    const baseline = try fdCount();
    {
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var first: Owner = .{};
        defer first.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var second: Owner = .{};
        defer second.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        const pair = try sockets();
        defer proof.close(pair[1]);
        var source = pair[0];
        {
            const adopted = try first.adopt(&domain, testing.allocator, &source, .{});
            try testing.expectEqual(adopted, try first.borrow());
            try testing.expectEqual(@as(Fd, -1), source);
        }
        const other = try sockets();
        defer proof.close(other[1]);
        var fd = other[0];
        try testing.expectError(error.OwnerBusy, first.adopt(&domain, testing.allocator, &fd, .{}));
        try testing.expectEqual(other[0], fd);
        try testing.expectError(error.ConnectionLimit, second.adopt(&domain, testing.allocator, &fd, .{}));
        try testing.expectEqual(@as(Fd, -1), fd);
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(other[0], linux.F.GETFD, 0)));
        try first.close();
        // Fail before state allocation, then after state allocation but
        // during Session allocation. Neither can leave a live claim.
        for (0..2) |fail_index| {
            const failed_pair = try sockets();
            defer proof.close(failed_pair[1]);
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            var candidate = failed_pair[0];
            try testing.expectError(error.OutOfMemory, second.adopt(&domain, failing.allocator(), &candidate, .{}));
            try testing.expectEqual(@as(Fd, -1), candidate);
            try testing.expectEqual(@as(usize, 0), domain.count);
            try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(failed_pair[0], linux.F.GETFD, 0)));
        }
        const fresh = try sockets();
        defer proof.close(fresh[1]);
        var next = fresh[0];
        const conn = try second.adopt(&domain, testing.allocator, &next, .{});
        try testing.expectEqual(fresh[0], (try conn.pollInterest()).fd);
        try second.close();
        try domain.deinit();
        const last = try sockets();
        defer proof.close(last[1]);
        defer proof.close(last[0]);
        var last_fd = last[0];
        try testing.expectError(error.DomainClosed, second.adopt(&domain, testing.allocator, &last_fd, .{}));
        try testing.expectEqual(last[0], last_fd);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 sibling connections cannot adopt or queue descriptors already owned by the domain" {
    const baseline = try fdCount();
    {
        const pair_a = try sockets();
        defer proof.close(pair_a[1]);
        const pair_b = try sockets();
        defer proof.close(pair_b[1]);
        var domain = Domain.init(3);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var a: Owner = .{};
        defer a.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var b: Owner = .{};
        defer b.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var third: Owner = .{};
        defer third.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var fd_a = pair_a[0];
        var fd_b = pair_b[0];
        const ca = try a.adopt(&domain, testing.allocator, &fd_a, .{});
        const cb = try b.adopt(&domain, testing.allocator, &fd_b, .{});
        const ra = try (wl.Display{ .id = .display, .stamp = ca.requests().display().stamp }).getRegistry(ca.requests());
        const rb = try (wl.Display{ .id = .display, .stamp = cb.requests().display().stamp }).getRegistry(cb.requests());
        const sa = try ra.bind(ca.requests(), 1, wl.Shm, 1);
        const sb = try rb.bind(cb.requests(), 1, wl.Shm, 1);
        var source = try marker(17);
        defer if (source >= 0) {
            proof.close(source);
        };
        const queued = source;
        {
            const pool = try sa.createPool(ca.requests(), .{ .move = &source }, 4096);
            try testing.expectEqual(@as(?u32, 1), ca.requests().versionOf(protocol.handle(pool)));
        }
        try testing.expectEqual(@as(Fd, -1), source);
        var mistaken = queued;
        try testing.expectError(error.DescriptorOwned, third.adopt(&domain, testing.allocator, &mistaken, .{}));
        try testing.expectEqual(@as(Fd, -1), mistaken);
        try expectMarker(queued, 17);
        const before = cb.testSession().queuedBytes();
        var moved_alias = queued;
        try testing.expectError(error.DescriptorAliased, sb.createPool(cb.requests(), .{ .move = &moved_alias }, 4096));
        try testing.expectEqual(queued, moved_alias);
        try testing.expectError(error.DescriptorAliased, sb.createPool(cb.requests(), .{ .duplicate = pair_a[0] }, 4096));
        // Incoming authority is still owned by ca until event delivery.
        const inbound = try marker(18);
        defer proof.close(inbound);
        try sendFragment(pair_a[1], &.{0}, &.{inbound});
        const read = try ca.readSome();
        try testing.expectEqual(@as(usize, 1), read.transferred.bytes);
        try testing.expectEqual(@as(usize, 1), read.transferred.fds);
        const received = ca.testSession().unreadFds()[0];
        var receive_alias = received;
        try testing.expectError(error.DescriptorOwned, third.adopt(&domain, testing.allocator, &receive_alias, .{}));
        try testing.expectEqual(@as(Fd, -1), receive_alias);
        try testing.expectError(error.DescriptorAliased, sb.createPool(cb.requests(), .{ .duplicate = received }, 4096));
        try expectMarker(received, 18);
        try testing.expectEqual(before, cb.testSession().queuedBytes());
        try testing.expectEqual(@as(usize, 2), domain.count);
        try a.close(); // Unlink non-head owner; sibling remains usable.
        try testing.expectEqual(@as(usize, 1), domain.count);
        try testing.expectEqual(pair_b[0], (try cb.pollInterest()).fd);
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(queued, linux.F.GETFD, 0)));
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(received, linux.F.GETFD, 0)));
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 failed listener reentry leaves owner available for exact retirement" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var fd = pair[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const callback = try (wl.Display{ .id = .display, .stamp = conn.requests().display().stamp }).sync(conn.requests());
        const Handler = struct {
            fn done(o: *Owner, _: *Conn, _: wl.Callback, _: wl.Callback.Event) !void {
                try o.close();
            }
        };
        try conn.setListener(callback, &owner, Handler.done);
        const words = [_]u32{ @backingInt(callback.id), 12 << 16, 1 };
        try sendFragment(pair[1], std.mem.asBytes(&words), &.{});
        try testing.expect((try conn.readSome()) == .transferred);
        try testing.expectError(error.Reentrant, conn.dispatchPending());
        try testing.expect((conn.failure() orelse return error.ExpectedFailure) == error.Reentrant);
        try testing.expectEqual(conn, try owner.borrow());
        try testing.expectEqual(@as(usize, 1), domain.count);
        try owner.close();
        try testing.expectEqual(@as(usize, 0), domain.count);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "R4 readiness is bound to the exact owner occurrence across sibling and reopen" {
    var domain = Domain.init(2);
    defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    var a: Owner = .{};
    defer a.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    var b: Owner = .{};
    defer b.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    const pair_a = try sockets();
    defer proof.close(pair_a[1]);
    const pair_b = try sockets();
    defer proof.close(pair_b[1]);
    var fd_a = pair_a[0];
    var fd_b = pair_b[0];
    {
        const adopted = try a.adopt(&domain, testing.allocator, &fd_a, .{});
        try testing.expectEqual(adopted, try a.borrow());
        try testing.expectEqual(@as(Fd, -1), fd_a);
    }
    {
        const adopted = try b.adopt(&domain, testing.allocator, &fd_b, .{});
        try testing.expectEqual(adopted, try b.borrow());
        try testing.expectEqual(@as(Fd, -1), fd_b);
    }
    var stale = try a.interest();
    stale.poll.revents = linux.POLL.IN;
    try testing.expectError(error.StaleInterest, b.advance(stale));
    try a.close();
    try testing.expectError(error.NoConnection, a.advance(stale));
    const replacement = try sockets();
    defer proof.close(replacement[1]);
    var next = replacement[0];
    // The kernel should reuse the just retired descriptor. Explicitly
    // require the same number for this Linux fixture, not just new identity.
    try testing.expectEqual(stale.poll.fd, next);
    const fresh = try a.adopt(&domain, testing.allocator, &next, .{});
    try testing.expectError(error.StaleInterest, a.advance(stale));
    try testing.expect(fresh.failure() == null);
    const valid = try a.interest();
    try testing.expectEqual(@as(usize, 0), (try a.advance(valid)).events);
}

test "local callback retirement is occurrence checked, queues no bytes and permits server deletion without done" {
    const baseline = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var fd = pair[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const req = conn.requests();
        const display: wl.Display = .{ .id = .display, .stamp = req.display().stamp };
        try testing.expectError(error.InvalidObject, conn.retireCallback(display));
        const Count = struct {
            n: usize = 0,
            fn done(self: *@This(), _: *Conn, _: wl.Callback, _: wl.Callback.Event) void {
                self.n += 1;
            }
        };
        var count: Count = .{};
        const old = try display.sync(req);
        try conn.setListener(old, &count, Count.done);
        const bytes = conn.testSession().queuedBytes();
        try conn.retireCallback(old);
        try testing.expectEqual(bytes, conn.testSession().queuedBytes());
        try testing.expectEqual(@as(?u32, null), req.versionOf(protocol.handle(old)));
        try testing.expectError(error.InvalidObject, conn.retireCallback(old));
        const deletion = [_]u32{ 1, 12 << 16 | 1, @backingInt(old.id) };
        try sendFragment(pair[1], std.mem.asBytes(&deletion), &.{});
        try testing.expect((try conn.readSome()) == .transferred);
        try testing.expectEqual(@as(usize, 0), try conn.dispatchPending());
        const fresh = try display.sync(req);
        try testing.expectEqual(old.id, fresh.id);
        try testing.expect(old.stamp != fresh.stamp);
        try testing.expectError(error.InvalidObject, conn.retireCallback(old));
        try conn.setListener(fresh, &count, Count.done);
        const completion = [_]u32{ @backingInt(fresh.id), 12 << 16, 1, 1, 12 << 16 | 1, @backingInt(fresh.id) };
        try sendFragment(pair[1], std.mem.asBytes(&completion), &.{});
        try testing.expect((try conn.readSome()) == .transferred);
        try testing.expectEqual(@as(usize, 1), try conn.dispatchPending());
        try testing.expectEqual(@as(usize, 1), count.n);
        try testing.expect(conn.failure() == null);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "descriptor oracle retires every received fd on failed marker validation" {
    const before = try proof.fdCount();
    {
        const pair = try proof.sockets();
        defer proof.close(pair[0]);
        defer proof.close(pair[1]);
        const wrong = try proof.marker(9);
        defer proof.close(wrong);
        const later = try proof.marker(1);
        defer proof.close(later);
        const baseline = try proof.fdCount();
        try proof.sendFragment(pair[0], &.{0}, &.{ wrong, later });
        var bytes: [16]u8 = undefined;
        var index: usize = 0;
        try testing.expectError(error.TestExpectedEqual, proof.drainPeer(pair[1], &bytes, &index));
        try testing.expectEqual(@as(usize, 0), index);
        try testing.expectEqual(baseline, try proof.fdCount());
        try proof.expectMarker(wrong, 9);
        try proof.expectMarker(later, 1);
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "owned socket preserves fragmented frames and early or late SCM rights across frame boundaries" {
    const socket = @import("wayland_socket.zig");
    const wire = @import("wayland_wire.zig");
    const before = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var rx = socket.Receive.init(pair[0]);
        defer rx.deinit();
        try testing.expectEqual(.blocked, try rx.advance());

        const first = try marker(33);
        defer proof.close(first);
        const second = try marker(77);
        defer proof.close(second);
        var bytes: [24]u8 = undefined;
        var no_rights = try wire.Builder.init(bytes[0..12], 1, 0);
        try no_rights.word(3);
        var needs_rights = try wire.Builder.init(bytes[12..24], 7, 2);
        try needs_rights.word(42);

        var early = try socket.Send.init(no_rights.finish()[0..1], &.{first});
        try testing.expectEqual(@as(usize, 1), try early.advance(pair[1]));
        try testing.expect(early.complete());
        try testing.expectEqual(@as(usize, 0), try early.advance(pair[1]));
        try testing.expectEqual(.progress, try rx.advance());
        try testing.expect((try rx.take(&.{})) == null);

        const tail = no_rights.finish()[1..];
        var middle = try socket.Send.init(tail, &.{});
        try testing.expectEqual(tail.len, try middle.advance(pair[1]));
        const frame = needs_rights.finish();
        try sendFragment(pair[1], frame, &.{});
        var received: [2]Fd = undefined;
        while ((try rx.take(&.{})) == null) try testing.expectEqual(.progress, try rx.advance());
        while ((try rx.peek()) == null) try testing.expectEqual(.progress, try rx.advance());
        try testing.expect((try rx.take(&received)) == null);
        try testing.expectEqual(@as(u32, 7), (try rx.peek()).?.object);

        // The second FD arrives with the following frame, but is consumed
        // using the signature of the frame already waiting at the head.
        try sendFragment(pair[1], no_rights.finish(), &.{second});
        try testing.expectEqual(.progress, try rx.advance());
        const decoded = (try rx.take(&received)).?;
        defer for (received) |fd| proof.close(fd);
        try expectMarker(received[0], 33);
        try expectMarker(received[1], 77);
        try testing.expectEqual(@as(u16, 2), decoded.opcode);
        var arguments: wire.Reader = .{ .bytes = decoded.payload };
        try testing.expectEqual(@as(u32, 42), try arguments.word());
        try testing.expect((try rx.take(&.{})) != null);
    }
    try testing.expectEqual(before, try fdCount());
}

test "owned socket closes both queued and excess rights when its descriptor budget is exhausted" {
    const socket = @import("wayland_socket.zig");
    const before = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var rx = socket.Receive.init(pair[0]);
        defer rx.deinit();
        const fd = try marker(19);
        defer proof.close(fd);
        try sendFragment(pair[1], "a", &.{fd});
        try testing.expectEqual(.progress, try rx.advance());
        var repeats: [64]Fd = undefined;
        @memset(&repeats, fd);
        try sendFragment(pair[1], "b", &repeats);
        try testing.expectError(error.DescriptorLimit, rx.advance());
        try testing.expectError(error.ConnectionFailed, rx.peek());
        try testing.expectEqual(before + 3, try fdCount());
    }
    try testing.expectEqual(before, try fdCount());
}

test "owned socket rejects EOF in a fragmented frame and retires its unclaimed right" {
    const socket = @import("wayland_socket.zig");
    const before = try fdCount();
    {
        const pair = try sockets();
        {
            defer proof.close(pair[1]);
            const fd = marker(93) catch |err| {
                proof.close(pair[0]);
                return err;
            };
            defer proof.close(fd);
            sendFragment(pair[1], "a", &.{fd}) catch |err| {
                proof.close(pair[0]);
                return err;
            };
        }
        var rx = socket.Receive.init(pair[0]);
        defer rx.deinit();
        try testing.expectEqual(.progress, try rx.advance());
        try testing.expectError(error.TruncatedStream, rx.advance());
        try testing.expectEqual(before + 1, try fdCount());
    }
    try testing.expectEqual(before, try fdCount());
}

test "owned sender sends rights once across real short writes and EAGAIN" {
    const socket = @import("wayland_socket.zig");
    const before = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[0]);
        defer proof.close(pair[1]);
        const snd: c_int = 2048;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setsockopt(pair[0], linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&snd).ptr, @sizeOf(c_int))));
        const fd = try marker(91);
        defer proof.close(fd);
        const body: [32 * 1024]u8 = @splat(0xbd);
        var tx = try socket.Send.init(&body, &.{fd});
        const first = try tx.advance(pair[0]);
        try testing.expect(first > 0 and first < body.len);
        try testing.expectEqual(@as(usize, 0), try tx.advance(pair[0]));
        var bytes: [body.len]u8 = undefined;
        var got_fds: [8]Fd = undefined;
        var got_count: usize = 0;
        defer for (got_fds[0..got_count]) |received| proof.close(received);
        var used: usize = 0;
        for (0..32) |_| {
            used += try proof.receiveFragment(pair[1], bytes[used..], &got_fds, &got_count);
            if (used == bytes.len) break;
            const sent = try tx.advance(pair[0]);
            try testing.expect(sent > 0);
        }
        try testing.expect(tx.complete());
        try testing.expectEqual(body.len, used);
        try testing.expectEqualSlices(u8, &body, &bytes);
        try testing.expectEqual(@as(usize, 1), got_count);
        try expectMarker(got_fds[0], 91);
    }
    try testing.expectEqual(before, try fdCount());
}

test "owned receive leaves room for a right arriving after a maximum-size frame" {
    const socket = @import("wayland_socket.zig");
    const wire = @import("wayland_wire.zig");
    const pair = try sockets();
    defer proof.close(pair[1]);
    var rx = socket.Receive.init(pair[0]);
    defer rx.deinit();
    const fd = try marker(31);
    defer proof.close(fd);
    var first: [wire.max_message_size]u8 = undefined;
    const contents: [wire.max_message_size - wire.header_size - 4]u8 = @splat(7);
    var frame = try wire.Builder.init(&first, 1, 0);
    try frame.array(&contents);
    var tx = try socket.Send.init(frame.finish(), &.{});
    for (0..64) |_| {
        if (tx.complete() and (try rx.peek()) != null) break;
        const sent = try tx.advance(pair[1]);
        const read = try rx.advance();
        try testing.expect(sent != 0 or read == .progress);
    }
    try testing.expect(tx.complete());
    var right: [1]Fd = undefined;
    try testing.expect((try rx.peek()) != null);
    try testing.expect((try rx.take(&right)) == null);
    var second: [wire.header_size]u8 = undefined;
    var next = try wire.Builder.init(&second, 1, 1);
    try sendFragment(pair[1], next.finish(), &.{fd});
    try testing.expectEqual(.progress, try rx.advance());
    try testing.expect((try rx.take(&right)) != null);
    defer proof.close(right[0]);
    try expectMarker(right[0], 31);
    try testing.expectEqual(@as(u16, 1), (try rx.take(&.{})).?.opcode);
}

test "owned connection queues bytes and descriptor copies atomically" {
    const Connection = @import("wayland_connection.zig").Connection;
    const codec = @import("wayland_wire.zig");
    const before = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var connection = Connection.adopt(pair[0]);
        defer connection.deinit();
        var body: [12]u8 = undefined;
        var build = try codec.Builder.init(&body, 1, 0);
        try build.word(2);
        {
            const fd = try marker(82);
            defer proof.close(fd);
            try testing.expectError(error.DuplicateDescriptor, connection.queue(build.finish(), &.{ fd, -1 }));
            try testing.expect(!connection.wantsWrite());
            try testing.expectEqual(before + 3, try fdCount());
            try connection.queue(build.finish(), &.{fd});
        }
        @memset(&body, 0);
        try testing.expect(connection.wantsWrite());
        try testing.expectEqual(@as(usize, 12), try connection.flush());
        try testing.expect(!connection.wantsWrite());
        var bytes: [12]u8 = undefined;
        var rights: [1]Fd = undefined;
        var count: usize = 0;
        defer for (rights[0..count]) |received| proof.close(received);
        try testing.expectEqual(@as(usize, 12), try proof.receiveFragment(pair[1], &bytes, &rights, &count));
        try testing.expectEqual(@as(usize, 1), count);
        try expectMarker(rights[0], 82);
        const words = [_]u32{ 1, 12 << 16, 2 };
        try testing.expectEqualSlices(u8, std.mem.asBytes(&words), &bytes);
    }
    try testing.expectEqual(before, try fdCount());
}

test "owned connection preserves a frame if the descriptor output is too short" {
    const Connection = @import("wayland_connection.zig").Connection;
    const owned = @import("wayland_objects.zig");
    const source: owned.Interface = .{ .name = "fixture_source", .events = &.{.{ .descriptors = 1, .payload_size = 0 }} };
    const before = try fdCount();
    {
        const pair = try sockets();
        defer proof.close(pair[1]);
        var connection = Connection.adopt(pair[0]);
        defer connection.deinit();
        const object = try connection.objects.create(&source, 1);
        const words = [_]u32{ object.id, 8 << 16 };
        const sent = try marker(17);
        defer proof.close(sent);
        try sendFragment(pair[1], std.mem.asBytes(&words), &.{sent});
        try testing.expectEqual(.progress, try connection.read());
        try testing.expectError(error.DescriptorOutputTooSmall, connection.next(&.{}));
        var rights: [1]Fd = undefined;
        const event = (try connection.next(&rights)).?;
        try testing.expectEqual(@as(usize, 1), event.descriptor_count);
        defer proof.close(rights[0]);
        try testing.expectEqual(object, event.value.message.object);
        try expectMarker(rights[0], 17);
    }
    try testing.expectEqual(before, try fdCount());
}
