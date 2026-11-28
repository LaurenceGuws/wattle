//! CPU sampled drawing kernel. Call only with admitted disjoint views,
//! a validated crop, and the clipped physical coverage of the destination.
const std = @import("std");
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

const Mapping = struct {
    horizontal: Axis,
    vertical: Axis,

    fn init(viewport: render.Viewport, destination: render.FractionalRect, crop: render.Rect) Mapping {
        return .{
            .horizontal = .{
                .logical_extent = @floatFromInt(viewport.logical.width),
                .physical_extent = @floatFromInt(viewport.physical.width),
                .destination_origin = destination.x,
                .destination_span = (destination.x + destination.width) - destination.x,
                .source_extent = crop.width,
            },
            .vertical = .{
                .logical_extent = @floatFromInt(viewport.logical.height),
                .physical_extent = @floatFromInt(viewport.physical.height),
                .destination_origin = destination.y,
                .destination_span = (destination.y + destination.height) - destination.y,
                .source_extent = crop.height,
            },
        };
    }
};

const LinearChannels = @Vector(4, u32);
const WeightedChannels = @Vector(4, u64);

// A mask is coverage, not four channels of colour. Its uniform tint can
// be applied after interpolation because multiplication distributes over
// the exact integer weights. Keep only coverage in each horizontal row.
fn Horizontal(comptime format: render.PixelFormat) type {
    return if (format == .alpha8) u32 else LinearChannels;
}

// Tile width bounds the stack even for extremely wide admitted targets.
// Horizontal sums fit u32: 255*255*65536 < 2^32. Vertical sums fit u64.
// Each tile keeps only two exact horizontal source rows, not an image cache.
const linear_tile_width = 128;
comptime {
    std.debug.assert(255 * 255 * @as(u64, weight_one) <= std.math.maxInt(u32));
    std.debug.assert(255 * 255 * @as(u64, weight_one) * weight_one <= std.math.maxInt(u64));
}

fn loadPixel(row: []const u8, x: usize, tint: render.Rgb, comptime format: render.PixelFormat) [4]u8 {
    return switch (format) {
        .alpha8 => .{ tint.red, tint.green, tint.blue, row[x] },
        .rgba8 => row[x * 4 ..][0..4].*,
        .xrgb8888 => blk: {
            const word = std.mem.readInt(u32, row[x * 4 ..][0..4], endian);
            break :blk .{ @truncate(word >> 16), @truncate(word >> 8), @truncate(word), 255 };
        },
    };
}

fn loadChannels(row: []const u8, x: u32, comptime format: render.PixelFormat) LinearChannels {
    comptime std.debug.assert(format != .alpha8);
    const rgba = loadPixel(row, x, .{ .red = 0, .green = 0, .blue = 0 }, format);
    if (format == .xrgb8888) return .{ rgba[0], rgba[1], rgba[2], 0 };
    const alpha: u32 = rgba[3];
    return .{ @as(u32, rgba[0]) * alpha, @as(u32, rgba[1]) * alpha, @as(u32, rgba[2]) * alpha, alpha };
}

fn horizontalRow(comptime format: render.PixelFormat, output: []Horizontal(format), source: render.PixelView, crop: render.Rect, row_index: u32, positions: []const Axis.Pair) void {
    std.debug.assert(row_index < crop.height);
    std.debug.assert(output.len == positions.len);
    const bytes_per_pixel: usize = if (format == .alpha8) 1 else 4;
    const offset = (@as(usize, @intCast(crop.y)) + row_index) * source.stride_bytes +
        @as(usize, @intCast(crop.x)) * bytes_per_pixel;
    const source_row = source.pixels[offset..][0 .. @as(usize, crop.width) * bytes_per_pixel];
    for (output, positions) |*result, position| {
        if (format == .alpha8) {
            const first: u32 = source_row[position.first];
            const second: u32 = source_row[position.second];
            result.* = first * (weight_one - position.fraction) + second * position.fraction;
        } else {
            const first = loadChannels(source_row, position.first, format);
            const second = loadChannels(source_row, position.second, format);
            result.* = first * @as(LinearChannels, @splat(weight_one - position.fraction)) +
                second * @as(LinearChannels, @splat(position.fraction));
        }
    }
}

