//! Deadline-bounded streams for the finite workload protocol.
const std = @import("std");
const process = @import("process");
const linux = std.os.linux;
const Io = std.Io;

var interrupted: std.atomic.Value(bool) = .init(false);

fn interrupt(_: linux.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

/// Install cancellation handlers before admitting any child.
pub fn installSignals() !void {
    const action: linux.Sigaction = .{ .handler = .{ .handler = interrupt }, .mask = linux.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .INT, .TERM }) |signal| {
        if (linux.errno(linux.sigaction(signal, &action, null)) != .SUCCESS) return error.SignalSetup;
    }
}

/// Refuse further work after SIGINT or SIGTERM.
pub fn checkInterrupted() !void {
    if (interrupted.load(.monotonic)) return error.Interrupted;
}

/// Read the awake monotonic clock in nanoseconds.
pub fn now(io: Io) u64 {
    return @intCast(Io.Clock.awake.now(io).nanoseconds);
}

/// Calculate a finite absolute deadline.
pub fn deadline(io: Io, seconds: u64) u64 {
    return now(io) + seconds * std.time.ns_per_s;
}

/// Wait for a descriptor or an absolute deadline, checking cancellation even
/// when a signal arrives between readiness checks.
pub fn ready(io: Io, fd: linux.fd_t, events: i16, until: u64) !bool {
    var descriptors = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        try checkInterrupted();
        const current = now(io);
        if (current >= until) return false;
        const ms = @min(100, (until - current + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
        const result = linux.poll(&descriptors, descriptors.len, @intCast(ms));
        switch (linux.errno(result)) {
            .INTR => continue,
            .SUCCESS => if (result != 0) return true,
            else => return error.PollFailed,
        }
    }
}

/// One exact child, with backpressure and finite receipt boundaries.
pub const Pipe = struct {
    child: process.Child,
    input: linux.fd_t,
    output: linux.fd_t,
    buffer: [65536]u8 = undefined,
    begin: usize = 0,
    end: usize = 0,

    /// Launch one child in its own process group with two pipes.
    pub fn spawn(io: Io, options: std.process.SpawnOptions) !Pipe {
        if (options.pgid != 0 or options.stdin != .pipe or options.stdout != .pipe) return error.InvalidPipeInvocation;
        var child = try process.Child.spawn(io, options);
        errdefer retire(io, &child);
        const streams = child.process orelse return error.MissingStreams;
        const input = (streams.stdin orelse return error.MissingStreams).handle;
        const output = (streams.stdout orelse return error.MissingStreams).handle;
        for ([_]linux.fd_t{ input, output }) |fd| {
            const flags = linux.fcntl(fd, linux.F.GETFL, 0);
            if (linux.errno(flags) != .SUCCESS) return error.PipeFlags;
            const nonblocking: linux.O = .{ .NONBLOCK = true };
            const bits: u32 = @bitCast(nonblocking);
            if (linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | bits)) != .SUCCESS) return error.PipeFlags;
        }
        return .{ .child = child, .input = input, .output = output };
    }

    /// Retire the owned child on success or failure.
    pub fn deinit(self: *Pipe, io: Io) void {
        retire(io, &self.child);
    }

    /// Wait for exact successful child completion within ten seconds.
    pub fn finish(self: *Pipe, io: Io) !void {
        if (!try ready(io, self.child.handle orelse return error.MissingChild, linux.POLL.IN, deadline(io, 10))) return error.ChildDeadline;
        try retireGroup(self.child.pid);
        if (!(try self.child.wait(io)).success()) return error.ChildFailed;
    }

    /// Report buffered or descriptor-readable bytes before the deadline.
    pub fn readable(self: *Pipe, io: Io, until: u64) !bool {
        return self.begin != self.end or try ready(io, self.output, linux.POLL.IN, until);
    }

    fn refill(self: *Pipe, io: Io, until: u64) !void {
        while (true) {
            if (!try ready(io, self.output, linux.POLL.IN, until)) return error.ReceiptDeadline;
            const count = linux.read(self.output, &self.buffer, self.buffer.len);
            switch (linux.errno(count)) {
                .INTR, .AGAIN => continue,
                .SUCCESS => {
                    if (count == 0) return error.UnexpectedChildEof;
                    self.begin = 0;
                    self.end = count;
                    return;
                },
                else => return error.ReceiptRead,
            }
        }
    }

    /// Send an exact bounded payload with backpressure.
    pub fn send(self: *Pipe, io: Io, bytes: []const u8) !void {
        const until = deadline(io, 60);
        var remaining = bytes;
        while (remaining.len != 0) {
            if (!try ready(io, self.input, linux.POLL.OUT, until)) return error.InputDeadline;
            const count = linux.write(self.input, remaining.ptr, @min(remaining.len, 65536));
            switch (linux.errno(count)) {
                .INTR, .AGAIN => continue,
                .SUCCESS => {
                    if (count == 0) return error.InputClosed;
                    remaining = remaining[count..];
                },
                else => return error.InputWrite,
            }
        }
    }

    /// Read one newline-terminated receipt into caller-owned storage.
    pub fn line(self: *Pipe, io: Io, dest: []u8) ![]const u8 {
        const until = deadline(io, 60);
        var used: usize = 0;
        while (true) {
            if (self.begin == self.end) try self.refill(io, until);
            const bytes = self.buffer[self.begin..self.end];
            const newline = std.mem.indexOfScalar(u8, bytes, '\n');
            const count = newline orelse bytes.len;
            if (count > dest.len - used) return error.ReceiptTooLong;
            @memcpy(dest[used..][0..count], bytes[0..count]);
            used += count;
            self.begin += count;
            if (newline != null) {
                self.begin += 1;
                return dest[0..used];
            }
        }
    }

    /// Require stdout to end at the expected payload boundary.
    pub fn expectEof(self: *Pipe, io: Io) !void {
        if (self.begin != self.end) return error.ExcessOutput;
        const until = deadline(io, 60);
        var byte: [1]u8 = undefined;
        while (true) {
            if (!try ready(io, self.output, linux.POLL.IN, until)) return error.ReceiptDeadline;
            const count = linux.read(self.output, &byte, 1);
            switch (linux.errno(count)) {
                .INTR, .AGAIN => continue,
                .SUCCESS => if (count == 0) return else return error.ExcessOutput,
                else => return error.ReceiptRead,
            }
        }
    }

    /// Fill the entire caller-owned capture buffer within one deadline.
    pub fn exact(self: *Pipe, io: Io, dest: []u8) !void {
        const until = deadline(io, 60);
        var remaining = dest;
        while (remaining.len != 0) {
            if (self.begin == self.end) try self.refill(io, until);
            const count = @min(remaining.len, self.end - self.begin);
            @memcpy(remaining[0..count], self.buffer[self.begin..][0..count]);
            self.begin += count;
            remaining = remaining[count..];
        }
    }
};

fn retire(io: Io, child: *process.Child) void {
    if (child.handle == null) return;
    // The workload owns a fresh process group. The unreaped leader's PID
    // cannot be reused before wait, so the group signal has exact identity.
    retireGroup(child.pid) catch |err| std.log.err("child group retirement failed: {t}", .{err});
    if (child.kill(io)) |_| {} else |err| std.log.err("child retirement failed: {t}", .{err});
}

fn retireGroup(pid: i32) !void {
    switch (linux.errno(linux.kill(-pid, .KILL))) {
        .SUCCESS, .SRCH => {},
        else => return error.GroupRetirementFailed,
    }
}
