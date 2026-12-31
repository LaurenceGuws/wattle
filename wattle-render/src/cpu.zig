//! Synchronous CPU drawing, retained resources and caller-owned targets.
const std = @import("std");
const render = @import("root.zig");
const geometry_ops = @import("geometry.zig");
const pixel_storage = @import("pixels.zig");
const sampling = @import("sampling.zig");
const rounded = @import("rounded.zig");

const Error = render.Error;
const Rect = render.Rect;
const Extent = render.Extent;
const FractionalRect = render.FractionalRect;
const Viewport = render.Viewport;
const Geometry = render.Geometry;
const Rgb = render.Rgb;
const CornerStyle = render.CornerStyle;
const RoundedPaint = render.RoundedPaint;
const PixelView = render.PixelView;
const PixelFormat = render.PixelFormat;
const Sample = render.Sample;
const Limits = render.Limits;
const Usage = render.Usage;
const Offset = render.Offset;

/// Runtime backend identity. Vulkan is a recognized request, not yet available.
pub const Backend = enum { cpu, vulkan };
/// Runtime selection; auto chooses a qualified capable implementation.
pub const BackendChoice = enum { auto, cpu, vulkan };

/// Backends actually included in this CPU-only build.
pub fn availableBackends() []const Backend {
    return &.{.cpu};
}

const Texture = render.Texture;

/// Backend selection and retained resource budgets.
pub const Options = struct {
    backend: BackendChoice = .auto,
    limits: Limits,
};

const Resource = struct {
    generation: u64,
    extent: render.Extent,
    format: render.PixelFormat,
    bytes: []u8,

    fn view(self: Resource) render.PixelView {
        return .{
            .pixels = self.bytes,
            .extent = self.extent,
            .format = self.format,
            .stride_bytes = @as(usize, self.extent.width) * self.format.bytesPerPixel(),
            .max_bytes = self.bytes.len,
        };
    }
};

const Active = struct {
    serial: u64,
    target: render.Target,
    viewport: render.Viewport,
};

const State = struct {
    allocator: std.mem.Allocator,
    limits: Limits,
    resources: render.texture_registry.Table(Resource),
    usage: Usage = .{ .textures = 0, .texture_bytes = 0 },
    next_frame: u64 = 1,
    active: ?Active = null,
};

