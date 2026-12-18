//! Test-only application reactor. No runtime package policy or hidden worker.
const std = @import("std");
const linux = std.os.linux;

/// A caller turn completes all admitted read leases before returning work.
pub const Result = enum { progress, control, timeout, interrupted };

/// Service at most two independent displays and one unrelated descriptor.
/// In the mixed scenario A uses Zig and B uses libwayland. Never prepare two C reads:
/// advance consumes and dispatches together, so a second live C lease would
/// overlap callbacks. Caller owns the absolute deadline and repeat policy.
/// A and B are the selected public package API types, not erased handles.
pub fn turn(
    comptime A: type,
    comptime B: type,
    a: ?*A.Window.Display,
    b: ?*B.Window.Display,
    deadline: u64,
    control_fd: linux.fd_t,
    sample_due: bool,
) !Result {
    if (a == null and b == null) return error.NoDisplay;
    if (a != null and b != null and @hasDecl(A.client.Owner, "leaseStats")) return error.UnsupportedWaitSet;
    if (try A.wait.nowNs() >= deadline and !sample_due) return .timeout;
    // Dispatch queued facts and flush before obtaining any read lease. A
    // pending dispatch is useful caller work; return to the scenario before
    // sleeping on a condition that those callbacks may already have met.
    var dispatched: usize = 0;
    if (a) |d| {
        dispatched += try d.conn.dispatchPending();
        try flush(A, d);
    }
    if (b) |d| {
        dispatched += try d.conn.dispatchPending();
        try flush(B, d);
    }
    if (dispatched != 0) return .progress;

    var ia: ?A.client.Owner.Interest = if (a) |d| try d.interest() else null;
    defer if (ia) |token| a.?.cancel(token) catch |err| std.debug.panic("sim Zig wait retirement: {t}", .{err});
    var ib: ?B.client.Owner.Interest = if (b) |d| try d.interest() else null;
    defer if (ib) |token| b.?.cancel(token) catch |err| std.debug.panic("sim alternate wait retirement: {t}", .{err});
    var fds = [_]linux.pollfd{
        if (ia) |token| token.poll else .{ .fd = -1, .events = 0, .revents = 0 },
        if (ib) |token| token.poll else .{ .fd = -1, .events = 0, .revents = 0 },
        .{ .fd = control_fd, .events = linux.POLL.IN, .revents = 0 },
    };
    var result = try A.wait.until(&fds, deadline);
    // Real input at an overdue repeat deadline must win over synthesis.
    if (result == .timeout and sample_due) result = try A.wait.readyNow(&fds);
    switch (result) {
        .timeout => return .timeout,
        .interrupted => return .interrupted,
        .ready => {},
    }
    // In a mixed wait, consume C before any other owner's callbacks.
    // On a valid token advance consumes its preparation on both success
    // and terminal error. Never retry a token after transferring it.
    if (ib) |token| {
        var ready = token;
        ready.poll.revents = fds[1].revents;
        ib = null;
        try b.?.advance(ready);
    }
    if (ia) |token| {
        var ready = token;
        ready.poll.revents = fds[0].revents;
        ia = null;
        try a.?.advance(ready);
    }
    return if (control_fd >= 0 and fds[2].revents != 0) .control else .progress;
}

fn flush(comptime Api: type, d: *Api.Window.Display) !void {
    // Every variant is a legal nonblocking outcome. The next interest
    // carries writable readiness for pending requests; no spin on EAGAIN.
    switch (try d.flushSome()) {
        .idle, .transferred, .blocked, .interrupted => {},
    }
}
