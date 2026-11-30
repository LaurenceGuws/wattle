//! Private cleared-frame recorder. UI composes through the exact geometry
//! and retained identities; the owner submits once and captures separately.
const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");

const Active = struct {
    serial: u64,
    viewport: render.Viewport,
    background: ?render.Rgb = null,
    failed: bool = false,
};

const State = struct {
    allocator: std.mem.Allocator,
    gpu: *vulkan.Offscreen,
    commands: []vulkan.Command,
    destinations: []vulkan.LogicalDestination,
    retired: []?render.Texture,
    retirement_count: usize = 0,
    used: usize = 0,
    next_serial: u64 = 1,
    active: ?Active = null,
    pending_serial: ?u64 = null,

    fn requireIdle(self: *State) vulkan.Error!void {
        if (self.pending_serial != null) return error.GpuBusy;
        try self.gpu.requireIdle();
    }

    fn metadata(self: *State, texture: render.Texture) render.Error!vulkan.Offscreen.TextureInfo {
        const info = try self.gpu.textureInfo(texture);
        std.debug.assert(texture.slot < self.retired.len);
        if (self.retired[texture.slot] != null) return error.StaleTexture;
        return info;
    }

    fn revoke(self: *State, texture: render.Texture) void {
        std.debug.assert(self.retired[texture.slot] == null);
        self.retired[texture.slot] = texture;
        self.retirement_count += 1;
    }

    fn drain(self: *State) vulkan.Error!void {
        if (self.retirement_count == 0) return;
        for (self.retired) |*slot| {
            const texture = slot.* orelse continue;
            try self.gpu.destroyTexture(texture);
            slot.* = null;
            self.retirement_count -= 1;
        }
        std.debug.assert(self.retirement_count == 0);
    }

    fn append(self: *State, command: vulkan.Command) vulkan.Error!void {
        if (self.active.?.background == null) return error.ImageUnavailable;
        if (self.used == self.commands.len) return error.CommandBudget;
        self.commands[self.used] = command;
        self.used += 1;
    }
};

