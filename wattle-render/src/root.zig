//! CPU drawing with checked logical mapping. All storage is borrowed from the caller.
const std = @import("std");
const sampling = @import("sampling.zig");
const renderer = @import("renderer.zig");
const rounded = @import("rounded.zig");

/// Opaque rendering and retained resource renderer.
pub const Renderer = renderer.Renderer;
/// One synchronous drawing lease.
pub const Frame = renderer.Frame;
/// Exact renderer-scoped retained resource identity.
pub const Texture = texture_registry.Texture;
/// Backend-internal identity machinery; not an application resource API.
pub const texture_registry = @import("texture_registry.zig");
/// Backend-internal exact inverse sampling coordinates.
pub const sampling_mapping = @import("sampling_mapping.zig");
/// Runtime backend identity.
pub const Backend = renderer.Backend;
/// Runtime backend selection.
pub const BackendChoice = renderer.BackendChoice;
/// Renderer creation options.
pub const RendererOptions = renderer.Options;
/// Retained resource admission limits.
pub const Limits = renderer.Limits;
/// Retained payload accounting.
pub const Usage = renderer.Usage;
/// Pixel origin for partial texture updates.
pub const Offset = renderer.Offset;
/// Backends actually included in this build.
pub const availableBackends = renderer.availableBackends;

