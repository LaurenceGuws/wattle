//! Native CPU drawing with checked logical mapping. All storage is borrowed from the caller.
const std = @import("std");
const sampled = @import("sampled.zig");
const owner = @import("owner.zig");

/// Opaque rendering and retained resource owner.
pub const Renderer = owner.Renderer;
/// One synchronous drawing lease.
pub const Frame = owner.Frame;
/// Exact renderer-scoped retained resource identity.
pub const Texture = owner.Texture;
/// Runtime backend identity.
pub const Backend = owner.Backend;
/// Runtime backend selection.
pub const BackendChoice = owner.BackendChoice;
/// Renderer creation options.
pub const RendererOptions = owner.Options;
/// Retained resource admission limits.
pub const Limits = owner.Limits;
/// Retained payload accounting.
pub const Usage = owner.Usage;
/// Pixel origin for partial texture updates.
pub const Offset = owner.Offset;
/// Backends actually included in this build.
pub const availableBackends = owner.availableBackends;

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

/// Half-open integer geometry in the coordinate space of its owner.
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

/// Positive two-dimensional extent, in the coordinate space of its owner.
pub const Extent = struct {
    width: u32,
    height: u32,

    fn validate(self: Extent) Error!void {
        const maximum = std.math.maxInt(i32);
        if (self.width == 0 or self.height == 0 or
            self.width > maximum or self.height > maximum) return error.InvalidExtent;
    }

    fn bounds(self: Extent) Rect {
        return .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
    }
};

/// Finite fractional geometry in logical units, with checked signed edges.
/// Solid coverage uses pixel centres, not fractional alpha coverage.
pub const FractionalRect = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,

    fn fromRect(rect: Rect) FractionalRect {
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
        try logical.validate();
        const width_limited = @as(u64, target.width_px) * logical.height <=
            @as(u64, target.height_px) * logical.width;
        const width_px: u32 = if (width_limited)
            target.width_px
        else
            @intCast(@as(u64, target.height_px) * logical.width / logical.height);
        const height_px: u32 = if (width_limited)
            @intCast(@as(u64, target.width_px) * logical.height / logical.width)
        else
            target.height_px;
        if (width_px == 0 or height_px == 0) return error.InvalidExtent;

        const viewport: Viewport = .{
            .logical = logical,
            .physical = .{
                .x = @intCast((target.width_px - width_px) / 2),
                .y = @intCast((target.height_px - height_px) / 2),
                .width = width_px,
                .height = height_px,
            },
        };
        try viewport.validate(target.bounds());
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

    /// Byte size of one source pixel.
    pub fn bytesPerPixel(self: PixelFormat) usize {
        return switch (self) {
            .alpha8 => 1,
            .rgba8, .xrgb8888 => 4,
        };
    }
};