fn blendLinear(comptime format: render.PixelFormat, pixel: *[4]u8, top: Horizontal(format), bottom: Horizontal(format), fraction: u32, opacity: u8, tint: render.Rgb, comptime full_opacity: bool) void {
    const denominator: u32 = if (full_opacity) 255 else 255 * 255;
    const wide_denominator = @as(u64, denominator) * weight_one * weight_one;

    const filtered: WeightedChannels = if (format == .alpha8) blk: {
        const coverage = @as(u64, top) * (weight_one - fraction) + @as(u64, bottom) * fraction;
        break :blk @splat(coverage);
    } else @as(WeightedChannels, top) * @as(WeightedChannels, @splat(weight_one - fraction)) +
        @as(WeightedChannels, bottom) * @as(WeightedChannels, @splat(fraction));
    if (format == .xrgb8888) {
        const weight_sum: u64 = @as(u64, weight_one) * weight_one;
        const result: LinearChannels = if (full_opacity)
            @intCast((filtered + @as(WeightedChannels, @splat(weight_sum / 2))) >> @as(@Vector(4, u6), @splat(32)))
        else blk: {
            if (opacity == 0) return;
            const background = std.mem.readInt(u32, pixel, endian);
            const prior: WeightedChannels = .{ (background >> 16) & 255, (background >> 8) & 255, background & 255, 0 };
            const rounded = filtered * @as(WeightedChannels, @splat(opacity)) +
                prior * @as(WeightedChannels, @splat(@as(u64, 255 - opacity) * weight_sum)) +
                @as(WeightedChannels, @splat(255 * weight_sum / 2));
            const reduced: @Vector(4, u16) = @intCast(rounded >> @as(@Vector(4, u6), @splat(32)));
            break :blk @intCast(reduced / @as(@Vector(4, u16), @splat(255)));
        };
        std.mem.writeInt(u32, pixel, result[0] << 16 | result[1] << 8 | result[2], endian);
        return;
    }
    const weighted = if (full_opacity) filtered else filtered * @as(WeightedChannels, @splat(opacity));
    const contribution = weighted[3];
    if (contribution == 0) return;
    std.debug.assert(contribution <= wide_denominator);

    const background = std.mem.readInt(u32, pixel, endian);
    const prior: LinearChannels = .{ (background >> 16) & 255, (background >> 8) & 255, background & 255, 0 };
    const numerator: LinearChannels = if (format == .alpha8) blk: {
        // A uniform tint permits one signed correction: background*D +
        // (tint-background)*coverage. The background term is integral in
        // Q32, so add it after flooring the signed correction. The largest
        // magnitude is bounded by 255*65025*2^32 + D/2 < 2^57.
        const SignedChannels = @Vector(4, i32);
        const SignedWide = @Vector(4, i64);
        const ink: SignedChannels = .{ tint.red, tint.green, tint.blue, 0 };
        const delta = ink - @as(SignedChannels, @intCast(prior));
        const correction = @as(SignedWide, delta) * @as(SignedWide, @splat(@as(i64, @intCast(contribution)))) +
            @as(SignedWide, @splat(@as(i64, @intCast(wide_denominator / 2))));
        const adjusted: SignedChannels = @intCast(correction >> @as(@Vector(4, u6), @splat(32)));
        const result = @as(SignedChannels, @intCast(prior)) * @as(SignedChannels, @splat(@as(i32, @intCast(denominator)))) + adjusted;
        std.debug.assert(@reduce(.And, result >= @as(SignedChannels, @splat(0))));
        break :blk @intCast(result);
    } else blk: {
        const rounded = weighted + @as(WeightedChannels, prior) * @as(WeightedChannels, @splat(wide_denominator - contribution)) +
            @as(WeightedChannels, @splat(wide_denominator / 2));
        break :blk @intCast(rounded >> @as(@Vector(4, u6), @splat(32)));
    };
    // Remove Q32 only after the full rounding term. The reduced numerator
    // fits u16 at full opacity (255*255 + 127), otherwise u32.
    // floor(n/(a*b)) == floor(floor(n/a)/b).
    const Reduced = @Vector(4, if (full_opacity) u16 else u32);
    const reduced: Reduced = @intCast(numerator);
    const result: LinearChannels = @intCast(reduced / @as(Reduced, @splat(denominator)));
    std.debug.assert(result[0] <= 255);
    std.debug.assert(result[1] <= 255);
    std.debug.assert(result[2] <= 255);
    std.mem.writeInt(u32, pixel, result[0] << 16 | result[1] << 8 | result[2], endian);
}

