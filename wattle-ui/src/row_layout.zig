//! Shared logical row and hit geometry. Selection and labels stay with callers.
const std = @import("std");
const render = @import("wattle_render");

/// Fixed vertical slots with a trailing paint gap.
pub const RowLayout = struct {
    bounds: render.Rect,
    pitch: u16,
    gap: u16,

    /// Admit complete rows and a positive paint extent.
    pub fn init(bounds: render.Rect, pitch: u16, gap: u16) !RowLayout {
        try bounds.validate();
        if (pitch <= gap or bounds.width == 0 or bounds.height % pitch != 0) return error.InvalidGeometry;
        return .{ .bounds = bounds, .pitch = pitch, .gap = gap };
    }

    /// Number of complete slots.
    pub fn count(self: RowLayout) usize {
        std.debug.assert(self.pitch > self.gap);
        return self.bounds.height / self.pitch;
    }

    /// Child-local paint rectangle, excluding the gap.
    pub fn row(self: RowLayout, index: usize) ?render.Rect {
        if (index >= self.count()) return null;
        return .{ .x = 0, .y = @intCast(index * self.pitch), .width = self.bounds.width, .height = self.pitch - self.gap };
    }

    /// Root-logical half-open hit testing, including each slot's trailing gap.
    pub fn at(self: RowLayout, x: f32, y: f32) ?usize {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
        const left: f64 = @floatFromInt(self.bounds.x);
        const top: f64 = @floatFromInt(self.bounds.y);
        const right: f64 = @floatFromInt(@as(i64, self.bounds.x) + self.bounds.width);
        const bottom: f64 = @floatFromInt(@as(i64, self.bounds.y) + self.bounds.height);
        if (x < left or x >= right or y < top or y >= bottom) return null;
        const index: usize = @intFromFloat((@as(f64, y) - top) / @as(f64, @floatFromInt(self.pitch)));
        return if (index < self.count()) index else null;
    }
};

/// Pure viewport bounds. The caller owns scroll input and selection.
pub const RowRange = struct {
    first: usize,
    len: usize,
    last_start: usize,

    /// Fit whole items, clamping the zero-based start to the last full viewport.
    /// Zero capacity or zero items has one empty range at the origin.
    pub fn fit(total: usize, slots: usize, requested_first: usize) RowRange {
        const len = @min(total, slots);
        const last_start = if (len == 0) 0 else total - len;
        return .{ .first = @min(requested_first, last_start), .len = len, .last_start = last_start };
    }
};

test "row range clamps, fits short and empty lists, and avoids endpoint overflow" {
    const t = std.testing;
    try t.expectEqual(RowRange{ .first = 3, .len = 4, .last_start = 6 }, RowRange.fit(10, 4, 3));
    try t.expectEqual(RowRange{ .first = 6, .len = 4, .last_start = 6 }, RowRange.fit(10, 4, 17));
    try t.expectEqual(RowRange{ .first = 0, .len = 3, .last_start = 0 }, RowRange.fit(3, 4, 2));
    try t.expectEqual(RowRange{ .first = 0, .len = 0, .last_start = 0 }, RowRange.fit(0, 4, 2));
    try t.expectEqual(RowRange{ .first = 0, .len = 0, .last_start = 0 }, RowRange.fit(10, 0, 2));
    const limit = std.math.maxInt(usize);
    const end = RowRange.fit(limit, 5, limit);
    try t.expectEqual(limit, end.first + end.len);
}

test "row paint extent, gap and hit admission use one logical geometry" {
    const list = try RowLayout.init(.{ .x = 8, .y = 90, .width = 696, .height = 420 }, 30, 2);
    try std.testing.expectEqual(@as(usize, 14), list.count());
    for (0..list.count()) |index| {
        const rect = list.row(index).?;
        try std.testing.expectEqual(@as(u32, 28), rect.height);
        const y: f32 = @floatFromInt(list.bounds.y + rect.y);
        try std.testing.expectEqual(@as(?usize, index), list.at(8, y));
        try std.testing.expectEqual(@as(?usize, index), list.at(703.75, y + 29.75));
        try std.testing.expect(list.at(8, y + 30) != index);
        try std.testing.expect(list.at(704, y) == null);
    }
    try std.testing.expect(list.row(14) == null and list.at(8, 510) == null);
    try std.testing.expect(list.at(8, std.math.nan(f32)) == null);
    try std.testing.expect(list.at(8, std.math.inf(f32)) == null);
    const empty = try RowLayout.init(.{ .x = 0, .y = 0, .width = 306, .height = 0 }, 27, 0);
    try std.testing.expect(empty.count() == 0 and empty.row(0) == null and empty.at(0, 0) == null);
    const bounds: render.Rect = .{ .x = 0, .y = 0, .width = 10, .height = 20 };
    try std.testing.expectError(error.InvalidGeometry, RowLayout.init(bounds, 0, 0));
    try std.testing.expectError(error.InvalidGeometry, RowLayout.init(bounds, 10, 10));
    try std.testing.expectError(error.InvalidGeometry, RowLayout.init(bounds, 3, 0));
    try std.testing.expectError(error.InvalidGeometry, RowLayout.init(.{ .x = std.math.maxInt(i32), .y = 0, .width = 10, .height = 20 }, 10, 0));
}
