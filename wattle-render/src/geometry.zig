//! Checked logical geometry, clipping and exact physical pixel-centre projection.
const std = @import("std");
const render = @import("root.zig");
const rounded = @import("rounded.zig");
const Error = render.Error;
const Rgb = render.Rgb;

/// Half-open integer geometry in the coordinate space of its renderer.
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

    /// Check the shared signed-edge and nonnegative extent contract.
    pub fn validate(self: Rect) Error!void {
        const maximum = std.math.maxInt(i32);
        if (self.width > maximum or self.height > maximum or
            self.right() > maximum or self.bottom() > maximum) return error.InvalidGeometry;
    }

    /// Translate without clipping and check both signed edges.
    pub fn translated(self: Rect, origin: Rect) Error!Rect {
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

    /// Half-open intersection. Validate rectangles at admission; this
    /// arithmetic is bounded even for empty or unadmitted rectangles.
    pub fn intersect(a: Rect, b: Rect) ?Rect {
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

    /// Whether the other rectangle's half-open edges are contained.
    pub fn containsRect(self: Rect, other: Rect) bool {
        return other.x >= self.x and other.y >= self.y and
            other.right() <= self.right() and other.bottom() <= self.bottom();
    }
};

/// Positive two-dimensional extent, in the coordinate space of its renderer.
pub const Extent = struct {
    width: u32,
    height: u32,

    /// Check a positive, representable physical or logical extent.
    pub fn validate(self: Extent) Error!void {
        const maximum = std.math.maxInt(i32);
        if (self.width == 0 or self.height == 0 or
            self.width > maximum or self.height > maximum) return error.InvalidExtent;
    }

    /// Return origin-relative bounds; validate the extent before admission.
    pub fn bounds(self: Extent) Rect {
        return .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
    }

    /// Admit a nonempty crop contained in this source extent.
    pub fn crop(self: Extent, region: ?Rect) Error!Rect {
        try self.validate();
        const source_bounds = self.bounds();
        const result = region orelse source_bounds;
        try result.validate();
        if (result.width == 0 or result.height == 0 or
            !source_bounds.containsRect(result)) return error.InvalidSourceRegion;
        return result;
    }
};

/// Finite fractional geometry in logical units, with checked signed edges.
/// Solid coverage uses pixel centres, not fractional alpha coverage.
pub const FractionalRect = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,

    /// Represent integer geometry exactly; conversion alone does not admit it.
    pub fn fromRect(rect: Rect) FractionalRect {
        return .{
            .x = @floatFromInt(rect.x),
            .y = @floatFromInt(rect.y),
            .width = @floatFromInt(rect.width),
            .height = @floatFromInt(rect.height),
        };
    }

    fn validate(self: FractionalRect) Error!void {
        const minimum: f64 = std.math.minInt(i32);
        const maximum: f64 = std.math.maxInt(i32);
        if (!std.math.isFinite(self.x) or !std.math.isFinite(self.y) or
            !std.math.isFinite(self.width) or !std.math.isFinite(self.height)) return error.InvalidGeometry;
        if (self.x < minimum or self.x > maximum or self.y < minimum or self.y > maximum or
            self.width < 0 or self.width > maximum or self.height < 0 or self.height > maximum or
            self.x + self.width > maximum or self.y + self.height > maximum) return error.InvalidGeometry;
    }

    /// Translate finite fractional geometry and check the represented edges.
    pub fn translated(self: FractionalRect, origin: Rect) Error!FractionalRect {
        try self.validate();
        const result: FractionalRect = .{
            .x = self.x + @as(f64, @floatFromInt(origin.x)),
            .y = self.y + @as(f64, @floatFromInt(origin.y)),
            .width = self.width,
            .height = self.height,
        };
        try result.validate();
        return result;
    }
};

