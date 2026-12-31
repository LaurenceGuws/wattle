//! Rounded physical coverage. Exact 8x8 subpixel grid at odd sixteenth
//! positions. Straight edges remain pixel-centre-snapped by Geometry.
//! Coverage is a count, not a separately quantized alpha channel.
const std = @import("std");
const render = @import("root.zig");
const endian = @import("builtin").cpu.arch.endian();

/// Explicit maximum admitted physical corner radius.
pub const max_radius = 2048;
/// Explicit maximum original snapped shape side.
pub const max_side = 8192;
/// Number of exact subpixel samples in the coverage denominator.
pub const samples = 64;
/// Combined coverage and opacity denominator.
pub const denominator = 255 * samples;

// The shared projection admits these fields before either executor uses
// them. Outer bounds retain the unclipped physical shape.
/// Admitted physical shape. Use RoundedClip.shape or a geometry projection.
pub const Shape = struct {
    bounds: render.Rect,
    rx: u32,
    ry: u32,
    inset_x: u32,
    inset_y: u32,
    corner_style: render.CornerStyle = .circular,

    /// Exact count of covered samples (0..64) at the original physical pixel.
    pub fn coverage(self: Shape, x: i32, y: i32) u32 {
        const outer = fillCoverage(self, x, y);
        const cut = if (self.inner()) |inside| fillCoverage(inside, x, y) else 0;
        std.debug.assert(cut <= outer);
        return outer - cut;
    }

    /// Half-open outer spans in original coordinates, before stroke subtraction.
    pub fn rowBounds(self: Shape, y: i32) Row {
        return outerRow(self, y);
    }

    /// Encode a sample clip for roundOpacity without widening GPU records.
    pub fn clipCurve(self: Shape) u32 {
        std.debug.assert(self.rx == self.ry and self.rx <= max_radius);
        return if (self.rx == 0) 0 else self.rx | (@as(u32, @backingInt(self.corner_style)) << 16);
    }

    fn inner(self: Shape) ?Shape {
        if (self.inset_x == 0 and self.inset_y == 0) return null;
        if (2 * self.inset_x >= self.bounds.width or 2 * self.inset_y >= self.bounds.height) return null;
        return .{
            .bounds = .{
                .x = self.bounds.x + @as(i32, @intCast(self.inset_x)),
                .y = self.bounds.y + @as(i32, @intCast(self.inset_y)),
                .width = self.bounds.width - 2 * self.inset_x,
                .height = self.bounds.height - 2 * self.inset_y,
            },
            .rx = self.rx -| self.inset_x,
            .ry = self.ry -| self.inset_y,
            .inset_x = 0,
            .inset_y = 0,
            .corner_style = self.corner_style,
        };
    }
};

/// Internal original geometry and separately clipped visible pixels.
pub const Projection = struct {
    shape: Shape,
    visible: render.Rect,
};

// Circular coverage remains an exact ellipse predicate. Continuous
// coverage uses a fixed Q15 normalization, then the exact fourth-power
// predicate in that representation. Both fit the same 64-bit shader
// arithmetic, including on devices without shaderInt64.
const Curve = struct {
    radius_x: u32,
    radius_y: u32,
    squared_x: u64,
    squared_y: u64,
    style: render.CornerStyle,

    fn init(shape: Shape) Curve {
        const x = shape.rx * 16;
        const y = shape.ry * 16;
        return .{
            .radius_x = x,
            .radius_y = y,
            .squared_x = @as(u64, x) * x,
            .squared_y = @as(u64, y) * y,
            .style = shape.corner_style,
        };
    }

    fn inside(curve: Curve, x: u32, y: u32) bool {
        switch (curve.style) {
            .circular => return @as(u64, x) * x * curve.squared_y + @as(u64, y) * y * curve.squared_x <= curve.squared_x * curve.squared_y,
            .continuous => {
                const nx = (x << 15) / curve.radius_x;
                const ny = (y << 15) / curve.radius_y;
                const nx2 = @as(u64, nx) * nx;
                const ny2 = @as(u64, ny) * ny;
                return nx2 * nx2 + ny2 * ny2 <= @as(u64, 1) << 60;
            },
        }
    }
};

fn cornerDistance(index: u32, side: u32) u32 {
    return @min(index, side - 1 - index);
}

