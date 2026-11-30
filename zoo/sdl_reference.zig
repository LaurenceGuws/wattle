//! Benchmark-only SDL3 reference. Same scene, geometry and text producer,
//! native SDL filtering/blending and actual completed offscreen frames.
const std = @import("std");
const render = @import("wattle_render");
const sdl = @import("sdl_abi");

/// Explicit SDL lane; never a fallback for another renderer.
pub const Backend = enum { software, vulkan };

const Error = render.Error || std.mem.Allocator.Error || error{ SdlFailure, SdlVersion };
const Resource = struct {
    generation: u64,
    texture: *sdl.SDL_Texture,
    extent: render.Extent,
    format: render.PixelFormat,
    streaming: bool,
    tint: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 },
    opacity: u8 = 255,
    filter: render.Filter = .linear,

    fn payload(self: Resource) usize {
        return @as(usize, self.extent.width) * self.extent.height * self.format.bytesPerPixel();
    }
};
const Registry = render.texture_registry.Table(Resource);

fn failure() Error {
    std.debug.print("SDL reference failure: {s}\n", .{std.mem.span(sdl.SDL_GetError())});
    return error.SdlFailure;
}

fn check(ok: bool) Error!void {
    if (!ok) return failure();
}

fn rect(value: render.Rect) sdl.SDL_Rect {
    return .{ .x = value.x, .y = value.y, .w = @intCast(value.width), .h = @intCast(value.height) };
}

fn frect(value: render.Rect) sdl.SDL_FRect {
    return .{ .x = @floatFromInt(value.x), .y = @floatFromInt(value.y), .w = @floatFromInt(value.width), .h = @floatFromInt(value.height) };
}

