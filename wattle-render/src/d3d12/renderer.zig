//! Direct3D 12 raster ownership. One shared device and independently fenced
//! targets. One ordered raster compositor owns fill and sampled drawing.
const std = @import("std");
const render = @import("wattle_render");
const abi = @import("d3d12_abi");
const driver = @import("device.zig");
const targets = @import("target.zig");
const commands = @import("commands.zig");
const textures = @import("textures.zig");

/// Native and shared geometry failures, plus exact frame and budget admission.
pub const Error = targets.Error || commands.Error || textures.Error || std.mem.Allocator.Error || error{
    InvalidLimits,
    TargetLimit,
    TargetsLive,
    FrameRequired,
    LoadRequired,
    ImageUnavailable,
};

/// Positive caller-owned command and target storage budgets. Capture storage
/// is acquired only on request, with one outstanding capture per renderer.
pub const Limits = struct {
    max_targets: u32,
    max_side: u32,
    max_target_bytes: u64,
    max_total_target_bytes: u64,
    max_readback_bytes: u64,
    max_commands: u32,
    max_coordinates: u32,
    max_tile_references: u32,
    max_frame_bytes: u64,
    textures: render.Limits = .{ .max_textures = 0, .max_texture_bytes = 0, .max_total_texture_bytes = 0 },
};

/// Explicit physical adapter selection; no automatic software fallback.
pub const Options = struct { adapter_index: u32, limits: Limits };

/// Exact distinct target occurrence, scoped to the owning renderer.
pub const TargetId = struct { occurrence: render.Texture };

/// Borrowed native resources for a caller-owned DXGI swapchain.
pub const BackbufferResource = abi.ID3D12Resource;
/// Native handles remain borrowed for the renderer's lifetime.
pub const PresentationHandles = struct {
    factory: *abi.IDXGIFactory4,
    device: *abi.ID3D12Device,
    queue: *abi.ID3D12CommandQueue,
};

const Table = render.texture_registry.Table(targets.Target);
const Load = union(enum) { clear: render.Rgb, preserve };

const Active = struct {
    serial: u64,
    id: TargetId,
    geometry: render.Geometry,
    load: ?Load = null,
    recording: commands.Recording = .{},
};

const State = struct {
    allocator: std.mem.Allocator,
    limits: Limits,
    device: driver.Device,
    targets: Table,
    scratch: commands.Scratch,
    textures: textures.Pool,
    allocated: u64 = 0,
    active: ?Active = null,
    capture_target: ?TargetId = null,
    next_frame: u64 = 1,

    fn lookup(self: *State, id: TargetId) Error!*targets.Target {
        return self.targets.lookup(id.occurrence);
    }

    fn idle(self: *const State) Error!void {
        if (self.active != null) return error.FrameActive;
    }
};