/// Maps one logical root to a contained physical pixel rectangle.
/// The caller chooses the mapping; it does not clear or present the target.
pub const Viewport = struct {
    logical: Extent,
    physical: Rect,

    /// Aspect-fit the logical extent, flooring the unconstrained dimension.
    /// An odd spare pixel stays on the right or bottom.
    pub fn fit(target: render.Target, logical: Extent) Error!Viewport {
        try target.validate();
        return fitExtent(.{ .width = target.width_px, .height = target.height_px }, logical);
    }

    /// Aspect-fit a physical extent without requiring host pixel storage.
    pub fn fitExtent(extent: Extent, logical: Extent) Error!Viewport {
        try extent.validate();
        try logical.validate();
        const width_limited = @as(u64, extent.width) * logical.height <=
            @as(u64, extent.height) * logical.width;
        const width_px: u32 = if (width_limited)
            extent.width
        else
            @intCast(@as(u64, extent.height) * logical.width / logical.height);
        const height_px: u32 = if (width_limited)
            @intCast(@as(u64, extent.width) * logical.height / logical.width)
        else
            extent.height;
        if (width_px == 0 or height_px == 0) return error.InvalidExtent;

        const viewport: Viewport = .{
            .logical = logical,
            .physical = .{
                .x = @intCast((extent.width - width_px) / 2),
                .y = @intCast((extent.height - height_px) / 2),
                .width = width_px,
                .height = height_px,
            },
        };
        try viewport.validate(extent.bounds());
        return viewport;
    }

    fn validate(self: Viewport, target_bounds: Rect) Error!void {
        try self.logical.validate();
        try self.physical.validate();
        if (self.physical.width == 0 or self.physical.height == 0 or
            !target_bounds.containsRect(self.physical)) return error.InvalidGeometry;
    }

    // A pixel centre lies on the included left edge or excluded right edge.
    // Evaluate ceil(value * physical / logical - 0.5) exactly for the
    // represented binary64 edge. Rounded multiply/divide can erase the
    // distinction between adjacent values on opposite sides of a centre.
    fn edge(value: f64, logical: u32, physical: u32) u32 {
        std.debug.assert(logical > 0);
        std.debug.assert(physical > 0);
        std.debug.assert(value >= 0 and value <= @as(f64, @floatFromInt(logical)));
        // At unit scale every half-pixel boundary is exactly representable.
        // Subtracting 0.5 is exact above the first centre in this range,
        // and smaller nonnegative values always round up to zero.
        if (logical == physical) return @intFromFloat(@ceil(value - 0.5));
        const result: u32 = if (@trunc(value) == value) blk: {
            const position: u64 = @intFromFloat(value);
            const numerator = 2 * position * physical + logical - 1;
            break :blk @intCast(numerator / (2 * @as(u64, logical)));
        } else blk: {
            // Smaller edges cannot reach the first pixel centre at any
            // admitted physical extent (at most maxInt(i32)).
            if (value <= 0x1p-32) break :blk 0;
            const parts = std.math.frexp(value);
            // value = significand * 2^exponent. Recover its exact 53-bit
            // integer significand, not an approximation of the scale.
            const significand: u64 = @intFromFloat(parts.significand * 0x1p53);
            const shift = 53 - parts.exponent;
            std.debug.assert(shift >= 22);
            std.debug.assert(shift <= 84);
            // The denominator needs at most 115 bits and the doubled
            // numerator at most 85. Both and their sum fit u128.
            const denominator = @as(u128, logical) << @as(u7, @intCast(shift));
            const numerator = @as(u128, significand) * physical;
            break :blk @intCast((2 * numerator + denominator - 1) / (2 * denominator));
        };
        std.debug.assert(result <= physical);
        return result;
    }

    // Caller has validated the viewport, rectangle and inherited logical clip.
    // Intersect before projection so every mapped edge lies within the target.
    fn projectClipped(self: Viewport, rect: FractionalRect, clip: Rect) ?Rect {
        const limits = FractionalRect.fromRect(clip);
        const left = @max(rect.x, limits.x);
        const top = @max(rect.y, limits.y);
        const right_edge = @min(rect.x + rect.width, limits.x + limits.width);
        const bottom_edge = @min(rect.y + rect.height, limits.y + limits.height);
        if (left >= right_edge or top >= bottom_edge) return null;

        const x0 = edge(left, self.logical.width, self.physical.width);
        const x1 = edge(right_edge, self.logical.width, self.physical.width);
        const y0 = edge(top, self.logical.height, self.physical.height);
        const y1 = edge(bottom_edge, self.logical.height, self.physical.height);
        std.debug.assert(x0 <= x1);
        std.debug.assert(y0 <= y1);
        if (x0 == x1 or y0 == y1) return null;
        const result: Rect = .{
            .x = self.physical.x + @as(i32, @intCast(x0)),
            .y = self.physical.y + @as(i32, @intCast(y0)),
            .width = x1 - x0,
            .height = y1 - y0,
        };
        std.debug.assert(self.physical.containsRect(result));
        return result;
    }
};