fn fillCoverage(shape: Shape, x: i32, y: i32) u32 {
    const local_x = @as(i64, x) - shape.bounds.x;
    const local_y = @as(i64, y) - shape.bounds.y;
    if (local_x < 0 or local_y < 0 or local_x >= shape.bounds.width or local_y >= shape.bounds.height) return 0;
    const dx = cornerDistance(@intCast(local_x), shape.bounds.width);
    const dy = cornerDistance(@intCast(local_y), shape.bounds.height);
    if (dx >= shape.rx or dy >= shape.ry) return samples;
    const near_x = (shape.rx - 1 - dx) * 16 + 1;
    const near_y = (shape.ry - 1 - dy) * 16 + 1;
    const curve = Curve.init(shape);
    if (curve.inside(near_x + 14, near_y + 14)) return samples;
    if (!curve.inside(near_x, near_y)) return 0;
    // Monotone rows: at most eight admitted-count decrements total.
    var n: u32 = 8;
    var count: u32 = 0;
    for (0..8) |row| {
        const sy = near_y + 2 * @as(u32, @intCast(row));
        while (n != 0 and !curve.inside(near_x + 2 * (n - 1), sy)) n -= 1;
        count += n;
    }
    return count;
}

/// Exact full, partial and empty coverage spans for one physical row.
pub const Row = struct {
    first: i32,
    full_first: i32,
    full_after: i32,
    after: i32,

    const Run = struct { count: ?u32, after: i32 };

    /// Bound the next constant-coverage or partial-coverage span.
    pub fn run(self: Row, x: i32, end: i32) Run {
        if (x < self.first) return .{ .count = 0, .after = @min(end, self.first) };
        if (x < self.full_first) return .{ .count = null, .after = @min(end, self.full_first) };
        if (x < self.full_after) return .{ .count = samples, .after = @min(end, self.full_after) };
        if (x < self.after) return .{ .count = null, .after = @min(end, self.after) };
        return .{ .count = 0, .after = end };
    }
};

fn edge(shape: Shape, dy: u32, comptime full: bool) u32 {
    // The first column satisfying the extreme sample test. Corner
    // coverage is monotone toward the solid centre.
    const offset: u32 = if (full) 15 else 1;
    const sy = (shape.ry - 1 - dy) * 16 + offset;
    const curve = Curve.init(shape);
    var left: u32 = 0;
    var right: u32 = shape.rx;
    while (left < right) {
        const mid = left + (right - left) / 2;
        const sx = (shape.rx - 1 - mid) * 16 + offset;
        if (curve.inside(sx, sy)) right = mid else left = mid + 1;
    }
    return left;
}

/// Find the original shape's full and partial spans on one row.
fn outerRow(shape: ?Shape, y: i32) Row {
    const empty: Row = .{ .first = 0, .full_first = 0, .full_after = 0, .after = 0 };
    const s = shape orelse return empty;
    const local = @as(i64, y) - s.bounds.y;
    if (local < 0 or local >= s.bounds.height) return empty;
    const dy = cornerDistance(@intCast(local), s.bounds.height);
    const curved = dy < s.ry and s.rx != 0;
    const nonzero = if (curved) edge(s, dy, false) else 0;
    const full = if (curved) edge(s, dy, true) else 0;
    const x = s.bounds.x;
    const right = x + @as(i32, @intCast(s.bounds.width));
    return .{
        .first = x + @as(i32, @intCast(nonzero)),
        .full_first = x + @as(i32, @intCast(full)),
        .full_after = right - @as(i32, @intCast(full)),
        .after = right - @as(i32, @intCast(nonzero)),
    };
}

fn blend(pixel: *[4]u8, ink: render.Rgb, amount: u32) void {
    if (amount == 0) return;
    if (amount == denominator) {
        pixel.* = std.mem.toBytes(@as(u32, ink.red) << 16 | @as(u32, ink.green) << 8 | ink.blue);
        return;
    }
    const prior = std.mem.readInt(u32, pixel, endian);
    const inv = denominator - amount;
    const red = (@as(u32, ink.red) * amount + ((prior >> 16) & 255) * inv + denominator / 2) / denominator;
    const green = (@as(u32, ink.green) * amount + ((prior >> 8) & 255) * inv + denominator / 2) / denominator;
    const blue = (@as(u32, ink.blue) * amount + (prior & 255) * inv + denominator / 2) / denominator;
    std.mem.writeInt(u32, pixel, red << 16 | green << 8 | blue, endian);
}