/// Private renderer specialization with an independently replaceable target.
/// Retired textures remain physically resident until queued work retires.
// zig-audit: acknowledge opaque_type
// reason: The frame recorder owns unique fixed-capacity storage and one GPU owner.
pub const Renderer = opaque {
    fn state(self: *Renderer) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: The original allocation is exactly State.
        // zig-audit: acknowledge align_cast
        // reason: The original allocation guarantees alignment.
        return @ptrCast(@alignCast(self));
    }

    /// Reserve command and retirement storage once. No display or CPU target.
    pub fn init(allocator: std.mem.Allocator, options: vulkan.Options) vulkan.Error!*Renderer {
        if (options.mapping_coordinates == 0 or !options.composite) return error.MappingUnavailable;
        const gpu = try vulkan.Offscreen.init(allocator, options);
        errdefer gpu.deinit() catch |err| std.debug.panic("constructor retirement: {t}", .{err});
        const impl = try allocator.create(State);
        errdefer allocator.destroy(impl);
        const commands = try allocator.alloc(vulkan.Command, options.max_commands);
        errdefer allocator.free(commands);
        const destinations = try allocator.alloc(vulkan.LogicalDestination, options.max_commands);
        errdefer allocator.free(destinations);
        const retired = try allocator.alloc(?render.Texture, options.max_textures);
        @memset(retired, null);
        impl.* = .{ .allocator = allocator, .gpu = gpu, .commands = commands, .destinations = destinations, .retired = retired };
        // zig-audit: acknowledge ptr_cast
        // reason: Hide the uniquely owned State.
        return @ptrCast(impl);
    }

    /// End all borrows and retire the GPU owner. Timeout leaves it live.
    pub fn deinit(self: *Renderer) vulkan.Error!void {
        const impl = self.state();
        try impl.gpu.deinit();
        const allocator = impl.allocator;
        allocator.free(impl.retired);
        allocator.free(impl.destinations);
        allocator.free(impl.commands);
        allocator.destroy(impl);
    }

    /// Current physical extent; no host storage is implied.
    pub fn extent(self: *Renderer) render.Extent {
        return self.state().gpu.targetExtent();
    }

    /// Replace an idle target without revoking retained textures. An
    /// active lease or unobserved submission must be retired first.
    pub fn resize(self: *Renderer, size: render.Extent) vulkan.Error!void {
        const impl = self.state();
        if (impl.active != null) return error.FrameActive;
        try impl.requireIdle();
        try impl.gpu.resize(size);
    }

    /// Actual retained payload, including deferred physical retirements.
    pub fn usage(self: *Renderer) render.Usage {
        const allocations = self.state().gpu.info();
        return .{ .textures = allocations.texture_count, .texture_bytes = allocations.texture_payload_bytes };
    }

    /// Actual GPU allocation requirements, not driver heaps.
    pub fn info(self: *Renderer) vulkan.Info {
        return self.state().gpu.info();
    }

    /// Copy an immutable source into a newly admitted image. Cold glyph
    /// uploads are permitted while recording, before the draw submission.
    pub fn createTexture(self: *Renderer, source: render.PixelView) vulkan.Error!render.Texture {
        const impl = self.state();
        try source.validate();
        try impl.requireIdle();
        if (impl.active) |active| {
            if (active.failed) return error.BackendFailed;
        } else try impl.drain();
        const texture = try impl.gpu.allocateTexture(source.extent, source.format);
        errdefer impl.revoke(texture);
        impl.gpu.updateTexture(texture, .{ .x = 0, .y = 0 }, source) catch |err| {
            if (impl.active) |*active| active.failed = true;
            return err;
        };
        return texture;
    }

    /// Replace texture pixels between frames, never underneath a recorded
    /// command that has yet to consume its source.
    pub fn updateTexture(self: *Renderer, texture: render.Texture, origin: render.Offset, source: render.PixelView) vulkan.Error!void {
        const impl = self.state();
        // zig-audit: acknowledge discard
        // reason: Validate the logical identity before updating raw GPU storage.
        _ = try impl.metadata(texture);
        if (impl.active != null) return error.FrameActive;
        try impl.requireIdle();
        try impl.gpu.updateTexture(texture, origin, source);
    }

    /// Revoke the logical handle immediately. Physical retirement is
    /// deferred until no recorded command can access the allocation.
    pub fn destroyTexture(self: *Renderer, texture: render.Texture) render.Error!void {
        const impl = self.state();
        // zig-audit: acknowledge discard
        // reason: Validate the exact owner and generation before revocation.
        _ = try impl.metadata(texture);
        impl.revoke(texture);
    }

    /// Admit a cleared-frame lease on the owner's current GPU extent.
    /// No host pixel target or implicit readback is required.
    pub fn begin(self: *Renderer, viewport: ?render.Viewport) vulkan.Error!Frame {
        const impl = self.state();
        if (impl.active != null) return error.FrameActive;
        const geometry = try render.Geometry.root(impl.gpu.targetExtent(), viewport);
        if (impl.next_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        try impl.requireIdle();
        try impl.drain();
        const serial = impl.next_serial;
        impl.next_serial += 1;
        impl.used = 0;
        impl.active = .{ .serial = serial, .viewport = geometry.viewport };
        return .{ .owner = self, .owner_identity = impl.gpu.identity(), .serial = serial };
    }

    /// Explicit diagnostic readback, never part of frame completion.
    pub fn capture(self: *Renderer, target: render.Target) vulkan.Error!void {
        const impl = self.state();
        if (impl.active != null) return error.FrameActive;
        try impl.requireIdle();
        try impl.gpu.readback(target);
    }

    /// Explicitly recover a timed-out synchronous operation after its
    /// frame lease has been aborted. Async submissions have their own
    /// exact token and cannot be consumed through this operation.
    pub fn recover(self: *Renderer) vulkan.Error!void {
        const impl = self.state();
        if (impl.active != null) return error.FrameActive;
        if (impl.pending_serial != null) return error.GpuBusy;
        try impl.gpu.wait();
        try impl.gpu.requireIdle();
        try impl.drain();
    }
};

