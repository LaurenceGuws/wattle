//! Shared admitted Q16 inverse mapping for CPU and GPU sampling.
const std = @import("std");
const render = @import("root.zig");

const weight_one: u32 = 65536;

/// Inverse pixel-centre mapping on one admitted axis.
pub const Axis = struct {
    logical_extent: f64,
    physical_extent: f64,
    destination_origin: f64,
    destination_span: f64,
    source_extent: u32,

    // One binary64 expression for both scalar and packed generation.
    // Do not reassociate the divisions or replace them with reciprocals:
    // the CPU's half-Q16 rounding boundaries are part of the contract.
    fn rounded(self: Axis, comptime lanes: comptime_int, pixels: @Vector(lanes, u32)) @Vector(lanes, f64) {
        std.debug.assert(self.destination_span > 0);
        std.debug.assert(self.source_extent > 0);
        const F = @Vector(lanes, f64);
        const centres = (@as(F, @floatFromInt(pixels)) + @as(F, @splat(0.5))) *
            @as(F, @splat(self.logical_extent)) / @as(F, @splat(self.physical_extent));
        const unit = @min(@as(F, @splat(1.0)), @max(@as(F, @splat(0.0)), (centres - @as(F, @splat(self.destination_origin))) / @as(F, @splat(self.destination_span))));
        const limit = @as(f64, @floatFromInt(@as(u64, self.source_extent) * weight_one));
        const result = @floor(unit * @as(F, @splat(limit)) + @as(F, @splat(0.5)));
        std.debug.assert(@reduce(.And, result <= @as(F, @splat(limit))));
        return result;
    }

    /// Both filters consume the same Q16 texel-edge coordinate. Rounding
    /// before choosing a texel prevents ordinary inverse-mapping roundoff
    /// from selecting the wrong side of an exact integer texel boundary.
    pub fn coordinate(self: Axis, pixel: u32) u64 {
        return @intFromFloat(self.rounded(1, .{pixel})[0]);
    }

    /// Write a bounded GPU axis table, preserving scalar binary64 results.
    /// Source sides <=65535 fit their complete Q16 edge in u32.
    pub fn writeCoordinates(self: Axis, start: u32, output: []u32) void {
        std.debug.assert(self.source_extent <= 65535);
        std.debug.assert(@as(u64, start) + output.len <= @as(u64, std.math.maxInt(u32)) + 1);
        const lanes = 4;
        var index: usize = 0;
        while (output.len - index >= lanes) : (index += lanes) {
            const first: u32 = start + @as(u32, @intCast(index));
            const pixels = @as(@Vector(lanes, u32), @splat(first)) + @as(@Vector(lanes, u32), .{ 0, 1, 2, 3 });
            const values: @Vector(lanes, u32) = @intFromFloat(self.rounded(lanes, pixels));
            output[index..][0..lanes].* = values;
        }
        for (output[index..], index..) |*entry, i| entry.* = @intCast(self.coordinate(start + @as(u32, @intCast(i))));
    }

    /// Select the crop-relative nearest texel.
    pub fn nearest(self: Axis, pixel: u32) u32 {
        return @min(self.source_extent - 1, @as(u32, @intCast(self.coordinate(pixel) / weight_one)));
    }

    /// Adjacent crop-relative texels and exact Q16 second weight.
    pub const Pair = struct {
        first: u32,
        second: u32,
        fraction: u32,
    };

    /// Clamp at texel centres and retain the exact fractional weight.
    pub fn linear(self: Axis, pixel: u32) Pair {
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

/// Shared mapping for both axes of a validated visible draw.
pub const Mapping = struct {
    horizontal: Axis,
    vertical: Axis,

    /// Construct from the original translated destination, not its clip.
    pub fn init(viewport: render.Viewport, destination: render.FractionalRect, crop: render.Rect) Mapping {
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