/// Storage-independent logical coordinates and inherited clipping.
/// The same admitted geometry projects CPU and GPU drawing to physical pixels.
pub const Geometry = struct {
    viewport: Viewport,
    bounds: Rect,
    clip: ?Rect,

    /// Admit an identity or explicit viewport within the target extent.
    pub fn root(extent: Extent, viewport: ?Viewport) Error!Geometry {
        try extent.validate();
        const mapping = viewport orelse Viewport{ .logical = extent, .physical = extent.bounds() };
        try mapping.validate(extent.bounds());
        return rootValidated(mapping);
    }

    /// Validate a storage-independent geometry against its target.
    pub fn validate(self: Geometry, extent: Extent) Error!void {
        try extent.validate();
        try validateBounds(self, extent.bounds());
    }

    /// Derive a child without changing its requested origin or escaping the clip.
    pub fn child(self: Geometry, extent: Extent, local: Rect) Error!Geometry {
        try extent.validate();
        try validateBounds(self, extent.bounds());
        return childValidated(self, local);
    }

    /// Check the complete mapping and local destination, including invisible
    /// geometry, then return the exact half-open physical coverage.
    pub fn project(self: Geometry, extent: Extent, local: FractionalRect) Error!?Rect {
        try extent.validate();
        try validateBounds(self, extent.bounds());
        return projectAbsolute(self, try local.translated(self.bounds));
    }

    /// Preserve the complete translated destination and its visible coverage.
    /// Sampling must not reconstruct the destination from the clipped pixels.
    pub fn samplingProjection(self: Geometry, extent: Extent, local: FractionalRect) Error!?SamplingProjection {
        try extent.validate();
        try validateBounds(self, extent.bounds());
        const absolute = try local.translated(self.bounds);
        const clip = self.clip orelse return null;
        const vp = self.viewport;
        // At unit scale an integral destination clips exactly in logical
        // pixels. Keep the uncut physical origin for the texture mapping.
        if (vp.logical.width == vp.physical.width and vp.logical.height == vp.physical.height and
            absolute.x == @trunc(absolute.x) and absolute.y == @trunc(absolute.y) and
            absolute.width == @trunc(absolute.width) and absolute.height == @trunc(absolute.height))
        {
            const rect: Rect = .{
                .x = @intFromFloat(absolute.x),
                .y = @intFromFloat(absolute.y),
                .width = @intFromFloat(absolute.width),
                .height = @intFromFloat(absolute.height),
            };
            const visible = rect.intersect(clip) orelse return null;
            return .{
                .viewport = vp,
                .absolute = absolute,
                .visible = try visible.translated(vp.physical),
                // A clipped draw can be visible even if its far edge
                // would exceed the compact physical representation.
                .integral = rect.translated(vp.physical) catch null,
            };
        }
        const visible = vp.projectClipped(absolute, clip) orelse return null;
        return .{ .viewport = vp, .absolute = absolute, .visible = visible };
    }

    // Same exact pixel-centre edge as Viewport.edge, extended to signed
    // unclipped geometry. A visible shape must retain its original corners.
    fn signedEdge(value: f64, logical: u32, physical: u32) i64 {
        if (value >= 0 and value <= @as(f64, @floatFromInt(logical)))
            return Viewport.edge(value, logical, physical);
        const magnitude = @abs(value);
        if (magnitude <= 0x1p-32) return 0;
        const parts = std.math.frexp(magnitude);
        const significand: u64 = @intFromFloat(parts.significand * 0x1p53);
        const shift: u7 = @intCast(53 - parts.exponent);
        const d = @as(i128, logical) << shift;
        const n = @as(i128, significand) * physical * (if (value < 0) @as(i128, -1) else 1);
        return @intCast(-@divFloor(d - 2 * n, 2 * d));
    }

    /// Retain the original snapped outer rectangle, with its separately
    /// clipped physical coverage. Refuse oversized shapes/radii rather
    /// than silently approximate them. Radius clamps to half the side.
    pub fn roundedProjection(self: Geometry, extent: Extent, local: FractionalRect, style: RoundedPaint) Error!?rounded.Projection {
        try extent.validate();
        try validateBounds(self, extent.bounds());
        const absolute = try local.translated(self.bounds);
        if (!std.math.isFinite(style.radius) or style.radius < 0 or style.radius > std.math.maxInt(i32)) return error.InvalidGeometry;
        if (style.stroke) |w| if (!std.math.isFinite(w) or w <= 0 or w > std.math.maxInt(i32)) return error.InvalidGeometry;
        const visible = projectAbsolute(self, absolute) orelse return null;
        const v = self.viewport;
        const x = @as(i64, v.physical.x) + signedEdge(absolute.x, v.logical.width, v.physical.width);
        const y = @as(i64, v.physical.y) + signedEdge(absolute.y, v.logical.height, v.physical.height);
        const right = @as(i64, v.physical.x) + signedEdge(absolute.x + absolute.width, v.logical.width, v.physical.width);
        const bottom = @as(i64, v.physical.y) + signedEdge(absolute.y + absolute.height, v.logical.height, v.physical.height);
        if (x < std.math.minInt(i32) or y < std.math.minInt(i32) or right > std.math.maxInt(i32) or bottom > std.math.maxInt(i32)) return error.InvalidGeometry;
        if (right - x > rounded.max_side or bottom - y > rounded.max_side) return error.InvalidGeometry;
        const width: u32 = @intCast(right - x);
        const height: u32 = @intCast(bottom - y);
        const sx = @as(f64, @floatFromInt(v.physical.width)) / @as(f64, @floatFromInt(v.logical.width));
        const sy = @as(f64, @floatFromInt(v.physical.height)) / @as(f64, @floatFromInt(v.logical.height));
        const rx: u32 = @intFromFloat(@min(@as(f64, @floatFromInt(width / 2)), @round(style.radius * sx)));
        const ry: u32 = @intFromFloat(@min(@as(f64, @floatFromInt(height / 2)), @round(style.radius * sy)));
        if (rx > rounded.max_radius or ry > rounded.max_radius) return error.InvalidGeometry;
        const ix: u32 = if (style.stroke) |w| @intFromFloat(@min(@as(f64, @floatFromInt(width)), @max(1, @round(w * sx)))) else 0;
        const iy: u32 = if (style.stroke) |w| @intFromFloat(@min(@as(f64, @floatFromInt(height)), @max(1, @round(w * sy)))) else 0;
        return .{ .shape = .{ .bounds = .{ .x = @intCast(x), .y = @intCast(y), .width = width, .height = height }, .rx = rx, .ry = ry, .inset_x = ix, .inset_y = iy, .corner_style = style.corner_style }, .visible = visible };
    }
};