/// One caller-serialized reference owner per process. SDL owns its native
/// allocations; the bounded registry counts logical source bytes only.
pub const Renderer = struct {
    allocator: std.mem.Allocator,
    size: render.Extent,
    limits: render.Limits,
    resources: Registry,
    usage_: render.Usage = .{ .textures = 0, .texture_bytes = 0 },
    renderer: *sdl.SDL_Renderer,
    device: ?*sdl.SDL_GPUDevice = null,
    surface: ?*sdl.SDL_Surface = null,
    target: ?*sdl.SDL_Texture = null,
    next_serial: u64 = 1,
    active: ?u64 = null,
    clip: ?render.Rect = null,
    ready: bool = false,
    failed: bool = false,

    /// Admit the exact named native SDL renderer with no window.
    pub fn init(allocator: std.mem.Allocator, size: render.Extent, limits: render.Limits, backend: Backend) Error!*Renderer {
        try size.validate();
        if (size.width > 4096 or size.height > 4096) return error.InvalidExtent;
        const version = sdl.SDL_GetVersion();
        if (version < 3004000 or version != sdl.SDL_MAJOR_VERSION * 1000000 + sdl.SDL_MINOR_VERSION * 1000 + sdl.SDL_MICRO_VERSION)
            return error.SdlVersion;
        if (backend == .vulkan) try check(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen", sdl.SDL_HINT_OVERRIDE));
        try check(sdl.SDL_Init(if (backend == .vulkan) sdl.SDL_INIT_VIDEO else 0));
        errdefer sdl.SDL_Quit();
        if (backend == .vulkan and !std.mem.eql(u8, std.mem.span(sdl.SDL_GetCurrentVideoDriver()), "offscreen")) return error.BackendUnavailable;
        const owner = try allocator.create(Renderer);
        errdefer allocator.destroy(owner);
        const resources = try Registry.init(allocator, limits.max_textures);
        errdefer resources.deinit(allocator);
        var device: ?*sdl.SDL_GPUDevice = null;
        errdefer if (device) |d| sdl.SDL_DestroyGPUDevice(d);
        var surface: ?*sdl.SDL_Surface = null;
        errdefer if (surface) |s| sdl.SDL_DestroySurface(s);
        const renderer = if (backend == .vulkan) blk: {
            const props = sdl.SDL_CreateProperties();
            if (props == 0) return failure();
            defer sdl.SDL_DestroyProperties(props);
            try check(sdl.SDL_SetStringProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_NAME_STRING, "vulkan"));
            try check(sdl.SDL_SetBooleanProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_SHADERS_SPIRV_BOOLEAN, true));
            try check(sdl.SDL_SetBooleanProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_VULKAN_REQUIRE_HARDWARE_ACCELERATION_BOOLEAN, true));
            try check(sdl.SDL_SetBooleanProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_DEBUGMODE_BOOLEAN, false));
            const d = sdl.SDL_CreateGPUDeviceWithProperties(props) orelse return failure();
            device = d;
            const driver = std.mem.span(sdl.SDL_GetGPUDeviceDriver(d));
            if (!std.mem.eql(u8, driver, "vulkan")) return error.BackendUnavailable;
            const device_name = sdl.SDL_GetStringProperty(sdl.SDL_GetGPUDeviceProperties(d), sdl.SDL_PROP_GPU_DEVICE_NAME_STRING, "unknown");
            std.debug.print("SDL reference driver={s} device={s}\n", .{ driver, std.mem.span(device_name) });
            break :blk sdl.SDL_CreateGPURenderer(d, null) orelse return failure();
        } else blk: {
            const s = sdl.SDL_CreateSurface(@intCast(size.width), @intCast(size.height), sdl.SDL_PIXELFORMAT_XRGB8888) orelse return failure();
            surface = s;
            break :blk sdl.SDL_CreateSoftwareRenderer(s) orelse return failure();
        };
        errdefer sdl.SDL_DestroyRenderer(renderer);
        const name = std.mem.span(sdl.SDL_GetRendererName(renderer));
        if (!std.mem.eql(u8, name, if (backend == .vulkan) "gpu" else "software")) return error.BackendUnavailable;
        var target: ?*sdl.SDL_Texture = null;
        errdefer if (target) |t| sdl.SDL_DestroyTexture(t);
        if (device != null) {
            target = sdl.SDL_CreateTexture(renderer, sdl.SDL_PIXELFORMAT_RGBA32, sdl.SDL_TEXTUREACCESS_TARGET, @intCast(size.width), @intCast(size.height)) orelse return failure();
            try check(sdl.SDL_SetRenderTarget(renderer, target));
        }
        try check(sdl.SDL_SetRenderDrawBlendMode(renderer, sdl.SDL_BLENDMODE_NONE));
        std.debug.print("SDL reference version={d} revision={s} renderer={s}\n", .{ version, std.mem.span(sdl.SDL_GetRevision()), name });
        owner.* = .{ .allocator = allocator, .size = size, .limits = limits, .resources = resources, .renderer = renderer, .device = device, .surface = surface, .target = target };
        return owner;
    }

    /// Destroy the SDL renderer before its externally owned device/surface.
    pub fn deinit(self: *Renderer) void {
        if (self.device) |d| check(sdl.SDL_WaitForGPUIdle(d)) catch |err| std.debug.panic("SDL terminal retirement: {t}", .{err});
        sdl.SDL_DestroyRenderer(self.renderer);
        if (self.device) |d| sdl.SDL_DestroyGPUDevice(d);
        if (self.surface) |s| sdl.SDL_DestroySurface(s);
        sdl.SDL_Quit();
        const allocator = self.allocator;
        self.resources.deinit(allocator);
        allocator.destroy(self);
    }

    /// Current physical target extent.
    pub fn extent(self: *Renderer) render.Extent {
        return self.size;
    }

    /// Report logical source payload, not SDL/driver memory requirements.
    pub fn usage(self: *Renderer) render.Usage {
        return self.usage_;
    }

    /// Upload a retained colour image or alpha coverage.
    pub fn createTexture(self: *Renderer, source: render.PixelView) Error!render.Texture {
        return self.create(source, false);
    }

    /// The changing raster uses SDL's native streaming texture interface.
    pub fn createStreamingTexture(self: *Renderer, source: render.PixelView) Error!render.Texture {
        return self.create(source, true);
    }

    fn create(self: *Renderer, source: render.PixelView, streaming: bool) Error!render.Texture {
        try source.validate();
        if (source.extent.width > 4096 or source.extent.height > 4096) return error.InvalidExtent;
        const bytes = @as(usize, source.extent.width) * source.extent.height * source.format.bytesPerPixel();
        const stored = @as(usize, source.extent.width) * source.extent.height * 4;
        if (stored > self.limits.max_texture_bytes or bytes > self.limits.max_total_texture_bytes - self.usage_.texture_bytes) return error.TextureBudget;
        if (streaming and source.format == .alpha8) return error.FormatMismatch;
        const handle = try self.resources.next();
        const format: sdl.SDL_PixelFormat = if (source.format == .xrgb8888) sdl.SDL_PIXELFORMAT_XRGB8888 else sdl.SDL_PIXELFORMAT_RGBA32;
        const texture = sdl.SDL_CreateTexture(self.renderer, format, if (streaming) sdl.SDL_TEXTUREACCESS_STREAMING else sdl.SDL_TEXTUREACCESS_STATIC, @intCast(source.extent.width), @intCast(source.extent.height)) orelse return failure();
        errdefer sdl.SDL_DestroyTexture(texture);
        try check(sdl.SDL_SetTextureBlendMode(texture, sdl.SDL_BLENDMODE_BLEND));
        try check(sdl.SDL_SetTextureScaleMode(texture, sdl.SDL_SCALEMODE_LINEAR));
        const resource: Resource = .{ .generation = handle.generation, .texture = texture, .extent = source.extent, .format = source.format, .streaming = streaming };
        try self.upload(resource, .{ .x = 0, .y = 0 }, source);
        self.resources.insert(handle, resource);
        self.usage_.textures += 1;
        self.usage_.texture_bytes += bytes;
        return handle;
    }

    fn upload(self: *Renderer, resource: Resource, origin: render.Offset, source: render.PixelView) Error!void {
        const area: sdl.SDL_Rect = .{ .x = @intCast(origin.x), .y = @intCast(origin.y), .w = @intCast(source.extent.width), .h = @intCast(source.extent.height) };
        if (source.format == .alpha8) {
            // SDL's ordinary 2D renderer uses colour textures. Expand
            // coverage to white straight RGBA once at upload, not per draw.
            const pitch = @as(usize, source.extent.width) * 4;
            const rgba = try self.allocator.alloc(u8, pitch * source.extent.height);
            defer self.allocator.free(rgba);
            for (0..source.extent.height) |y| {
                for (0..source.extent.width) |x| {
                    rgba[y * pitch + x * 4 ..][0..4].* = .{ 255, 255, 255, source.pixels[y * source.stride_bytes + x] };
                }
            }
            try check(sdl.SDL_UpdateTexture(resource.texture, &area, rgba.ptr, @intCast(pitch)));
        } else if (resource.streaming) {
            // zig-audit: acknowledge anyopaque
            // reason: SDL returns the borrowed streaming texture mapping through void**.
            var mapped: ?*anyopaque = null;
            var pitch: c_int = 0;
            try check(sdl.SDL_LockTexture(resource.texture, &area, &mapped, &pitch));
            defer sdl.SDL_UnlockTexture(resource.texture);
            const row_bytes = @as(usize, source.extent.width) * 4;
            if (pitch < 0 or @as(usize, @intCast(pitch)) < row_bytes) return error.InvalidStride;
            // zig-audit: acknowledge ptr_cast
            // reason: SDL guarantees the locked region is writable with the returned pitch.
            const bytes: [*]u8 = @ptrCast(mapped orelse return error.SdlFailure);
            for (0..source.extent.height) |y| @memcpy(bytes[y * @as(usize, @intCast(pitch)) ..][0..row_bytes], source.pixels[y * source.stride_bytes ..][0..row_bytes]);
        } else {
            if (source.stride_bytes > std.math.maxInt(c_int)) return error.InvalidStride;
            try check(sdl.SDL_UpdateTexture(resource.texture, &area, source.pixels.ptr, @intCast(source.stride_bytes)));
        }
    }

    /// Replace a contained region with the same format.
    pub fn updateTexture(self: *Renderer, handle: render.Texture, origin: render.Offset, source: render.PixelView) Error!void {
        if (self.active != null) return error.FrameActive;
        const resource = try self.resources.lookup(handle);
        try source.validate();
        if (source.format != resource.format) return error.FormatMismatch;
        if (@as(u64, origin.x) + source.extent.width > resource.extent.width or @as(u64, origin.y) + source.extent.height > resource.extent.height) return error.InvalidSourceRegion;
        try self.upload(resource.*, origin, source);
    }

    /// SDL owns queued-resource retirement; never retain a stale handle.
    pub fn destroyTexture(self: *Renderer, handle: render.Texture) render.Error!void {
        const resource = try self.resources.lookup(handle);
        self.usage_.texture_bytes -= resource.payload();
        self.usage_.textures -= 1;
        sdl.SDL_DestroyTexture(resource.texture);
        self.resources.slots[handle.slot] = null;
    }

    /// Admit one synchronous SDL frame. The target is renderer-owned.
    pub fn begin(self: *Renderer, viewport: ?render.Viewport) Error!Frame {
        if (self.failed) return error.SdlFailure;
        if (self.active != null) return error.FrameActive;
        const geometry = try render.Geometry.root(self.size, viewport);
        if (self.next_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        const serial = self.next_serial;
        self.next_serial += 1;
        self.active = serial;
        self.ready = false;
        return .{ .owner = self, .serial = serial, .geometry = geometry };
    }

    fn setClip(self: *Renderer, clip: ?render.Rect) Error!void {
        if (std.meta.eql(self.clip, clip)) return;
        const area = if (clip) |value| rect(value) else null;
        try check(sdl.SDL_SetRenderClipRect(self.renderer, if (area) |*value| value else null));
        self.clip = clip;
    }

    fn complete(self: *Renderer) Error!void {
        // Offscreen GPU RenderPresent explicitly submits the target work.
        // WaitForGPUIdle prevents comparing queue submission to completion.
        try check(sdl.SDL_RenderPresent(self.renderer));
        if (self.device) |d| try check(sdl.SDL_WaitForGPUIdle(d));
    }

    /// Diagnostic capture only, converted to XRGB; normalize the unused byte.
    pub fn capture(self: *Renderer, target: render.Target) Error!void {
        if (self.active != null) return error.FrameActive;
        if (self.failed) return error.SdlFailure;
        if (!self.ready) return error.InvalidStorage;
        try target.validate();
        if (target.width_px != self.size.width or target.height_px != self.size.height) return error.InvalidExtent;
        if (target.stride_bytes > std.math.maxInt(c_int)) return error.InvalidStride;
        try self.setClip(null);
        const pixels: *sdl.SDL_Surface = sdl.SDL_RenderReadPixels(self.renderer, null) orelse return failure();
        defer sdl.SDL_DestroySurface(pixels);
        if (pixels.w != @as(c_int, @intCast(self.size.width)) or pixels.h != @as(c_int, @intCast(self.size.height))) return error.InvalidExtent;
        try check(sdl.SDL_ConvertPixels(pixels.w, pixels.h, pixels.format, pixels.pixels, pixels.pitch, sdl.SDL_PIXELFORMAT_XRGB8888, target.pixels.ptr, @intCast(target.stride_bytes)));
        for (0..target.height_px) |y| {
            const row = target.pixels[y * target.stride_bytes ..][0 .. @as(usize, target.width_px) * 4];
            for (0..target.width_px) |x| {
                const pixel = row[x * 4 ..][0..4];
                std.mem.writeInt(u32, pixel, std.mem.readInt(u32, pixel, @import("builtin").cpu.arch.endian()) & 0xffffff, @import("builtin").cpu.arch.endian());
            }
        }
    }
};

