//! CPU sampled drawing kernel. Call only with admitted disjoint views,
//! a validated crop, and the clipped physical coverage of the destination.
const std = @import("std");
const render = @import("root.zig");
const rounded_coverage = @import("rounded.zig");

const weight_one: u32 = 65536;
const endian = @import("builtin").cpu.arch.endian();

const Axis = render.sampling_mapping.Axis;
const Mapping = render.sampling_mapping.Mapping;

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

fn tintChannels(tint: render.Rgb) LinearChannels {
    return .{ tint.red, tint.green, tint.blue, 0 };
}

fn loadPixel(row: []const u8, x: usize, tint: LinearChannels, comptime format: render.PixelFormat) LinearChannels {
    return switch (format) {
        .alpha8 => .{ tint[0], tint[1], tint[2], row[x] },
        .rgba8 => @intCast(@as(@Vector(4, u8), row[x * 4 ..][0..4].*)),
        .xrgb8888, .argb8888_premultiplied => blk: {
            const word = std.mem.readInt(u32, row[x * 4 ..][0..4], endian);
            break :blk .{ (word >> 16) & 255, (word >> 8) & 255, word & 255, if (format == .xrgb8888) 255 else word >> 24 };
        },
    };
}

fn loadChannels(row: []const u8, x: u32, comptime format: render.PixelFormat) LinearChannels {
    comptime std.debug.assert(format != .alpha8);
    const rgba = loadPixel(row, x, @splat(0), format);
    if (format == .xrgb8888) return .{ rgba[0], rgba[1], rgba[2], 0 };
    const alpha: u32 = rgba[3];
    if (format == .argb8888_premultiplied)
        return .{ @min(rgba[0], alpha) * 255, @min(rgba[1], alpha) * 255, @min(rgba[2], alpha) * 255, alpha };
    return .{ rgba[0] * alpha, rgba[1] * alpha, rgba[2] * alpha, alpha };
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

fn blendLinear(comptime format: render.PixelFormat, pixel: *[4]u8, top: Horizontal(format), bottom: Horizontal(format), fraction: u32, opacity: u8, tint: LinearChannels, comptime full_opacity: bool) void {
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
        const ink: SignedChannels = @intCast(tint);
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

fn paintLinear(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, visible: render.Rect, opacity: u8, tint: LinearChannels, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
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

/// Shared alpha-aware filtering into straight RGBA, for texture
/// preparation rather than compositing onto a framebuffer. Reuse the
/// exact horizontal premultiplied sums and Axis mapping.
pub fn resizeRgba(source: render.PixelView, output: []u8, extent: render.Extent, stride_bytes: usize) void {
    const crop: render.Rect = .{ .x = 0, .y = 0, .width = source.extent.width, .height = source.extent.height };
    const viewport: render.Viewport = .{
        .logical = extent,
        .physical = .{ .x = 0, .y = 0, .width = extent.width, .height = extent.height },
    };
    const mapping = Mapping.init(viewport, .{ .x = 0, .y = 0, .width = @floatFromInt(extent.width), .height = @floatFromInt(extent.height) }, crop);
    var positions: [linear_tile_width]Axis.Pair = undefined;
    var rows: [2][linear_tile_width]LinearChannels = undefined;
    var column: u32 = 0;
    const full_weight: u64 = @as(u64, weight_one) * weight_one;
    while (column < extent.width) {
        const width = @min(linear_tile_width, extent.width - column);
        for (positions[0..width], 0..) |*position, i| position.* = mapping.horizontal.linear(column + @as(u32, @intCast(i)));
        var resident: [2]?u32 = .{ null, null };
        for (0..extent.height) |y| {
            const position = mapping.vertical.linear(@intCast(y));
            const first_slot: usize = if (resident[1] == position.first) 1 else 0;
            if (resident[first_slot] != position.first) {
                horizontalRow(.rgba8, rows[first_slot][0..width], source, crop, position.first, positions[0..width]);
                resident[first_slot] = position.first;
            }
            const second_slot = if (position.fraction == 0 or position.second == position.first) first_slot else 1 - first_slot;
            if (second_slot != first_slot and resident[second_slot] != position.second) {
                horizontalRow(.rgba8, rows[second_slot][0..width], source, crop, position.second, positions[0..width]);
                resident[second_slot] = position.second;
            }
            const row = output[y * stride_bytes + @as(usize, column) * 4 ..][0 .. @as(usize, width) * 4];
            for (0..width) |x| {
                const filtered = @as(WeightedChannels, rows[first_slot][x]) * @as(WeightedChannels, @splat(weight_one - position.fraction)) +
                    @as(WeightedChannels, rows[second_slot][x]) * @as(WeightedChannels, @splat(position.fraction));
                const coverage = filtered[3];
                const alpha: u8 = @intCast((coverage + full_weight / 2) / full_weight);
                const pixel = row[x * 4 ..][0..4];
                if (alpha == 0) {
                    pixel.* = @splat(0);
                } else {
                    pixel.* = .{
                        @intCast((filtered[0] + coverage / 2) / coverage),
                        @intCast((filtered[1] + coverage / 2) / coverage),
                        @intCast((filtered[2] + coverage / 2) / coverage),
                        alpha,
                    };
                }
            }
        }
        column += width;
    }
}

// Exact one-to-one sampling needs no coordinate reconstruction or four-tap
// filtering. Restrict this specialization to identity-scale viewports and
// integral destination origins. Up to 2^26 the inverse centre multiplication
// is exact in binary64; the subsequent ratio has < 0.5 Q16 unit error even
// at the maximum admitted source extent. Both filters therefore select the
// same texel with unit weight.
fn integerOrigin(viewport: render.Viewport, destination: render.FractionalRect) ?[2]i32 {
    if (viewport.logical.width != viewport.physical.width or
        viewport.logical.height != viewport.physical.height) return null;
    if (viewport.logical.width > (1 << 26) or viewport.logical.height > (1 << 26)) return null;
    if (@trunc(destination.x) != destination.x or @trunc(destination.y) != destination.y) return null;
    return .{ @intFromFloat(destination.x), @intFromFloat(destination.y) };
}

fn alignedOrigin(viewport: render.Viewport, destination: render.FractionalRect, crop: render.Rect) ?[2]i32 {
    const origin = integerOrigin(viewport, destination) orelse return null;
    if (destination.width != @as(f64, @floatFromInt(crop.width)) or
        destination.height != @as(f64, @floatFromInt(crop.height))) return null;
    return origin;
}

fn blendDirect(pixel: *[4]u8, rgba: LinearChannels, opacity: u8, comptime full_opacity: bool, comptime premultiplied: bool) void {
    const denominator: u32 = if (full_opacity) 255 else 255 * 255;
    const contribution: u32 = if (full_opacity) rgba[3] else rgba[3] * opacity;
    if (contribution == 0) return;
    std.debug.assert(contribution <= denominator);
    const background = std.mem.readInt(u32, pixel, endian);
    const Channels = @Vector(4, u32);
    const foreground: Channels = .{ rgba[0], rgba[1], rgba[2], 0 };
    const prior: Channels = .{ (background >> 16) & 255, (background >> 8) & 255, background & 255, 0 };
    // Maximum numerator is 255*65025 + 32512; each channel fits u32.
    const ink = if (premultiplied)
        @min(foreground, @as(Channels, @splat(rgba[3]))) * @as(Channels, @splat(if (full_opacity) 255 else 255 * @as(u32, opacity)))
    else
        foreground * @as(Channels, @splat(contribution));
    const blended = (ink +
        prior * @as(Channels, @splat(denominator - contribution)) +
        @as(Channels, @splat(denominator / 2))) / @as(Channels, @splat(denominator));
    std.debug.assert(blended[0] <= 255);
    std.debug.assert(blended[1] <= 255);
    std.debug.assert(blended[2] <= 255);
    std.mem.writeInt(u32, pixel, blended[0] << 16 | blended[1] << 8 | blended[2], endian);
}

fn paintPixel(pixel: *[4]u8, rgba: LinearChannels, opacity: u8, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
    if (format == .xrgb8888 and full_opacity) {
        const word = rgba[0] << 16 | rgba[1] << 8 | rgba[2];
        std.mem.writeInt(u32, pixel, word, endian);
    } else {
        blendDirect(pixel, rgba, opacity, full_opacity, format == .argb8888_premultiplied);
    }
}

fn paintAligned(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, origin: [2]i32, visible: render.Rect, opacity: u8, tint: LinearChannels, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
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

fn paintNearest(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, visible: render.Rect, opacity: u8, tint: LinearChannels, comptime format: render.PixelFormat, comptime full_opacity: bool) void {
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

// At integral reduction ratios the pixel centre is either exactly a texel
// centre (odd factor), or halfway between two centres (even factor).
// The Q16 coordinate is exact for the same conservative binary64 bound
// used by aligned sampling. No new filtering or rounding policy.
const Reduction = struct {
    origin: [2]i32,
    factor_x: u32,
    factor_y: u32,
};

fn integerReduction(viewport: render.Viewport, destination: render.FractionalRect, crop: render.Rect) ?Reduction {
    const origin = integerOrigin(viewport, destination) orelse return null;
    if (destination.width < 1 or destination.height < 1 or
        @trunc(destination.width) != destination.width or @trunc(destination.height) != destination.height) return null;
    const width: u32 = @intFromFloat(destination.width);
    const height: u32 = @intFromFloat(destination.height);
    if (crop.width % width != 0 or crop.height % height != 0) return null;
    return .{
        .origin = origin,
        .factor_x = crop.width / width,
        .factor_y = crop.height / height,
    };
}

fn averageOpaque(a: u32, b: u32, c: u32, d: u32) u32 {
    // Separate R/B and G lanes so the four eight-bit values never carry
    // into neighbouring channels. Duplicate a tap on odd reduction axes.
    const red_blue: u32 = 0x00ff00ff;
    const green: u32 = 0x0000ff00;
    const rb_sum = (a & red_blue) + (b & red_blue) + (c & red_blue) + (d & red_blue);
    const g_sum = (a & green) + (b & green) + (c & green) + (d & green);
    return ((rb_sum + 0x00020002) >> 2 & red_blue) | ((g_sum + 0x00000200) >> 2 & green);
}

fn paintReduction(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, reduction: Reduction, visible: render.Rect) void {
    const first_x: usize = (reduction.factor_x - 1) / 2;
    const first_y: usize = (reduction.factor_y - 1) / 2;
    const second_x: usize = reduction.factor_x / 2;
    const second_y: usize = reduction.factor_y / 2;
    const relative_x: usize = @intCast(@as(i64, visible.x) - viewport.physical.x - reduction.origin[0]);
    const relative_y: usize = @intCast(@as(i64, visible.y) - viewport.physical.y - reduction.origin[1]);
    const source_left = @as(usize, @intCast(crop.x)) * 4;
    const source_top: usize = @intCast(crop.y);
    const target_left = @as(usize, @intCast(visible.x)) * 4;
    const target_top: usize = @intCast(visible.y);
    std.debug.assert((relative_x + visible.width) * reduction.factor_x <= crop.width);
    std.debug.assert((relative_y + visible.height) * reduction.factor_y <= crop.height);

    for (0..visible.height) |row| {
        const source_y = source_top + (relative_y + row) * reduction.factor_y;
        const top_offset = (source_y + first_y) * source.stride_bytes + source_left;
        const bottom_offset = (source_y + second_y) * source.stride_bytes + source_left;
        const top_row = source.pixels[top_offset..][0 .. @as(usize, crop.width) * 4];
        const bottom_row = source.pixels[bottom_offset..][0 .. @as(usize, crop.width) * 4];
        const target_offset = (target_top + row) * target.stride_bytes + target_left;
        const target_row = target.pixels[target_offset..][0 .. @as(usize, visible.width) * 4];
        for (0..visible.width) |column| {
            const source_x = (relative_x + column) * reduction.factor_x;
            const left = (source_x + first_x) * 4;
            const right = (source_x + second_x) * 4;
            const a = std.mem.readInt(u32, top_row[left..][0..4], endian);
            const b = std.mem.readInt(u32, top_row[right..][0..4], endian);
            const c = std.mem.readInt(u32, bottom_row[left..][0..4], endian);
            const d = std.mem.readInt(u32, bottom_row[right..][0..4], endian);
            std.mem.writeInt(u32, target_row[column * 4 ..][0..4], averageOpaque(a, b, c, d), endian);
        }
    }
}

// At the measured 3:2 reduction, the same Q16 pixel centres select
// fractions 1/4 and 3/4 alternately. Use the existing packed RGB lane
// technique with weights 9,3,3,1; no intermediate rounding. Restrict
// admission to exact integer origin/identity viewport and both axes.
fn threeHalvesOrigin(viewport: render.Viewport, destination: render.FractionalRect, crop: render.Rect) ?[2]i32 {
    const origin = integerOrigin(viewport, destination) orelse return null;
    if (@trunc(destination.width) != destination.width or @trunc(destination.height) != destination.height) return null;
    if (destination.width * 3 != @as(f64, @floatFromInt(crop.width)) * 2 or
        destination.height * 3 != @as(f64, @floatFromInt(crop.height)) * 2) return null;
    return origin;
}

fn quarterOpaque(a: u32, b: u32, c: u32, d: u32) u32 {
    const rb: u32 = 0x00ff00ff;
    const g: u32 = 0x0000ff00;
    // Every separated lane is <= 16*255+8 < 65536.
    const rb_sum = 9 * (a & rb) + 3 * ((b & rb) + (c & rb)) + (d & rb);
    const g_sum = 9 * (a & g) + 3 * ((b & g) + (c & g)) + (d & g);
    return ((rb_sum + 0x00080008) >> 4 & rb) | ((g_sum + 0x00000800) >> 4 & g);
}

fn paintThreeHalves(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, origin: [2]i32, visible: render.Rect) void {
    const relative_x: usize = @intCast(@as(i64, visible.x) - viewport.physical.x - origin[0]);
    const relative_y: usize = @intCast(@as(i64, visible.y) - viewport.physical.y - origin[1]);
    const source_left = @as(usize, @intCast(crop.x)) * 4;
    const source_top: usize = @intCast(crop.y);
    const target_left = @as(usize, @intCast(visible.x)) * 4;
    const target_top: usize = @intCast(visible.y);
    std.debug.assert(@as(u64, relative_x + visible.width) * 3 <= @as(u64, crop.width) * 2);
    std.debug.assert(@as(u64, relative_y + visible.height) * 3 <= @as(u64, crop.height) * 2);
    for (0..visible.height) |row| {
        const y = relative_y + row;
        const first_y = y + y / 2;
        const major_y = first_y + y % 2;
        const minor_y = first_y + (1 - y % 2);
        const top_offset = (source_top + major_y) * source.stride_bytes + source_left;
        const bottom_offset = (source_top + minor_y) * source.stride_bytes + source_left;
        const top_row = source.pixels[top_offset..][0 .. @as(usize, crop.width) * 4];
        const bottom_row = source.pixels[bottom_offset..][0 .. @as(usize, crop.width) * 4];
        const target_offset = (target_top + row) * target.stride_bytes + target_left;
        const target_row = target.pixels[target_offset..][0 .. @as(usize, visible.width) * 4];
        for (0..visible.width) |column| {
            const x = relative_x + column;
            const first_x = x + x / 2;
            const major = (first_x + x % 2) * 4;
            const minor = (first_x + (1 - x % 2)) * 4;
            const a = std.mem.readInt(u32, top_row[major..][0..4], endian);
            const b = std.mem.readInt(u32, top_row[minor..][0..4], endian);
            const c = std.mem.readInt(u32, bottom_row[major..][0..4], endian);
            const d = std.mem.readInt(u32, bottom_row[minor..][0..4], endian);
            std.mem.writeInt(u32, target_row[column * 4 ..][0..4], quarterOpaque(a, b, c, d), endian);
        }
    }
}

/// Paint only validated visible pixels while mapping against the full original
/// destination. Format and filter dispatch occur outside the pixel loops.
pub fn paint(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, visible: render.Rect, opacity: u8, tint: render.Rgb, comptime format: render.PixelFormat, comptime filter: render.Filter) void {
    // Pass uniform colour by value, rather than through an aggregate
    // reference that may alias destination memory in the hot loop.
    const ink = tintChannels(tint);
    if (alignedOrigin(viewport, destination, crop)) |origin| {
        if (opacity == 255) {
            paintAligned(target, viewport, source, crop, origin, visible, opacity, ink, format, true);
        } else {
            paintAligned(target, viewport, source, crop, origin, visible, opacity, ink, format, false);
        }
        return;
    }
    if (format == .xrgb8888 and filter == .linear and opacity == 255) {
        if (integerReduction(viewport, destination, crop)) |reduction| {
            paintReduction(target, viewport, source, crop, reduction, visible);
            return;
        }
        if (threeHalvesOrigin(viewport, destination, crop)) |origin| {
            paintThreeHalves(target, viewport, source, crop, origin, visible);
            return;
        }
    }
    if (filter == .linear) {
        if (opacity == 255) {
            paintLinear(target, viewport, source, crop, destination, visible, opacity, ink, format, true);
        } else {
            paintLinear(target, viewport, source, crop, destination, visible, opacity, ink, format, false);
        }
    } else if (opacity == 255) {
        paintNearest(target, viewport, source, crop, destination, visible, opacity, ink, format, true);
    } else {
        paintNearest(target, viewport, source, crop, destination, visible, opacity, ink, format, false);
    }
}

/// Keep the ordinary sampling kernels and original inverse mapping for every
/// span. Only partial corner pixels need a separate opacity calculation.
pub fn paintRounded(target: render.Target, viewport: render.Viewport, source: render.PixelView, crop: render.Rect, destination: render.FractionalRect, projection: rounded_coverage.Projection, opacity: u8, tint: render.Rgb, comptime format: render.PixelFormat, comptime filter: render.Filter) void {
    const shape = projection.shape;
    const visible = projection.visible;
    const end_x = visible.x + @as(i32, @intCast(visible.width));
    const end_y = visible.y + @as(i32, @intCast(visible.height));
    const middle = shape.bounds.y + @as(i32, @intCast(shape.ry));
    const middle_end = shape.bounds.y + @as(i32, @intCast(shape.bounds.height - shape.ry));
    var y = visible.y;
    while (y < end_y) {
        if (y >= middle and y < middle_end) {
            const after = @min(end_y, middle_end);
            paint(target, viewport, source, crop, destination, .{ .x = visible.x, .y = y, .width = visible.width, .height = @intCast(after - y) }, opacity, tint, format, filter);
            y = after;
            continue;
        }
        const row = rounded_coverage.rowBounds(shape, y);
        var x = visible.x;
        while (x < end_x) {
            const run = row.run(x, end_x);
            std.debug.assert(run.after > x);
            if (run.count == rounded_coverage.samples) {
                paint(target, viewport, source, crop, destination, .{ .x = x, .y = y, .width = @intCast(run.after - x), .height = 1 }, opacity, tint, format, filter);
            } else if (run.count == null) {
                while (x < run.after) : (x += 1) {
                    const amount: u8 = @intCast((@as(u32, opacity) * rounded_coverage.coverage(shape, x, y) + rounded_coverage.samples / 2) / rounded_coverage.samples);
                    if (amount != 0) paint(target, viewport, source, crop, destination, .{ .x = x, .y = y, .width = 1, .height = 1 }, amount, tint, format, filter);
                }
            }
            x = run.after;
        }
        y += 1;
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
    inline for ([_]render.PixelFormat{ .alpha8, .rgba8, .argb8888_premultiplied }) |format| {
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
                @import("sampling_reference.zig").paint(e, viewport, source, crop, destination, visible, opacity, tint, format, filter);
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
                blendDirect(&pixel, @intCast(@as(@Vector(4, u8), rgba)), @intCast(o), true, false);
            } else {
                blendDirect(&pixel, @intCast(@as(@Vector(4, u8), rgba)), @intCast(o), false, false);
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
    inline for ([_]render.PixelFormat{ .alpha8, .rgba8, .argb8888_premultiplied }) |format| {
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
                    @import("sampling_reference.zig").paint(try render.Target.init(&expected, target_options), case.viewport, source, case.crop, case.destination, case.visible, opacity, tint, format, filter);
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
                blendLinear(.alpha8, &pixel, top, bottom, fraction, @intCast(opacity), tintChannels(ink), true);
            } else {
                blendLinear(.alpha8, &pixel, top, bottom, fraction, @intCast(opacity), tintChannels(ink), false);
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

test "integer opaque reduction matches general Q16 filtering for odd and even axes" {
    const tint: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const viewport: render.Viewport = .{
        .logical = .{ .width = 9, .height = 7 },
        .physical = .{ .x = 1, .y = 1, .width = 9, .height = 7 },
    };
    const destination: render.FractionalRect = .{ .x = -1, .y = -1, .width = 7, .height = 5 };
    const visible: render.Rect = .{ .x = 2, .y = 1, .width = 5, .height = 4 };
    var bytes: [43 * 149]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @truncate(index * 53 + 17);
    const source = try render.PixelView.init(&bytes, .{
        .extent = .{ .width = 37, .height = 43 },
        .stride_bytes = 149,
        .max_bytes = bytes.len,
        .format = .xrgb8888,
    });
    const options: render.Target.Options = .{ .width_px = 11, .height_px = 9, .stride_bytes = 47, .max_bytes = 423 };
    for (1..6) |factor_x| {
        for (1..6) |factor_y| {
            const crop: render.Rect = .{
                .x = 1,
                .y = 2,
                .width = @intCast(7 * factor_x),
                .height = @intCast(5 * factor_y),
            };
            var expected: [430]u8 = @splat(0x5a);
            var actual = expected;
            paintLinear(try render.Target.init(&expected, options), viewport, source, crop, destination, visible, 255, tintChannels(tint), .xrgb8888, true);
            const reduction = integerReduction(viewport, destination, crop).?;
            paintReduction(try render.Target.init(&actual, options), viewport, source, crop, reduction, visible);
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
    var fractional = destination;
    fractional.x += 0.25;
    try std.testing.expect(integerReduction(viewport, fractional, .{ .x = 1, .y = 2, .width = 14, .height = 10 }) == null);
    try std.testing.expect(integerReduction(viewport, destination, .{ .x = 1, .y = 2, .width = 15, .height = 10 }) == null);
}

test "exact three halves reduction preserves clipped quarter taps and padding" {
    const tint: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const viewport: render.Viewport = .{
        .logical = .{ .width = 12, .height = 10 },
        .physical = .{ .x = 1, .y = 1, .width = 12, .height = 10 },
    };
    const crop: render.Rect = .{ .x = 1, .y = 2, .width = 15, .height = 12 };
    var bytes: [17 * 73]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x33524154494f);
    prng.random().bytes(&bytes);
    const source = try render.PixelView.init(&bytes, .{
        .extent = .{ .width = 18, .height = 17 },
        .stride_bytes = 73,
        .max_bytes = bytes.len,
        .format = .xrgb8888,
    });
    const options: render.Target.Options = .{ .width_px = 14, .height_px = 12, .stride_bytes = 59, .max_bytes = 708 };
    // Every starting parity and odd/even clipped tail, negative logical
    // origin and nonzero viewport/crop origins. Preserve padding and X.
    for (0..2) |y| {
        for (0..2) |x| {
            for (1..9) |height| {
                for (1..11) |width| {
                    if (x + width > 10 or y + height > 8) continue;
                    const destination: render.FractionalRect = .{ .x = 0, .y = 0, .width = 10, .height = 8 };
                    const visible: render.Rect = .{ .x = @intCast(x + 1), .y = @intCast(y + 1), .width = @intCast(width), .height = @intCast(height) };
                    var expected: [713]u8 = @splat(0xa5);
                    var actual = expected;
                    paintLinear(try render.Target.init(&expected, options), viewport, source, crop, destination, visible, 255, tintChannels(tint), .xrgb8888, true);
                    paintThreeHalves(try render.Target.init(&actual, options), viewport, source, crop, threeHalvesOrigin(viewport, destination, crop).?, visible);
                    try std.testing.expectEqualSlices(u8, &expected, &actual);
                }
            }
        }
    }
    const destination: render.FractionalRect = .{ .x = -1, .y = -1, .width = 10, .height = 8 };
    const visible: render.Rect = .{ .x = 1, .y = 1, .width = 9, .height = 7 };
    var expected: [713]u8 = @splat(0xa5);
    var actual = expected;
    paintLinear(try render.Target.init(&expected, options), viewport, source, crop, destination, visible, 255, tintChannels(tint), .xrgb8888, true);
    paintThreeHalves(try render.Target.init(&actual, options), viewport, source, crop, threeHalvesOrigin(viewport, destination, crop).?, visible);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    var fractional = destination;
    fractional.x += 0.25;
    try std.testing.expect(threeHalvesOrigin(viewport, fractional, crop) == null);
    fractional = destination;
    fractional.width += 1;
    try std.testing.expect(threeHalvesOrigin(viewport, fractional, crop) == null);
}

test "packed quarter weights match independent per-channel arithmetic" {
    var prng = std.Random.DefaultPrng.init(0x51554152544552);
    const random = prng.random();
    for (0..65536) |_| {
        const a = random.int(u32);
        const b = random.int(u32);
        const c = random.int(u32);
        const d = random.int(u32);
        var expected: u32 = 0;
        for ([_]u5{ 0, 8, 16 }) |shift| {
            const sum = 9 * ((a >> shift) & 255) + 3 * ((b >> shift) & 255) + 3 * ((c >> shift) & 255) + ((d >> shift) & 255);
            expected |= ((sum + 8) / 16) << shift;
        }
        try std.testing.expectEqual(expected, quarterOpaque(a, b, c, d));
    }
    try std.testing.expectEqual(@as(u32, 0xffffff), quarterOpaque(0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff));
}
