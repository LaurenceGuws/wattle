const std = @import("std");
const t = std.testing;
const linux = std.os.linux;
const transfer = @import("transfer.zig");

fn close(fd: transfer.Fd) void {
    if (fd < 0) return;
    // zig-audit: acknowledge discard
    // reason: Fixture owns this Linux descriptor; close consumes it.
    _ = linux.close(fd);
}

fn assertClosed(fd: transfer.Fd) !void {
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
}

fn limits(max: usize) transfer.Limits {
    return .{ .deadline_ns = 1000, .idle_ns = 100, .max_bytes = max };
}

fn ready(fd: linux.pollfd) !bool {
    var items = [_]linux.pollfd{fd};
    const n = linux.poll(&items, items.len, 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(n));
    return n == 1 and items[0].revents != 0;
}

test "receive pipe preserves blocking producer, exact cap and EOF" {
    var producer: transfer.Fd = -1;
    var read = try transfer.Receiver.open(0, limits(5), &producer);
    defer read.cancel();
    defer close(producer);
    const rfd = read.interest().?.fd;
    for ([_]transfer.Fd{ rfd, producer }) |fd| {
        const flags = linux.fcntl(fd, linux.F.GETFD, 0);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(flags));
        try t.expect(flags & linux.FD_CLOEXEC != 0);
    }
    const rflags: linux.O = @bitCast(@as(u32, @truncate(linux.fcntl(rfd, linux.F.GETFL, 0))));
    const wflags: linux.O = @bitCast(@as(u32, @truncate(linux.fcntl(producer, linux.F.GETFL, 0))));
    try t.expect(rflags.NONBLOCK and !wflags.NONBLOCK);
    var output: [16]u8 = @splat(0x5a);
    try t.expectEqual(transfer.Progress.idle, try read.step(1, false, &output));
    try t.expectEqual(transfer.Progress.blocked, try read.step(2, true, &output));
    try t.expectEqual(@as(?u64, 100), read.deadline());
    try t.expectEqual(@as(usize, 5), linux.write(producer, "hello", 5));
    close(producer);
    producer = -1;
    try t.expect(try ready(read.interest().?));
    try t.expectEqual(transfer.Progress{ .bytes = 5 }, try read.step(3, true, &output));
    try t.expectEqualStrings("hello", output[0..5]);
    try t.expectEqual(@as(u8, 0x5a), output[5]);
    try t.expectEqual(@as(?u64, 103), read.deadline());
    try t.expectEqual(transfer.Progress.complete, try read.step(4, true, &.{}));
    try t.expectEqual(@as(usize, 5), read.received());
    try t.expect(read.interest() == null and read.deadline() == null);
    try assertClosed(rfd);
    try t.expectError(error.Retired, read.step(5, true, &output));
}

test "exact size is not success until EOF and extra byte stays out of caller buffer" {
    var producer: transfer.Fd = -1;
    var read = try transfer.Receiver.open(0, limits(2), &producer);
    defer read.cancel();
    defer close(producer);
    const fd = read.interest().?.fd;
    var output: [4]u8 = @splat(0xaa);
    try t.expectEqual(@as(usize, 2), linux.write(producer, "ab", 2));
    try t.expectEqual(transfer.Progress{ .bytes = 2 }, try read.step(1, true, &output));
    try t.expectEqual(transfer.Progress.blocked, try read.step(2, true, &output));
    try t.expectEqual(@as(usize, 1), linux.write(producer, "c", 1));
    try t.expectError(error.LimitExceeded, read.step(3, true, &output));
    try t.expectEqualSlices(u8, &.{ 'a', 'b', 0xaa, 0xaa }, &output);
    try t.expectEqual(@as(usize, 2), read.received());
    try assertClosed(fd);
}

test "zero length transfer, empty scratch, monotonic deadlines and cancellation" {
    for ([_]usize{ 0, 7 }) |maximum| {
        var producer: transfer.Fd = -1;
        var read = try transfer.Receiver.open(5, limits(maximum), &producer);
        defer read.cancel();
        defer close(producer);
        const fd = read.interest().?.fd;
        if (maximum != 0) {
            try t.expectError(error.EmptyBuffer, read.step(6, true, &.{}));
            try t.expectEqual(fd, read.interest().?.fd);
        }
        close(producer);
        producer = -1;
        var scratch: [8]u8 = undefined;
        try t.expectEqual(transfer.Progress.complete, try read.step(7, true, &scratch));
        try assertClosed(fd);
    }
    var producer: transfer.Fd = -1;
    var read = try transfer.Receiver.open(5, limits(7), &producer);
    defer read.cancel();
    defer close(producer);
    const fd = read.interest().?.fd;
    try t.expectError(error.ClockRegressed, read.step(4, false, &.{}));
    try assertClosed(fd);
    try t.expectError(error.InvalidDescriptor, transfer.Receiver.open(1000, limits(7), &producer));
    close(producer);
    producer = -1;
    try t.expectError(error.InvalidLimits, transfer.Receiver.open(1000, limits(7), &producer));
}