/// Exact live frame lease; queued command borrows do not outlive its owner.
pub const Frame = struct {
    owner: *Renderer,
    owner_identity: u64,
    serial: u64,

    fn live(self: Frame) render.Error!*State {
        const impl = self.owner.state();
        if (self.owner_identity != impl.gpu.identity()) return error.WrongOwner;
        const active = impl.active orelse return error.StaleFrame;
        if (active.serial != self.serial) return error.StaleFrame;
        return impl;
    }

    fn recording(self: Frame) vulkan.Error!*State {
        const impl = try self.live();
        if (impl.active.?.failed) return error.BackendFailed;
        return impl;
    }

    /// Borrow the exact live viewport.
    pub fn canvas(self: Frame) vulkan.Error!Canvas {
        const impl = try self.recording();
        return Canvas.fromGeometry(self, try render.Geometry.root(impl.gpu.targetExtent(), impl.active.?.viewport));
    }

    /// Start from a complete clear, discarding previously queued draws.
    pub fn clear(self: Frame, color: render.Rgb) vulkan.Error!void {
        const impl = try self.recording();
        impl.used = 0;
        impl.active.?.background = color;
    }

    fn queueRecorded(self: Frame) vulkan.Error!*State {
        const impl = try self.recording();
        errdefer impl.active.?.failed = true;
        const background = impl.active.?.background orelse return error.ImageUnavailable;
        try impl.gpu.submitDraw(background, impl.commands[0..impl.used]);
        return impl;
    }

    /// Submit once, wait for its exact fence, then drain revoked textures.
    /// On failure abort the lease; a pending GPU submission remains owned.
    pub fn end(self: Frame) vulkan.Error!void {
        const impl = try self.queueRecorded();
        errdefer impl.active.?.failed = true;
        try impl.gpu.wait();
        try impl.drain();
        impl.used = 0;
        impl.active = null;
    }

    /// Submit once without waiting and consume the recording lease.
    /// The returned token owns completion of this exact submission.
    /// On admission/queue failure the failed lease still needs abort.
    pub fn submit(self: Frame) vulkan.Error!Submission {
        const impl = try self.queueRecorded();
        std.debug.assert(impl.pending_serial == null);
        impl.pending_serial = self.serial;
        impl.used = 0;
        impl.active = null;
        return .{ .owner = self.owner, .owner_identity = self.owner_identity, .serial = self.serial };
    }

    /// Discard unsubmitted commands or close a failed lease. Does not
    /// conceal a submission failure or retry work.
    pub fn abort(self: Frame) render.Error!void {
        const impl = try self.live();
        impl.used = 0;
        impl.active = null;
    }
};

/// Copyable identity of one pending submission, not an extra ownership
/// pin. Successful completion consumes all copies. Caller serializes
/// access and keeps the renderer live; no compositor release is implied.
pub const Submission = struct {
    owner: *Renderer,
    owner_identity: u64,
    serial: u64,

    fn live(self: Submission) vulkan.Error!*State {
        const impl = self.owner.state();
        if (self.owner_identity != impl.gpu.identity()) return error.WrongOwner;
        if (impl.pending_serial != self.serial) return error.StaleFrame;
        return impl;
    }

    fn retire(self: Submission, blocking: bool) vulkan.Error!bool {
        const impl = try self.live();
        if (blocking) {
            try impl.gpu.wait();
        } else if (!try impl.gpu.poll()) return false;
        try impl.gpu.requireIdle();
        try impl.drain();
        impl.pending_serial = null;
        return true;
    }

    /// Nonblocking fence observation; false leaves the same token live.
    pub fn poll(self: Submission) vulkan.Error!bool {
        return self.retire(false);
    }

    /// Wait up to the owner's bounded fence deadline, then retire revoked
    /// textures. Timeout leaves the token live for a subsequent attempt.
    pub fn wait(self: Submission) vulkan.Error!void {
        const retired = try self.retire(true);
        std.debug.assert(retired);
    }
};