/// Benchmark-only frame lease.
pub const Frame = struct {
    owner: *Renderer,
    serial: u64,
    geometry: render.Geometry,

    fn validate(self: Frame) render.Error!void {
        if (self.owner.active != self.serial) return error.StaleFrame;
    }

    /// Clear all pixels, including the letterbox.
    pub fn clear(self: Frame, color: render.Rgb) Error!void {
        try self.validate();
        try check(sdl.SDL_SetRenderDrawColor(self.owner.renderer, color.red, color.green, color.blue, 255));
        try check(sdl.SDL_RenderClear(self.owner.renderer));
    }

    /// Borrow the root canvas.
    pub fn canvas(self: Frame) Error!Canvas {
        try self.validate();
        return Canvas.init(self, self.geometry);
    }

    /// Complete native SDL rendering before reporting a frame.
    pub fn end(self: Frame) Error!void {
        try self.validate();
        try self.owner.complete();
        self.owner.ready = true;
        self.owner.active = null;
    }

    /// SDL cannot roll back queued commands. Poison the benchmark owner
    /// rather than retry or publish an incomplete frame.
    pub fn abort(self: Frame) render.Error!void {
        try self.validate();
        self.owner.failed = true;
        self.owner.active = null;
    }
};

/// Same geometry and painter inputs as the native Zoo, using SDL's own
/// floating destination, filter, blend and scissor rasterization.
pub const Canvas = struct {
    frame: Frame,
    viewport: render.Viewport,
    bounds: render.Rect,
    clip: ?render.Rect,
    physical_clip: ?render.Rect,

    fn init(frame: Frame, mapping: render.Geometry) Error!Canvas {
        const coverage = try mapping.project(frame.owner.size, .{ .x = 0, .y = 0, .width = @floatFromInt(mapping.bounds.width), .height = @floatFromInt(mapping.bounds.height) });
        return .{ .frame = frame, .viewport = mapping.viewport, .bounds = mapping.bounds, .clip = mapping.clip, .physical_clip = coverage };
    }

    fn geometry(self: Canvas) render.Geometry {
        return .{ .viewport = self.viewport, .bounds = self.bounds, .clip = self.clip };
    }

    /// Validate exact live owner before glyph uploads.
    pub fn validateOwner(self: Canvas, owner: *Renderer) Error!void {
        try self.frame.validate();
        if (self.frame.owner != owner) return error.WrongOwner;
    }

    /// Compose the shared nested geometry.
    pub fn child(self: Canvas, local: render.Rect) Error!Canvas {
        try self.frame.validate();
        return init(self.frame, try self.geometry().child(self.frame.owner.size, local));
    }

    /// Paint local canvas bounds.
    pub fn fill(self: Canvas, color: render.Rgb) Error!void {
        try self.fillRect(.{ .x = 0, .y = 0, .width = self.bounds.width, .height = self.bounds.height }, color);
    }

    /// Project a solid rectangle using shared exact physical coverage.
    pub fn fillRect(self: Canvas, local: render.Rect, color: render.Rgb) Error!void {
        try local.validate();
        try self.fillFractionalRect(render.FractionalRect.fromRect(local), color);
    }

    /// SDL performs the actual solid draw.
    pub fn fillFractionalRect(self: Canvas, local: render.FractionalRect, color: render.Rgb) Error!void {
        try self.frame.validate();
        const owner = self.frame.owner;
        const physical = (try self.geometry().project(owner.size, local)) orelse return;
        try owner.setClip(self.physical_clip);
        try check(sdl.SDL_SetRenderDrawColor(owner.renderer, color.red, color.green, color.blue, 255));
        const area = frect(physical);
        try check(sdl.SDL_RenderFillRect(owner.renderer, &area));
    }

    /// Draw retained colour via native SDL sampling.
    pub fn drawTexture(self: Canvas, handle: render.Texture, options: render.Sample) Error!void {
        try self.sample(handle, options, .{ .red = 255, .green = 255, .blue = 255 }, false);
    }

    /// Draw retained coverage via native SDL texture tint and alpha blend.
    pub fn drawTextureMask(self: Canvas, handle: render.Texture, options: render.Sample, tint: render.Rgb) Error!void {
        try self.sample(handle, options, tint, true);
    }

    fn sample(self: Canvas, handle: render.Texture, options: render.Sample, tint: render.Rgb, mask: bool) Error!void {
        try self.frame.validate();
        const owner = self.frame.owner;
        const resource = try owner.resources.lookup(handle);
        if ((resource.format == .alpha8) != mask) return error.FormatMismatch;
        const crop = try resource.extent.crop(options.source);
        const projection = (try self.geometry().samplingProjection(owner.size, options.destination)) orelse return;
        if (options.opacity == 0) return;
        try owner.setClip(self.physical_clip);
        if (!std.meta.eql(resource.tint, tint)) {
            try check(sdl.SDL_SetTextureColorMod(resource.texture, tint.red, tint.green, tint.blue));
            resource.tint = tint;
        }
        if (resource.opacity != options.opacity) {
            try check(sdl.SDL_SetTextureAlphaMod(resource.texture, options.opacity));
            resource.opacity = options.opacity;
        }
        if (resource.filter != options.filter) {
            try check(sdl.SDL_SetTextureScaleMode(resource.texture, if (options.filter == .linear) sdl.SDL_SCALEMODE_LINEAR else sdl.SDL_SCALEMODE_NEAREST));
            resource.filter = options.filter;
        }
        const viewport = projection.viewport;
        const sx = @as(f64, @floatFromInt(viewport.physical.width)) / @as(f64, @floatFromInt(viewport.logical.width));
        const sy = @as(f64, @floatFromInt(viewport.physical.height)) / @as(f64, @floatFromInt(viewport.logical.height));
        const dst: sdl.SDL_FRect = .{
            .x = @floatCast(@as(f64, @floatFromInt(viewport.physical.x)) + projection.absolute.x * sx),
            .y = @floatCast(@as(f64, @floatFromInt(viewport.physical.y)) + projection.absolute.y * sy),
            .w = @floatCast(projection.absolute.width * sx),
            .h = @floatCast(projection.absolute.height * sy),
        };
        const src = frect(crop);
        try check(sdl.SDL_RenderTexture(owner.renderer, resource.texture, &src, &dst));
    }
};
