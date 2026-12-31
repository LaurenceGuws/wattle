//! Private target-frame recorder. UI composes through the exact geometry
//! and retained identities; the owner submits once and captures separately.
const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");

/// Copyable identity of an independently owned GPU target.
pub const TargetId = vulkan.TargetId;
/// Explicit Linux export device and exact image/write identities.
pub const DmaBufOptions = vulkan.DmaBufOptions;
/// Explicit packed DMA-BUF source semantics.
pub const DmaBufFormat = vulkan.DmaBufFormat;
/// Orthogonal orientation of a raw texture crop.
pub const SourceTransform = vulkan.SourceTransform;
/// Allocation-only packed DMA-BUF layout; no read grant.
pub const DmaBufLayout = vulkan.DmaBufLayout;
/// Exact committed external source grant.
pub const DmaBufSource = vulkan.DmaBufSource;
/// Optional caller-stable binding across separate read grants.
pub const DmaBufBinding = vulkan.DmaBufBinding;
/// Exclusive fresh writable external allocation.
pub const DmaBufDestination = vulkan.DmaBufDestination;
/// Selected physical DRM device.
pub const DmaBufDevice = vulkan.DmaBufDevice;
/// Exact independently owned exported image.
pub const ExportId = vulkan.ExportId;
/// Exact producer submission receipt.
pub const ExportWrite = vulkan.ExportWrite;
/// Borrowed external release sync-file and its exact occurrence.
pub const ExportRelease = vulkan.ExportRelease;
/// Actual image allocation and plane metadata.
pub const ExportInfo = vulkan.ExportInfo;
/// Owned external descriptor and metadata.
pub const ExportMemory = vulkan.ExportMemory;
/// Read-only extent, allocation and completion metadata.
pub const TargetInfo = vulkan.TargetInfo;
/// Exact target-bound surface occurrence, independent of swapchain generation.
pub const PresentationId = vulkan.PresentationId;
/// Aggregate logical WSI reservations, not physical driver residency.
pub const PresentationUsage = vulkan.PresentationUsage;
/// Diagnostic foreign Wayland ABI borrow, owned by the window caller.
pub const WaylandSurface = vulkan.WaylandSurface;
/// Logical WSI budget, not a physical allocation ceiling.
pub const SwapchainLimits = vulkan.SwapchainLimits;
/// Snapshot of the exact currently admitted WSI generation.
pub const SwapchainInfo = vulkan.SwapchainInfo;
/// Exact completed diagnostic WSI presentation receipt.
pub const PresentInfo = vulkan.PresentInfo;
/// Exact rejected enqueue, after its resource fences have retired.
pub const PresentRejection = vulkan.PresentRejection;
/// Accepted or rejected completed enqueue, distinct from an admission error.
pub const PresentOutcome = vulkan.PresentOutcome;

const Active = struct {
    serial: u64,
    extent: render.Extent,
    viewport: render.Viewport,
    list: ?vulkan.Recording,
    failed: bool = false,
    overlap: bool = false,
};

const State = struct {
    allocator: std.mem.Allocator,
    gpu: *vulkan.Offscreen,
    // The renderer owns one registry. Index supplies the slot and zero
    // is never a live generation, including after slot reuse.
    retired: []u64,
    retirement_count: usize = 0,
    active: ?Active = null,
    pending_serial: ?u64 = null,
    // A cold upload may reuse the physical fence after the prior draw
    // completed. Its token must never wait on that later upload.
    pending_complete: bool = false,
    batch_uploads: bool,

    // A recording takes precedence even when it overlaps a prior submission.
    fn requireIdle(self: *State) vulkan.Error!void {
        if (self.active != null) return error.FrameActive;
        try self.requireSubmissionIdle();
    }

    // Allocation admission can reuse every logically retired texture once
    // both the recording and the exact submission have retired.
    fn drainIdle(self: *State) vulkan.Error!void {
        try self.requireIdle();
        try self.drain();
    }

    fn requireSubmissionIdle(self: *State) vulkan.Error!void {
        if (self.pending_serial != null) return error.GpuBusy;
        try self.gpu.requireIdle();
    }

    fn metadata(self: *State, texture: render.Texture) render.Error!vulkan.Offscreen.TextureInfo {
        const info = try self.gpu.textureInfo(texture);
        std.debug.assert(texture.slot < self.retired.len);
        if (self.retired[texture.slot] != 0) return error.StaleTexture;
        return info;
    }

    // Check logical revocation before the recording validates identity and storage.
    fn checkRevocation(self: *State, texture: render.Texture) render.Error!void {
        if (texture.owner_identity == self.gpu.identity() and texture.slot < self.retired.len and
            self.retired[texture.slot] != 0) return error.StaleTexture;
    }

    fn revoke(self: *State, texture: render.Texture) void {
        std.debug.assert(self.retired[texture.slot] == 0 and texture.generation != 0);
        self.retired[texture.slot] = texture.generation;
        self.retirement_count += 1;
    }

    fn drain(self: *State) vulkan.Error!void {
        if (self.retirement_count == 0) return;
        for (self.retired, 0..) |*generation, slot| {
            if (generation.* == 0) continue;
            try self.gpu.destroyTexture(.{ .owner_identity = self.gpu.identity(), .slot = @intCast(slot), .generation = generation.* });
            generation.* = 0;
            self.retirement_count -= 1;
        }
        std.debug.assert(self.retirement_count == 0);
    }
};