/// Retained-only logical Canvas specialization for the private GPU recorder.
pub const Canvas = struct {
    frame: Frame,
    viewport: render.Viewport,
    bounds: render.Rect,
    clip: ?render.Rect,

    fn fromGeometry(frame: Frame, mapping: render.Geometry) Canvas {
        return .{ .frame = frame, .viewport = mapping.viewport, .bounds = mapping.bounds, .clip = mapping.clip };
    }

    fn geometry(self: Canvas) render.Geometry {
        return .{ .viewport = self.viewport, .bounds = self.bounds, .clip = self.clip };
    }

    fn validated(self: Canvas) vulkan.Error!*State {
        const impl = try self.frame.recording();
        if (!std.meta.eql(self.viewport, impl.active.?.viewport)) return error.InvalidGeometry;
        try self.geometry().validate(impl.gpu.targetExtent());
        return impl;
    }

    /// Validate lease, geometry and exact retained owner.
    pub fn validateOwner(self: Canvas, owner: *Renderer) vulkan.Error!void {
        // zig-audit: acknowledge discard
        // reason: Validate without retaining a mutable State borrow.
        _ = try self.validated();
        if (self.frame.owner != owner) return error.WrongOwner;
    }

    /// Derive a child without mutating the parent or its clip.
    pub fn child(self: Canvas, local: render.Rect) vulkan.Error!Canvas {
        const impl = try self.validated();
        return fromGeometry(self.frame, try self.geometry().child(impl.gpu.targetExtent(), local));
    }

    /// Fill the visible local bounds.
    pub fn fill(self: Canvas, color: render.Rgb) vulkan.Error!void {
        try self.fillRect(.{ .x = 0, .y = 0, .width = self.bounds.width, .height = self.bounds.height }, color);
    }

    /// Fill a local integer rectangle.
    pub fn fillRect(self: Canvas, local: render.Rect, color: render.Rgb) vulkan.Error!void {
        try local.validate();
        try self.fillFractionalRect(render.FractionalRect.fromRect(local), color);
    }

    /// Project exact fractional coverage and retain painter order.
    pub fn fillFractionalRect(self: Canvas, local: render.FractionalRect, color: render.Rgb) vulkan.Error!void {
        const impl = try self.validated();
        const rect = (try self.geometry().project(impl.gpu.targetExtent(), local)) orelse return;
        try impl.append(.{ .fill = .{ .rect = rect, .color = color } });
    }

    /// Record one retained colour texture.
    pub fn drawTexture(self: Canvas, texture: render.Texture, options: render.Sample) vulkan.Error!void {
        try self.sample(texture, options, .{ .red = 255, .green = 255, .blue = 255 }, false);
    }

    /// Record one tinted retained coverage texture.
    pub fn drawTextureMask(self: Canvas, texture: render.Texture, options: render.Sample, tint: render.Rgb) vulkan.Error!void {
        try self.sample(texture, options, tint, true);
    }

    fn sample(self: Canvas, texture: render.Texture, options: render.Sample, tint: render.Rgb, mask: bool) vulkan.Error!void {
        const impl = try self.validated();
        const metadata = try impl.metadata(texture);
        if (!metadata.ready) return error.TextureUnavailable;
        if ((metadata.format == .alpha8) != mask) return error.FormatMismatch;
        const crop = try metadata.extent.crop(options.source);
        const geometry_ = self.geometry();
        if (try geometry_.samplingProjection(impl.gpu.targetExtent(), options.destination) == null or options.opacity == 0) return;
        if (impl.used == impl.commands.len) return error.CommandBudget;
        const destination = &impl.destinations[impl.used];
        destination.* = .{ .geometry = geometry_, .rect = options.destination };
        try impl.append(.{ .sample = .{ .texture = texture, .source = crop, .destination = .{ .logical = destination }, .filter = options.filter, .opacity = options.opacity, .tint = tint } });
    }
};