/// One caller-serialized renderer. The opaque allocation prevents mutation
/// of the native resources, target registry and active frame lease.
// zig-audit: acknowledge opaque_type
// reason: Enforce exact renderer and target ownership through the methods.
pub const Renderer = opaque {
    fn state(self: *Renderer) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: Renderer denotes the exact stable State allocated by init.
        // zig-audit: acknowledge align_cast
        // reason: The originating State allocation guarantees alignment.
        return @ptrCast(@alignCast(self));
    }

    /// Admit the selected hardware adapter and exact slot/command capacities.
    pub fn init(allocator: std.mem.Allocator, options: Options) Error!*Renderer {
        const limits = options.limits;
        if (limits.max_targets == 0 or limits.max_targets > 256 or limits.max_side == 0 or limits.max_side > 8192 or
            limits.max_target_bytes < 4 or limits.max_total_target_bytes < limits.max_target_bytes or limits.max_commands == 0 or limits.max_commands > 65535 or
            limits.max_coordinates > 16 * 1024 * 1024 or limits.max_tile_references == 0 or limits.max_tile_references > 16 * 1024 * 1024 or
            limits.max_frame_bytes < 65536 or limits.max_frame_bytes > 256 * 1024 * 1024)
            return error.InvalidLimits;
        const impl = try allocator.create(State);
        errdefer allocator.destroy(impl);
        const table = try Table.init(allocator, limits.max_targets);
        errdefer table.deinit(allocator);
        const scratch = try commands.Scratch.init(allocator, limits.max_commands, limits.max_coordinates, limits.max_tile_references);
        errdefer scratch.deinit(allocator);
        const pool = try textures.Pool.init(allocator, limits.textures);
        errdefer pool.deinit(allocator);
        const device = try driver.Device.init(options.adapter_index, limits.max_targets);
        impl.* = .{ .allocator = allocator, .limits = limits, .device = device, .targets = table, .scratch = scratch, .textures = pool };
        // zig-audit: acknowledge ptr_cast
        // reason: Hide the stable State allocation and mutable native handles.
        return @ptrCast(impl);
    }

    /// Retire only after all target lifetimes and recordings are retired.
    pub fn deinit(self: *Renderer) Error!void {
        const impl = self.state();
        try impl.idle();
        for (impl.targets.slots) |slot| if (slot != null) return error.TargetsLive;
        impl.textures.reap(&impl.device);
        if (impl.textures.usage.textures != 0) return error.TexturesLive;
        std.debug.assert(impl.allocated == 0 and impl.capture_target == null);
        const allocator = impl.allocator;
        impl.textures.deinit(allocator);
        impl.scratch.deinit(allocator);
        impl.device.deinit();
        impl.targets.deinit(allocator);
        allocator.destroy(impl);
    }

    /// Borrow native handles for external presentation integration. The
    /// caller must retire swapchains before destroying this renderer.
    pub fn presentationHandles(self: *Renderer) PresentationHandles {
        const device = &self.state().device;
        return .{ .factory = device.factory, .device = device.device, .queue = device.queue };
    }

    /// Actual admitted driver-reflected target allocation bytes.
    pub fn targetBytes(self: *Renderer) u64 {
        return self.state().allocated;
    }

    /// Exact retained texture payload and slot inventory.
    pub fn usage(self: *Renderer) render.Usage {
        return self.state().textures.usage;
    }

    /// Actual driver-reflected shared texture arena allocation.
    pub fn textureBytes(self: *Renderer) u64 {
        const buffer = self.state().textures.buffer orelse return 0;
        return buffer.allocation;
    }

    /// Actual live target-owned frame-upload allocations.
    pub fn frameBytes(self: *Renderer) u64 {
        var bytes: u64 = 0;
        for (self.state().targets.slots) |slot| {
            if (slot) |target| if (target.frame_upload) |buffer| {
                bytes += buffer.allocation;
            };
        }
        return bytes;
    }

    /// Actual temporary preserved-image allocations for pending targets.
    pub fn preserveBytes(self: *Renderer) u64 {
        var bytes: u64 = 0;
        for (self.state().targets.slots) |slot| {
            if (slot) |target| if (target.prior) |buffer| {
                bytes += buffer.allocation;
            };
        }
        return bytes;
    }

    /// Admit a tightly packed retained texture into the shared arena.
    pub fn createTexture(self: *Renderer, source: render.PixelView) Error!render.Texture {
        const impl = self.state();
        if (impl.active == null) impl.textures.reap(&impl.device);
        return impl.textures.create(&impl.device, source);
    }

    /// Update a completed texture's exact contained subregion.
    pub fn updateTexture(self: *Renderer, handle: render.Texture, origin: render.Offset, source: render.PixelView) Error!void {
        const impl = self.state();
        try impl.idle();
        try impl.textures.update(&impl.device, handle, origin, source);
    }

    /// Revoke a handle immediately; recordings and GPU work retain its
    /// storage until their exact use completes.
    pub fn destroyTexture(self: *Renderer, handle: render.Texture) Error!void {
        const impl = self.state();
        try impl.textures.destroy(&impl.device, handle, impl.active != null);
    }

    /// Admit an independent offscreen RGBA8 target.
    pub fn createTarget(self: *Renderer, extent: render.Extent) Error!TargetId {
        return self.admitTarget(extent, null);
    }

    /// Acquire a reference to a same-device swapchain buffer at PRESENT.
    /// The caller can queue Present after submit; queue order covers rendering.
    /// Retirement of the receipt and DXGI acquisition govern buffer reuse.
    /// Capture a backbuffer before handing its contents to Present.
    pub fn adoptTarget(self: *Renderer, extent: render.Extent, resource: *BackbufferResource) Error!TargetId {
        return self.admitTarget(extent, resource);
    }

    fn admitTarget(self: *Renderer, extent: render.Extent, external: ?*BackbufferResource) Error!TargetId {
        const impl = self.state();
        try impl.idle();
        try extent.validate();
        if (extent.width > impl.limits.max_side or extent.height > impl.limits.max_side) return error.InvalidExtent;
        const remaining = @min(impl.limits.max_target_bytes, impl.limits.max_total_target_bytes - impl.allocated);
        if (@as(u64, extent.width) * extent.height * 4 > remaining) return error.TargetBudget;
        if (impl.device.lost()) return error.DeviceLost;
        if (external) |resource| {
            const identity = try targets.resourceIdentity(resource);
            for (impl.targets.slots) |slot| {
                if (slot) |target| if (target.identity == identity) return error.AliasedStorage;
            }
        }
        const handle = impl.targets.next() catch |err| switch (err) {
            error.TextureLimit => return error.TargetLimit,
            else => return err,
        };
        const target = try targets.Target.init(&impl.device, extent, handle.slot, handle.generation, remaining, external);
        impl.targets.insert(handle, target);
        impl.allocated += target.allocation;
        return .{ .occurrence = handle };
    }

    /// Retire an idle target. Removed devices cannot execute pending work.
    pub fn destroyTarget(self: *Renderer, id: TargetId) Error!void {
        const impl = self.state();
        try impl.idle();
        const target = try impl.lookup(id);
        if (target.pending != null and !impl.device.lost()) return error.TargetBusy;
        if (target.readback != null) {
            std.debug.assert(impl.capture_target != null and std.meta.eql(impl.capture_target.?, id));
            impl.capture_target = null;
        }
        std.debug.assert(target.allocation <= impl.allocated);
        impl.allocated -= target.allocation;
        target.deinit();
        impl.targets.remove(id.occurrence);
    }

    /// Admit one recording while other targets retain their submissions.
    /// Every frame explicitly clears or preserves an admitted image.
    pub fn begin(self: *Renderer, id: TargetId, viewport: ?render.Viewport) Error!Frame {
        const impl = self.state();
        try impl.idle();
        impl.textures.reap(&impl.device);
        const target = try impl.lookup(id);
        if (target.pending != null) return error.TargetBusy;
        if (target.failed) return error.TargetFailed;
        if (impl.device.lost()) return error.DeviceLost;
        if (impl.next_frame == std.math.maxInt(u64)) return error.SerialExhausted;
        const geometry = try render.Geometry.root(target.extent, viewport);
        const serial = impl.next_frame;
        impl.next_frame += 1;
        impl.active = .{ .serial = serial, .id = id, .geometry = geometry };
        return .{ .owner = self, .owner_identity = impl.targets.identity, .serial = serial };
    }

    /// Diagnostic capture owns only one bounded temporary readback buffer.
    /// On a fence timeout retry capture on the same target.
    pub fn capture(self: *Renderer, id: TargetId, destination: render.Target, timeout_ms: u32) Error!void {
        const impl = self.state();
        try impl.idle();
        const target = try impl.lookup(id);
        if (impl.capture_target) |capturing| {
            if (!std.meta.eql(capturing, id)) return error.TargetBusy;
        }
        if (impl.limits.max_readback_bytes == 0) return error.ReadbackBudget;
        defer impl.capture_target = if (target.readback != null) id else null;
        try target.capture(&impl.device, destination, impl.limits.max_readback_bytes, timeout_ms);
        impl.textures.reap(&impl.device);
    }
};