test "real short writes and reads conserve every byte without allocations" {
    const size = 256 * 1024 + 13;
    const payload = try t.allocator.alloc(u8, size);
    defer t.allocator.free(payload);
    const received = try t.allocator.alloc(u8, size);
    defer t.allocator.free(received);
    for (payload, 0..) |*byte, index| byte.* = @truncate(index *% 31 +% (index >> 8));
    var producer: transfer.Fd = -1;
    const bounds: transfer.Limits = .{ .deadline_ns = 100000, .idle_ns = 10000, .max_bytes = size };
    var read = try transfer.Receiver.open(0, bounds, &producer);
    defer read.cancel();
    defer close(producer);
    const wfd = producer;
    // Make the real backpressure witness independent of host pipe defaults.
    const capacity = linux.fcntl(wfd, linux.F.SETPIPE_SZ, 4096);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(capacity));
    try t.expect(capacity <= transfer.quantum);
    var send = try transfer.Sender.adopt(&producer, payload, 0, bounds);
    defer send.cancel();
    try t.expectEqual(@as(transfer.Fd, -1), producer);
    const rfd = read.interest().?.fd;
    try t.expectEqual(transfer.Progress.idle, try send.step(1, false));
    try t.expect((try send.step(2, true)) == .bytes);
    const before = send.sent();
    try t.expect(before > 0 and before < size);
    try t.expectEqual(transfer.Progress.blocked, try send.step(3, true));
    try t.expectEqual(before, send.sent());
    for (4..10000) |now| {
        if (send.interest()) |interest| {
            const result = try send.step(now, try ready(interest));
            if (result == .complete) try t.expectEqual(size, send.sent());
        }
        const result = try read.step(now, try ready(read.interest().?), received[read.received()..]);
        if (result == .complete) break;
    } else return error.IncompleteFixture;
    try t.expectEqual(size, read.received());
    try t.expectEqual(size, send.sent());
    try t.expectEqualSlices(u8, payload, received);
    try assertClosed(rfd);
    try assertClosed(wfd);
}

test "stalled read and write expire without extending idle on EAGAIN" {
    var producer: transfer.Fd = -1;
    var read = try transfer.Receiver.open(0, limits(32), &producer);
    defer read.cancel();
    defer close(producer);
    var send = try transfer.Sender.adopt(&producer, "test", 0, limits(32));
    defer send.cancel();
    const rfd = read.interest().?.fd;
    const wfd = send.interest().?.fd;
    var scratch: [1]u8 = undefined;
    try t.expectEqual(transfer.Progress.blocked, try read.step(99, true, &scratch));
    try t.expectError(error.Timeout, read.step(100, true, &.{}));
    try t.expectError(error.Timeout, send.step(100, true));
    try assertClosed(rfd);
    try assertClosed(wfd);
}

test "sender rejects wrong descriptor direction and over-budget ownership" {
    for ([_]bool{ false, true }) |wrong_direction| {
        var pair: [2]transfer.Fd = undefined;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pair, .{ .CLOEXEC = true })));
        const index: usize = if (wrong_direction) 0 else 1;
        defer close(pair[1 - index]);
        const fd = pair[index];
        if (wrong_direction) {
            try t.expectError(error.InvalidDescriptor, transfer.Sender.adopt(&pair[index], "x", 0, limits(1)));
        } else {
            try t.expectError(error.LimitExceeded, transfer.Sender.adopt(&pair[index], "too big", 0, limits(1)));
        }
        try t.expectEqual(@as(transfer.Fd, -1), pair[index]);
        try assertClosed(fd);
    }
}

test "closed reader is a regular error, even with default SIGPIPE disposition" {
    var original: linux.Sigaction = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, null, &original)));
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = @splat(0), .flags = 0 };
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, &default, null)));
    defer {
        // zig-audit: acknowledge discard
        // reason: Restore the test process's original signal disposition.
        _ = linux.sigaction(.PIPE, &original, null);
    }
    var original_mask: linux.sigset_t = undefined;
    var pipe_mask: linux.sigset_t = @splat(0);
    linux.sigaddset(&pipe_mask, .PIPE);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.UNBLOCK, &pipe_mask, &original_mask)));
    defer {
        // zig-audit: acknowledge discard
        // reason: Restore the test process's original signal mask.
        _ = linux.sigprocmask(linux.SIG.SETMASK, &original_mask, null);
    }
    var pair: [2]transfer.Fd = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pair, .{ .CLOEXEC = true })));
    close(pair[0]);
    const fd = pair[1];
    var send = try transfer.Sender.adopt(&pair[1], "x", 0, limits(1));
    defer send.cancel();
    try t.expectError(error.PeerClosed, send.step(1, true));
    try assertClosed(fd);
    var mask: linux.sigset_t = undefined;
    var disposition: linux.Sigaction = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.SETMASK, null, &mask)));
    try t.expect(!linux.sigismember(&mask, .PIPE));
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, null, &disposition)));
    try t.expect(disposition.handler.handler == linux.SIG.DFL);
}