test "recorded texture revocation protects earlier draws and rejects new use" {
    const extent: render.Extent = .{ .width = 4, .height = 1 };
    const allocator = std.testing.allocator;
    const owner = try Renderer.init(allocator, .{
        .extent = extent,
        .max_commands = 4,
        .max_textures = 2,
        .max_texture_bytes = 4,
        .mapping_coordinates = 32,
        .max_allocation_bytes = 1024 * 1024,
        .composite = true,
    });
    defer owner.deinit() catch |err| std.debug.panic("test owner retirement: {t}", .{err});
    const red = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const green = try render.PixelView.init(&.{ 0, 255, 0, 255 }, .{
        .extent = red.extent,
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const a = try owner.createTexture(red);
    var bytes: [16]u8 = @splat(0x4d);
    const target = try render.Target.init(&bytes, .{ .width_px = 4, .height_px = 1, .stride_bytes = 16, .max_bytes = 16 });
    const frame = try owner.begin(null);
    const canvas = try frame.canvas();
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    try frame.clear(black);
    const left: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 2, .height = 1 }, .filter = .linear };
    try canvas.drawTexture(a, left);
    try std.testing.expectError(error.FrameActive, owner.updateTexture(a, .{ .x = 0, .y = 0 }, green));
    try owner.destroyTexture(a);
    try std.testing.expectError(error.StaleTexture, canvas.drawTexture(a, left));
    try std.testing.expectError(error.StaleTexture, owner.destroyTexture(a));
    const b = try owner.createTexture(green);
    try std.testing.expectError(error.TextureLimit, owner.createTexture(red));
    var right = left;
    right.destination.x = 2;
    try canvas.drawTexture(b, right);
    try frame.end();
    try std.testing.expectEqual(@as(u32, 1), owner.usage().textures);
    try std.testing.expectError(error.StaleFrame, canvas.drawTexture(b, left));
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0x4d))), &bytes);
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0, 0, 0, 255, 0, 0, 255, 0, 0, 0, 255, 0, 0 }, &bytes);
    const c = try owner.createTexture(red);
    try std.testing.expectEqual(a.slot, c.slot);
    try std.testing.expect(a.generation != c.generation);
    const second = try owner.begin(null);
    try second.clear(black);
    try (try second.canvas()).drawTexture(c, left);
    try owner.destroyTexture(c);
    try second.abort();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0, 0, 0, 255, 0, 0, 255, 0, 0, 0, 255, 0, 0 }, &bytes);
    const third = try owner.begin(null);
    try std.testing.expectEqual(@as(u32, 1), owner.usage().textures);
    try third.clear(black);
    try third.end();
    try owner.destroyTexture(b);
}

test "recorded command refusal and exact owner validation" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 1, .height = 1 };
    const options: vulkan.Options = .{
        .extent = extent,
        .max_commands = 1,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 2,
        .max_allocation_bytes = 1024 * 1024,
        .composite = true,
    };
    const owner = try Renderer.init(allocator, options);
    defer owner.deinit() catch |err| std.debug.panic("test retirement: {t}", .{err});
    const other = try Renderer.init(allocator, options);
    defer other.deinit() catch |err| std.debug.panic("test retirement: {t}", .{err});
    var bytes: [4]u8 = @splat(0x4d);
    const target = try render.Target.init(&bytes, .{ .width_px = 1, .height_px = 1, .stride_bytes = 4, .max_bytes = 4 });
    const frame = try owner.begin(null);
    const canvas = try frame.canvas();
    const color: render.Rgb = .{ .red = 11, .green = 19, .blue = 31 };
    try std.testing.expectError(error.WrongOwner, canvas.validateOwner(other));
    try std.testing.expectError(error.ImageUnavailable, canvas.fill(color));
    try frame.clear(color);
    try canvas.fill(color);
    try std.testing.expectError(error.CommandBudget, canvas.fill(color));
    try frame.clear(color);
    try canvas.fill(color);
    try frame.end();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &.{ 31, 19, 11, 0 }, &bytes);
}