/// A caller-serialized CPU rendering owner with explicit retained storage.
/// All frames, canvases and handle operations require a live owner.
// zig-audit: acknowledge opaque_type
// reason: Public callers cannot mutate retained allocations or active-frame ownership.
pub const Renderer = opaque {
    fn state(self: *Renderer) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: Renderer denotes the exact stable State allocation made by init.
        // zig-audit: acknowledge align_cast
        // reason: The originating State allocation guarantees alignment.
        return @ptrCast(@alignCast(self));
    }

    /// Select a qualified backend and allocate bounded texture slot metadata.
    pub fn init(allocator: std.mem.Allocator, options: Options) (render.Error || std.mem.Allocator.Error)!*Renderer {
        switch (options.backend) {
            .auto, .cpu => {},
            .vulkan => return error.BackendUnavailable,
        }
        const self = try allocator.create(State);
        errdefer allocator.destroy(self);
        const resources = try render.texture_registry.Table(Resource).init(allocator, options.limits.max_textures);
        self.* = .{
            .allocator = allocator,
            .limits = options.limits,
            .resources = resources,
        };
        // zig-audit: acknowledge ptr_cast
        // reason: Hide the aligned allocation and its mutable state from public callers.
        return @ptrCast(self);
    }

    /// Revoke the active CPU frame and free all owned resources.
    /// Does not touch caller-owned target bytes. All owner borrows must end.
    pub fn deinit(self: *Renderer) void {
        const impl = self.state();
        const allocator = impl.allocator;
        for (impl.resources.slots) |slot| {
            if (slot) |resource| allocator.free(resource.bytes);
        }
        impl.resources.deinit(allocator);
        allocator.destroy(impl);
    }

    /// Report the selected backend; selection never changes during this lifetime.
    pub fn backend(_: *Renderer) Backend {
        return .cpu;
    }

    /// Report currently retained texture payloads.
    pub fn usage(self: *Renderer) Usage {
        return self.state().usage;
    }

    /// Copy a validated pixel view into a tightly packed retained resource.
    /// Only active pixel bytes are copied; source padding is not retained.
    pub fn createTexture(self: *Renderer, source: render.PixelView) (render.Error || std.mem.Allocator.Error)!Texture {
        const impl = self.state();
        try source.validate();
        const handle = try impl.resources.next();
        const stride_bytes = @as(usize, source.extent.width) * source.format.bytesPerPixel();
        const size_bytes = stride_bytes * source.extent.height;
        if (size_bytes > impl.limits.max_texture_bytes or
            size_bytes > impl.limits.max_total_texture_bytes - impl.usage.texture_bytes) return error.TextureBudget;

        const bytes = try impl.allocator.alloc(u8, size_bytes);
        for (0..source.extent.height) |row| {
            @memcpy(bytes[row * stride_bytes ..][0..stride_bytes], source.pixels[row * source.stride_bytes ..][0..stride_bytes]);
        }
        impl.resources.insert(handle, .{
            .generation = handle.generation,
            .extent = source.extent,
            .format = source.format,
            .bytes = bytes,
        });
        impl.usage.textures += 1;
        impl.usage.texture_bytes += size_bytes;
        return handle;
    }

    /// Replace a contained subregion without changing format, extent or identity.
    /// Validate the entire update before writing; no allocation.
    pub fn updateTexture(self: *Renderer, texture: Texture, origin: Offset, source: render.PixelView) render.Error!void {
        const resource = try self.state().resources.lookup(texture);
        try source.validate();
        if (source.format != resource.format) return error.FormatMismatch;
        if (@as(u64, origin.x) + source.extent.width > resource.extent.width or
            @as(u64, origin.y) + source.extent.height > resource.extent.height) return error.InvalidSourceRegion;
        const source_bytes = source.stride_bytes * source.extent.height;
        if (render.spansOverlap(resource.bytes, source.pixels[0..source_bytes])) return error.AliasedStorage;
        const bytes_per_pixel = resource.format.bytesPerPixel();
        const row_bytes = @as(usize, source.extent.width) * bytes_per_pixel;
        const left = @as(usize, origin.x) * bytes_per_pixel;
        const stride = @as(usize, resource.extent.width) * bytes_per_pixel;
        for (0..source.extent.height) |row| {
            const offset = (@as(usize, origin.y) + row) * stride + left;
            @memcpy(resource.bytes[offset..][0..row_bytes], source.pixels[row * source.stride_bytes ..][0..row_bytes]);
        }
    }

    /// Retire one exact allocation. CPU draws have completed before returning.
    pub fn destroyTexture(self: *Renderer, texture: Texture) render.Error!void {
        const impl = self.state();
        const resource = try impl.resources.lookup(texture);
        const bytes = resource.bytes;
        std.debug.assert(impl.usage.textures > 0);
        std.debug.assert(impl.usage.texture_bytes >= bytes.len);
        impl.usage.textures -= 1;
        impl.usage.texture_bytes -= bytes.len;
        impl.resources.remove(texture);
        impl.allocator.free(bytes);
    }

    /// Admit one exclusive CPU target borrow, optionally through a viewport.
    /// No allocation or presentation. A second active frame is rejected.
    pub fn begin(self: *Renderer, target: render.Target, viewport: ?render.Viewport) render.Error!Frame {
        const impl = self.state();
        if (impl.active != null) return error.FrameActive;
        const root = if (viewport) |mapping| try render.Canvas.rootMapped(target, mapping) else try render.Canvas.root(target);
        if (impl.next_frame == std.math.maxInt(u64)) return error.IdentityExhausted;
        const serial = impl.next_frame;
        impl.next_frame += 1;
        impl.active = .{ .serial = serial, .target = target, .viewport = root.viewport };
        return .{ .owner = self, .owner_identity = impl.resources.identity, .serial = serial };
    }
};

/// A copyable identity for one active synchronous CPU frame, not extra pins.
/// The owner and target must remain live until the lease ends.
pub const Frame = struct {
    owner: *Renderer,
    owner_identity: u64,
    serial: u64,

    /// Borrow a managed canvas. All derived views become stale when this ends.
    pub fn canvas(self: Frame) render.Error!render.Canvas {
        return render.Canvas.fromFrame(self);
    }

    /// Overwrite the entire admitted target, including viewport bars.
    pub fn clear(self: Frame, color: render.Rgb) render.Error!void {
        const active = try resolveFrame(self);
        try active.target.clear(color);
    }

    /// Release the target borrow. CPU drawing was synchronous, not presentation.
    pub fn end(self: Frame) render.Error!void {
        try finish(self);
    }

    /// Release an incomplete frame. Already written pixels are not rolled back.
    pub fn abort(self: Frame) render.Error!void {
        try finish(self);
    }

    fn finish(self: Frame) render.Error!void {
        const impl = try liveState(self);
        impl.active = null;
    }
};

fn liveState(frame: Frame) render.Error!*State {
    const impl = frame.owner.state();
    if (impl.resources.identity != frame.owner_identity) return error.WrongOwner;
    const active = impl.active orelse return error.StaleFrame;
    if (active.serial != frame.serial) return error.StaleFrame;
    return impl;
}

/// Internal bridge: recover a live target only after checking the exact lease.
pub fn resolveFrame(frame: Frame) render.Error!Active {
    return (try liveState(frame)).active.?;
}

