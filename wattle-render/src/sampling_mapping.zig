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

    /// Both filters consume the same Q16 texel-edge coordinate. Rounding
    /// before choosing a texel prevents ordinary inverse-mapping roundoff
    /// from selecting the wrong side of an exact integer texel boundary.
    pub fn coordinate(self: Axis, pixel: u32) u64 {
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
