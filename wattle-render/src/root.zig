//! Native, physical-pixel CPU drawing. All storage is borrowed from the caller.
const std = @import("std");

/// Explicit target admission and geometry failures.
pub const Error = error{
    InvalidExtent,
    InvalidStride,
    InvalidStorage,
    TargetTooLarge,
    ArithmeticOverflow,
    InvalidGeometry,
};

/// Opaque RGB ink; the initial XRGB8888 target writes a zero unused byte.
pub const Rgb = struct {
    red: u8,
    green: u8,
    blue: u8,

    fn word(self: Rgb) u32 {
        return (@as(u32, self.red) << 16) | (@as(u32, self.green) << 8) | self.blue;
    }
};

/// Half-open physical pixel geometry. Edges must fit signed coordinates.
pub const Rect = struct {
    x: i32,
    y: i32,
    width: u32,
    height: u32,

    fn right(self: Rect) i64 {
        return @as(i64, self.x) + self.width;
    }

    fn bottom(self: Rect) i64 {
        return @as(i64, self.y) + self.height;
    }

    fn validate(self: Rect) Error!void {
        const maximum = std.math.maxInt(i32);
        if (self.width > maximum or self.height > maximum or
            self.right() > maximum or self.bottom() > maximum) return error.InvalidGeometry;
    }

    fn translated(self: Rect, origin: Rect) Error!Rect {
        try self.validate();
        const result: Rect = .{
            .x = std.math.add(i32, origin.x, self.x) catch return error.InvalidGeometry,
            .y = std.math.add(i32, origin.y, self.y) catch return error.InvalidGeometry,
            .width = self.width,
            .height = self.height,
        };
        try result.validate();
        return result;
    }

    fn intersect(a: Rect, b: Rect) ?Rect {
        const left = @max(a.x, b.x);
        const top = @max(a.y, b.y);
        const right_edge = @min(a.right(), b.right());
        const bottom_edge = @min(a.bottom(), b.bottom());
        if (right_edge <= left or bottom_edge <= top) return null;
        return .{
            .x = left,
            .y = top,
            .width = @intCast(right_edge - left),
            .height = @intCast(bottom_edge - top),
        };
    }

    fn containsRect(self: Rect, other: Rect) bool {
        return other.x >= self.x and other.y >= self.y and
            other.right() <= self.right() and other.bottom() <= self.bottom();
    }
};

/// A synchronous mutable borrow of native-endian XRGB8888 bytes.
/// The caller admits the complete strided extent, keeps storage alive, and
/// excludes concurrent writers. Validation also guards fabricated values.
pub const Target = struct {
    pixels: []u8,
    width_px: u32,
    height_px: u32,
    stride_bytes: usize,
    max_bytes: usize,

    /// Caller-admitted physical extent, row stride and byte budget.
    pub const Options = struct {
        width_px: u32,
        height_px: u32,
        stride_bytes: usize,
        max_bytes: usize,
    };

    /// Validate and borrow the caller's complete strided pixel target.
    pub fn init(pixels: []u8, options: Options) Error!Target {
        const target: Target = .{
            .pixels = pixels,
            .width_px = options.width_px,
            .height_px = options.height_px,
            .stride_bytes = options.stride_bytes,
            .max_bytes = options.max_bytes,
        };
        try target.validate();
        return target;
    }

    /// Reject invalid dimensions, overflow, short storage or a budget violation.
    pub fn validate(self: Target) Error!void {
        const maximum = std.math.maxInt(i32);
        if (self.width_px == 0 or self.height_px == 0 or
            self.width_px > maximum or self.height_px > maximum) return error.InvalidExtent;
        const row_bytes = std.math.mul(usize, self.width_px, 4) catch return error.ArithmeticOverflow;
        if (self.stride_bytes < row_bytes) return error.InvalidStride;
        const size_bytes = std.math.mul(usize, self.stride_bytes, self.height_px) catch return error.ArithmeticOverflow;
        if (size_bytes > self.max_bytes) return error.TargetTooLarge;
        if (size_bytes > self.pixels.len) return error.InvalidStorage;
    }

    fn bounds(self: Target) Rect {
        return .{ .x = 0, .y = 0, .width = self.width_px, .height = self.height_px };
    }

    /// Overwrite the complete target, excluding row padding and trailing bytes.
    pub fn clear(self: Target, color: Rgb) Error!void {
        try self.validate();
        self.paint(self.bounds(), color);
    }

    fn paint(self: Target, rect: Rect, color: Rgb) void {
        std.debug.assert(rect.width > 0);
        std.debug.assert(rect.height > 0);
        std.debug.assert(self.bounds().containsRect(rect));

        const left_bytes: usize = @as(usize, @intCast(rect.x)) * 4;
        const width_bytes: usize = @as(usize, rect.width) * 4;
        const top: usize = @intCast(rect.y);
        const pixel = std.mem.toBytes(color.word());

        std.debug.assert(left_bytes + width_bytes <= self.stride_bytes);
        for (top..top + rect.height) |y| {
            const offset = y * self.stride_bytes + left_bytes;
            const row = self.pixels[offset..][0..width_bytes];
            for (0..rect.width) |x| row[x * 4 ..][0..4].* = pixel;
        }
    }
};

/// A cheap borrowed view. Clipping never changes the requested local origin.
/// Like Target, a Canvas must not outlive or race its underlying storage.
pub const Canvas = struct {
    target: Target,
    bounds: Rect,
    clip: ?Rect,

    /// Borrow the entire admitted target as the initial local canvas.
    pub fn root(target: Target) Error!Canvas {
        try target.validate();
        const bounds = target.bounds();
        return .{ .target = target, .bounds = bounds, .clip = bounds };
    }

    fn validate(self: Canvas) Error!void {
        try self.target.validate();
        try self.bounds.validate();
        if (self.clip) |clip| {
            try clip.validate();
            if (clip.width == 0 or clip.height == 0 or
                !self.bounds.containsRect(clip) or
                !self.target.bounds().containsRect(clip)) return error.InvalidGeometry;
        }
    }

    /// Compose a child coordinate space without allocation or mutable clip state.
    pub fn child(self: Canvas, local: Rect) Error!Canvas {
        try self.validate();
        const bounds = try local.translated(self.bounds);
        return .{
            .target = self.target,
            .bounds = bounds,
            .clip = if (self.clip) |clip| clip.intersect(bounds) else null,
        };
    }

    /// Fill only the visible portion of this view.
    pub fn fill(self: Canvas, color: Rgb) Error!void {
        try self.validate();
        if (self.clip) |clip| self.target.paint(clip, color);
    }

    /// Fill a local integer rectangle, intersecting every inherited clip.
    /// All fallible geometry checks precede writes.
    pub fn fillRect(self: Canvas, local: Rect, color: Rgb) Error!void {
        try self.validate();
        const absolute = try local.translated(self.bounds);
        const clip = self.clip orelse return;
        if (clip.intersect(absolute)) |visible| self.target.paint(visible, color);
    }
};

test {
    // zig-audit: acknowledge discard
    // reason: Discover the separate native pixel proof root, not a runtime value.
    _ = @import("tests.zig");
}