fn paintLinear(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, visible: render.Rect, opacity: u8, tint: render.Rgb, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
    const mapping = Mapping.init(viewport, destination, crop);
    const horizontal = mapping.horizontal;
    const vertical = mapping.vertical;
    const left: usize = @intCast(visible.x);
    const top: usize = @intCast(visible.y);
    const relative_x: u32 = @intCast(visible.x - viewport.physical.x);
    const relative_y: u32 = @intCast(visible.y - viewport.physical.y);
    std.debug.assert(visible.width > 0);
    std.debug.assert(visible.height > 0);
    std.debug.assert(horizontal.destination_span > 0);
    std.debug.assert(vertical.destination_span > 0);

    var positions: [linear_tile_width]Axis.Pair = undefined;
    var rows: [2][linear_tile_width]Horizontal(format) = undefined;
    var column: u32 = 0;
    while (column < visible.width) {
        const tile_width = @min(linear_tile_width, visible.width - column);
        const tile_positions = positions[0..tile_width];
        for (tile_positions, 0..) |*position, index| {
            position.* = horizontal.linear(relative_x + column + @as(u32, @intCast(index)));
        }
        var resident: [2]?u32 = .{ null, null };
        for (0..visible.height) |row| {
            const position = vertical.linear(relative_y + @as(u32, @intCast(row)));
            const first_slot: usize = if (resident[1] == position.first) 1 else 0;
            if (resident[first_slot] != position.first) {
                horizontalRow(format, rows[first_slot][0..tile_width], source, crop, position.first, tile_positions);
                resident[first_slot] = position.first;
            }
            // Zero vertical weight needs only the first source row.
            const second_slot = if (position.fraction == 0 or position.second == position.first)
                first_slot
            else
                1 - first_slot;
            if (second_slot != first_slot and resident[second_slot] != position.second) {
                horizontalRow(format, rows[second_slot][0..tile_width], source, crop, position.second, tile_positions);
                resident[second_slot] = position.second;
            }
            const offset = (top + row) * target.stride_bytes + (left + column) * 4;
            const target_row = target.pixels[offset..][0 .. @as(usize, tile_width) * 4];
            for (0..tile_width) |x| {
                blendLinear(format, target_row[x * 4 ..][0..4], rows[first_slot][x], rows[second_slot][x], position.fraction, opacity, tint, full_opacity);
            }
        }
        column += tile_width;
    }
}

// Exact one-to-one sampling needs no coordinate reconstruction or four-tap
// filtering. Restrict this specialization to identity-scale viewports and
// integral destination origins. Up to 2^26 the inverse centre multiplication
// is exact in binary64; the subsequent ratio has < 0.5 Q16 unit error even
// at the maximum admitted source extent. Both filters therefore select the
// same texel with unit weight.
fn alignedOrigin(viewport: render.Viewport, destination: render.FractionalRect, crop: render.Rect) ?[2]i32 {
    if (viewport.logical.width != viewport.physical.width or
        viewport.logical.height != viewport.physical.height) return null;
    if (viewport.logical.width > (1 << 26) or viewport.logical.height > (1 << 26)) return null;
    if (@trunc(destination.x) != destination.x or @trunc(destination.y) != destination.y) return null;
    if (destination.width != @as(f64, @floatFromInt(crop.width)) or
        destination.height != @as(f64, @floatFromInt(crop.height))) return null;
    return .{ @intFromFloat(destination.x), @intFromFloat(destination.y) };
}

fn blendDirect(pixel: *[4]u8, rgba: [4]u8, opacity: u8, comptime full_opacity: bool) void {
    const denominator: u32 = if (full_opacity) 255 else 255 * 255;
    const contribution: u32 = if (full_opacity) rgba[3] else @as(u32, rgba[3]) * opacity;
    if (contribution == 0) return;
    std.debug.assert(contribution <= denominator);
    const background = std.mem.readInt(u32, pixel, endian);
    const Channels = @Vector(4, u32);
    const foreground: Channels = .{ rgba[0], rgba[1], rgba[2], 0 };
    const prior: Channels = .{ (background >> 16) & 255, (background >> 8) & 255, background & 255, 0 };
    // Maximum numerator is 255*65025 + 32512; each channel fits u32.
    const blended = (foreground * @as(Channels, @splat(contribution)) +
        prior * @as(Channels, @splat(denominator - contribution)) +
        @as(Channels, @splat(denominator / 2))) / @as(Channels, @splat(denominator));
    std.debug.assert(blended[0] <= 255);
    std.debug.assert(blended[1] <= 255);
    std.debug.assert(blended[2] <= 255);
    std.mem.writeInt(u32, pixel, blended[0] << 16 | blended[1] << 8 | blended[2], endian);
}