/// Internal span kernel; callers have admitted the target and projection.
pub fn paint(target: render.Target, p: Projection, ink: render.Rgb, opacity: u8) void {
    if (opacity == 0) return;
    const shape = p.shape;
    const inner = shape.inner();
    const end = p.visible.x + @as(i32, @intCast(p.visible.width));
    const end_y = p.visible.y + @as(i32, @intCast(p.visible.height));
    var y = p.visible.y;
    while (y < end_y) : (y += 1) {
        const outer_row = outerRow(shape, y);
        const inner_row = outerRow(inner, y);
        const row = target.pixels[@as(usize, @intCast(y)) * target.stride_bytes ..];
        var x = p.visible.x;
        while (x < end) {
            const outside = outer_row.run(x, end);
            const cutout = inner_row.run(x, end);
            const after = @min(outside.after, cutout.after);
            std.debug.assert(after > x);
            if (outside.count != 0 and cutout.count != samples) {
                const first: usize = @as(usize, @intCast(x)) * 4;
                const width: usize = @as(usize, @intCast(after - x));
                const span = row[first..][0 .. width * 4];
                if (outside.count == samples and cutout.count == 0) {
                    // Opaque interior has no prior-pixel read or circle work.
                    if (opacity == 255) {
                        const pixel = std.mem.toBytes(@as(u32, ink.red) << 16 | @as(u32, ink.green) << 8 | ink.blue);
                        for (0..width) |i| span[i * 4 ..][0..4].* = pixel;
                    } else {
                        for (0..width) |i| blend(span[i * 4 ..][0..4], ink, @as(u32, opacity) * samples);
                    }
                } else {
                    for (0..width) |i| {
                        const px = x + @as(i32, @intCast(i));
                        const outer = outside.count orelse fillCoverage(shape, px, y);
                        const cut = cutout.count orelse fillCoverage(inner.?, px, y);
                        std.debug.assert(cut <= outer);
                        blend(span[i * 4 ..][0..4], ink, @as(u32, opacity) * (outer - cut));
                    }
                }
            }
            x = after;
        }
    }
}

/// Convert one complete XRGB frame to premultiplied ARGB. Only the
/// narrow transition at each corner needs subpixel coverage work.
pub fn finishOpaque(target: render.Target, shape: Shape) void {
    const left: usize = @intCast(shape.bounds.x);
    const right = left + shape.bounds.width;
    const top: usize = @intCast(shape.bounds.y);
    for (top..top + shape.bounds.height) |y| {
        const spans = outerRow(shape, @intCast(y));
        const row = target.pixels[y * target.stride_bytes ..][0 .. right * 4];
        const center_start: usize = @intCast(spans.full_first);
        const center_end: usize = @intCast(spans.full_after);
        @memset(row[left * 4 .. @as(usize, @intCast(spans.first)) * 4], 0);
        @memset(row[@as(usize, @intCast(spans.after)) * 4 ..], 0);
        const alpha_byte = if (endian == .little) 3 else 0;
        for (center_start..center_end) |x| row[4 * x + alpha_byte] = 255;
        for ([_][2]usize{ .{ @intCast(spans.first), center_start }, .{ center_end, @intCast(spans.after) } }) |range| {
            for (range[0]..range[1]) |x| {
                const count = fillCoverage(shape, @intCast(x), @intCast(y));
                const pixel = row[4 * x ..][0..4];
                const alpha: u8 = @intCast((255 * count + samples / 2) / samples);
                for (pixel, 0..) |*channel, i| {
                    channel.* = if (i == alpha_byte) alpha else @intCast((@as(u32, channel.*) * alpha + 127) / 255);
                }
            }
        }
    }
}

/// Finish XRGB in place using disjoint samples for body, border and outside.
/// A second alpha blend would dim the rim again at the translucent pixels.
pub fn finishBorder(target: render.Target, shape: Shape, ink: render.Rgb) void {
    const inner = shape.inner();
    const end = shape.bounds.x + @as(i32, @intCast(shape.bounds.width));
    const top: usize = @intCast(shape.bounds.y);
    const alpha_byte = if (endian == .little) 3 else 0;
    const solid = std.mem.toBytes(@as(u32, 255) << 24 | @as(u32, ink.red) << 16 | @as(u32, ink.green) << 8 | ink.blue);
    for (top..top + shape.bounds.height) |row_index| {
        const y: i32 = @intCast(row_index);
        const outer_row = outerRow(shape, y);
        const inner_row = outerRow(inner, y);
        const row = target.pixels[row_index * target.stride_bytes ..][0 .. @as(usize, @intCast(end)) * 4];
        var x = shape.bounds.x;
        while (x < end) {
            const outer = outer_row.run(x, end);
            const body = inner_row.run(x, end);
            const after = @min(outer.after, body.after);
            const first: usize = @intCast(x);
            const len: usize = @intCast(after - x);
            const span = row[first * 4 ..][0 .. len * 4];
            if (outer.count == 0) {
                @memset(span, 0);
            } else if (body.count == samples) {
                for (0..len) |i| span[i * 4 + alpha_byte] = 255;
            } else if (outer.count == samples and body.count == 0) {
                for (0..len) |i| span[i * 4 ..][0..4].* = solid;
            } else {
                for (0..len) |i| {
                    const px = x + @as(i32, @intCast(i));
                    const total = outer.count orelse fillCoverage(shape, px, y);
                    const content = body.count orelse fillCoverage(inner.?, px, y);
                    const border = total - content;
                    for (span[i * 4 ..][0..4], solid, 0..) |*channel, rim, index| {
                        channel.* = @intCast(if (index == alpha_byte)
                            (total * 255 + samples / 2) / samples
                        else
                            (@as(u32, channel.*) * content + @as(u32, rim) * border + samples / 2) / samples);
                    }
                }
            }
            x = after;
        }
    }
}
