//! Test-only scalar reference frozen from the pre-optimization CPU kernel
//! at f7e54a2. Deliberately retain its arithmetic and control flow to detect
//! semantic drift in the production specializations.
const std = @import("std");
comptime {
    if (!@import("builtin").is_test) @compileError("Scalar sampling reference is test-only");
}

const render = @import("root.zig");

const weight_one: u32 = 65536;
const endian = @import("builtin").cpu.arch.endian();

const Axis = struct {
    logical_extent: f64,
    physical_extent: f64,
    destination_origin: f64,
    destination_span: f64,
    source_extent: u32,

    // Both filters consume the same Q16 texel-edge coordinate. Rounding
    // before choosing a texel prevents ordinary inverse-mapping roundoff
    // from selecting the wrong side of an exact integer texel boundary.
    fn coordinate(self: Axis, pixel: u32) u64 {
        std.debug.assert(self.destination_span > 0);
        std.debug.assert(self.source_extent > 0);
        const centre = (@as(f64, @floatFromInt(pixel)) + 0.5) *
            self.logical_extent / self.physical_extent;
        const unit = @min(1.0, @max(0.0, (centre - self.destination_origin) / self.destination_span));
        const limit = @as(u64, self.source_extent) * weight_one;
        const coordinate_q16: u64 = @intFromFloat(@floor(unit * @as(f64, @floatFromInt(limit)) + 0.5));
        std.debug.assert(coordinate_q16 <= limit);
        return coordinate_q16;
    }

    fn nearest(self: Axis, pixel: u32) u32 {
        return @min(self.source_extent - 1, @as(u32, @intCast(self.coordinate(pixel) / weight_one)));
    }

    const Pair = struct {
        first: u32,
        second: u32,
        fraction: u32,
    };

    fn linear(self: Axis, pixel: u32) Pair {
        const position = @min(
            @as(u64, self.source_extent - 1) * weight_one,
            self.coordinate(pixel) -| (weight_one / 2),
        );
        const first: u32 = @intCast(position / weight_one);
        const fraction: u32 = @intCast(position % weight_one);
        std.debug.assert(first < self.source_extent);
        std.debug.assert(fraction < weight_one);
        return .{
            .first = first,
            .second = @min(first + 1, self.source_extent - 1),
            .fraction = fraction,
        };
    }
};

// Channels are multiplied by alpha before filtering. Weighted sums remain
// exact integers until the final opaque-target source-over rounding.
const Premultiplied = struct {
    red: u64 = 0,
    green: u64 = 0,
    blue: u64 = 0,
    alpha: u64 = 0,

    fn load(source: render.PixelView, crop: render.Rect, x: u32, y: u32, comptime format: render.PixelFormat, tint: render.Rgb) Premultiplied {
        std.debug.assert(x < crop.width);
        std.debug.assert(y < crop.height);
        const source_x = @as(usize, @intCast(crop.x)) + x;
        const source_y = @as(usize, @intCast(crop.y)) + y;
        const offset = source_y * source.stride_bytes + source_x * @as(usize, if (format == .alpha8) 1 else 4);
        // Premultiplied packed input extends the frozen oracle without
        // changing the original straight-alpha/coverage arithmetic.
        if (format == .argb8888_premultiplied) {
            const word = std.mem.readInt(u32, source.pixels[offset..][0..4], endian);
            const alpha: u64 = word >> 24;
            return .{
                .red = @min(@as(u64, (word >> 16) & 255), alpha) * 255,
                .green = @min(@as(u64, (word >> 8) & 255), alpha) * 255,
                .blue = @min(@as(u64, word & 255), alpha) * 255,
                .alpha = alpha,
            };
        }
        const rgba = if (format == .alpha8)
            [4]u8{ tint.red, tint.green, tint.blue, source.pixels[offset] }
        else
            source.pixels[offset..][0..4].*;
        const alpha: u64 = rgba[3];
        return .{
            .red = @as(u64, rgba[0]) * alpha,
            .green = @as(u64, rgba[1]) * alpha,
            .blue = @as(u64, rgba[2]) * alpha,
            .alpha = alpha,
        };
    }

    fn add(self: *Premultiplied, pixel: Premultiplied, weight: u64) void {
        self.red += pixel.red * weight;
        self.green += pixel.green * weight;
        self.blue += pixel.blue * weight;
        self.alpha += pixel.alpha * weight;
    }

    fn linear(source: render.PixelView, crop: render.Rect, horizontal: Axis.Pair, vertical: Axis.Pair, comptime format: render.PixelFormat, tint: render.Rgb) Premultiplied {
        const left: u64 = weight_one - horizontal.fraction;
        const right: u64 = horizontal.fraction;
        const top: u64 = weight_one - vertical.fraction;
        const bottom: u64 = vertical.fraction;
        var result: Premultiplied = .{};
        result.add(load(source, crop, horizontal.first, vertical.first, format, tint), left * top);
        result.add(load(source, crop, horizontal.second, vertical.first, format, tint), right * top);
        result.add(load(source, crop, horizontal.first, vertical.second, format, tint), left * bottom);
        result.add(load(source, crop, horizontal.second, vertical.second, format, tint), right * bottom);
        return result;
    }

    fn channel(value: u64, background: u8, opacity: u8, remaining: u64, comptime denominator: u64) u32 {
        // Even for Q16 x Q16, the numerator is bounded by 255*denominator
        // (< 2^56). Round only once, after filtering and compositing.
        return @intCast((value * opacity + @as(u64, background) * remaining + denominator / 2) / denominator);
    }

    fn blend(self: Premultiplied, pixel: *[4]u8, opacity: u8, comptime weight_sum: u64) void {
        const denominator = 255 * 255 * weight_sum;
        const contribution = self.alpha * opacity;
        std.debug.assert(contribution <= denominator);
        if (contribution == 0) return;
        const remaining = denominator - contribution;
        const background = std.mem.readInt(u32, pixel, endian);
        const red = channel(self.red, @truncate(background >> 16), opacity, remaining, denominator);
        const green = channel(self.green, @truncate(background >> 8), opacity, remaining, denominator);
        const blue = channel(self.blue, @truncate(background), opacity, remaining, denominator);
        std.debug.assert(red <= 255);
        std.debug.assert(green <= 255);
        std.debug.assert(blue <= 255);
        std.mem.writeInt(u32, pixel, red << 16 | green << 8 | blue, endian);
    }
};