/// An exact recording lease, scoped to one owning renderer occurrence.
pub const Frame = struct {
    owner: *Renderer,
    owner_identity: u64,
    serial: u64,

    fn recording(self: Frame) Error!*State {
        const impl = self.owner.state();
        if (impl.targets.identity != self.owner_identity) return error.WrongOwner;
        const active = impl.active orelse return error.StaleFrame;
        if (active.serial != self.serial) return error.StaleFrame;
        return impl;
    }

    /// Set the initial target colour and discard previous unsubmitted draws.
    pub fn clear(self: Frame, color: render.Rgb) Error!void {
        const impl = try self.recording();
        impl.active.?.load = .{ .clear = color };
        impl.active.?.recording = .{};
    }

    /// Retain the last completed owned image and discard unsubmitted draws.
    pub fn preserve(self: Frame) Error!void {
        const impl = try self.recording();
        const target = try impl.lookup(impl.active.?.id);
        if (!target.initialized or target.isAdopted()) return error.ImageUnavailable;
        impl.active.?.load = .preserve;
        impl.active.?.recording = .{};
    }

    /// Derive the root geometry of this recording.
    pub fn canvas(self: Frame) Error!Canvas {
        const impl = try self.recording();
        return Canvas.fromGeometry(self, impl.active.?.geometry);
    }

    /// Discard a recording without executing GPU work.
    pub fn abort(self: Frame) Error!void {
        const impl = try self.recording();
        impl.active = null;
        impl.textures.reap(&impl.device);
    }

    /// Publish one independently fenced submission. Pre-execution failures
    /// leave the recording available for explicit abort.
    pub fn submit(self: Frame) Error!Submission {
        const impl = try self.recording();
        const active = impl.active.?;
        const load = active.load orelse return error.LoadRequired;
        const clear_color = switch (load) {
            .clear => |color| color,
            .preserve => null,
        };
        const target = try impl.lookup(active.id);
        const binding = if (active.recording.commands == 0) null else try impl.scratch.prepare(impl.allocator, &impl.device, &target.frame_upload, target.extent, active.recording, clear_color orelse .{ .red = 0, .green = 0, .blue = 0 }, impl.limits.max_frame_bytes);
        const source_address = if (active.recording.samples != 0) impl.textures.buffer.?.address else if (binding != null) target.frame_upload.?.address else 0;
        const damage = if (clear_color == null and binding != null) impl.scratch.damage(active.recording) else null;
        const serial = try target.submit(&impl.device, clear_color, binding, source_address, damage);
        impl.scratch.markUsed(active.recording, &impl.textures, serial);
        impl.active = null;
        impl.textures.reap(&impl.device);
        return .{ .owner = self.owner, .id = active.id, .serial = serial };
    }
};