/// The shape of the curve joining two straight edges at a corner.
pub const CornerStyle = enum(u1) {
    /// A quarter-circle in logical space. The default for existing callers.
    circular,
    /// A fourth-power superellipse with curvature tending to zero at the joins.
    continuous,
};

/// A rounded sample clip in original target-relative physical pixels.
pub const RoundedClip = struct {
    bounds: Rect,
    radius: u32,
    corner_style: CornerStyle = .circular,

    /// Validate and clamp the original curve independently of target visibility.
    pub fn shape(self: RoundedClip) Error!rounded.Shape {
        try self.bounds.validate();
        if (self.bounds.width > rounded.max_side or self.bounds.height > rounded.max_side or
            self.radius > std.math.maxInt(i32)) return error.InvalidGeometry;
        const radius = @min(self.radius, self.bounds.width / 2, self.bounds.height / 2);
        if (radius > rounded.max_radius) return error.InvalidGeometry;
        return .{
            .bounds = self.bounds,
            .rx = radius,
            .ry = radius,
            .inset_x = 0,
            .inset_y = 0,
            .corner_style = self.corner_style,
        };
    }

    /// Intersect the target without changing the original shape.
    pub fn project(self: RoundedClip, extent: Extent) Error!?rounded.Projection {
        const original = try self.shape();
        try extent.validate();
        const visible = self.bounds.intersect(extent.bounds()) orelse return null;
        return .{ .shape = original, .visible = visible };
    }
};

