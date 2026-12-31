//! Shared bounded benchmark transport, lifecycle accounting and clocks.
const std = @import("std");
const linux = std.os.linux;
const frame_timing = @import("frame_timing.zig");

/// Requested Zig allocation accounting.
pub const Tracker = @import("debug").allocation.Tracker;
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
/// Nanosecond clock observation.
pub const clock = @import("debug").clock.now;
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
    const command = try readByte();
    if (command != 'r' and command != 't') return error.Protocol;
    if (command == 't' and (rounds == 0 or rounds > frame_timing.max_frames)) return error.FrameTraceLimit;
    const trace = if (command == 't') try std.heap.page_allocator.alloc(frame_timing.Timing, rounds) else null;
    defer if (trace) |records| std.heap.page_allocator.free(records);
    const wall = try clock(.MONOTONIC);
    const cpu = try clock(.PROCESS_CPUTIME_ID);
    if (trace) |records| {
        for (records, 0..) |*entry, i| {
            const start = try clock(.MONOTONIC);
            try drawing.draw(i);
            entry.* = .{ .start_ns = start, .end_ns = try clock(.MONOTONIC) };
        }
    } else {
        for (0..rounds) |i| try drawing.draw(i);
    }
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
    if (trace) |records| try writeAll(std.mem.sliceAsBytes(records));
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