/// Private renderer specialization with independently owned targets.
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
        if (!options.composite or (options.mapping_coordinates == 0 and !options.rounded_geometry)) return error.MappingUnavailable;
        const gpu = try vulkan.Offscreen.init(allocator, options);
        errdefer gpu.deinit() catch |err| std.debug.panic("constructor retirement: {t}", .{err});
        const impl = try allocator.create(State);
        errdefer allocator.destroy(impl);
        const retired = try allocator.alloc(u64, options.max_textures);
        @memset(retired, 0);
        impl.* = .{ .allocator = allocator, .gpu = gpu, .retired = retired, .batch_uploads = options.cold_upload_bytes != 0 };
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
        try impl.drainIdle();
        try impl.gpu.resize(size);
    }

    /// Resize shared execution storage only with one live target.
    /// Callers retire optional retained targets before this transaction.
    pub fn resizeWithExecution(self: *Renderer, size: render.Extent) vulkan.Error!void {
        const impl = self.state();
        try impl.drainIdle();
        try impl.gpu.resizeWithExecution(size);
    }

    /// Identify the selected target without creating a new lease.
    pub fn currentTarget(self: *Renderer) TargetId {
        return self.state().gpu.currentTarget();
    }

    /// Inspect an exact live target without changing selection.
    pub fn targetInfo(self: *Renderer, id: TargetId) vulkan.Error!TargetInfo {
        return self.state().gpu.targetInfo(id);
    }

    /// Create an independent uninitialized target within the owner budget.
    pub fn createTarget(self: *Renderer, size: render.Extent) vulkan.Error!TargetId {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.createTarget(size);
    }

    /// Select an exact target after recording and submission retirement.
    pub fn selectTarget(self: *Renderer, id: TargetId) vulkan.Error!void {
        const impl = self.state();
        try impl.requireIdle();
        try impl.gpu.selectTarget(id);
    }

    /// Transactionally replace one target while preserving all other targets.
    pub fn resizeTarget(self: *Renderer, id: TargetId, size: render.Extent) vulkan.Error!void {
        const impl = self.state();
        try impl.drainIdle();
        try impl.gpu.resizeTarget(id, size);
    }

    /// Retire an idle unselected target and invalidate its identity.
    pub fn destroyTarget(self: *Renderer, id: TargetId) vulkan.Error!void {
        const impl = self.state();
        try impl.requireIdle();
        try impl.gpu.destroyTarget(id);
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

    /// Query exact explicit-modifier foreign source sampling capability.
    pub fn supportsImport(self: *Renderer, pixel_format: DmaBufFormat, extent_: render.Extent, modifier: u64) vulkan.Error!bool {
        return self.state().gpu.supportsImport(pixel_format, extent_, modifier);
    }

    /// Enumerate packed external sampling modifiers into caller storage.
    pub fn importModifiers(self: *Renderer, pixel_format: DmaBufFormat, extent_: render.Extent, destination: []u64) vulkan.Error![]const u64 {
        return self.state().gpu.importModifiers(pixel_format, extent_, destination);
    }

    /// Validate allocation binding without borrowing a read grant or
    /// changing a current frame/submission.
    pub fn validateImport(self: *Renderer, layout: DmaBufLayout) vulkan.Error!void {
        return self.state().gpu.validateImport(layout);
    }

    /// Import an immutable external source into the existing texture owner.
    pub fn importDmaBuf(self: *Renderer, source: DmaBufSource) vulkan.Error!render.Texture {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.importDmaBuf(source);
    }

    /// Physically retire the exact owned texture or imported source grant.
    /// Unlike deferred logical destruction, refuse a live recording or
    /// outstanding GPU read and leave the caller's identity unchanged.
    pub fn retireTexture(self: *Renderer, texture: render.Texture) vulkan.Error!void {
        const impl = self.state();
        try impl.requireIdle();
        if ((try impl.metadata(texture)).imported)
            try impl.gpu.releaseImportedTexture(texture)
        else
            try impl.gpu.destroyTexture(texture);
    }

    /// Copy an immutable source into a newly admitted image. With the
    /// explicit cold-upload reservation, creation during recording queues
    /// owned initial bytes rather than waiting for an individual upload.
    /// They remain usable for later draws even if this frame is abandoned.
    pub fn createTexture(self: *Renderer, source: render.PixelView) vulkan.Error!render.Texture {
        const impl = self.state();
        try source.validate();
        if (impl.active) |active| {
            if (active.failed) return error.BackendFailed;
        }
        // Explicit overlap mode permits a cold cache miss to wait for
        // the prior GPU fence. The caller's completion token stays live.
        if (impl.active != null and impl.active.?.overlap and impl.pending_serial != null) {
            if (!impl.pending_complete) {
                try impl.gpu.wait();
                try impl.gpu.requireIdle();
                impl.pending_complete = true;
            }
            try impl.gpu.requireIdle();
        } else try impl.requireSubmissionIdle();
        if (impl.active == null) {
            try impl.drain();
        } else if (impl.batch_uploads) {
            return impl.gpu.createStagedTexture(source);
        }
        const texture = try impl.gpu.allocateTexture(source.extent, source.format);
        errdefer impl.revoke(texture);
        impl.gpu.updateTexture(texture, .{ .x = 0, .y = 0 }, source) catch |err| {
            if (impl.active) |*active| active.failed = true;
            return err;
        };
        return texture;
    }

    /// Complete copied initializations left by aborted frames without
    /// changing the last target. No outstanding lease may be consumed.
    pub fn flushUploads(self: *Renderer) vulkan.Error!void {
        const impl = self.state();
        try impl.drainIdle();
        try impl.gpu.flushUploads();
    }

    /// Replace initialized texture pixels between frames. A staged first
    /// upload must first complete through a draw or flushUploads().
    pub fn updateTexture(self: *Renderer, texture: render.Texture, origin: render.Offset, source: render.PixelView) vulkan.Error!void {
        const impl = self.state();
        // zig-audit: acknowledge discard
        // reason: Validate the logical identity before updating raw GPU storage.
        _ = try impl.metadata(texture);
        try impl.drainIdle();
        try impl.gpu.updateTexture(texture, origin, source);
    }

    /// Revoke the logical handle immediately. Physical retirement is
    /// deferred until no recorded command can access the allocation.
    pub fn destroyTexture(self: *Renderer, texture: render.Texture) render.Error!void {
        const impl = self.state();
        if ((try impl.metadata(texture)).imported) return error.InvalidStorage;
        impl.revoke(texture);
    }

    /// Admit a frame lease on the owner's current GPU extent.
    /// No host pixel target or implicit readback is required.
    pub fn begin(self: *Renderer, viewport: ?render.Viewport) vulkan.Error!Frame {
        return self.beginFrame(.target, viewport);
    }

    /// Admit an exact direct-export lease, independent of the selected
    /// internal target. All canvas and physical geometry uses its extent.
    pub fn beginExport(self: *Renderer, id: ExportId, viewport: ?render.Viewport) vulkan.Error!Frame {
        return self.beginFrame(.{ .attachment = id }, viewport);
    }

    /// Admit the next host-only compute frame while the previous
    /// submission remains owned. Cold glyph creation can wait for its
    /// fence, but only the prior token may consume logical completion.
    pub fn beginOverlap(self: *Renderer, viewport: ?render.Viewport) vulkan.Error!Frame {
        return self.beginFrame(.overlap, viewport);
    }

    const RecordingMode = union(enum) { target, attachment: ExportId, overlap };

    fn beginFrame(self: *Renderer, mode: RecordingMode, viewport: ?render.Viewport) vulkan.Error!Frame {
        const impl = self.state();
        if (impl.active != null) return error.FrameActive;
        const size = switch (mode) {
            .attachment => |id| (try impl.gpu.exportInfo(id)).extent,
            .target, .overlap => impl.gpu.targetExtent(),
        };
        const geometry = try render.Geometry.root(size, viewport);
        if (mode != .overlap or impl.pending_serial == null) {
            try impl.requireSubmissionIdle();
            try impl.drain();
        }
        const list = switch (mode) {
            .target => try impl.gpu.beginList(),
            .attachment => |id| try impl.gpu.beginExportList(id),
            .overlap => try impl.gpu.beginOverlapList(),
        };
        impl.active = .{ .serial = list.serial, .extent = size, .viewport = geometry.viewport, .list = list, .overlap = mode == .overlap };
        return .{ .owner = self, .owner_identity = list.owner_identity, .serial = list.serial };
    }

    /// Selected DRM device for explicit export.
    pub fn dmabufDevice(self: *Renderer) vulkan.Error!DmaBufDevice {
        return self.state().gpu.dmabufDevice();
    }

    /// Exact external format admission on the selected physical device.
    pub fn supportsExport(self: *Renderer, size: render.Extent, modifier: u64) vulkan.Error!bool {
        return self.state().gpu.supportsExport(size, modifier);
    }

    /// Admit external image storage in the existing GPU owner.
    pub fn createExport(self: *Renderer, size: render.Extent, modifier: u64) vulkan.Error!ExportId {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.createExport(size, modifier);
    }

    /// Check the exact modifier and direct write capability.
    pub fn supportsRenderExport(self: *Renderer, size: render.Extent, modifier: u64) vulkan.Error!bool {
        return self.state().gpu.supportsRenderExport(size, modifier);
    }

    /// Admit a directly rendered export image under the shared budget.
    pub fn createRenderExport(self: *Renderer, size: render.Extent, modifier: u64) vulkan.Error!ExportId {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.createRenderExport(size, modifier);
    }

    /// Check typed direct export support; the default remains XRGB.
    pub fn supportsRenderExportFormat(self: *Renderer, size: render.Extent, modifier: u64, format: DmaBufFormat) vulkan.Error!bool {
        return self.state().gpu.supportsRenderExportFormat(size, modifier, format);
    }

    /// Enumerate exact exportable direct-write modifiers without a sampling-import intersection.
    /// Insufficient caller storage refuses rather than returning a truncated result.
    pub fn renderExportModifiers(self: *Renderer, format: DmaBufFormat, extent_: render.Extent, destination: []u64) vulkan.Error![]const u64 {
        return self.state().gpu.renderExportModifiers(format, extent_, destination);
    }

    /// Admit a typed direct export under the same shared budget.
    pub fn createRenderExportFormat(self: *Renderer, size: render.Extent, modifier: u64, format: DmaBufFormat) vulkan.Error!ExportId {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.createRenderExportFormat(size, modifier, format);
    }

    /// Allocate a local-only pair using the existing raster export owner.
    pub fn createLocalCaptureSource(self: *Renderer, size: render.Extent, modifier: u64, format: DmaBufFormat) vulkan.Error!ExportId {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.createLocalCaptureSource(size, modifier, format);
    }

    /// Check exact packed writable capture-destination transfer capability.
    pub fn supportsCaptureDestination(self: *Renderer, format: DmaBufFormat, size: render.Extent, modifier: u64) vulkan.Error!bool {
        return self.state().gpu.supportsCaptureDestination(format, size, modifier);
    }

    /// Admit one existing exclusively writable external client allocation.
    pub fn importCaptureDestination(self: *Renderer, destination: DmaBufDestination) vulkan.Error!ExportId {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.importCaptureDestination(destination);
    }

    /// Check exact imported raster-attachment capability.
    pub fn supportsRenderImport(self: *Renderer, size: render.Extent, modifier: u64) vulkan.Error!bool {
        return self.state().gpu.supportsRenderImport(size, modifier);
    }

    /// Admit a caller-allocated writable export in the same GPU owner.
    pub fn importRenderExport(self: *Renderer, destination: DmaBufDestination) vulkan.Error!ExportId {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.importRenderExport(destination);
    }

    /// Borrow allocation metadata.
    pub fn exportInfo(self: *Renderer, id: ExportId) vulkan.Error!ExportInfo {
        return self.state().gpu.exportInfo(id);
    }

    /// Export one owned memory fd.
    pub fn exportMemory(self: *Renderer, id: ExportId) vulkan.Error!ExportMemory {
        return self.state().gpu.exportMemory(id);
    }

    /// Queue a copy of the completed selected target into the exact image.
    pub fn queueExport(self: *Renderer, id: ExportId, release: ?ExportRelease) vulkan.Error!ExportWrite {
        const impl = self.state();
        try impl.requireIdle();
        return impl.gpu.queueExport(id, release);
    }

    /// Copy an exact completed local source through the actual borrowed
    /// destination reservation fence, preserving undamaged pixels.
    pub fn queueCaptureCopy(self: *Renderer, source: ExportWrite, destination: ExportId, acquire_fd: i32, regions: []const render.Rect) vulkan.Error!ExportWrite {
        const impl = self.state();
        try impl.requireIdle();
        return impl.gpu.queueCaptureCopy(source, destination, acquire_fd, regions);
    }

    /// Read exact local source pixels into the typed caller-owned rows.
    pub fn captureExport(self: *Renderer, source: ExportWrite, target: render.Target, format: DmaBufFormat, regions: []const render.Rect) vulkan.Error!void {
        const impl = self.state();
        try impl.drainIdle();
        return impl.gpu.captureExport(source, target, format, regions);
    }

    /// Export one exact completion sync-file.
    pub fn exportCompletion(self: *Renderer, write: ExportWrite) vulkan.Error!i32 {
        return self.state().gpu.exportCompletion(write);
    }

    /// Observe the exact producer without waiting.
    pub fn pollExport(self: *Renderer, write: ExportWrite) vulkan.Error!bool {
        return self.state().gpu.pollExport(write);
    }

    /// Observe only the specified producer fence.
    pub fn finishExport(self: *Renderer, write: ExportWrite) vulkan.Error!void {
        return self.state().gpu.finishExport(write);
    }

    /// Record external publication before the next transport flush.
    pub fn publishExport(self: *Renderer, write: ExportWrite) vulkan.Error!void {
        return self.state().gpu.publishExport(write);
    }

    /// Cancel an exact unpublished write after its producer retires.
    pub fn cancelExport(self: *Renderer, write: ExportWrite) vulkan.Error!void {
        const impl = self.state();
        if (impl.active != null or impl.pending_serial != null) return error.GpuBusy;
        try impl.gpu.cancelExport(write);
    }

    /// Query the exact external release without waiting or transferring
    /// the caller's descriptor. This never grants a target reuse lease.
    pub fn releaseReady(self: *Renderer, receipt: ExportRelease) vulkan.Error!bool {
        return self.state().gpu.releaseReady(receipt);
    }

    /// Retire one exact externally released allocation.
    pub fn destroyExport(self: *Renderer, id: ExportId, release: ?ExportRelease) vulkan.Error!void {
        const impl = self.state();
        try impl.requireIdle();
        try impl.gpu.destroyExport(id, release);
    }

    /// Exact selected binding, if present.
    pub fn currentPresentation(self: *Renderer) ?PresentationId {
        return self.state().gpu.currentPresentation();
    }

    /// Attach an exact idle target to a pinned Wayland surface.
    pub fn attachWsi(self: *Renderer, target: TargetId, handles: WaylandSurface) vulkan.Error!PresentationId {
        const impl = self.state();
        try impl.requireIdle();
        return impl.gpu.attachWsi(target, handles);
    }

    /// Detach an exact binding without retiring its image or textures.
    pub fn detachWsi(self: *Renderer, id: PresentationId) vulkan.Error!void {
        const impl = self.state();
        try impl.requireIdle();
        try impl.gpu.detachWsi(id);
    }

    /// Aggregate live binding reservations and payload.
    pub fn presentationUsage(self: *Renderer) vulkan.Error!PresentationUsage {
        return self.state().gpu.presentationUsage();
    }

    /// Inspect a parked or selected binding without changing selection.
    pub fn presentationInfo(self: *Renderer, id: PresentationId) vulkan.Error!SwapchainInfo {
        return self.state().gpu.presentationInfo(id);
    }

    /// Present an exact selected binding after draw completion.
    pub fn presentSurface(self: *Renderer, id: PresentationId) vulkan.Error!PresentOutcome {
        const impl = self.state();
        try impl.requireIdle();
        return impl.gpu.presentSurface(id);
    }

    /// Retire an exact selected presentation, without consuming another binding.
    pub fn recoverSurface(self: *Renderer, id: PresentationId) vulkan.Error!?PresentOutcome {
        const impl = self.state();
        if (impl.active != null or impl.pending_serial != null) return error.GpuBusy;
        return impl.gpu.recoverSurface(id);
    }

    /// Separate admitted swapchain payload and reservation.
    pub fn swapchainInfo(self: *Renderer) vulkan.Error!SwapchainInfo {
        return self.state().gpu.swapchainInfo();
    }

    /// Present the selected completed GPU image using the explicit WSI lane.
    pub fn presentWsi(self: *Renderer) vulkan.Error!PresentOutcome {
        const impl = self.state();
        try impl.requireIdle();
        return impl.gpu.presentWsi();
    }

    /// Retire a known outstanding presentation or cancel an acquired image.
    /// A completed enqueue returns its exact accepted or rejected receipt.
    pub fn recoverWsi(self: *Renderer) vulkan.Error!?PresentOutcome {
        const impl = self.state();
        if (impl.active != null or impl.pending_serial != null) return error.GpuBusy;
        return impl.gpu.recoverWsi();
    }

    /// Explicit diagnostic readback, never part of frame completion.
    pub fn capture(self: *Renderer, target: render.Target) vulkan.Error!void {
        const impl = self.state();
        try impl.drainIdle();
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

/// Exact live frame lease on the GPU owner's prepared command list.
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
        return Canvas.fromGeometry(self, try render.Geometry.root(impl.active.?.extent, impl.active.?.viewport));
    }

    /// Start from a complete clear, discarding previously queued draws.
    pub fn clear(self: Frame, color: render.Rgb) vulkan.Error!void {
        const impl = try self.recording();
        try impl.active.?.list.?.clear(color);
    }

    /// Clear an explicit ARGB export to transparent black.
    pub fn clearTransparent(self: Frame) vulkan.Error!void {
        const impl = try self.recording();
        try impl.active.?.list.?.clearTransparent();
    }

    /// Start from the exact completed target image. Like clear, this
    /// discards earlier unsubmitted draws. No additional target is created.
    /// Requires initialized contents and an ordinary idle recording.
    pub fn preserve(self: Frame) vulkan.Error!void {
        const impl = try self.recording();
        try impl.active.?.list.?.preserve();
    }

    /// Explicit physical target coordinates, independent of the logical
    /// viewport. Painter order, source crop, clipping, format, bounds and
    /// exact texture/lease admission remain owned by the renderer.
    pub const PhysicalCommand = vulkan.Command;

    /// Record one explicit physical operation through the exact live lease.
    pub fn drawPhysical(self: Frame, operation: PhysicalCommand) vulkan.Error!void {
        const impl = try self.recording();
        if (operation == .sample) try impl.checkRevocation(operation.sample.texture);
        try impl.active.?.list.?.drawPhysical(operation);
    }

    /// Stage one whole-image update for this frame, copied immediately.
    pub fn stageTexture(self: Frame, texture: render.Texture, source: render.PixelView) vulkan.Error!void {
        const impl = try self.recording();
        // zig-audit: acknowledge discard
        // reason: Check logical revocation before raw staging.
        _ = try impl.metadata(texture);
        try impl.active.?.list.?.stageTexture(texture, source);
    }

    /// Seal and prepare the next frame without consuming the pending token.
    pub fn prepare(self: Frame) vulkan.Error!void {
        const impl = try self.recording();
        try impl.active.?.list.?.prepare();
    }

    fn queueRecorded(self: Frame) vulkan.Error!*State {
        const impl = try self.recording();
        if (impl.pending_serial != null) return error.GpuBusy;
        errdefer impl.active.?.failed = true;
        try impl.active.?.list.?.submit();
        impl.active.?.list = null;
        return impl;
    }

    /// Submit once, wait for its exact fence, then drain revoked textures.
    /// On failure abort the lease; a pending GPU submission remains owned.
    pub fn end(self: Frame) vulkan.Error!void {
        const impl = try self.queueRecorded();
        errdefer impl.active.?.failed = true;
        try impl.gpu.wait();
        try impl.drain();
        impl.active = null;
    }

    /// Submit once without waiting and consume the recording lease.
    /// The returned token owns completion of this exact submission.
    /// On admission/queue failure the failed lease still needs abort.
    pub fn submit(self: Frame) vulkan.Error!Submission {
        const impl = try self.queueRecorded();
        std.debug.assert(impl.pending_serial == null);
        impl.pending_serial = self.serial;
        impl.pending_complete = false;
        impl.active = null;
        return .{ .owner = self.owner, .owner_identity = self.owner_identity, .serial = self.serial };
    }

    /// Submit to the exact export selected at beginExport. Admission
    /// refusal leaves the lease available for explicit abort or retry.
    pub fn submitExport(self: Frame, id: ExportId, release: ?ExportRelease) vulkan.Error!ExportWrite {
        const impl = try self.recording();
        if (impl.pending_serial != null) return error.GpuBusy;
        const write = try impl.active.?.list.?.submitExport(id, release);
        impl.active = null;
        return write;
    }

    /// Submit the paired local raster occurrence, with no storage
    /// publication. The producer completion remains separately observable.
    pub fn submitLocalExport(self: Frame, id: ExportId) vulkan.Error!ExportWrite {
        const impl = try self.recording();
        if (impl.pending_serial != null) return error.GpuBusy;
        const write = try impl.active.?.list.?.submitLocalExport(id);
        impl.active = null;
        return write;
    }

    /// Discard unsubmitted commands or close a failed lease. Does not
    /// conceal a submission failure or retry work.
    pub fn abort(self: Frame) render.Error!void {
        const impl = try self.live();
        if (impl.active.?.list) |list| try list.abort();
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
        if (!impl.pending_complete) {
            if (blocking) {
                try impl.gpu.wait();
            } else if (!try impl.gpu.poll()) return false;
            // In particular a retry after device loss must not turn a
            // failed draw into a successfully completed submission.
            try impl.gpu.requireIdle();
            impl.pending_complete = true;
        }
        // A later cold upload could have failed after the exact prior
        // draw completed. Its error and retirement belong to recover(),
        // not this token. Likewise a live list can retain revoked images.
        if (impl.active == null) {
            if (impl.gpu.requireIdle()) |_| {
                try impl.drain();
            } else |err| switch (err) {
                error.GpuBusy, error.BackendFailed => {},
                else => return err,
            }
        }
        impl.pending_serial = null;
        impl.pending_complete = false;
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

    // Geometry operations admit their complete input themselves. Check
    // the live lease and its exact viewport here, not the geometry twice.
    fn live(self: Canvas) vulkan.Error!*State {
        const impl = try self.frame.recording();
        if (!std.meta.eql(self.viewport, impl.active.?.viewport)) return error.InvalidGeometry;
        return impl;
    }

    /// Validate lease, geometry and exact retained owner.
    pub fn validateOwner(self: Canvas, owner: *Renderer) vulkan.Error!void {
        const impl = try self.live();
        try self.geometry().validate(impl.active.?.extent);
        if (self.frame.owner != owner) return error.WrongOwner;
    }

    /// Derive a child without mutating the parent or its clip.
    pub fn child(self: Canvas, local: render.Rect) vulkan.Error!Canvas {
        const impl = try self.live();
        return fromGeometry(self.frame, try self.geometry().child(impl.active.?.extent, local));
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
        const impl = try self.live();
        try impl.active.?.list.?.fillLogical(self.geometry(), local, color);
    }

    /// Draw one logical rounded fill or inset border in painter order.
    pub fn roundedRect(self: Canvas, local: render.FractionalRect, style: render.RoundedPaint) vulkan.Error!void {
        const impl = try self.live();
        try impl.active.?.list.?.roundedRect(self.geometry(), local, style);
    }

    /// Record one retained colour texture.
    pub fn drawTexture(self: Canvas, texture: render.Texture, options: render.Sample) vulkan.Error!void {
        try self.sample(texture, options, .{ .red = 255, .green = 255, .blue = 255 }, false);
    }

    /// Sample the current completed image of one unselected target.
    /// The ordinary recording and exact submission own the read borrow.
    /// No texture handle, pixel copy or persistent alias is created.
    pub fn drawTarget(self: Canvas, target: TargetId, options: render.Sample) vulkan.Error!void {
        const impl = try self.live();
        try impl.active.?.list.?.sampleTarget(target, self.geometry(), options);
    }

    /// One unscaled coverage mask in a shared texture.
    pub const Mask = vulkan.Recording.Mask;

    /// Draw a checked run of nearest one-to-one masks in painter order.
    pub fn drawTextureMasks(self: Canvas, texture: render.Texture, items: []const Mask) vulkan.Error!void {
        const impl = try self.live();
        try impl.checkRevocation(texture);
        try impl.active.?.list.?.masks(texture, self.geometry(), items);
    }

    /// Record one tinted retained coverage texture.
    pub fn drawTextureMask(self: Canvas, texture: render.Texture, options: render.Sample, tint: render.Rgb) vulkan.Error!void {
        try self.sample(texture, options, tint, true);
    }

    fn sample(self: Canvas, texture: render.Texture, options: render.Sample, tint: render.Rgb, mask: bool) vulkan.Error!void {
        const impl = try self.live();
        try impl.checkRevocation(texture);
        try impl.active.?.list.?.sample(texture, self.geometry(), options, tint, mask);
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
    try std.testing.expectError(error.StaleTexture, owner.destroyTexture(a));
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
    const last = try owner.begin(null);
    try std.testing.expectEqual(@as(u32, 0), owner.usage().textures);
    try last.abort();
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
    // Raw state, registry, prepared list, mapped axes; recorder state and retirement.
    for (0..6) |index| {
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
    try std.testing.expectError(error.GpuBusy, owner.retireTexture(texture));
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
    try owner.retireTexture(replacement);
    try std.testing.expectEqual(@as(u32, 0), owner.usage().textures);
    try std.testing.expectError(error.StaleTexture, owner.retireTexture(replacement));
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
    const variants: []const bool = if (@import("executor_selection").compute_enabled) &.{ false, true } else &.{false};
    for (variants) |compute| {
        const owner = try Renderer.init(std.testing.allocator, .{
            .extent = .{ .width = 2, .height = 1 },
            .max_commands = 2,
            .max_textures = 1,
            .max_texture_bytes = 4,
            .mapping_coordinates = 64,
            .composite = true,
            .compute_tiles = compute,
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
}

test "overlap owns a staged snapshot and seals next host work before prior completion" {
    if (!@import("executor_selection").compute_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 5, .height = 3 };
    const owner = try Renderer.init(allocator, .{
        .extent = extent,
        .max_commands = 3,
        .max_textures = 3,
        .max_texture_bytes = 16,
        .overlap_upload_bytes = 4,
        .mapping_coordinates = 64,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
    });
    defer owner.deinit() catch |err| std.debug.panic("overlap retirement: {t}", .{err});
    const opts: render.PixelView.Options = .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 7,
        .max_bytes = 7,
        .format = .rgba8,
    };
    const red = try render.PixelView.init(&.{ 255, 0, 0, 255, 0x55, 0x55, 0x55 }, opts);
    var green_bytes: [7]u8 = .{ 0, 255, 0, 255, 0x66, 0x66, 0x66 };
    const green = try render.PixelView.init(&green_bytes, opts);
    const texture = try owner.createTexture(red);
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const full: render.Sample = .{ .destination = render.FractionalRect.fromRect(extent.bounds()), .filter = .linear };
    var bytes: [5 * 3 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 5, .height_px = 3, .stride_bytes = 20, .max_bytes = bytes.len });
    const first = try owner.begin(null);
    try first.clear(black);
    try (try first.canvas()).drawTexture(texture, full);
    const previous = try first.submit();
    const foreign: ExportId = .{ .owner_identity = 0, .slot = 0, .generation = 0 };
    try std.testing.expectError(error.GpuBusy, owner.resize(extent));
    try std.testing.expectError(error.GpuBusy, owner.destroyExport(foreign, null));
    try std.testing.expectError(error.GpuBusy, owner.retireTexture(texture));
    const next = try owner.beginOverlap(null);
    try std.testing.expectError(error.FrameActive, owner.destroyExport(foreign, null));
    try std.testing.expectError(error.FrameActive, owner.retireTexture(texture));
    try std.testing.expectError(error.FrameActive, owner.resize(.{ .width = 17, .height = 9 }));
    try std.testing.expectError(error.FrameActive, owner.beginOverlap(null));
    try std.testing.expectError(error.ImageUnavailable, next.stageTexture(texture, green));
    try next.clear(black);
    try next.stageTexture(texture, green);
    try std.testing.expectError(error.CommandBudget, next.stageTexture(texture, red));
    const canvas = try next.canvas();
    try canvas.drawTexture(texture, full);
    // A synchronous cold cache miss may complete the prior physical
    // fence, but its exact logical token must remain unconsumed.
    const cold = try owner.createTexture(red);
    try owner.destroyTexture(cold);
    try next.prepare();
    @memset(&green_bytes, 0);
    try std.testing.expectError(error.FrameActive, next.clear(black));
    try std.testing.expectError(error.FrameActive, canvas.drawTexture(texture, full));
    try std.testing.expectError(error.FrameActive, next.stageTexture(texture, red));
    try std.testing.expectError(error.GpuBusy, next.submit());
    try std.testing.expectError(error.FrameActive, owner.capture(target));
    try std.testing.expectEqual(@as(u32, 2), owner.usage().textures);
    try previous.wait();
    try std.testing.expectError(error.FrameActive, owner.resize(extent));
    // Do not destroy even logically revoked images until the next
    // recording lease is retired.
    try std.testing.expectEqual(@as(u32, 2), owner.usage().textures);
    const pending = try next.submit();
    try std.testing.expectError(error.StaleFrame, previous.wait());
    try pending.wait();
    try std.testing.expectEqual(@as(u32, 1), owner.usage().textures);
    try owner.capture(target);
    for (0..15) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0 }, bytes[i * 4 ..][0..4]);
    const abandoned = try owner.beginOverlap(null);
    try abandoned.clear(black);
    try abandoned.stageTexture(texture, red);
    try (try abandoned.canvas()).drawTexture(texture, full);
    try abandoned.prepare();
    try abandoned.abort();
    const last = try owner.begin(null);
    try last.clear(black);
    try (try last.canvas()).drawTexture(texture, full);
    try last.end();
    try owner.capture(target);
    for (0..15) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0 }, bytes[i * 4 ..][0..4]);
}