/// Exact submitted target occurrence. A completed GPU fence alone does not
/// admit reuse until this receipt is consumed successfully.
pub const Submission = struct {
    owner: *Renderer,
    id: TargetId,
    serial: u64,

    /// Wait for the exact target's fence with the caller's finite timeout.
    pub fn wait(self: Submission, timeout_ms: u32) Error!void {
        const impl = self.owner.state();
        const target = try impl.lookup(self.id);
        try target.wait(&impl.device, self.serial, timeout_ms);
        if (impl.active == null) impl.textures.reap(&impl.device);
    }
};

/// A borrowed geometry view. Child clipping and fractional edges use the
/// same checked projection as the CPU renderer.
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

    /// Verify a live canvas belongs to the exact retained texture owner.
    pub fn validateOwner(self: Canvas, owner: *Renderer) Error!void {
        if (self.frame.owner != owner) return error.WrongOwner;
        // zig-audit: acknowledge discard
        // reason: Validate the frame and inherited geometry before external drawing.
        _ = try self.live();
    }

    fn live(self: Canvas) Error!*State {
        const impl = try self.frame.recording();
        const active = impl.active.?;
        if (!std.meta.eql(self.viewport, active.geometry.viewport)) return error.InvalidGeometry;
        const target = try impl.lookup(active.id);
        try self.geometry().validate(target.extent);
        return impl;
    }

    /// Derive a clipped child view without changing the requested origin.
    pub fn child(self: Canvas, local: render.Rect) Error!Canvas {
        const impl = try self.live();
        const target = try impl.lookup(impl.active.?.id);
        return fromGeometry(self.frame, try self.geometry().child(target.extent, local));
    }

    /// Fill this view's visible extent.
    pub fn fill(self: Canvas, color: render.Rgb) Error!void {
        try self.fillRect(.{ .x = 0, .y = 0, .width = self.bounds.width, .height = self.bounds.height }, color);
    }

    /// Draw one clipped integer rectangle.
    pub fn fillRect(self: Canvas, rect: render.Rect, color: render.Rgb) Error!void {
        try rect.validate();
        try self.fillFractionalRect(render.FractionalRect.fromRect(rect), color);
    }

    /// Project through the shared pixel-centre rule before recording.
    pub fn fillFractionalRect(self: Canvas, rect: render.FractionalRect, color: render.Rgb) Error!void {
        const impl = try self.live();
        const active = &impl.active.?;
        const target = try impl.lookup(active.id);
        const visible = (try self.geometry().project(target.extent, rect)) orelse return;
        if (active.load == null) return error.LoadRequired;
        try impl.scratch.fill(&active.recording, visible, color);
    }

    /// Project original rounded geometry and admit one ordered draw.
    pub fn roundedRect(self: Canvas, local: render.FractionalRect, style: render.RoundedPaint) Error!void {
        const impl = try self.live();
        const active = &impl.active.?;
        const target = try impl.lookup(active.id);
        const projection = (try self.geometry().roundedProjection(target.extent, local, style)) orelse return;
        if (active.load == null) return error.LoadRequired;
        try impl.scratch.rounded(&active.recording, projection, style);
    }

    /// Sample a retained colour texture with exact encoded alpha.
    pub fn drawTexture(self: Canvas, handle: render.Texture, options: render.Sample) Error!void {
        try self.sample(handle, options, .{ .red = 255, .green = 255, .blue = 255 }, false);
    }

    /// Sample retained coverage tinted by opaque RGB.
    pub fn drawTextureMask(self: Canvas, handle: render.Texture, options: render.Sample, tint: render.Rgb) Error!void {
        try self.sample(handle, options, tint, true);
    }

    /// Admit a batch of ordered masks atomically.
    pub const Mask = render.Mask;

    /// Record an ordered run, rolling back all counters on admission failure.
    pub fn drawTextureMasks(self: Canvas, handle: render.Texture, masks: []const Mask) Error!void {
        const impl = try self.live();
        const source = try impl.textures.lookup(handle);
        if (source.format != .alpha8) return error.FormatMismatch;
        if (masks.len > impl.limits.max_commands) return error.CommandBudget;
        const before = impl.active.?.recording;
        errdefer impl.active.?.recording = before;
        for (masks) |mask| {
            try self.sample(handle, .{
                .source = mask.source,
                .destination = .{ .x = @floatFromInt(mask.x), .y = @floatFromInt(mask.y), .width = @floatFromInt(mask.source.width), .height = @floatFromInt(mask.source.height) },
                .filter = .nearest,
                .opacity = mask.opacity,
            }, mask.tint, true);
        }
    }

    fn sample(self: Canvas, handle: render.Texture, options: render.Sample, tint: render.Rgb, mask: bool) Error!void {
        const impl = try self.live();
        const active = &impl.active.?;
        const source = try impl.textures.lookup(handle);
        if ((source.format == .alpha8) != mask) return error.FormatMismatch;
        const crop = try source.extent.crop(options.source);
        const target = try impl.lookup(active.id);
        const clip = if (options.rounded_clip) |shape| try shape.project(target.extent) else null;
        var projection = (try self.geometry().samplingProjection(target.extent, options.destination)) orelse return;
        if (options.rounded_clip != null) projection.visible = projection.visible.intersect((clip orelse return).visible) orelse return;
        if (active.load == null) return error.LoadRequired;
        try impl.scratch.sample(&active.recording, handle, source, crop, projection, options, tint, if (clip) |p| p.shape else null);
    }
};
