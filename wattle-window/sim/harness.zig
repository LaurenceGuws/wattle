//! Shared bounded benchmark transport, lifecycle accounting and clocks.
const std = @import("std");
const linux = std.os.linux;

/// Track requested Zig allocation bytes, excluding native-library heaps.
pub const Tracker = struct {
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
        const result = std.heap.c_allocator.rawAlloc(n, alignment, ra) orelse return null;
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
        std.heap.c_allocator.rawFree(bytes, alignment, ra);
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
    // Native has no separate external allocator counter.
    const external_allocations: i32 = -1;
    const payload_bytes: i64 = if (payload) |bytes| @intCast(bytes) else -1;
    try writeAll(try std.fmt.bufPrint(&line, "{s} {d} {d} {d} {d} {d} {d}\n", .{ name, tracker.live, tracker.peak, tracker.allocations, tracker.frees, payload_bytes, external_allocations }));
}

/// Emit a finite scenario receipt with a concrete compile-time format.
pub fn record(
    comptime fmt: []const u8,
    // zig-audit: acknowledge anytype
    // reason: Each scenario supplies its concrete formatting tuple; no erased runtime arguments.
    args: anytype,
) !void {
    var bytes: [1024]u8 = undefined;
    try writeAll(try std.fmt.bufPrint(&bytes, fmt, args));
}