/// Explicit target admission and geometry failures.
pub const Error = error{
    InvalidExtent,
    InvalidStride,
    InvalidStorage,
    TargetTooLarge,
    ArithmeticOverflow,
    InvalidGeometry,
    SourceTooLarge,
    FormatMismatch,
    InvalidSourceRegion,
    AliasedStorage,
    BackendUnavailable,
    IdentityExhausted,
    IdentityBusy,
    WrongOwner,
    StaleTexture,
    TextureLimit,
    TextureBudget,
    FrameActive,
    StaleFrame,
    FrameRequired,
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

    fn containsRect(self: Rect, other: Rect) bool {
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

    fn translated(self: FractionalRect, origin: Rect) Error!FractionalRect {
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
    pub fn fit(target: Target, logical: Extent) Error!Viewport {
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

    fn rootValidated(viewport: Viewport) Geometry {
        const bounds = viewport.logical.bounds();
        return .{ .viewport = viewport, .bounds = bounds, .clip = bounds };
    }

    fn validateBounds(self: Geometry, target_bounds: Rect) Error!void {
        try self.viewport.validate(target_bounds);
        try self.bounds.validate();
        if (self.clip) |clip| {
            try clip.validate();
            if (clip.width == 0 or clip.height == 0 or
                !self.bounds.containsRect(clip) or
                !self.viewport.logical.bounds().containsRect(clip)) return error.InvalidGeometry;
        }
    }

    /// Validate a storage-independent geometry against its target.
    pub fn validate(self: Geometry, extent: Extent) Error!void {
        try extent.validate();
        try self.validateBounds(extent.bounds());
    }

    /// Derive a child without changing its requested origin or escaping the clip.
    pub fn child(self: Geometry, extent: Extent, local: Rect) Error!Geometry {
        try extent.validate();
        try self.validateBounds(extent.bounds());
        return self.childValidated(local);
    }

    fn childValidated(self: Geometry, local: Rect) Error!Geometry {
        const bounds = try local.translated(self.bounds);
        return .{
            .viewport = self.viewport,
            .bounds = bounds,
            .clip = if (self.clip) |clip| clip.intersect(bounds) else null,
        };
    }

    /// Check the complete mapping and local destination, including invisible
    /// geometry, then return the exact half-open physical coverage.
    pub fn project(self: Geometry, extent: Extent, local: FractionalRect) Error!?Rect {
        try extent.validate();
        try self.validateBounds(extent.bounds());
        return self.projectAbsolute(try local.translated(self.bounds));
    }

    /// Preserve the complete translated destination and its visible coverage.
    /// Sampling must not reconstruct the destination from the clipped pixels.
    pub fn samplingProjection(self: Geometry, extent: Extent, local: FractionalRect) Error!?SamplingProjection {
        try extent.validate();
        try self.validateBounds(extent.bounds());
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
        try self.validateBounds(extent.bounds());
        const absolute = try local.translated(self.bounds);
        if (!std.math.isFinite(style.radius) or style.radius < 0 or style.radius > std.math.maxInt(i32)) return error.InvalidGeometry;
        if (style.stroke) |w| if (!std.math.isFinite(w) or w <= 0 or w > std.math.maxInt(i32)) return error.InvalidGeometry;
        const visible = self.projectAbsolute(absolute) orelse return null;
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

    fn projectAbsolute(self: Geometry, absolute: FractionalRect) ?Rect {
        return self.viewport.projectClipped(absolute, self.clip orelse return null);
    }
};

/// The shape of the curve joining two straight edges at a corner.
pub const CornerStyle = enum(u1) {
    /// A quarter-circle in logical space. The default for existing callers.
    circular,
    /// A fourth-power superellipse with curvature tending to zero at the joins.
    continuous,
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

fn storageSpan(extent: Extent, stride_bytes: usize, bytes_per_pixel: usize) Error!usize {
    try extent.validate();
    const row_bytes = std.math.mul(usize, extent.width, bytes_per_pixel) catch return error.ArithmeticOverflow;
    if (stride_bytes < row_bytes) return error.InvalidStride;
    return std.math.mul(usize, stride_bytes, extent.height) catch error.ArithmeticOverflow;
}

/// Read-only sampled pixel representation.
pub const PixelFormat = enum {
    alpha8,
    rgba8,
    /// Native-endian 0xXXRRGGBB; X is ignored, every sample is opaque.
    xrgb8888,
    /// Native-endian 0xAARRGGBB with already-premultiplied colour.
    /// Channels exceeding alpha are clamped during sampling.
    argb8888_premultiplied,

    /// Byte size of one source pixel.
    pub fn bytesPerPixel(self: PixelFormat) usize {
        return switch (self) {
            .alpha8 => 1,
            .rgba8, .xrgb8888, .argb8888_premultiplied => 4,
        };
    }
};

/// Borrowed coverage, straight RGBA bytes or native-endian packed words.
/// The caller retains storage ownership and must not mutate or retire the
/// view during a synchronous draw.
/// Source and target must not alias, including through different mappings of
/// the same storage. Draw admission rejects overlapping virtual address spans.
pub const PixelView = struct {
    pixels: []const u8,
    extent: Extent,
    stride_bytes: usize,
    max_bytes: usize,
    format: PixelFormat,

    /// Positive pixel dimensions, byte stride and admitted storage budget.
    pub const Options = struct {
        extent: Extent,
        stride_bytes: usize,
        max_bytes: usize,
        format: PixelFormat,
    };

    /// Admit a read-only source view without allocating or copying.
    pub fn init(pixels: []const u8, options: Options) Error!PixelView {
        const self: PixelView = .{
            .pixels = pixels,
            .extent = options.extent,
            .stride_bytes = options.stride_bytes,
            .max_bytes = options.max_bytes,
            .format = options.format,
        };
        try self.validate();
        return self;
    }

    /// Reject malformed source storage before any sampling.
    pub fn validate(self: PixelView) Error!void {
        const size_bytes = try storageSpan(self.extent, self.stride_bytes, self.format.bytesPerPixel());
        if (size_bytes > self.max_bytes) return error.SourceTooLarge;
        if (size_bytes > self.pixels.len) return error.InvalidStorage;
    }

    fn crop(self: PixelView, region: ?Rect) Error!Rect {
        return self.extent.crop(region);
    }
};

/// Resize a complete straight-RGBA8 source into caller-owned straight
/// RGBA8 pixels, using the existing alpha-aware Q16 bilinear weights.
/// Quantize alpha and unpremultiplied RGB once; alpha-zero output has
/// zero RGB. No allocation, compositing, retained state or colour transform.
/// Source and destination must be disjoint (including padding/aliases).
/// Rejected operations leave the destination untouched.
pub fn resizeRgba(source: PixelView, output: []u8, extent: Extent, stride_bytes: usize, max_bytes: usize) Error!void {
    try source.validate();
    if (source.format != .rgba8) return error.FormatMismatch;
    const span = try storageSpan(extent, stride_bytes, 4);
    if (span > max_bytes) return error.TargetTooLarge;
    if (span > output.len) return error.InvalidStorage;
    if (spansOverlap(source.pixels, output)) return error.AliasedStorage;
    sampling.resizeRgba(source, output, extent, stride_bytes);
}

/// Nearest texel or alpha-aware bilinear filtering, clamped to the source region.
/// Both use a source coordinate rounded to 16 fractional bits.
pub const Filter = enum { nearest, linear };

/// A source region mapped to an unclipped fractional local destination.
pub const Sample = struct {
    source: ?Rect = null,
    destination: FractionalRect,
    filter: Filter,
    opacity: u8 = 255,
};

/// Test whether two virtual address spans overlap; callers exclude distinct
/// mappings of the same storage separately.
pub fn spansOverlap(first: []const u8, second: []const u8) bool {
    if (first.len == 0 or second.len == 0) return false;
    const a = @intFromPtr(first.ptr);
    const b = @intFromPtr(second.ptr);
    // Subtract in address order, avoiding addition past the address range.
    return if (a <= b) b - a < first.len else a - b < second.len;
}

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
        const size_bytes = try storageSpan(.{ .width = self.width_px, .height = self.height_px }, self.stride_bytes, 4);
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

    /// After an opaque frame is finished, convert its whole target in place
    /// to premultiplied ARGB with rounded outer corners. The caller must
    /// publish the bytes as ARGB and repaint before using them as XRGB again.
    pub fn finishRounded(self: Target, viewport: Viewport, radius: f64, corner_style: CornerStyle) Error!void {
        if (!std.meta.eql(viewport.physical, self.bounds())) return error.InvalidGeometry;
        try self.finishRoundedRegion(viewport, radius, corner_style, null);
    }

    /// Finish an opaque frame with an inside border. Border, content and
    /// transparency divide the very same subpixel coverage at the edge.
    pub fn finishRoundedBorder(self: Target, viewport: Viewport, radius: f64, corner_style: CornerStyle, width: f64, color: Rgb) Error!void {
        if (!std.meta.eql(viewport.physical, self.bounds())) return error.InvalidGeometry;
        try self.finishRoundedRegion(viewport, radius, corner_style, .{ .width = width, .color = color });
    }

    /// Inside rim width in logical pixels and opaque encoded RGB ink.
    pub const FrameBorder = struct { width: f64, color: Rgb };

    /// Finish only the physical viewport, leaving the surrounding pixels
    /// untouched. The caller owns existing alpha outside the viewport.
    pub fn finishRoundedRegion(self: Target, viewport: Viewport, radius: f64, corner_style: CornerStyle, border: ?FrameBorder) Error!void {
        try self.validate();
        const extent: Extent = .{ .width = self.width_px, .height = self.height_px };
        const geometry = try Geometry.root(extent, viewport);
        const shape = (try geometry.roundedProjection(extent, .{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(viewport.logical.width),
            .height = @floatFromInt(viewport.logical.height),
        }, .{ .color = .{ .red = 0, .green = 0, .blue = 0 }, .radius = radius, .corner_style = corner_style, .stroke = if (border) |rim| rim.width else null })) orelse
            return error.InvalidGeometry;
        if (border) |rim| rounded.finishBorder(self, shape.shape, rim.color) else rounded.finishOpaque(self, shape.shape);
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
/// A managed view resolves its live frame before touching the target. A raw
/// borrowed view requires the caller to enforce its own storage lifetime and
/// exclusive access; never bypass an active frame's target borrow.
pub const Canvas = struct {
    backing: union(enum) { borrowed: Target, managed: Frame },
    viewport: Viewport,
    bounds: Rect,
    clip: ?Rect,

    /// Borrow the complete target with identity physical coordinates.
    pub fn root(target: Target) Error!Canvas {
        return rootMapped(target, .{
            .logical = .{ .width = target.width_px, .height = target.height_px },
            .physical = target.bounds(),
        });
    }

    /// Borrow a target through an explicit logical-to-physical viewport.
    pub fn rootMapped(target: Target, viewport: Viewport) Error!Canvas {
        try target.validate();
        const mapping = try Geometry.root(.{ .width = target.width_px, .height = target.height_px }, viewport);
        return .{ .backing = .{ .borrowed = target }, .viewport = mapping.viewport, .bounds = mapping.bounds, .clip = mapping.clip };
    }

    /// Construct a managed view from the exact live frame mapping.
    pub fn fromFrame(frame: Frame) Error!Canvas {
        const active = try renderer.resolveFrame(frame);
        const mapping = Geometry.rootValidated(active.viewport);
        return .{ .backing = .{ .managed = frame }, .viewport = mapping.viewport, .bounds = mapping.bounds, .clip = mapping.clip };
    }

    fn validatedTarget(self: Canvas) Error!Target {
        const target = switch (self.backing) {
            .borrowed => |target| target,
            .managed => |frame| blk: {
                const active = try renderer.resolveFrame(frame);
                if (!std.meta.eql(active.viewport, self.viewport)) return error.InvalidGeometry;
                break :blk active.target;
            },
        };
        try target.validate();
        try self.geometry().validateBounds(target.bounds());
        return target;
    }

    fn geometry(self: Canvas) Geometry {
        return .{ .viewport = self.viewport, .bounds = self.bounds, .clip = self.clip };
    }

    /// Check geometry and the exact target lease without drawing or allocating.
    pub fn validate(self: Canvas) Error!void {
        // zig-audit: acknowledge discard
        // reason: A validation-only caller does not borrow the underlying pixels.
        _ = try self.validatedTarget();
    }

    /// Require a managed canvas belonging to the exact retained owner.
    pub fn validateOwner(self: Canvas, owner: *Renderer) Error!void {
        try self.validate();
        switch (self.backing) {
            .borrowed => return error.FrameRequired,
            .managed => |frame| if (frame.owner != owner) return error.WrongOwner,
        }
    }

    /// Compose a child coordinate space without allocation or mutable clip state.
    pub fn child(self: Canvas, local: Rect) Error!Canvas {
        // zig-audit: acknowledge discard
        // reason: Child admission must check the live target but does not retain its raw storage.
        _ = try self.validatedTarget();
        const mapping = try self.geometry().childValidated(local);
        return .{ .backing = self.backing, .viewport = mapping.viewport, .bounds = mapping.bounds, .clip = mapping.clip };
    }

    /// Fill only the visible portion of this view.
    pub fn fill(self: Canvas, color: Rgb) Error!void {
        const target = try self.validatedTarget();
        self.paintLogical(target, FractionalRect.fromRect(self.bounds), color);
    }

    /// Fill a local integer rectangle, intersecting every inherited clip.
    /// All fallible geometry checks precede writes.
    pub fn fillRect(self: Canvas, local: Rect, color: Rgb) Error!void {
        const target = try self.validatedTarget();
        const absolute = try local.translated(self.bounds);
        self.paintLogical(target, FractionalRect.fromRect(absolute), color);
    }

    /// Fill finite fractional local geometry using shared pixel-centre edges.
    pub fn fillFractionalRect(self: Canvas, local: FractionalRect, color: Rgb) Error!void {
        const target = try self.validatedTarget();
        const absolute = try local.translated(self.bounds);
        self.paintLogical(target, absolute, color);
    }

    /// Rounded fill or inset border, with one coverage-weighted source-over.
    /// Geometry is admitted completely before drawing. No temporary mask.
    pub fn roundedRect(self: Canvas, local: FractionalRect, style: RoundedPaint) Error!void {
        const target = try self.validatedTarget();
        const p = (try self.geometry().roundedProjection(.{ .width = target.width_px, .height = target.height_px }, local, style)) orelse return;
        if (style.opacity == 255 and style.stroke == null and (p.shape.rx == 0 or p.shape.ry == 0)) {
            target.paint(p.visible, style.color);
            return;
        }
        rounded.paint(target, p, style.color, style.opacity);
    }

    /// Draw alpha8 coverage tinted with encoded RGB, over initialized opaque pixels.
    pub fn drawMask(self: Canvas, source: PixelView, options: Sample, tint: Rgb) Error!void {
        try self.drawSampled(source, options, tint, .alpha8);
    }

    /// Draw colour pixels with their declared alpha semantics and source-over.
    pub fn drawImage(self: Canvas, source: PixelView, options: Sample) Error!void {
        const white: Rgb = .{ .red = 255, .green = 255, .blue = 255 };
        switch (source.format) {
            .alpha8, .rgba8 => try self.drawSampled(source, options, white, .rgba8),
            .xrgb8888 => try self.drawSampled(source, options, white, .xrgb8888),
            .argb8888_premultiplied => try self.drawSampled(source, options, white, .argb8888_premultiplied),
        }
    }

    /// Draw a renderer-owned colour texture through a live managed canvas.
    pub fn drawTexture(self: Canvas, texture: Texture, options: Sample) Error!void {
        const source = try self.textureView(texture);
        try self.drawImage(source, options);
    }

    /// Draw a renderer-owned alpha8 texture tinted with encoded RGB.
    pub fn drawTextureMask(self: Canvas, texture: Texture, options: Sample, tint: Rgb) Error!void {
        const source = try self.textureView(texture);
        try self.drawMask(source, options, tint);
    }

    fn textureView(self: Canvas, texture: Texture) Error!PixelView {
        return switch (self.backing) {
            .borrowed => error.FrameRequired,
            .managed => |frame| renderer.resolveTexture(frame, texture),
        };
    }

    fn drawSampled(self: Canvas, source: PixelView, options: Sample, tint: Rgb, comptime format: PixelFormat) Error!void {
        const target = try self.validatedTarget();
        try source.validate();
        if (source.format != format) return error.FormatMismatch;
        const crop = try source.crop(options.source);
        const absolute = try options.destination.translated(self.bounds);
        const target_size = target.stride_bytes * target.height_px;
        const source_size = source.stride_bytes * source.extent.height;
        if (spansOverlap(target.pixels[0..target_size], source.pixels[0..source_size])) return error.AliasedStorage;
        const visible = self.geometry().projectAbsolute(absolute) orelse return;
        if (options.opacity == 0) return;
        switch (options.filter) {
            .nearest => sampling.paint(target, self.viewport, source, crop, absolute, visible, options.opacity, tint, format, .nearest),
            .linear => sampling.paint(target, self.viewport, source, crop, absolute, visible, options.opacity, tint, format, .linear),
        }
    }

    fn paintLogical(self: Canvas, target: Target, absolute: FractionalRect, color: Rgb) void {
        if (self.geometry().projectAbsolute(absolute)) |visible| target.paint(visible, color);
    }
};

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

test {
    // zig-audit: acknowledge discard
    // reason: Discover the separate pixel proof root, not a runtime value.
    _ = @import("drawing_tests.zig");
    // zig-audit: acknowledge discard
    // reason: Include internal sampling-kernel equivalence proofs.
    _ = sampling;
    // zig-audit: acknowledge discard
    // reason: Discover the independent public ownership and lifetime proofs.
    _ = @import("renderer_tests.zig");
    // zig-audit: acknowledge discard
    // reason: Discover independent rounded coverage and span proofs.
    _ = @import("rounded_tests.zig");
}

test "RGBA resize exact independent rational alpha oracle and padded output" {
    const prng_seed = 0x524742415245;
    var prng = std.Random.DefaultPrng.init(prng_seed);
    const Q: u64 = 65536;
    const D: u64 = Q * Q;
    const Oracle = struct {
        fn axis(src: u32, dst: u32, pixel: usize) [3]u64 {
            const edge = ((2 * @as(u64, pixel) + 1) * src * Q + dst) / (2 * @as(u64, dst));
            const centre = @min(@as(u64, src - 1) * Q, edge -| (Q / 2));
            const first = centre / Q;
            return .{ first, @min(first + 1, src - 1), centre % Q };
        }
    };
    var source_bytes: [19 * 85]u8 = undefined;
    var expected: [139 * 4 * 31 + 31 * 3 + 8]u8 = undefined;
    var actual = expected;
    for ([_]Extent{ .{ .width = 1, .height = 1 }, .{ .width = 3, .height = 19 }, .{ .width = 20, .height = 19 }, .{ .width = 17, .height = 7 } }) |src| {
        prng.random().bytes(&source_bytes);
        // Deliberate transparent color and full-alpha cases.
        for (0..src.height) |y| for (0..src.width) |x| {
            if ((x + y) % 3 == 0) source_bytes[y * 85 + x * 4 + 3] = 0 else if ((x + y) % 3 == 1) source_bytes[y * 85 + x * 4 + 3] = 255;
        };
        const source = try PixelView.init(&source_bytes, .{ .extent = src, .stride_bytes = 85, .max_bytes = source_bytes.len, .format = .rgba8 });
        for ([_]Extent{ .{ .width = 1, .height = 1 }, .{ .width = 22, .height = 22 }, .{ .width = 139, .height = 31 }, .{ .width = 3, .height = 2 }, src }) |dst| {
            const stride = @as(usize, dst.width) * 4 + 3;
            @memset(&actual, 0xa5);
            @memset(&expected, 0xa5);
            try resizeRgba(source, &actual, dst, stride, actual.len);
            for (0..dst.height) |y| {
                const ay = Oracle.axis(src.height, dst.height, y);
                for (0..dst.width) |x| {
                    const ax = Oracle.axis(src.width, dst.width, x);
                    var sum: [4]u64 = @splat(0);
                    for (0..2) |j| for (0..2) |i| {
                        const w = (if (i == 0) Q - ax[2] else ax[2]) * (if (j == 0) Q - ay[2] else ay[2]);
                        const rgba = source_bytes[ay[j] * 85 + ax[i] * 4 ..][0..4];
                        const a = @as(u64, rgba[3]) * w;
                        sum[3] += a;
                        for (0..3) |c| sum[c] += @as(u64, rgba[c]) * a;
                    };
                    const alpha: u8 = @intCast((sum[3] + D / 2) / D);
                    const pixel = expected[y * stride + x * 4 ..][0..4];
                    pixel.* = if (alpha == 0) @splat(0) else .{ @intCast((sum[0] + sum[3] / 2) / sum[3]), @intCast((sum[1] + sum[3] / 2) / sum[3]), @intCast((sum[2] + sum[3] / 2) / sum[3]), alpha };
                }
            }
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
    // A transparent saturated neighbor must never tint the opaque sample.
    const pair = [_]u8{ 255, 0, 255, 0, 0, 255, 0, 255 };
    const source = try PixelView.init(&pair, .{ .extent = .{ .width = 2, .height = 1 }, .stride_bytes = 8, .max_bytes = 8, .format = .rgba8 });
    var pixel: [4]u8 = undefined;
    try resizeRgba(source, &pixel, .{ .width = 1, .height = 1 }, 4, 4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 128 }, &pixel);
}

test "RGBA resize refuses bad storage format alias and budget before writing" {
    var bytes: [64]u8 = @splat(0x42);
    var output: [64]u8 = @splat(0xa5);
    const original = output;
    const extent: Extent = .{ .width = 4, .height = 4 };
    const source = try PixelView.init(&bytes, .{ .extent = extent, .stride_bytes = 16, .max_bytes = 64, .format = .rgba8 });
    try std.testing.expectError(error.InvalidStride, resizeRgba(source, &output, extent, 15, 64));
    try std.testing.expectError(error.TargetTooLarge, resizeRgba(source, &output, extent, 16, 63));
    try std.testing.expectError(error.InvalidStorage, resizeRgba(source, output[0..63], extent, 16, 64));
    try std.testing.expectError(error.InvalidExtent, resizeRgba(source, &output, .{ .width = 0, .height = 1 }, 16, 64));
    var wrong = source;
    wrong.format = .xrgb8888;
    try std.testing.expectError(error.FormatMismatch, resizeRgba(wrong, &output, extent, 16, 64));
    wrong = source;
    wrong.max_bytes = 63;
    try std.testing.expectError(error.SourceTooLarge, resizeRgba(wrong, &output, extent, 16, 64));
    try std.testing.expectError(error.AliasedStorage, resizeRgba(source, &bytes, extent, 16, 64));
    try std.testing.expectEqualSlices(u8, &original, &output);
    try std.testing.expectEqualSlices(u8, &(@as([64]u8, @splat(0x42))), &bytes);
}