/// Paint only validated visible pixels while mapping against the full original
/// destination. Format and filter dispatch occur outside the pixel loops.
pub fn paint(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, visible: render.Rect, opacity: u8, tint: render.Rgb, comptime format: render.PixelFormat, comptime filter: render.Filter) void {
    const horizontal: Axis = .{
        .logical_extent = @floatFromInt(viewport.logical.width),
        .physical_extent = @floatFromInt(viewport.physical.width),
        .destination_origin = destination.x,
        .destination_span = (destination.x + destination.width) - destination.x,
        .source_extent = crop.width,
    };
    const vertical: Axis = .{
        .logical_extent = @floatFromInt(viewport.logical.height),
        .physical_extent = @floatFromInt(viewport.physical.height),
        .destination_origin = destination.y,
        .destination_span = (destination.y + destination.height) - destination.y,
        .source_extent = crop.height,
    };
    std.debug.assert(source.format == format);
    std.debug.assert(visible.width > 0);
    std.debug.assert(visible.height > 0);
    std.debug.assert(horizontal.destination_span > 0);
    std.debug.assert(vertical.destination_span > 0);
    const left: u32 = @intCast(visible.x);
    const top: u32 = @intCast(visible.y);
    const relative_x: u32 = @intCast(visible.x - viewport.physical.x);
    const relative_y: u32 = @intCast(visible.y - viewport.physical.y);
    for (0..visible.height) |row| {
        const y: u32 = @intCast(row);
        const vertical_sample = if (filter == .nearest)
            vertical.nearest(relative_y + y)
        else
            vertical.linear(relative_y + y);
        const offset = (@as(usize, top) + row) * target.stride_bytes + @as(usize, left) * 4;
        const target_row = target.pixels[offset..][0 .. @as(usize, visible.width) * 4];
        for (0..visible.width) |column| {
            const x: u32 = @intCast(column);
            const pixel = if (filter == .nearest)
                Premultiplied.load(source, crop, horizontal.nearest(relative_x + x), vertical_sample, format, tint)
            else
                Premultiplied.linear(source, crop, horizontal.linear(relative_x + x), vertical_sample, format, tint);
            pixel.blend(target_row[column * 4 ..][0..4], opacity, if (filter == .nearest) 1 else @as(u64, weight_one) * weight_one);
        }
    }
}
