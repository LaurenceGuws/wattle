//! Actual caller wait-set tests through the public package entrypoints.
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const opts = @import("selection");
const fixture = @import("socket-proof");
const reactor = @import("reactor.zig");

fn exercise(comptime Api: type) !void {
    const before = try fixture.fdCount();
    {
        var domain = Api.Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("sim test domain retirement: {t}", .{err});
        const pair = try fixture.sockets();
        var peer = pair[1];
        defer if (peer >= 0) fixture.close(peer);
        var source = pair[0];
        defer if (source >= 0) fixture.close(source);
        const d = try Api.Window.Display.adopt(testing.allocator, &domain, &source, .{
            .surfaces = 1,
            .buffers_per_surface = 2,
            .max_side = 128,
            .max_buffer_bytes = 4096,
            .mapped_bytes = 8192,
        });
        defer d.destroy() catch |err| std.debug.panic("sim test display retirement: {t}", .{err});
        var pipe: [2]linux.fd_t = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
        defer fixture.close(pipe[0]);
        defer fixture.close(pipe[1]);
        try testing.expectEqual(@as(usize, 1), linux.write(pipe[1], "x", 1));
        try testing.expectEqual(reactor.Result.control, try reactor.turn(Api, Api, d, null, (try Api.wait.nowNs()) + std.time.ns_per_s, pipe[0], false));
        var byte: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), linux.read(pipe[0], &byte, 1));
        try testing.expectEqual(@as(u8, 'x'), byte[0]);
        if (comptime @hasDecl(Api.client.Owner, "leaseStats")) {
            const stats = try d.owner.leaseStats();
            try testing.expectEqual(@as(u64, 1), stats.prepared);
            try testing.expectEqual(stats.prepared, stats.cancelled);
        }
        const timer_result = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(timer_result));
        const timer: linux.fd_t = @intCast(timer_result);
        defer fixture.close(timer);
        const spec: linux.itimerspec = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms } };
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.timerfd_settime(timer, .{}, &spec, null)));
        try testing.expectEqual(reactor.Result.control, try reactor.turn(Api, Api, d, null, (try Api.wait.nowNs()) + std.time.ns_per_s, timer, false));
        var expirations: u64 = 0;
        try testing.expectEqual(@sizeOf(u64), linux.read(timer, std.mem.asBytes(&expirations).ptr, @sizeOf(u64)));
        try testing.expectEqual(@as(u64, 1), expirations);
        const start = try Api.wait.nowNs();
        try testing.expectEqual(reactor.Result.timeout, try reactor.turn(Api, Api, d, null, start + 5 * std.time.ns_per_ms, -1, false));
        try testing.expect((try Api.wait.nowNs()) - start >= 5 * std.time.ns_per_ms);
        if (comptime @hasDecl(Api.client.Owner, "leaseStats")) {
            const stats = try d.owner.leaseStats();
            try testing.expectEqual(@as(u64, 3), stats.prepared);
            try testing.expectEqual(stats.prepared, stats.cancelled);
        }
        if (comptime @import("builtin").cpu.arch == .x86_64) {
            const Signals = fixture.Signals;
            const action: linux.Sigaction = .{ .handler = .{ .handler = Signals.handler }, .mask = linux.sigemptyset(), .flags = 0 };
            var previous: linux.Sigaction = undefined;
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.USR1, &action, &previous)));
            defer {
                const result = linux.errno(linux.sigaction(.USR1, &previous, null));
                if (result != .SUCCESS) std.debug.panic("sim test handler restoration: {t}", .{result});
            }
            var mask = linux.sigemptyset();
            linux.sigaddset(&mask, .USR1);
            var old_mask: linux.sigset_t = undefined;
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.UNBLOCK, &mask, &old_mask)));
            defer {
                const result = linux.errno(linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null));
                if (result != .SUCCESS) std.debug.panic("sim test signal mask restoration: {t}", .{result});
            }
            const signal_timer = try Signals.timer();
            defer Signals.stopTimer(signal_timer);
            const deadline = (try Api.wait.nowNs()) + 30 * std.time.ns_per_ms;
            var interrupted: usize = 0;
            for (0..128) |_| switch (try reactor.turn(Api, Api, d, null, deadline, -1, false)) {
                .interrupted => interrupted += 1,
                .timeout => break,
                else => return error.UnexpectedReadiness,
            } else return error.DeadlineNotReached;
            try testing.expect(interrupted > 0 and (try Api.wait.nowNs()) >= deadline);
            if (comptime @hasDecl(Api.client.Owner, "leaseStats")) {
                const stats = try d.owner.leaseStats();
                try testing.expectEqual(stats.prepared, stats.cancelled);
            }
            std.debug.print("sim actual interrupted wait turns: {d}\n", .{interrupted});
        }
        fixture.close(peer);
        peer = -1;
        try testing.expectError(if (@hasDecl(Api.client.Owner, "leaseStats")) error.LibwaylandError else error.ConnectionClosed, reactor.turn(Api, Api, d, null, (try Api.wait.nowNs()) + std.time.ns_per_s, -1, false));
        if (comptime @hasDecl(Api.client.Owner, "leaseStats")) {
            const stats = try d.owner.leaseStats();
            try testing.expectEqual(@as(u64, 1), stats.completed);
            try testing.expectEqual(stats.prepared, stats.completed + stats.cancelled);
        }
        try testing.expect(d.conn.failure() != null);
    }
    try testing.expectEqual(before, try fixture.fdCount());
}

test "Zig transport caller pipe, timer, timeout, interruption and EOF" {
    if (comptime !opts.zig) return error.SkipZigTest;
    try exercise(@import("zig-cpu"));
}
test "libwayland caller pipe, timer, timeout, interruption and EOF" {
    if (comptime !opts.libwayland) return error.SkipZigTest;
    try exercise(@import("lib-cpu"));
}