/// Internal bridge: resolve texture storage only for a live frame and owner.
pub fn resolveTexture(frame: Frame, texture: Texture) render.Error!render.PixelView {
    return (try (try liveState(frame)).resources.lookup(texture)).view();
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
    pub fn init(pixels: []u8, options: Target.Options) Error!Target {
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
        const size_bytes = try pixel_storage.storageSpan(.{ .width = self.width_px, .height = self.height_px }, self.stride_bytes, 4);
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
        const active = try resolveFrame(frame);
        const mapping = geometry_ops.rootValidated(active.viewport);
        return .{ .backing = .{ .managed = frame }, .viewport = mapping.viewport, .bounds = mapping.bounds, .clip = mapping.clip };
    }

    fn validatedTarget(self: Canvas) Error!Target {
        const target = switch (self.backing) {
            .borrowed => |target| target,
            .managed => |frame| blk: {
                const active = try resolveFrame(frame);
                if (!std.meta.eql(active.viewport, self.viewport)) return error.InvalidGeometry;
                break :blk active.target;
            },
        };
        try target.validate();
        try geometry_ops.validateBounds(self.geometry(), target.bounds());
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
        const mapping = try geometry_ops.childValidated(self.geometry(), local);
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
            .managed => |frame| resolveTexture(frame, texture),
        };
    }

    fn drawSampled(self: Canvas, source: PixelView, options: Sample, tint: Rgb, comptime format: PixelFormat) Error!void {
        const target = try self.validatedTarget();
        try source.validate();
        if (source.format != format) return error.FormatMismatch;
        const crop = try source.extent.crop(options.source);
        const absolute = try options.destination.translated(self.bounds);
        const target_size = target.stride_bytes * target.height_px;
        const source_size = source.stride_bytes * source.extent.height;
        if (render.spansOverlap(target.pixels[0..target_size], source.pixels[0..source_size])) return error.AliasedStorage;
        const clip = if (options.rounded_clip) |shape| try shape.project(.{ .width = target.width_px, .height = target.height_px }) else null;
        var visible = geometry_ops.projectAbsolute(self.geometry(), absolute) orelse return;
        if (options.rounded_clip != null) {
            var projection = clip orelse return;
            visible = visible.intersect(projection.visible) orelse return;
            projection.visible = visible;
            if (options.opacity == 0) return;
            switch (options.filter) {
                .nearest => sampling.paintRounded(target, self.viewport, source, crop, absolute, projection, options.opacity, tint, format, .nearest),
                .linear => sampling.paintRounded(target, self.viewport, source, crop, absolute, projection, options.opacity, tint, format, .linear),
            }
            return;
        }
        if (options.opacity == 0) return;
        switch (options.filter) {
            .nearest => sampling.paint(target, self.viewport, source, crop, absolute, visible, options.opacity, tint, format, .nearest),
            .linear => sampling.paint(target, self.viewport, source, crop, absolute, visible, options.opacity, tint, format, .linear),
        }
    }

    fn paintLogical(self: Canvas, target: Target, absolute: FractionalRect, color: Rgb) void {
        if (geometry_ops.projectAbsolute(self.geometry(), absolute)) |visible| target.paint(visible, color);
    }
};

test "resource and frame sequences reject exhaustion without changing admitted state" {
    const renderer = try Renderer.init(std.testing.allocator, .{
        .limits = .{ .max_textures = 1, .max_texture_bytes = 4, .max_total_texture_bytes = 4 },
    });
    defer renderer.deinit();
    const source = try render.PixelView.init(&.{255}, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 1,
        .max_bytes = 1,
        .format = .alpha8,
    });
    const impl = renderer.state();
    impl.resources.next_generation = std.math.maxInt(u64) - 1;
    const texture = try renderer.createTexture(source);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), texture.generation);
    try renderer.destroyTexture(texture);
    try std.testing.expectError(error.IdentityExhausted, renderer.createTexture(source));
    try std.testing.expectEqual(Usage{ .textures = 0, .texture_bytes = 0 }, renderer.usage());

    var pixels: [4]u8 = @splat(0x5a);
    const target = try render.Target.init(&pixels, .{ .width_px = 1, .height_px = 1, .stride_bytes = 4, .max_bytes = 4 });
    impl.next_frame = std.math.maxInt(u64) - 1;
    const frame = try renderer.begin(target, null);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), frame.serial);
    try frame.abort();
    try std.testing.expectError(error.IdentityExhausted, renderer.begin(target, null));
    try std.testing.expectError(error.StaleFrame, frame.clear(.{ .red = 0, .green = 0, .blue = 0 }));
    try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a, 0x5a }, &pixels);
}

test "retained update rejects overlapping source span before mutation" {
    const renderer = try Renderer.init(std.testing.allocator, .{
        .limits = .{ .max_textures = 1, .max_texture_bytes = 4, .max_total_texture_bytes = 4 },
    });
    defer renderer.deinit();
    const source = try render.PixelView.init(&.{ 10, 20, 30, 40 }, .{
        .extent = .{ .width = 4, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .alpha8,
    });
    const texture = try renderer.createTexture(source);
    const resource = try renderer.state().resources.lookup(texture);
    var overlap = resource.view();
    overlap.pixels = overlap.pixels[0..2];
    overlap.extent.width = 2;
    overlap.stride_bytes = 2;
    overlap.max_bytes = 2;
    try std.testing.expectError(error.AliasedStorage, renderer.updateTexture(texture, .{ .x = 1, .y = 0 }, overlap));
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, resource.bytes);
}
