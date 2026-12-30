//! Synchronous CPU ownership. Geometry and sampling remain in the shared
//! drawing primitives; only resource residency and frame admission live here.
const std = @import("std");
const render = @import("root.zig");

/// Runtime backend identity. Vulkan is a recognized request, not yet available.
pub const Backend = enum { cpu, vulkan };
/// Runtime selection; auto chooses a qualified capable implementation.
pub const BackendChoice = enum { auto, cpu, vulkan };

/// Backends actually included in this CPU-only build.
pub fn availableBackends() []const Backend {
    return &.{.cpu};
}

/// Explicit admission limits for retained texture payloads and slot metadata.
pub const Limits = struct {
    max_textures: u32,
    max_texture_bytes: usize,
    max_total_texture_bytes: usize,
};

/// Observable retained payload and occupied-slot accounting (not allocator overhead).
pub const Usage = struct {
    textures: u32,
    texture_bytes: usize,
};

const Texture = render.Texture;

/// Pixel origin for a texture subregion update.
pub const Offset = struct { x: u32, y: u32 };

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
        impl.resources.slots[texture.slot] = null;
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
