//! CPU surface geometry and storage admission, independent of transport.
const std = @import("std");

/// Wayland fractional scale denominator.
pub const scale_unit: u32 = 120;
/// Maximum admitted fractional scale, eight logical-to-physical times.
pub const max_scale: u32 = 8 * scale_unit;
/// Extent, scale and byte-budget admission errors.
pub const Error = error{ InvalidExtent, InvalidScale, BufferBudget };

/// Positive logical or physical dimensions after admission.
pub const Extent = struct {
    width: u32,
    height: u32,

    /// Reject zero dimensions or dimensions exceeding the caller limit.
    pub fn validate(e: Extent, max_side: u32) Error!void {
        if (e.width == 0 or e.height == 0 or e.width > max_side or e.height > max_side)
            return error.InvalidExtent;
    }

    /// Round scaled dimensions half up with checked integer arithmetic.
    pub fn pixels(e: Extent, scale: u32, max_side: u32) Error!Extent {
        try e.validate(max_side);
        try validateScale(scale);
        const result: Extent = .{
            .width = std.math.cast(u32, (@as(u64, e.width) * scale + scale_unit / 2) / scale_unit) orelse return error.InvalidExtent,
            .height = std.math.cast(u32, (@as(u64, e.height) * scale + scale_unit / 2) / scale_unit) orelse return error.InvalidExtent,
        };
        try result.validate(max_side);
        return result;
    }

    /// Admit tightly packed XRGB8888 storage against stride and byte bounds.
    pub fn layout(e: Extent, max_side: u32, max_bytes: usize) Error!Layout {
        try e.validate(max_side);
        const stride = @as(u64, e.width) * 4;
        const bytes = std.math.mul(u64, stride, e.height) catch return error.InvalidExtent;
        if (bytes > std.math.maxInt(i32) or bytes > max_bytes) return error.BufferBudget;
        return .{ .extent = e, .stride = @intCast(stride), .bytes = @intCast(bytes) };
    }
};

/// Validated physical extent, row stride and total mapping bytes.
pub const Layout = struct { extent: Extent, stride: u32, bytes: usize };

/// Admit the bounded positive scale in 120ths.
pub fn validateScale(scale: u32) Error!void {
    if (scale == 0 or scale > max_scale) return error.InvalidScale;
}

/// Convert a positive compositor integer scale to bounded 120ths.
pub fn integerScale(factor: i32) Error!u32 {
    if (factor <= 0 or factor > max_scale / scale_unit) return error.InvalidScale;
    return @as(u32, @intCast(factor)) * scale_unit;
}

/// Zero in a configure means the client chooses that dimension.
pub fn resolve(proposed: Extent, fallback: Extent) Extent {
    return .{
        .width = if (proposed.width == 0) fallback.width else proposed.width,
        .height = if (proposed.height == 0) fallback.height else proposed.height,
    };
}

test "fractional physical extents round half up and 4K is admitted by a real budget" {
    const t = std.testing;
    const e: Extent = .{ .width = 127, .height = 65 };
    try t.expectEqual(Extent{ .width = 191, .height = 98 }, try e.pixels(180, 16384));
    try t.expectEqual(Extent{ .width = 222, .height = 114 }, try e.pixels(210, 16384));
    const full: Extent = .{ .width = 3840, .height = 2160 };
    try t.expectEqual(@as(usize, 33177600), (try full.layout(16384, 64 * 1024 * 1024)).bytes);
    try t.expectError(error.BufferBudget, full.layout(16384, 16 * 1024 * 1024));
    try t.expectError(error.InvalidScale, e.pixels(0, 16384));
    try t.expectError(error.InvalidExtent, (Extent{ .width = 1, .height = 1 }).pixels(1, 16384));
    try t.expectError(error.InvalidExtent, (Extent{ .width = 4097, .height = 1 }).pixels(120, 4096));
    try t.expectEqual(Extent{ .width = 127, .height = 48 }, resolve(.{ .width = 0, .height = 48 }, e));
}