test "progress cannot extend the absolute total deadline" {
    var producer: transfer.Fd = -1;
    var read = try transfer.Receiver.open(0, .{ .deadline_ns = 10, .idle_ns = 8, .max_bytes = 16 }, &producer);
    defer read.cancel();
    defer close(producer);
    const fd = read.interest().?.fd;
    var scratch: [1]u8 = undefined;
    try t.expectEqual(@as(usize, 1), linux.write(producer, "a", 1));
    try t.expectEqual(transfer.Progress{ .bytes = 1 }, try read.step(7, true, &scratch));
    try t.expectEqual(@as(?u64, 10), read.deadline());
    try t.expectEqual(@as(usize, 1), linux.write(producer, "b", 1));
    try t.expectEqual(transfer.Progress{ .bytes = 1 }, try read.step(9, true, &scratch));
    try t.expectEqual(@as(?u64, 10), read.deadline());
    try t.expectError(error.Timeout, read.step(10, true, &scratch));
    try assertClosed(fd);
}

test "retired transfer cannot close a reused descriptor number" {
    var producer: transfer.Fd = -1;
    var read = try transfer.Receiver.open(0, limits(2), &producer);
    defer read.cancel();
    defer close(producer);
    const retired = read.interest().?.fd;
    read.cancel();
    try assertClosed(retired);
    const result = linux.eventfd(0, linux.EFD.CLOEXEC);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(result));
    const fd: transfer.Fd = @intCast(result);
    defer close(fd);
    // The next descriptor should use the freshly retired slot on this
    // isolated test thread. No other descriptor acquisition intervenes.
    try t.expectEqual(retired, fd);
    read.cancel();
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    try t.expectError(error.Retired, read.step(1, true, &.{}));
}

test "wrong object and packet-mode descriptors are refused and retired" {
    const memory = linux.memfd_create("transfer-test", linux.MFD.CLOEXEC);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(memory));
    var fd: transfer.Fd = @intCast(memory);
    const before = fd;
    try t.expectError(error.InvalidDescriptor, transfer.Sender.adopt(&fd, "x", 0, limits(1)));
    try t.expectEqual(@as(transfer.Fd, -1), fd);
    try assertClosed(before);

    var pair: [2]transfer.Fd = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pair, .{ .DIRECT = true, .CLOEXEC = true })));
    defer close(pair[0]);
    const packet = pair[1];
    try t.expectError(error.InvalidDescriptor, transfer.Sender.adopt(&pair[1], "x", 0, limits(1)));
    try assertClosed(packet);
    try t.expectEqual(@as(transfer.Fd, -1), pair[1]);

    var absent = packet;
    try t.expectError(error.InvalidDescriptor, transfer.Sender.adopt(&absent, "x", 0, limits(1)));
    try t.expectEqual(@as(transfer.Fd, -1), absent);
}

test "preexisting pending SIGPIPE is not consumed by a failed write" {
    var original: linux.Sigaction = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, null, &original)));
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = @splat(0), .flags = 0 };
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, &default, null)));
    defer {
        // zig-audit: acknowledge discard
        // reason: Restore the test process disposition.
        _ = linux.sigaction(.PIPE, &original, null);
    }
    var mask: linux.sigset_t = @splat(0);
    linux.sigaddset(&mask, .PIPE);
    var previous: linux.sigset_t = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &mask, &previous)));
    defer {
        // zig-audit: acknowledge discard
        // reason: Restore the exact test-thread mask after draining its signal.
        _ = linux.sigprocmask(linux.SIG.SETMASK, &previous, null);
    }
    const zero: linux.timespec = .{ .sec = 0, .nsec = 0 };
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.tgkill(linux.getpid(), linux.gettid(), .PIPE)));
    defer {
        // zig-audit: acknowledge discard
        // reason: Drain the test's pre-existing pending signal before unblocking.
        _ = linux.syscall4(.rt_sigtimedwait, @intFromPtr(&mask), 0, @intFromPtr(&zero), @sizeOf(linux.sigset_t));
    }
    var pair: [2]transfer.Fd = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pair, .{ .CLOEXEC = true })));
    close(pair[0]);
    var send = try transfer.Sender.adopt(&pair[1], "x", 0, limits(1));
    defer send.cancel();
    try t.expectError(error.PeerClosed, send.step(1, true));
    var pending: linux.sigset_t = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.syscall2(.rt_sigpending, @intFromPtr(&pending), @sizeOf(linux.sigset_t))));
    try t.expect(linux.sigismember(&pending, .PIPE));
    var after: linux.sigset_t = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.SETMASK, null, &after)));
    try t.expect(linux.sigismember(&after, .PIPE));
}