test "overlap allocation rollback and refusal preserve staged and submitted ownership" {
    if (!@import("executor_selection").compute_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 5, .height = 3 };
    const options: vulkan.Options = .{
        .extent = extent,
        .max_commands = 3,
        .max_textures = 2,
        .max_texture_bytes = 16,
        .overlap_upload_bytes = 4,
        .mapping_coordinates = 8,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
    };
    // Raw owner, registry, prepared commands, tile work, centre cache,
    // staged upload, retained-frame owner and deferred retirement slots.
    for (0..8) |index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = index });
        try std.testing.expectError(error.OutOfMemory, Renderer.init(failing.allocator(), options));
    }
    const owner = try Renderer.init(allocator, options);
    defer owner.deinit() catch |err| std.debug.panic("overlap retirement: {t}", .{err});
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
    const large = try render.PixelView.init(&.{ 1, 2, 3, 255, 4, 5, 6, 255 }, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 8,
        .max_bytes = 8,
        .format = .rgba8,
    });
    const texture = try owner.createTexture(red);
    const other = try owner.createTexture(large);
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const full: render.Sample = .{ .destination = render.FractionalRect.fromRect(extent.bounds()), .filter = .linear };
    var bytes: [5 * 3 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 5, .height_px = 3, .stride_bytes = 20, .max_bytes = bytes.len });
    const first = try owner.begin(null);
    try first.clear(black);
    try (try first.canvas()).drawTexture(texture, full);
    const pending = try first.submit();
    const next = try owner.beginOverlap(null);
    try next.clear(black);
    try std.testing.expectError(error.InvalidSourceRegion, next.stageTexture(texture, large));
    try std.testing.expectError(error.TextureBudget, next.stageTexture(other, large));
    try next.stageTexture(texture, green);
    const canvas = try next.canvas();
    try canvas.drawTexture(texture, full);
    try canvas.drawTexture(texture, full);
    try std.testing.expectError(error.MappingBudget, next.prepare());
    // Failed preparation has not sealed or modified the previous image.
    try next.clear(black);
    try next.stageTexture(texture, green);
    try (try next.canvas()).drawTexture(texture, full);
    try next.prepare();
    try next.abort();
    try pending.wait();
    try owner.capture(target);
    for (0..15) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, bytes[i * 4 ..][0..4]);
    const last = try owner.begin(null);
    try last.clear(black);
    try (try last.canvas()).drawTexture(texture, full);
    try last.end();
    try owner.capture(target);
    for (0..15) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, bytes[i * 4 ..][0..4]);
}