test "recorder constructor rolls back every bounded host allocation" {
    const options: vulkan.Options = .{
        .extent = .{ .width = 2, .height = 1 },
        .max_commands = 2,
        .max_textures = 2,
        .max_texture_bytes = 4,
        .mapping_coordinates = 16,
        .max_allocation_bytes = 1024 * 1024,
        .composite = true,
    };
    // Raw state, registry, preparation; recorder state, commands,
    // destinations and deferred retirement storage.
    for (0..7) |index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        try std.testing.expectError(error.OutOfMemory, Renderer.init(failing.allocator(), options));
    }
}

test "refused recorded submission closes only by abort and preserves last capture" {
    const owner = try Renderer.init(std.testing.allocator, .{
        .extent = .{ .width = 2, .height = 1 },
        .max_commands = 2,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 2,
        .max_allocation_bytes = 1024 * 1024,
        .composite = true,
    });
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const texture = try owner.createTexture(source);
    var bytes: [8]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 2, .height_px = 1, .stride_bytes = 8, .max_bytes = 8 });
    const first = try owner.begin(null);
    const prior: render.Rgb = .{ .red = 3, .green = 5, .blue = 7 };
    try first.clear(prior);
    try first.end();
    try owner.capture(target);
    const before = bytes;
    const second = try owner.begin(null);
    try second.clear(.{ .red = 0, .green = 0, .blue = 0 });
    const canvas = try second.canvas();
    try canvas.drawTexture(texture, .{ .destination = .{ .x = 0, .y = 0, .width = 2, .height = 1 }, .filter = .linear });
    try std.testing.expectError(error.MappingBudget, second.end());
    try std.testing.expectError(error.BackendFailed, second.end());
    try std.testing.expectError(error.BackendFailed, canvas.fill(prior));
    try second.abort();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &before, &bytes);
    const third = try owner.begin(null);
    try third.clear(prior);
    try third.end();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &before, &bytes);
}

test "submission owns the pending frame and revoked resources until observed completion" {
    const allocator = std.testing.allocator;
    const extent_: render.Extent = .{ .width = 7, .height = 3 };
    const options: vulkan.Options = .{
        .extent = extent_,
        .max_commands = 4,
        .max_textures = 2,
        .max_texture_bytes = 4,
        .mapping_coordinates = 64,
        .max_allocation_bytes = 1024 * 1024,
        .composite = true,
    };
    const owner = try Renderer.init(allocator, options);
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const other = try Renderer.init(allocator, options);
    defer other.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    try std.testing.expectEqual(extent_, owner.extent());
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const texture = try owner.createTexture(source);
    const first = try owner.begin(null);
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const green: render.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    try first.clear(black);
    const canvas = try first.canvas();
    try canvas.drawTexture(texture, .{
        .destination = .{ .x = 0, .y = 0, .width = 7, .height = 3 },
        .filter = .linear,
    });
    const submitted = try first.submit();
    try std.testing.expectError(error.StaleFrame, first.end());
    try std.testing.expectError(error.StaleFrame, canvas.fill(green));
    var bytes: [3 * (7 * 4 + 3) + 2]u8 = @splat(0x55);
    const target = try render.Target.init(&bytes, .{
        .width_px = 7,
        .height_px = 3,
        .stride_bytes = 31,
        .max_bytes = 93,
    });
    // The hardware may have signaled already; owner authority remains
    // pending until the exact token observes the fence.
    try std.testing.expectError(error.GpuBusy, owner.begin(null));
    try std.testing.expectError(error.GpuBusy, owner.createTexture(source));
    try std.testing.expectError(error.GpuBusy, owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source));
    try std.testing.expectError(error.GpuBusy, owner.capture(target));
    try std.testing.expectError(error.GpuBusy, owner.recover());
    try std.testing.expectEqualSlices(u8, &(@as([bytes.len]u8, @splat(0x55))), &bytes);
    try owner.destroyTexture(texture);
    try std.testing.expectError(error.StaleTexture, owner.destroyTexture(texture));
    try std.testing.expectEqual(@as(u32, 1), owner.usage().textures);
    var foreign = submitted;
    foreign.owner = other;
    try std.testing.expectError(error.WrongOwner, foreign.poll());
    var forged = submitted;
    forged.serial += 1;
    try std.testing.expectError(error.StaleFrame, forged.wait());
    if (!try submitted.poll()) {
        try std.testing.expectError(error.GpuBusy, owner.begin(null));
        try submitted.wait();
    }
    try std.testing.expectError(error.StaleFrame, submitted.poll());
    try std.testing.expectEqual(@as(u32, 0), owner.usage().textures);
    try owner.capture(target);
    for (0..3) |row| {
        for (0..7) |x| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, bytes[row * 31 + x * 4 ..][0..4]);
        try std.testing.expectEqualSlices(u8, &.{ 0x55, 0x55, 0x55 }, bytes[row * 31 + 28 ..][0..3]);
    }
    try std.testing.expectEqualSlices(u8, &.{ 0x55, 0x55 }, bytes[93..]);
    const replacement = try owner.createTexture(source);
    try std.testing.expectEqual(texture.slot, replacement.slot);
    try std.testing.expect(texture.generation != replacement.generation);
    const second = try owner.begin(null);
    try second.clear(green);
    const next = try second.submit();
    try std.testing.expectError(error.StaleFrame, submitted.wait());
    try std.testing.expectError(error.GpuBusy, owner.begin(null));
    try next.wait();
    try owner.capture(target);
    for (0..3) |row| {
        for (0..7) |x| try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0 }, bytes[row * 31 + x * 4 ..][0..4]);
    }
}

