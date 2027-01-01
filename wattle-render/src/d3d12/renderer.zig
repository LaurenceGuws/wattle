//! Direct3D 12 raster ownership. One shared device and independently fenced
//! targets. The first admitted drawing cut is clear and opaque clipped fills.
const std = @import("std");
const render = @import("wattle_render");
const abi = @import("d3d12_abi");
const driver = @import("device.zig");
const targets = @import("target.zig");

/// Native and shared geometry failures, plus exact frame and budget admission.
pub const Error = targets.Error || std.mem.Allocator.Error || error{
    InvalidLimits,
    TargetLimit,
    TargetsLive,
    FrameRequired,
    ClearRequired,
    CommandBudget,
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
const Active = struct {
    serial: u64,
    id: TargetId,
    geometry: render.Geometry,
    clear: ?render.Rgb = null,
    count: usize = 0,
};

const State = struct {
    allocator: std.mem.Allocator,
    limits: Limits,
    device: driver.Device,
    targets: Table,
    fills: []targets.Fill,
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
            limits.max_target_bytes < 4 or limits.max_total_target_bytes < limits.max_target_bytes or limits.max_commands == 0 or limits.max_commands > 65535)
            return error.InvalidLimits;
        const impl = try allocator.create(State);
        errdefer allocator.destroy(impl);
        const table = try Table.init(allocator, limits.max_targets);
        errdefer table.deinit(allocator);
        const fills = try allocator.alloc(targets.Fill, limits.max_commands);
        errdefer allocator.free(fills);
        const device = try driver.Device.init(options.adapter_index, limits.max_targets);
        impl.* = .{ .allocator = allocator, .limits = limits, .device = device, .targets = table, .fills = fills };
        // zig-audit: acknowledge ptr_cast
        // reason: Hide the stable State allocation and mutable native handles.
        return @ptrCast(impl);
    }

    /// Retire only after all target lifetimes and recordings are retired.
    pub fn deinit(self: *Renderer) Error!void {
        const impl = self.state();
        try impl.idle();
        for (impl.targets.slots) |slot| if (slot != null) return error.TargetsLive;
        std.debug.assert(impl.allocated == 0 and impl.capture_target == null);
        const allocator = impl.allocator;
        impl.device.deinit();
        impl.targets.deinit(allocator);
        allocator.free(impl.fills);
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
    /// Every frame starts with an explicit whole-target clear.
    pub fn begin(self: *Renderer, id: TargetId, viewport: ?render.Viewport) Error!Frame {
        const impl = self.state();
        try impl.idle();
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

    /// Set the initial target colour and discard previous unsubmitted fills.
    pub fn clear(self: Frame, color: render.Rgb) Error!void {
        const impl = try self.recording();
        impl.active.?.clear = color;
        impl.active.?.count = 0;
    }

    /// Derive the root geometry of this recording.
    pub fn canvas(self: Frame) Error!Canvas {
        const impl = try self.recording();
        return .{ .frame = self, .mapping = impl.active.?.geometry };
    }

    /// Discard a recording without executing GPU work.
    pub fn abort(self: Frame) Error!void {
        const impl = try self.recording();
        impl.active = null;
    }

    /// Publish one independently fenced submission. Pre-execution failures
    /// leave the recording available for explicit abort.
    pub fn submit(self: Frame) Error!Submission {
        const impl = try self.recording();
        const active = impl.active.?;
        const clear_color = active.clear orelse return error.ClearRequired;
        const target = try impl.lookup(active.id);
        const serial = try target.submit(&impl.device, clear_color, impl.fills[0..active.count]);
        impl.active = null;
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
    }
};

/// A borrowed geometry view. Child clipping and fractional edges use the
/// same checked projection as the CPU renderer.
pub const Canvas = struct {
    frame: Frame,
    mapping: render.Geometry,

    fn live(self: Canvas) Error!*State {
        const impl = try self.frame.recording();
        const active = impl.active.?;
        if (!std.meta.eql(self.mapping.viewport, active.geometry.viewport)) return error.InvalidGeometry;
        const target = try impl.lookup(active.id);
        try self.mapping.validate(target.extent);
        return impl;
    }

    /// Derive a clipped child view without changing the requested origin.
    pub fn child(self: Canvas, local: render.Rect) Error!Canvas {
        const impl = try self.live();
        const target = try impl.lookup(impl.active.?.id);
        return .{ .frame = self.frame, .mapping = try self.mapping.child(target.extent, local) };
    }

    /// Fill this view's visible extent.
    pub fn fill(self: Canvas, color: render.Rgb) Error!void {
        try self.fillRect(.{ .x = 0, .y = 0, .width = self.mapping.bounds.width, .height = self.mapping.bounds.height }, color);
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
        const visible = (try self.mapping.project(target.extent, rect)) orelse return;
        if (active.clear == null) return error.ClearRequired;
        if (active.count == impl.fills.len) return error.CommandBudget;
        impl.fills[active.count] = .{ .rect = visible, .color = color };
        active.count += 1;
    }
};