fn paintPixel(pixel: *[4]u8, rgba: [4]u8, opacity: u8, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
    if (format == .xrgb8888 and full_opacity) {
        const word = @as(u32, rgba[0]) << 16 | @as(u32, rgba[1]) << 8 | rgba[2];
        std.mem.writeInt(u32, pixel, word, endian);
    } else {
        blendDirect(pixel, rgba, opacity, full_opacity);
    }
}

fn paintAligned(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, origin: [2]i32, visible: render.Rect, opacity: u8, tint: render.Rgb, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
    const bytes_per_pixel: usize = if (format == .alpha8) 1 else 4;
    const source_left: usize = @intCast(@as(i64, visible.x) - viewport.physical.x - origin[0]);
    const source_top: usize = @intCast(@as(i64, visible.y) - viewport.physical.y - origin[1]);
    std.debug.assert(source_left + visible.width <= crop.width);
    std.debug.assert(source_top + visible.height <= crop.height);
    const left_bytes = (@as(usize, @intCast(crop.x)) + source_left) * bytes_per_pixel;
    const top = @as(usize, @intCast(crop.y)) + source_top;
    const target_left: usize = @intCast(visible.x);
    const target_top: usize = @intCast(visible.y);
    for (0..visible.height) |row| {
        const source_offset = (top + row) * source.stride_bytes + left_bytes;
        const source_row = source.pixels[source_offset..][0 .. @as(usize, visible.width) * bytes_per_pixel];
        const target_offset = (target_top + row) * target.stride_bytes + target_left * 4;
        const target_row = target.pixels[target_offset..][0 .. @as(usize, visible.width) * 4];
        for (0..visible.width) |column| {
            const rgba = loadPixel(source_row, column, tint, format);
            paintPixel(target_row[column * 4 ..][0..4], rgba, opacity, format, full_opacity);
        }
    }
}

fn paintNearest(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, visible: render.Rect, opacity: u8, tint: render.Rgb, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
    const mapping = Mapping.init(viewport, destination, crop);
    const bytes_per_pixel: usize = if (format == .alpha8) 1 else 4;
    const source_left = @as(usize, @intCast(crop.x)) * bytes_per_pixel;
    const source_top: usize = @intCast(crop.y);
    const target_left: usize = @intCast(visible.x);
    const target_top: usize = @intCast(visible.y);
    const relative_x: u32 = @intCast(visible.x - viewport.physical.x);
    const relative_y: u32 = @intCast(visible.y - viewport.physical.y);
    std.debug.assert(visible.width > 0);
    std.debug.assert(visible.height > 0);
    for (0..visible.height) |row| {
        const source_y = mapping.vertical.nearest(relative_y + @as(u32, @intCast(row)));
        const source_offset = (source_top + source_y) * source.stride_bytes + source_left;
        const source_row = source.pixels[source_offset..][0 .. @as(usize, crop.width) * bytes_per_pixel];
        const target_offset = (target_top + row) * target.stride_bytes + target_left * 4;
        const target_row = target.pixels[target_offset..][0 .. @as(usize, visible.width) * 4];
        for (0..visible.width) |column| {
            const source_x = mapping.horizontal.nearest(relative_x + @as(u32, @intCast(column)));
            paintPixel(target_row[column * 4 ..][0..4], loadPixel(source_row, source_x, tint, format), opacity, format, full_opacity);
        }
    }
}

/// Paint only validated visible pixels while mapping against the full original
/// destination. Format and filter dispatch occur outside the pixel loops.
pub fn paint(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, visible: render.Rect, opacity: u8, tint: render.Rgb, comptime format: render.PixelFormat, comptime filter: render.Filter) void {
    if (alignedOrigin(viewport, destination, crop)) |origin| {
        if (opacity == 255) {
            paintAligned(target, viewport, source, crop, origin, visible, opacity, tint, format, true);
        } else {
            paintAligned(target, viewport, source, crop, origin, visible, opacity, tint, format, false);
        }
        return;
    }
    if (filter == .linear) {
        if (opacity == 255) {
            paintLinear(target, viewport, source, crop, destination, visible, opacity, tint, format, true);
        } else {
            paintLinear(target, viewport, source, crop, destination, visible, opacity, tint, format, false);
        }
    } else if (opacity == 255) {
        paintNearest(target, viewport, source, crop, destination, visible, opacity, tint, format, true);
    } else {
        paintNearest(target, viewport, source, crop, destination, visible, opacity, tint, format, false);
    }
}

