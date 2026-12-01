//! Shared test-only Linux descriptor and signal oracles.
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const Fd = linux.fd_t;

/// Create a real close-on-exec Unix stream socketpair for a test.
pub fn sockets() ![2]Fd {
    var fds: [2]Fd = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    return fds;
}

/// Count live process descriptors using a scoped procfs iterator.
pub fn fdCount() !usize {
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(testing.io)) |_| count += 1;
    return count;
}

/// Send exactly one bounded wire fragment and its SCM_RIGHTS copies.
pub fn sendFragment(peer: Fd, bytes: []const u8, fds: []const Fd) !void {
    var control: [@sizeOf(linux.cmsghdr) + 256 * @sizeOf(Fd)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    try testing.expect(fds.len <= 256 and bytes.len != 0);
    const header: linux.cmsghdr = .{ .len = @sizeOf(linux.cmsghdr) + fds.len * @sizeOf(Fd), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(control[0..@sizeOf(linux.cmsghdr)], std.mem.asBytes(&header));
    @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. fds.len * @sizeOf(Fd)], std.mem.sliceAsBytes(fds));
    const iov: [1]std.posix.iovec_const = .{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = if (fds.len == 0) null else &control,
        .controllen = if (fds.len == 0) 0 else std.mem.alignForward(usize, header.len, @alignOf(linux.cmsghdr)),
        .flags = 0,
    };
    try testing.expectEqual(bytes.len, linux.sendmsg(peer, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT));
}

/// Create an owned 4096-byte memfd with a one-byte identity witness.
pub fn marker(value: u8) !Fd {
    const rc = linux.memfd_create("r4a-fd-proof", linux.MFD.CLOEXEC);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: Fd = @intCast(rc);
    errdefer close(fd);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(fd, 4096)));
    try testing.expectEqual(@as(usize, 1), linux.write(fd, &.{value}, 1));
    return fd;
}

/// Verify identity and close-on-exec on a received descriptor.
pub fn expectMarker(fd: Fd, expected: u8) !void {
    var value: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), linux.pread(fd, &value, 1, 0));
    try testing.expectEqual(expected, value[0]);
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(flags));
    try testing.expect(flags & linux.FD_CLOEXEC != 0);
}

/// Receive one bounded fragment with owned descriptors. On success the
/// caller owns every returned fd; on error this function retires them.
pub fn receiveFragment(peer: Fd, bytes: []u8, fds: []Fd, used: *usize) !usize {
    var control: [@sizeOf(linux.cmsghdr) + 256 * @sizeOf(Fd)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov: [1]std.posix.iovec = .{.{ .base = bytes.ptr, .len = bytes.len }};
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const rc = linux.recvmsg(peer, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
    switch (linux.errno(rc)) {
        .AGAIN => return 0,
        .SUCCESS => {},
        else => return error.Read,
    }
    // Collect every kernel-delivered descriptor before checking markers.
    // Failed assertions must not leak the unexamined tail of this batch.
    var received: [256]Fd = undefined;
    var count: usize = 0;
    defer for (received[0..count]) |fd| close(fd);
    try testing.expect(msg.controllen <= control.len);
    var offset: usize = 0;
    while (offset + @sizeOf(linux.cmsghdr) <= msg.controllen) {
        const header = std.mem.bytesToValue(linux.cmsghdr, control[offset..][0..@sizeOf(linux.cmsghdr)]);
        try testing.expect(header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS);
        try testing.expect(header.len >= @sizeOf(linux.cmsghdr) and header.len <= msg.controllen - offset);
        const payload = control[offset + @sizeOf(linux.cmsghdr) .. offset + header.len];
        try testing.expect(payload.len % @sizeOf(Fd) == 0);
        try testing.expect(payload.len / @sizeOf(Fd) <= received.len - count);
        var i: usize = 0;
        while (i < payload.len) : (i += @sizeOf(Fd)) {
            received[count] = std.mem.readInt(Fd, payload[i..][0..@sizeOf(Fd)], @import("builtin").cpu.arch.endian());
            count += 1;
        }
        offset += std.mem.alignForward(usize, header.len, @alignOf(linux.cmsghdr));
    }
    try testing.expect(msg.flags & linux.MSG.CTRUNC == 0);
    try testing.expect(used.* <= fds.len and count <= fds.len - used.*);
    @memcpy(fds[used.*..][0..count], received[0..count]);
    used.* += count;
    count = 0;
    return rc;
}

/// Receive bounded bytes and validate all transferred marker descriptors.
pub fn drainPeer(peer: Fd, bytes: []u8, fd_index: *usize) !usize {
    var received: [64]Fd = undefined;
    var used: usize = 0;
    defer for (received[0..used]) |fd| close(fd);
    const size = try receiveFragment(peer, bytes, &received, &used);
    try testing.expect(fd_index.* <= 64 and used <= 64 - fd_index.*);
    for (received[0..used], fd_index.*..) |fd, index| try expectMarker(fd, @intCast(index));
    fd_index.* += used;
    return size;
}

/// Thread-targeted signal/timer witness, Linux x86_64 test only.
pub const Signals = struct {
    /// Atomically incremented number of delivered test signals.
    pub var received: u32 = 0;
    /// Record an actual signal without allocation or I/O.
    pub fn handler(_: linux.SIG) callconv(.c) void {
        // zig-audit: acknowledge discard
        // reason: Only the atomic increment matters; the previous counter is not a signal-handler decision.
        _ = @atomicRmw(u32, &received, .Add, 1, .monotonic);
    }
    // Exact Linux x86_64 sigevent UAPI; this timer fixture is not a
    // production portability layer. Target only this test thread.
    const Sigevent = extern struct {
        value: usize = 0,
        signo: c_int,
        notify: c_int = 4, // SIGEV_THREAD_ID
        tid: linux.pid_t,
        padding: [11]c_int = @splat(0),
    };
    /// Create a periodic four-millisecond signal targeted at the test thread.
    pub fn timer() !c_int {
        if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
        try testing.expectEqual(@as(usize, 64), @sizeOf(Sigevent));
        var event: Sigevent = .{ .signo = @intCast(@backingInt(linux.SIG.USR1)), .tid = linux.gettid() };
        var id: c_int = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.syscall3(.timer_create, @backingInt(@as(linux.clockid_t, .MONOTONIC)), @intFromPtr(&event), @intFromPtr(&id))));
        errdefer stopTimer(id);
        const tick: linux.timespec = .{ .sec = 0, .nsec = 4 * std.time.ns_per_ms };
        const spec: linux.itimerspec = .{ .it_interval = tick, .it_value = tick };
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.syscall4(.timer_settime, @as(u32, @bitCast(id)), 0, @intFromPtr(&spec), 0)));
        return id;
    }

    /// Retire the exact test timer before restoring the signal handler.
    pub fn stopTimer(id: c_int) void {
        const result = linux.syscall1(.timer_delete, @as(u32, @bitCast(id)));
        if (linux.errno(result) != .SUCCESS) std.debug.panic("fixture timer retirement: {t}", .{linux.errno(result)});
    }
};

/// Consume one fixture-owned descriptor; cleanup failures are test failures.
pub fn close(fd: Fd) void {
    const result = linux.errno(linux.close(fd));
    if (result != .SUCCESS and result != .INTR) std.debug.panic("fixture descriptor retirement: {t}", .{result});
}