test "eight independent jobs borrow one payload and retire exact local descriptors" {
    const size = 32 * 1024 + 3;
    const payload = try t.allocator.alloc(u8, size);
    defer t.allocator.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i *% 17);
    const bounds: transfer.Limits = .{ .deadline_ns = 100000, .idle_ns = 10000, .max_bytes = size };
    const Job = struct {
        read: transfer.Receiver,
        send: transfer.Sender,
        rfd: transfer.Fd,
        wfd: transfer.Fd,
        done: bool = false,
    };
    var jobs: [8]Job = undefined;
    var admitted: usize = 0;
    defer for (jobs[0..admitted]) |*job| {
        job.read.cancel();
        job.send.cancel();
    };
    for (&jobs) |*job| {
        var producer: transfer.Fd = -1;
        var read = try transfer.Receiver.open(0, bounds, &producer);
        errdefer read.cancel();
        const rfd = read.interest().?.fd;
        const wfd = producer;
        const send = try transfer.Sender.adopt(&producer, payload, 0, bounds);
        job.* = .{ .read = read, .send = send, .rfd = rfd, .wfd = wfd };
        admitted += 1;
        try t.expect(job.send.bytes.ptr == payload.ptr);
    }
    var scratch: [4096]u8 = undefined;
    for (1..1000) |now| {
        var remaining: usize = 0;
        for (&jobs) |*job| {
            if (job.done) continue;
            remaining += 1;
            if (job.send.interest()) |interest| {
                // zig-audit: acknowledge discard
                // reason: Read side independently checks the exact complete payload.
                _ = try job.send.step(now, try ready(interest));
            }
            const offset = job.read.received();
            switch (try job.read.step(now, try ready(job.read.interest().?), &scratch)) {
                .bytes => |count| try t.expectEqualSlices(u8, payload[offset..][0..count], scratch[0..count]),
                .complete => {
                    job.done = true;
                    try t.expectEqual(size, job.read.received());
                    try t.expectEqual(size, job.send.sent());
                    try assertClosed(job.rfd);
                    try assertClosed(job.wfd);
                },
                .idle, .blocked, .interrupted => {},
            }
        }
        if (remaining == 0) break;
    } else return error.IncompleteFixture;
    std.debug.print("Platform transfer state: receiver={d}B sender={d}B eight={d}B; shared payload={d}B, exact deliveries={d}B\n", .{ @sizeOf(transfer.Receiver), @sizeOf(transfer.Sender), 8 * (@sizeOf(transfer.Receiver) + @sizeOf(transfer.Sender)), size, 8 * size });
}

test "kernel descriptor exhaustion leaves no receiver or producer ownership" {
    var original: linux.rlimit = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.getrlimit(.NOFILE, &original)));
    var restricted = original;
    restricted.cur = 0;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.setrlimit(.NOFILE, &restricted)));
    // Only this test process's soft descriptor limit changes. Restore it
    // before reporting any test outcome.
    var producer: transfer.Fd = -1;
    const result = transfer.Receiver.open(0, limits(16), &producer);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.setrlimit(.NOFILE, &original)));
    if (result) |value| {
        var unexpected = value;
        unexpected.cancel();
        close(producer);
        return error.ExpectedExhaustion;
    } else |err| try t.expectEqual(error.PipeUnavailable, err);
    try t.expectEqual(@as(transfer.Fd, -1), producer);
}

test "empty immutable source closes without a payload write" {
    var producer: transfer.Fd = -1;
    var read = try transfer.Receiver.open(0, limits(0), &producer);
    defer read.cancel();
    defer close(producer);
    var send = try transfer.Sender.adopt(&producer, "", 0, limits(0));
    defer send.cancel();
    const fd = send.interest().?.fd;
    try t.expectEqual(transfer.Progress.complete, try send.step(1, false));
    try assertClosed(fd);
    try t.expectEqual(@as(usize, 0), send.sent());
    try t.expectEqual(transfer.Progress.complete, try read.step(2, true, &.{}));
}