test "batched glyph identities remain usable after frame abort and exact async completion" {
    const variants: []const bool = if (@import("executor_selection").compute_enabled) &.{ false, true } else &.{false};
    for (variants) |compute| {
        const extent: render.Extent = .{ .width = 5, .height = 3 };
        const owner = try Renderer.init(std.testing.allocator, .{
            .extent = extent,
            .max_commands = 4,
            .max_textures = 4,
            .max_texture_bytes = 4,
            .cold_upload_bytes = 12,
            .mapping_coordinates = 64,
            .composite = true,
            .max_allocation_bytes = 4 * 1024 * 1024,
            .compute_tiles = compute,
            .overlap_upload_bytes = if (compute) 4 else 0,
        });
        defer owner.deinit() catch |err| std.debug.panic("batch retirement: {t}", .{err});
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
        const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
        const full: render.Sample = .{ .destination = render.FractionalRect.fromRect(extent.bounds()), .filter = .linear };
        const abandoned = try owner.begin(null);
        try abandoned.clear(black);
        const texture = try owner.createTexture(red);
        try (try abandoned.canvas()).drawTexture(texture, full);
        try abandoned.abort();
        try std.testing.expectError(error.TextureUnavailable, owner.updateTexture(texture, .{ .x = 0, .y = 0 }, green));
        const first = try owner.begin(null);
        try first.clear(black);
        try (try first.canvas()).drawTexture(texture, full);
        const prior = try first.submit();
        try std.testing.expectError(error.GpuBusy, owner.flushUploads());
        const next = if (compute) try owner.beginOverlap(null) else blk: {
            try prior.wait();
            break :blk try owner.begin(null);
        };
        try next.clear(black);
        // Compute can admit earlier staged resources before their fence is
        // observed, then a cold allocation observes it without consuming
        // the prior token. New cold data and a staged stream share a draw.
        try (try next.canvas()).drawTexture(texture, full);
        const second = try owner.createTexture(if (compute) red else green);
        var right = full;
        right.destination.x = 3;
        right.destination.width = 2;
        try (try next.canvas()).drawTexture(second, right);
        try owner.destroyTexture(second);
        try std.testing.expectError(error.StaleTexture, (try next.canvas()).drawTexture(second, full));
        if (compute) {
            try next.stageTexture(texture, green);
            try next.prepare();
            try std.testing.expectError(error.GpuBusy, next.submit());
            try prior.wait();
        }
        const final = try next.submit();
        try std.testing.expectError(error.StaleFrame, prior.poll());
        try final.wait();
        try std.testing.expectEqual(@as(u32, 1), owner.usage().textures);
        var bytes: [5 * 3 * 4]u8 = undefined;
        const target = try render.Target.init(&bytes, .{ .width_px = 5, .height_px = 3, .stride_bytes = 20, .max_bytes = bytes.len });
        try owner.capture(target);
        for (0..15) |i| {
            const green_pixel = if (compute) i % 5 < 3 else i % 5 >= 3;
            const expected: [4]u8 = if (green_pixel) .{ 0, 255, 0, 0 } else .{ 0, 0, 255, 0 };
            try std.testing.expectEqualSlices(u8, &expected, bytes[i * 4 ..][0..4]);
        }
    }
}