/// Borrowed coverage, straight RGBA bytes or native-endian XRGB words.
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
        const bounds = self.extent.bounds();
        const result = region orelse bounds;
        try result.validate();
        if (result.width == 0 or result.height == 0 or
            !bounds.containsRect(result)) return error.InvalidSourceRegion;
        return result;
    }
};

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
        try viewport.validate(target.bounds());
        const bounds = viewport.logical.bounds();
        return .{ .backing = .{ .borrowed = target }, .viewport = viewport, .bounds = bounds, .clip = bounds };
    }

    /// Construct a managed view from the exact live frame mapping.
    pub fn fromFrame(frame: Frame) Error!Canvas {
        const active = try owner.resolveFrame(frame);
        const viewport = active.viewport;
        const bounds = viewport.logical.bounds();
        return .{ .backing = .{ .managed = frame }, .viewport = viewport, .bounds = bounds, .clip = bounds };
    }

    fn validatedTarget(self: Canvas) Error!Target {
        const target = switch (self.backing) {
            .borrowed => |target| target,
            .managed => |frame| blk: {
                const active = try owner.resolveFrame(frame);
                if (!std.meta.eql(active.viewport, self.viewport)) return error.InvalidGeometry;
                break :blk active.target;
            },
        };
        try target.validate();
        try self.viewport.validate(target.bounds());
        try self.bounds.validate();
        if (self.clip) |clip| {
            try clip.validate();
            if (clip.width == 0 or clip.height == 0 or
                !self.bounds.containsRect(clip) or
                !self.viewport.logical.bounds().containsRect(clip)) return error.InvalidGeometry;
        }
        return target;
    }

    /// Check geometry and the exact target lease without drawing or allocating.
    pub fn validate(self: Canvas) Error!void {
        // zig-audit: acknowledge discard
        // reason: A validation-only caller does not borrow the underlying pixels.
        _ = try self.validatedTarget();
    }

    /// Compose a child coordinate space without allocation or mutable clip state.
    pub fn child(self: Canvas, local: Rect) Error!Canvas {
        // zig-audit: acknowledge discard
        // reason: Child admission must check the live target but does not retain its raw storage.
        _ = try self.validatedTarget();
        const bounds = try local.translated(self.bounds);
        return .{
            .backing = self.backing,
            .viewport = self.viewport,
            .bounds = bounds,
            .clip = if (self.clip) |clip| clip.intersect(bounds) else null,
        };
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

    /// Draw alpha8 coverage tinted with encoded RGB, over initialized opaque pixels.
    pub fn drawMask(self: Canvas, source: PixelView, options: Sample, tint: Rgb) Error!void {
        try self.drawSampled(source, options, tint, .alpha8);
    }

    /// Draw straight RGBA or opaque XRGB with filtering and source-over.
    pub fn drawImage(self: Canvas, source: PixelView, options: Sample) Error!void {
        const white: Rgb = .{ .red = 255, .green = 255, .blue = 255 };
        switch (source.format) {
            .alpha8, .rgba8 => try self.drawSampled(source, options, white, .rgba8),
            .xrgb8888 => try self.drawSampled(source, options, white, .xrgb8888),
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
            .managed => |frame| owner.resolveTexture(frame, texture),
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
        const clip = self.clip orelse return;
        const visible = self.viewport.projectClipped(absolute, clip) orelse return;
        if (options.opacity == 0) return;
        switch (options.filter) {
            .nearest => sampled.paint(target, self.viewport, source, crop, absolute, visible, options.opacity, tint, format, .nearest),
            .linear => sampled.paint(target, self.viewport, source, crop, absolute, visible, options.opacity, tint, format, .linear),
        }
    }

    fn paintLogical(self: Canvas, target: Target, absolute: FractionalRect, color: Rgb) void {
        const clip = self.clip orelse return;
        if (self.viewport.projectClipped(absolute, clip)) |visible| target.paint(visible, color);
    }
};

test "pixel centre edge mapping remains exact at admitted extreme extents" {
    const maximum = std.math.maxInt(i32);
    try std.testing.expectEqual(@as(u32, maximum), Viewport.edge(maximum, maximum, maximum));
    try std.testing.expectEqual(@as(u32, maximum - 1), Viewport.edge(@as(f64, maximum) - 0.5, maximum, maximum));
    try std.testing.expectEqual(@as(u32, 0), Viewport.edge(0x1p-32, 1, maximum));
    try std.testing.expectEqual(@as(u32, 1_073_741_823), Viewport.edge(0.5, 1, maximum));
    try std.testing.expectEqual(@as(u32, 1_073_741_824), Viewport.edge(0.5000000000000001, 1, maximum));
}

test {
    // zig-audit: acknowledge discard
    // reason: Discover the separate native pixel proof root, not a runtime value.
    _ = @import("tests.zig");
    // zig-audit: acknowledge discard
    // reason: Include internal sampling-kernel equivalence proofs.
    _ = sampled;
    // zig-audit: acknowledge discard
    // reason: Discover the independent public ownership and lifetime proofs.
    _ = @import("owner_tests.zig");
}