test "aligned paths preserve the general sampling contract including crop and padding" {
    const tint: render.Rgb = .{ .red = 201, .green = 50, .blue = 107 };
    const viewport: render.Viewport = .{
        .logical = .{ .width = 17, .height = 9 },
        .physical = .{ .x = 2, .y = 1, .width = 17, .height = 9 },
    };
    const crop: render.Rect = .{ .x = 1, .y = 1, .width = 14, .height = 7 };
    const destination: render.FractionalRect = .{ .x = -3, .y = -2, .width = 14, .height = 7 };
    const visible: render.Rect = .{ .x = 3, .y = 2, .width = 10, .height = 4 };
    inline for ([_]render.PixelFormat{ .alpha8, .rgba8 }) |format| {
        const stride: usize = 16 * (if (format == .alpha8) @as(usize, 1) else 4) + 3;
        var bytes: [9 * stride]u8 = undefined;
        for (&bytes, 0..) |*byte, index| byte.* = @truncate(index * 71 + 29);
        const source = try render.PixelView.init(&bytes, .{
            .extent = .{ .width = 16, .height = 9 },
            .stride_bytes = stride,
            .max_bytes = bytes.len,
            .format = format,
        });
        inline for ([_]render.Filter{ .nearest, .linear }) |filter| {
            for ([_]u8{ 0, 1, 17, 127, 128, 254, 255 }) |opacity| {
                var expected: [11 * 83]u8 = undefined;
                for (&expected, 0..) |*byte, index| byte.* = @truncate(index * 37 + 123);
                var actual = expected;
                const options: render.Target.Options = .{ .width_px = 20, .height_px = 11, .stride_bytes = 83, .max_bytes = actual.len };
                const a = try render.Target.init(&actual, options);
                const e = try render.Target.init(&expected, options);
                @import("sampled_reference.zig").paint(e, viewport, source, crop, destination, visible, opacity, tint, format, filter);
                paint(a, viewport, source, crop, destination, visible, opacity, tint, format, filter);
                try std.testing.expectEqualSlices(u8, &expected, &actual);
            }
        }
    }
}

test "direct source-over equals exact integer oracle across all alpha and opacity bytes" {
    for (0..256) |a| {
        for (0..256) |o| {
            const rgba: [4]u8 = .{ @truncate(a * 19 + o), @truncate(o * 17 + a), @truncate(a + o * 31), @intCast(a) };
            const background: u32 = 0x7f315baf;
            var pixel = std.mem.toBytes(background);
            if (o == 255) {
                blendDirect(&pixel, rgba, @intCast(o), true);
            } else {
                blendDirect(&pixel, rgba, @intCast(o), false);
            }
            const contribution = @as(u64, a) * o;
            const expected: u32 = if (contribution == 0) background else blk: {
                var word: u32 = 0;
                for (0..3) |channel| {
                    const shift: u5 = @intCast((2 - channel) * 8);
                    const prior = (background >> shift) & 255;
                    const value = (@as(u64, rgba[channel]) * contribution + prior * (65025 - contribution) + 32512) / 65025;
                    word |= @as(u32, @intCast(value)) << shift;
                }
                break :blk word;
            };
            try std.testing.expectEqual(expected, std.mem.readInt(u32, &pixel, endian));
        }
    }
}