test "revoked texture storage returns to idle target admission" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 256, .height = 128 };
    const small: render.Extent = .{ .width = 128, .height = 64 };
    const pixels = try allocator.alloc(u8, extent.width * extent.height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 255);
    const source = try render.PixelView.init(pixels, .{ .extent = extent, .stride_bytes = extent.width * 4, .max_bytes = pixels.len, .format = .rgba8 });
    const capture = try render.Target.init(pixels, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = pixels.len });
    const ink: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    for ([_]bool{ false, true }) |compute| {
        if (compute and !@import("executor_selection").compute_enabled) continue;
        var options: vulkan.Options = .{
            .extent = extent,
            .max_targets = 3,
            .max_commands = 4,
            .max_textures = 1,
            .max_texture_bytes = pixels.len,
            .mapping_coordinates = 1024,
            .reserve_transfer_bytes = pixels.len,
            .composite = true,
            .compute_tiles = compute,
            .max_allocation_bytes = 16 * 1024 * 1024,
        };
        const replacement_bytes = measured: {
            const probe = try Renderer.init(allocator, options);
            defer probe.deinit() catch |err| std.debug.panic("admission probe retirement: {t}", .{err});
            const parked = try probe.createTarget(small);
            const replacement = try probe.createTarget(extent);
            const texture = try probe.createTexture(source);
            const info = probe.info();
            const bytes = (try probe.targetInfo(replacement)).image_bytes;
            options.max_allocation_bytes = info.image_bytes - bytes + info.transfer_bytes + @max(bytes, info.texture_bytes);
            try probe.retireTexture(texture);
            try probe.destroyTarget(parked);
            try probe.destroyTarget(replacement);
            break :measured bytes;
        };
        const owner = try Renderer.init(allocator, options);
        defer owner.deinit() catch |err| std.debug.panic("target admission retirement: {t}", .{err});
        const primary = owner.currentTarget();
        const parked = try owner.createTarget(small);
        const frame = try owner.begin(null);
        try frame.clear(ink);
        try frame.end();
        const initial = try owner.targetInfo(primary);
        const hidden = try owner.createTexture(source);
        const full = owner.info();
        try std.testing.expectError(error.MemoryBudget, owner.resizeTarget(parked, extent));
        try std.testing.expectError(error.MemoryBudget, owner.createTarget(extent));
        try std.testing.expectEqual(full, owner.info());

        try owner.destroyTexture(hidden);
        try std.testing.expectError(error.StaleTexture, owner.updateTexture(hidden, .{ .x = 0, .y = 0 }, source));
        try owner.resizeTarget(parked, extent);
        try std.testing.expectEqual(@as(u64, 0), owner.info().texture_bytes);
        try std.testing.expectEqual(replacement_bytes, (try owner.targetInfo(parked)).image_bytes);
        try std.testing.expectEqual(initial, try owner.targetInfo(primary));
        try std.testing.expectEqual(primary, owner.currentTarget());
        try owner.destroyTarget(parked);

        const next = try owner.createTarget(small);
        const other = try owner.createTexture(source);
        try owner.destroyTexture(other);
        const added = try owner.createTarget(extent);
        try std.testing.expectEqual(@as(u32, 0), owner.info().texture_count);
        try owner.destroyTarget(added);
        try owner.destroyTarget(next);
        try owner.capture(capture);
        for (0..extent.width * extent.height) |i| try std.testing.expectEqualSlices(u8, &.{ ink.blue, ink.green, ink.red, 0 }, pixels[i * 4 ..][0..4]);
        std.debug.print("idle target admission: compute={} revoked={d} replacement={d} budget={d}\n", .{ compute, full.texture_bytes, replacement_bytes, options.max_allocation_bytes });
    }
}

