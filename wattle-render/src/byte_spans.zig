//! Backend-internal first-fit suballocation of sorted disjoint byte spans.
const std = @import("std");

/// One exact live allocation.
pub const Span = struct { offset: u64, bytes: u64 };
/// Refuse invalid alignment or exhausted capacity without changing spans.
pub const Error = error{ InvalidAlignment, MemoryBudget };

/// Reserve the first aligned gap, preserving sorted live-span metadata.
pub fn reserve(spans: []Span, count: *usize, capacity: u64, bytes: u64, alignment: u64) Error!u64 {
    std.debug.assert(count.* <= spans.len);
    if (count.* == spans.len or bytes == 0 or bytes > capacity) return error.MemoryBudget;
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidAlignment;
    var cursor: u64 = 0;
    for (0..count.* + 1) |index| {
        const end = if (index == count.*) capacity else spans[index].offset;
        const offset = (std.math.add(u64, cursor, alignment - 1) catch return error.MemoryBudget) & ~(alignment - 1);
        if (offset <= end and bytes <= end - offset) {
            std.mem.copyBackwards(Span, spans[index + 1 .. count.* + 1], spans[index..count.*]);
            spans[index] = .{ .offset = offset, .bytes = bytes };
            count.* += 1;
            return offset;
        }
        if (index < count.*) cursor = spans[index].offset + spans[index].bytes;
    }
    return error.MemoryBudget;
}

/// Remove only an exact live span. False leaves the inventory unchanged.
pub fn release(spans: []Span, count: *usize, offset: u64, bytes: u64) bool {
    std.debug.assert(count.* <= spans.len);
    for (spans[0..count.*], 0..) |span, index| {
        if (span.offset != offset or span.bytes != bytes) continue;
        std.mem.copyForwards(Span, spans[index .. count.* - 1], spans[index + 1 .. count.*]);
        count.* -= 1;
        return true;
    }
    return false;
}