test "scaled paths preserve the frozen scalar sampling contract across tile boundaries" {
    const tint: render.Rgb = .{ .red = 31, .green = 219, .blue = 143 };
    // The visible width crosses two tile boundaries and includes a short tail.
    const width = 267;
    const height = 29;
    const pitch = width * 4 + 3;
    var expected: [height * pitch + 5]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const target_options: render.Target.Options = .{ .width_px = width, .height_px = height, .stride_bytes = pitch, .max_bytes = pitch * height };
    const cases = [_]struct {
        viewport: render.Viewport,
        crop: render.Rect,
        destination: render.FractionalRect,
        visible: render.Rect,
    }{
        .{
            .viewport = .{ .logical = .{ .width = 177, .height = 19 }, .physical = .{ .x = 1, .y = 1, .width = 265, .height = 27 } },
            .crop = .{ .x = 2, .y = 1, .width = 13, .height = 7 },
            .destination = .{ .x = -0.75, .y = -1.25, .width = 177.75, .height = 20.25 },
            .visible = .{ .x = 3, .y = 2, .width = 261, .height = 25 },
        },
        .{
            .viewport = .{ .logical = .{ .width = 260, .height = 27 }, .physical = .{ .x = 2, .y = 1, .width = 260, .height = 27 } },
            .crop = .{ .x = 0, .y = 0, .width = 15, .height = 9 },
            .destination = .{ .x = 0, .y = 1.25, .width = 260, .height = 3.5 },
            .visible = .{ .x = 2, .y = 2, .width = 260, .height = 4 },
        },
        .{
            .viewport = .{ .logical = .{ .width = 260, .height = 27 }, .physical = .{ .x = 2, .y = 1, .width = 260, .height = 27 } },
            .crop = .{ .x = 8, .y = 5, .width = 1, .height = 1 },
            .destination = .{ .x = 0, .y = 0, .width = 260, .height = 27 },
            .visible = .{ .x = 2, .y = 1, .width = 260, .height = 27 },
        },
    };
    inline for ([_]render.PixelFormat{ .alpha8, .rgba8 }) |format| {
        const stride = 17 * (if (format == .alpha8) @as(usize, 1) else 4) + 3;
        var bytes: [10 * stride]u8 = undefined;
        for (&bytes, 0..) |*byte, index| byte.* = if (index % 11 == 0) 0 else @truncate(index * 53 + 17);
        const source = try render.PixelView.init(&bytes, .{
            .extent = .{ .width = 17, .height = 10 },
            .stride_bytes = stride,
            .max_bytes = bytes.len,
            .format = format,
        });
        for (cases) |case| {
            for ([_]u8{ 0, 1, 17, 127, 128, 254, 255 }) |opacity| {
                inline for ([_]render.Filter{ .nearest, .linear }) |filter| {
                    for (&expected, 0..) |*byte, index| byte.* = @truncate(index * 29 + 71);
                    actual = expected;
                    @import("sampled_reference.zig").paint(try render.Target.init(&expected, target_options), case.viewport, source, case.crop, case.destination, case.visible, opacity, tint, format, filter);
                    paint(try render.Target.init(&actual, target_options), case.viewport, source, case.crop, case.destination, case.visible, opacity, tint, format, filter);
                    try std.testing.expectEqualSlices(u8, &expected, &actual);
                }
            }
        }
    }
}

test "scaled uniform tint correction matches integer source-over for all alpha and opacity bytes" {
    const D: u64 = 65025 * @as(u64, weight_one) * weight_one;
    for (0..256) |alpha| {
        for (0..256) |opacity| {
            const top: u32 = @as(u32, @intCast(alpha)) * weight_one;
            const bottom: u32 = @as(u32, @intCast(255 - alpha)) * weight_one;
            const fraction: u32 = @intCast((alpha * 257 + opacity * 13) % weight_one);
            const ink: render.Rgb = .{
                .red = @truncate(alpha * 19 + opacity),
                .green = @truncate(opacity * 17 + alpha),
                .blue = @truncate(alpha + opacity * 31),
            };
            const background: u32 = 0x7f315baf;
            var pixel = std.mem.toBytes(background);
            if (opacity == 255) {
                blendLinear(.alpha8, &pixel, top, bottom, fraction, @intCast(opacity), ink, true);
            } else {
                blendLinear(.alpha8, &pixel, top, bottom, fraction, @intCast(opacity), ink, false);
            }
            const coverage = (@as(u64, top) * (weight_one - fraction) + @as(u64, bottom) * fraction) * opacity;
            const expected: u32 = if (coverage == 0) background else blk: {
                const colors = [3]u8{ ink.red, ink.green, ink.blue };
                var word: u32 = 0;
                for (colors, 0..) |color, channel| {
                    const shift: u5 = @intCast((2 - channel) * 8);
                    const prior = (background >> shift) & 255;
                    const value = (@as(u64, color) * coverage + prior * (D - coverage) + D / 2) / D;
                    word |= @as(u32, @intCast(value)) << shift;
                }
                break :blk word;
            };
            try std.testing.expectEqual(expected, std.mem.readInt(u32, &pixel, endian));
        }
    }
}
