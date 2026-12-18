//! Shared bounded benchmark transport, lifecycle accounting and clocks.
const std = @import("std");
const linux = std.os.linux;

/// Track requested Zig allocation bytes, excluding external-library heaps.
pub const Tracker = struct {
    backing: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    allocations: usize = 0,
    frees: usize = 0,
    /// Borrow the tracker-wrapped Zig allocator.
    pub fn allocator(self: *Tracker) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .free = free, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap } };
    }
    // zig-audit: acknowledge anyopaque
    // reason: Zig allocator callbacks recover the exact live Tracker context.
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        // zig-audit: acknowledge ptr_cast
        // reason: This allocator vtable is used only with its owning Tracker.
        // zig-audit: acknowledge align_cast
        // reason: The original Tracker pointer provides the required alignment.
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        const result = self.backing.rawAlloc(n, alignment, ra) orelse return null;
        self.live += n;
        self.peak = @max(self.peak, self.live);
        self.allocations += 1;
        return result;
    }
    // zig-audit: acknowledge anyopaque
    // reason: Zig allocator callbacks recover the exact live Tracker context.
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        // zig-audit: acknowledge ptr_cast
        // reason: This allocator vtable is used only with its owning Tracker.
        // zig-audit: acknowledge align_cast
        // reason: The original Tracker pointer provides the required alignment.
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        self.live -= bytes.len;
        self.frees += 1;
        self.backing.rawFree(bytes, alignment, ra);
    }
};
/// Write an exact finite protocol payload.
pub fn writeAll(bytes: []const u8) !void {
    var left = bytes;
    while (left.len > 0) {
        const n = linux.write(1, left.ptr, left.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return error.Write;
        left = left[n..];
    }
}
/// Read an exact finite protocol payload.
pub fn readAll(bytes: []u8) !void {
    var remaining = bytes;
    while (remaining.len > 0) {
        const n = linux.read(0, remaining.ptr, remaining.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return error.Read;
        remaining = remaining[n..];
    }
}
/// Read one command byte.
pub fn readByte() !u8 {
    var byte: [1]u8 = undefined;
    try readAll(&byte);
    return byte[0];
}
/// Sample the requested monotonic or process CPU clock in nanoseconds.
pub fn clock(id: linux.clockid_t) !u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(id, &ts)) != .SUCCESS) return error.Clock;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
/// Report a blocked lifecycle checkpoint.
pub fn stage(name: []const u8, tracker: *const Tracker, payload: ?usize) !void {
    var line: [512]u8 = undefined;
    // Preserve the last v2 wire field for frozen reference executables.
    // The Wattle lane has no separate external allocator counter.
    const external_allocations: i32 = -1;
    const payload_bytes: i64 = if (payload) |bytes| @intCast(bytes) else -1;
    try writeAll(try std.fmt.bufPrint(&line, "{s} {d} {d} {d} {d} {d} {d}\n", .{ name, tracker.live, tracker.peak, tracker.allocations, tracker.frees, payload_bytes, external_allocations }));
}

/// Measure an owned finite drawing workload using the shared sampler protocol.
pub fn measure(comptime Drawing: type, tracker: *Tracker, bytes: []const u8, rounds: usize, drawing: Drawing) !void {
    try stage("ready", tracker, drawing.payload());
    if (try readByte() != 'w') return error.Protocol;
    for (0..10) |i| try drawing.draw(i);
    if (@hasDecl(Drawing, "finish")) try drawing.finish();
    try stage("warm", tracker, drawing.payload());
    if (try readByte() != 'r') return error.Protocol;
    const wall = try clock(.MONOTONIC);
    const cpu = try clock(.PROCESS_CPUTIME_ID);
    for (0..rounds) |i| try drawing.draw(i);
    // The last GPU completion belongs inside the measured interval.
    if (@hasDecl(Drawing, "finish")) try drawing.finish();
    const cpu_ns = try clock(.PROCESS_CPUTIME_ID) - cpu;
    const wall_ns = try clock(.MONOTONIC) - wall;
    var line: [256]u8 = undefined;
    try writeAll(try std.fmt.bufPrint(&line, "timing {d} {d} {d}\n", .{ rounds, cpu_ns, wall_ns }));
    try stage("post", tracker, drawing.payload());
    if (try readByte() != 'p') return error.Protocol;
    // GPU diagnostics capture only after timed work has retired.
    if (@hasDecl(Drawing, "capture")) try drawing.capture();
    try writeAll(bytes);
    if (try readByte() != 'd') return error.Protocol;
}

/// Emit a finite scenario receipt with a concrete compile-time format.
pub fn record(
    comptime fmt: []const u8,
    // zig-audit: acknowledge anytype
    // reason: Each workload supplies a concrete formatting tuple.
    args: anytype,
) !void {
    var bytes: [1024]u8 = undefined;
    try writeAll(try std.fmt.bufPrint(&bytes, fmt, args));
}

test "tracking counts requested bytes and exact retirement with chosen allocator" {
    var tracker: Tracker = .{ .backing = std.testing.allocator };
    const allocator_ = tracker.allocator();
    const first = try allocator_.alloc(u8, 31);
    const second = try allocator_.alloc(u32, 7);
    try std.testing.expectEqual(@as(usize, 59), tracker.live);
    try std.testing.expectEqual(@as(usize, 59), tracker.peak);
    allocator_.free(first);
    allocator_.free(second);
    try std.testing.expectEqual(@as(usize, 0), tracker.live);
    try std.testing.expectEqual(@as(usize, 2), tracker.allocations);
    try std.testing.expectEqual(tracker.allocations, tracker.frees);
}