test "completed target sampling borrows exact storage through frame retirement" {
    if (!@import("executor_selection").compute_enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    const extent: render.Extent = .{ .width = 17, .height = 13 };
    const options: vulkan.Options = .{
        .extent = extent,
        .max_targets = 3,
        .sample_targets = true,
        .max_commands = 16,
        .max_textures = 4,
        .max_texture_bytes = 4096,
        .mapping_coordinates = 256,
        .overlap_upload_bytes = 16,
        .composite = true,
        .compute_tiles = true,
        .max_allocation_bytes = 16 * 1024 * 1024,
    };
    var invalid = options;
    invalid.max_textures = 512;
    try std.testing.expectError(error.TextureLimit, Renderer.init(a, invalid));
    invalid = options;
    invalid.compute_tiles = false;
    try std.testing.expectError(error.BackendUnavailable, Renderer.init(a, invalid));
    invalid = options;
    invalid.max_targets = 1;
    try std.testing.expectError(error.BackendUnavailable, Renderer.init(a, invalid));
    invalid = options;
    invalid.mapping_coordinates = 0;
    try std.testing.expectError(error.MappingUnavailable, Renderer.init(a, invalid));
    const owner = try Renderer.init(a, options);
    defer owner.deinit() catch |err| std.debug.panic("target sampling retirement: {t}", .{err});
    const main = owner.currentTarget();
    const size: render.Extent = .{ .width = 5, .height = 3 };
    const source = try owner.createTarget(size);
    const second = try owner.createTarget(.{ .width = 3, .height = 2 });
    const background: render.Rgb = .{ .red = 11, .green = 37, .blue = 193 };
    const red: render.Rgb = .{ .red = 249, .green = 5, .blue = 17 };
    const green: render.Rgb = .{ .red = 22, .green = 211, .blue = 71 };
    const sample: render.Sample = .{ .destination = .{ .x = 1.25, .y = 2.5, .width = 11, .height = 7.75 }, .filter = .linear, .opacity = 173, .source = .{ .x = 1, .y = 0, .width = 4, .height = 3 } };
    const empty = try owner.begin(null);
    try empty.clear(background);
    const ec = try empty.canvas();
    try std.testing.expectError(error.TargetActive, ec.drawTarget(main, sample));
    try std.testing.expectError(error.ImageUnavailable, ec.drawTarget(source, sample));
    var foreign = source;
    foreign.owner_identity +%= 1;
    try std.testing.expectError(error.WrongOwner, ec.drawTarget(foreign, sample));
    try empty.abort();

    try owner.selectTarget(source);
    const initial = try owner.begin(null);
    try initial.clear(red);
    try (try initial.canvas()).fillRect(.{ .x = 2, .y = 1, .width = 3, .height = 2 }, green);
    try initial.end();
    try owner.selectTarget(second);
    const other = try owner.begin(null);
    try other.clear(green);
    try (try other.canvas()).fillRect(.{ .x = 1, .y = 0, .width = 2, .height = 1 }, red);
    try other.end();

    var source_bytes: [5 * 3 * 4]u8 = undefined;
    var second_bytes: [3 * 2 * 4]u8 = undefined;
    const source_pixels = try render.Target.init(&source_bytes, .{ .width_px = 5, .height_px = 3, .stride_bytes = 20, .max_bytes = source_bytes.len });
    const second_pixels = try render.Target.init(&second_bytes, .{ .width_px = 3, .height_px = 2, .stride_bytes = 12, .max_bytes = second_bytes.len });
    try owner.capture(second_pixels);
    try owner.selectTarget(source);
    try owner.capture(source_pixels);
    const source_view = try render.PixelView.init(&source_bytes, .{ .extent = size, .stride_bytes = 20, .max_bytes = source_bytes.len, .format = .xrgb8888 });
    const second_view = try render.PixelView.init(&second_bytes, .{ .extent = .{ .width = 3, .height = 2 }, .stride_bytes = 12, .max_bytes = second_bytes.len, .format = .xrgb8888 });
    // An ordinary texture uses the disjoint texture namespace and stays
    // live alongside two sampled targets.
    const texture = try owner.createTexture(second_view);
    // zig-audit: acknowledge catch_unreachable
    // reason: The exact live texture outlives every completed test frame.
    defer owner.destroyTexture(texture) catch unreachable;
    try owner.selectTarget(main);
    const usage = owner.info();
    const viewport: render.Viewport = .{ .logical = .{ .width = 12, .height = 9 }, .physical = .{ .x = 1, .y = 1, .width = 15, .height = 11 } };
    var expected: [17 * 13 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const opts: render.Target.Options = .{ .width_px = 17, .height_px = 13, .stride_bytes = 68, .max_bytes = expected.len };
    const cpu_target = try render.Target.init(&expected, opts);
    const gpu_target = try render.Target.init(&actual, opts);
    try cpu_target.clear(background);
    const cpu = try (try render.Canvas.rootMapped(cpu_target, viewport)).child(.{ .x = -2, .y = 1, .width = 12, .height = 6 });
    const second_sample: render.Sample = .{ .destination = .{ .x = 5, .y = -1, .width = 4.25, .height = 5.5 }, .filter = .nearest };
    try cpu.drawImage(source_view, sample);
    try cpu.drawImage(second_view, second_sample);
    try cpu.drawImage(second_view, .{ .destination = .{ .x = 3, .y = 0, .width = 3, .height = 2 }, .filter = .nearest });
    const frame = try owner.begin(viewport);
    try frame.clear(background);
    const canvas = try (try frame.canvas()).child(.{ .x = -2, .y = 1, .width = 12, .height = 6 });
    try canvas.drawTarget(source, sample);
    try canvas.drawTarget(second, second_sample);
    try canvas.drawTexture(texture, .{ .destination = .{ .x = 3, .y = 0, .width = 3, .height = 2 }, .filter = .nearest });
    var invalid_crop = sample;
    invalid_crop.source = .{ .x = 4, .y = 2, .width = 2, .height = 2 };
    try std.testing.expectError(error.InvalidSourceRegion, canvas.drawTarget(source, invalid_crop));
    try std.testing.expectError(error.FrameActive, owner.selectTarget(source));
    try std.testing.expectError(error.FrameActive, owner.resizeTarget(source, .{ .width = 4, .height = 3 }));
    try std.testing.expectError(error.FrameActive, owner.destroyTarget(second));
    const submitted = try frame.submit();
    try std.testing.expectError(error.GpuBusy, owner.selectTarget(source));
    try std.testing.expectError(error.GpuBusy, owner.resizeTarget(source, size));
    try std.testing.expectError(error.GpuBusy, owner.destroyTarget(second));
    try submitted.wait();
    try std.testing.expectError(error.StaleFrame, canvas.drawTarget(source, sample));
    try owner.capture(gpu_target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try std.testing.expectEqual(usage, owner.info());
    // Preserve may use either formerly sampled target immediately after
    // retirement. Compare the completed bytes before changing them.
    try owner.selectTarget(source);
    var unchanged: [source_bytes.len]u8 = undefined;
    const check = try render.Target.init(&unchanged, .{ .width_px = 5, .height_px = 3, .stride_bytes = 20, .max_bytes = unchanged.len });
    try owner.capture(check);
    try std.testing.expectEqualSlices(u8, &source_bytes, &unchanged);
    const repair = try owner.begin(null);
    try repair.preserve();
    try (try repair.canvas()).fillRect(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, green);
    try repair.end();
    try owner.capture(source_pixels);
    try owner.selectTarget(main);
    // Clearing or abandoning a recorded borrow must not execute it.
    const discard = try owner.begin(null);
    try discard.clear(red);
    try (try discard.canvas()).drawTarget(source, sample);
    try discard.clear(background);
    try discard.end();
    try owner.capture(gpu_target);
    try cpu_target.clear(background);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    const abort = try owner.begin(null);
    try abort.preserve();
    try (try abort.canvas()).drawTarget(source, sample);
    try abort.abort();
    try owner.capture(gpu_target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    // Same-size resize keeps completed pixels. Actual replacement
    // invalidates readiness, not the target identity or other targets.
    try owner.resizeTarget(source, size);
    const same = try owner.begin(null);
    try same.clear(background);
    try (try same.canvas()).drawTarget(source, sample);
    try same.abort();
    try owner.resizeTarget(source, .{ .width = 4, .height = 3 });
    const replaced = try owner.begin(null);
    try replaced.clear(background);
    try std.testing.expectError(error.ImageUnavailable, (try replaced.canvas()).drawTarget(source, sample));
    try (try replaced.canvas()).drawTarget(second, second_sample);
    try replaced.end();
    try owner.selectTarget(source);
    const rebuilt = try owner.begin(null);
    try rebuilt.clear(red);
    try rebuilt.end();
    try owner.selectTarget(main);
    const current = try owner.begin(null);
    try current.clear(background);
    try (try current.canvas()).drawTarget(source, .{ .destination = .{ .x = 0, .y = 0, .width = 4, .height = 3 }, .filter = .nearest });
    try current.end();
    try owner.destroyTarget(source);
    const reused = try owner.createTarget(size);
    try std.testing.expectEqual(source.slot, reused.slot);
    try std.testing.expect(source.generation != reused.generation);
    const stale = try owner.begin(null);
    try stale.clear(background);
    try std.testing.expectError(error.StaleTarget, (try stale.canvas()).drawTarget(source, sample));
    try std.testing.expectError(error.ImageUnavailable, (try stale.canvas()).drawTarget(reused, sample));
    try stale.abort();
    try owner.selectTarget(reused);
    const initialized = try owner.begin(null);
    try initialized.clear(green);
    try initialized.end();
    try owner.selectTarget(main);
    const fresh = try owner.begin(null);
    try fresh.clear(background);
    const fresh_sample: render.Sample = .{ .destination = .{ .x = 2, .y = 1, .width = 5, .height = 3 }, .filter = .nearest };
    try (try fresh.canvas()).drawTarget(reused, fresh_sample);
    try fresh.end();
    try owner.capture(gpu_target);
    try cpu_target.clear(background);
    try (try render.Canvas.root(cpu_target)).fillRect(.{ .x = 2, .y = 1, .width = 5, .height = 3 }, green);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    const overlap = try owner.beginOverlap(null);
    try overlap.clear(background);
    try std.testing.expectError(error.BackendUnavailable, (try overlap.canvas()).drawTarget(second, second_sample));
    try overlap.abort();
    try owner.destroyTarget(reused);
    try owner.destroyTarget(second);
    try std.testing.expectEqual(@as(u32, 1), owner.info().target_count);

    var disabled_options = options;
    disabled_options.sample_targets = false;
    const disabled = try Renderer.init(a, disabled_options);
    defer disabled.deinit() catch |err| std.debug.panic("disabled target sampling retirement: {t}", .{err});
    const disabled_target = try disabled.createTarget(size);
    const disabled_frame = try disabled.begin(null);
    try disabled_frame.clear(background);
    try std.testing.expectError(error.BackendUnavailable, (try disabled_frame.canvas()).drawTarget(disabled_target, sample));
    try disabled_frame.abort();
}

test "mask runs match ordered draws and roll back invalid crops, geometry and command overflow" {
    const variants: []const bool = if (@import("executor_selection").compute_enabled) &.{ false, true } else &.{false};
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: render.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    for (variants) |compute| {
        const owner = try Renderer.init(std.testing.allocator, .{
            .extent = .{ .width = 8, .height = 4 },
            .max_commands = 2,
            .max_textures = 2,
            .max_texture_bytes = 4,
            .mapping_coordinates = 10,
            .composite = true,
            .compute_tiles = compute,
            .max_allocation_bytes = 4 * 1024 * 1024,
        });
        defer owner.deinit() catch |err| std.debug.panic("mask retirement {t}", .{err});
        const alpha = try owner.createTexture(try render.PixelView.init(&.{ 32, 64, 144, 255 }, .{
            .extent = .{ .width = 4, .height = 1 },
            .stride_bytes = 4,
            .max_bytes = 4,
            .format = .alpha8,
        }));
        const color = try owner.createTexture(try render.PixelView.init(&.{ 32, 64, 144, 255 }, .{
            .extent = .{ .width = 1, .height = 1 },
            .stride_bytes = 4,
            .max_bytes = 4,
            .format = .rgba8,
        }));
        const a: Canvas.Mask = .{ .source = .{ .x = 1, .y = 0, .width = 3, .height = 1 }, .x = -1, .y = 0, .tint = red };
        const b: Canvas.Mask = .{ .source = .{ .x = 0, .y = 0, .width = 2, .height = 1 }, .x = 1, .y = 0, .opacity = 183, .tint = green };
        var wrong = b;
        wrong.x = 40;
        wrong.source.x = 3;
        var hidden = a;
        hidden.x = 50;
        var transparent = b;
        transparent.opacity = 0;
        var overflow = a;
        overflow.x = std.math.maxInt(i32);
        // Unit, integral, fractional up/down and asymmetric projection.
        for ([_][3]u32{ .{ 6, 6, 2 }, .{ 6, 3, 2 }, .{ 5, 4, 3 }, .{ 6, 4, 3 }, .{ 7, 4, 3 }, .{ 5, 6, 2 } }) |size| {
            const vp: render.Viewport = .{ .logical = .{ .width = size[1], .height = 2 }, .physical = .{ .x = 1, .y = 1, .width = size[0], .height = size[2] } };
            var captures: [2][128]u8 = undefined;
            for (&captures, 0..) |*pixels, index| {
                const frame = try owner.begin(vp);
                try frame.clear(black);
                const canvas = try (try frame.canvas()).child(.{ .x = 0, .y = 0, .width = 3, .height = 1 });
                if (index == 0) {
                    for ([_]Canvas.Mask{ a, b }) |m| try canvas.drawTextureMask(alpha, .{
                        .destination = .{
                            .x = @floatFromInt(m.x),
                            .y = @floatFromInt(m.y),
                            .width = @floatFromInt(m.source.width),
                            .height = 1,
                        },
                        .source = m.source,
                        .filter = .nearest,
                        .opacity = m.opacity,
                    }, m.tint);
                } else {
                    try std.testing.expectError(error.FormatMismatch, canvas.drawTextureMasks(color, &.{a}));
                    try std.testing.expectError(error.InvalidSourceRegion, canvas.drawTextureMasks(alpha, &.{ a, wrong }));
                    try std.testing.expectError(error.InvalidGeometry, canvas.drawTextureMasks(alpha, &.{ a, overflow }));
                    try std.testing.expectError(error.CommandBudget, canvas.drawTextureMasks(alpha, &.{ a, b, a }));
                    var forged = canvas;
                    forged.clip.?.x = -1;
                    try std.testing.expectError(error.InvalidGeometry, forged.drawTextureMasks(alpha, &.{a}));
                    try canvas.drawTextureMasks(alpha, &.{});
                    try canvas.drawTextureMasks(alpha, &.{ a, hidden, transparent, b });
                }
                try frame.end();
                try std.testing.expectError(error.StaleFrame, canvas.drawTextureMasks(alpha, &.{a}));
                try owner.capture(try render.Target.init(pixels, .{ .width_px = 8, .height_px = 4, .stride_bytes = 32, .max_bytes = 128 }));
            }
            try std.testing.expectEqualSlices(u8, &captures[0], &captures[1]);
            try std.testing.expect(!std.mem.eql(u8, captures[1][0..4], captures[1][36..40]));
        }
        const last = try owner.begin(null);
        try last.clear(black);
        const canvas = try last.canvas();
        try canvas.drawTextureMasks(alpha, &.{a});
        try owner.destroyTexture(alpha);
        try std.testing.expectError(error.StaleTexture, canvas.drawTextureMasks(alpha, &.{a}));
        try last.end();
        try owner.destroyTexture(color);
    }
}