/// Logical rounded paint. Uniform logical radius, optional positive
/// inset border, explicit encoded RGB and opacity. Physical radii and
/// border insets are snapped independently on each viewport axis.
pub const RoundedPaint = struct {
    radius: f64,
    corner_style: CornerStyle = .circular,
    stroke: ?f64 = null,
    color: Rgb,
    opacity: u8 = 255,
};

/// Exact geometry for a visible sampled destination.
pub const SamplingProjection = struct {
    /// Unclipped physical destination for integral unit-scale sampling.
    integral: ?Rect = null,
    viewport: Viewport,
    absolute: FractionalRect,
    visible: Rect,
};

// Internal CPU and checked geometry entry points share the same admitted path.
// Call these operations only after the owner has validated the target and mapping.
/// Begin with a viewport already admitted by the target owner.
pub fn rootValidated(viewport: Viewport) Geometry {
    const bounds = viewport.logical.bounds();
    return .{ .viewport = viewport, .bounds = bounds, .clip = bounds };
}

/// Validate geometry against an already admitted physical target bound.
pub fn validateBounds(self: Geometry, target_bounds: Rect) Error!void {
    try self.viewport.validate(target_bounds);
    try self.bounds.validate();
    if (self.clip) |clip| {
        try clip.validate();
        if (clip.width == 0 or clip.height == 0 or
            !self.bounds.containsRect(clip) or
            !self.viewport.logical.bounds().containsRect(clip)) return error.InvalidGeometry;
    }
}

/// Derive a child from an already admitted parent mapping.
pub fn childValidated(self: Geometry, local: Rect) Error!Geometry {
    const bounds = try local.translated(self.bounds);
    return .{
        .viewport = self.viewport,
        .bounds = bounds,
        .clip = if (self.clip) |clip| clip.intersect(bounds) else null,
    };
}

/// Project an admitted absolute rectangle through an admitted mapping.
pub fn projectAbsolute(self: Geometry, absolute: FractionalRect) ?Rect {
    return self.viewport.projectClipped(absolute, self.clip orelse return null);
}

test "pixel centre edge mapping remains exact at admitted extreme extents" {
    const maximum = std.math.maxInt(i32);
    try std.testing.expectEqual(@as(u32, 0), Viewport.edge(0, maximum, maximum));
    try std.testing.expectEqual(@as(u32, 0), Viewport.edge(0.5, maximum, maximum));
    try std.testing.expectEqual(@as(u32, 1), Viewport.edge(0.5000000000000001, maximum, maximum));
    try std.testing.expectEqual(@as(u32, maximum), Viewport.edge(maximum, maximum, maximum));
    try std.testing.expectEqual(@as(u32, maximum - 1), Viewport.edge(@as(f64, maximum) - 0.5, maximum, maximum));
    try std.testing.expectEqual(@as(u32, 0), Viewport.edge(0x1p-32, 1, maximum));
    try std.testing.expectEqual(@as(u32, 1_073_741_823), Viewport.edge(0.5, 1, maximum));
    try std.testing.expectEqual(@as(u32, 1_073_741_824), Viewport.edge(0.5000000000000001, 1, maximum));
}

// Bounded exact coverage of the current dependency group. An intersecting
// rectangle needs a dependency; capacity also closes a group, never reorders
// a command. Small groups avoid the false overlaps of a bounding box.
/// Track bounded disjoint coverage until the next execution dependency.
pub const CoverageGroup = struct {
    rectangles: [64]Rect = undefined,
    count: usize = 0,

    /// Include the rectangle, returning true when a new dependency group begins.
    pub fn include(self: *CoverageGroup, rect: Rect) bool {
        const overlap = self.count == self.rectangles.len or for (self.rectangles[0..self.count]) |prior| {
            if (prior.intersect(rect) != null) break true;
        } else false;
        if (overlap) self.count = 0;
        self.rectangles[self.count] = rect;
        self.count += 1;
        return overlap;
    }
};