test "renderer destruction drains an outstanding submitted frame" {
    const owner = try Renderer.init(std.testing.allocator, .{
        .extent = .{ .width = 16, .height = 16 },
        .max_commands = 2,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 64,
        .max_allocation_bytes = 1024 * 1024,
        .composite = true,
    });
    errdefer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const frame = try owner.begin(null);
    try frame.clear(.{ .red = 11, .green = 22, .blue = 33 });
    // zig-audit: acknowledge discard
    // reason: Owner destruction is explicitly the terminal retirement path.
    _ = try frame.submit();
    try owner.deinit();
}

test "resize requires exact submission retirement and keeps recorded owner identities" {
    const owner = try Renderer.init(std.testing.allocator, .{
        .extent = .{ .width = 2, .height = 1 },
        .max_commands = 2,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 64,
        .composite = true,
        .max_allocation_bytes = 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const texture = try owner.createTexture(source);
    const first = try owner.begin(null);
    const ink: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    try first.clear(ink);
    const canvas = try first.canvas();
    const extent: render.Extent = .{ .width = 5, .height = 3 };
    try std.testing.expectError(error.FrameActive, owner.resize(extent));
    const submission = try first.submit();
    try std.testing.expectError(error.GpuBusy, owner.resize(extent));
    try std.testing.expectError(error.GpuBusy, owner.resize(owner.extent()));
    try submission.wait();
    try owner.resize(extent);
    try std.testing.expectError(error.StaleFrame, canvas.fill(ink));
    try std.testing.expectError(error.StaleFrame, submission.poll());
    var pixels: [5 * 3 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = 5, .height_px = 3, .stride_bytes = 20, .max_bytes = pixels.len });
    try std.testing.expectError(error.ImageUnavailable, owner.capture(target));
    const frame = try owner.begin(null);
    try frame.clear(ink);
    try (try frame.canvas()).drawTexture(texture, .{ .destination = render.FractionalRect.fromRect(extent.bounds()), .filter = .nearest });
    try frame.end();
    try owner.capture(target);
    for (0..15) |index| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, pixels[index * 4 ..][0..4]);
}
