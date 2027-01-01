//! Bounded GLES frames into independently owned DMA-BUF targets.
//! One caller-serialized context owns all images and exact frame identities.
const std = @import("std");
const render = @import("wattle_render");
const gl = @import("gles_abi");
const device = @import("device.zig");
const target = @import("target.zig");
const texture = @import("texture.zig");
const pipeline = @import("pipeline.zig");
const command = @import("commands.zig");
const result = @import("result.zig");

const scaled_nearest_side_limit: u32 = 4096;

/// Explicit renderer operation failures.
pub const Error = result.Error;
/// Borrowed render-node admission and exact destination read selection.
pub const DeviceOptions = device.Options;
/// Explicit GLES feedback mechanism.
pub const DestinationRead = device.DestinationRead;
/// Exact independently owned target identity.
pub const TargetId = render.dmabuf.ExportId;
/// Exact completed producer write identity.
pub const ExportWrite = render.dmabuf.ExportWrite;
/// Exact external release receipt.
pub const ExportRelease = render.dmabuf.ExportRelease;

/// Fixed owner bounds. Actual target backing bytes and retained texture
/// payloads have separate explicit budgets.
pub const Options = struct {
    device: DeviceOptions,
    max_extent: render.Extent,
    max_targets: u32,
    max_target_bytes: u64,
    limits: render.Limits,
    max_commands: u32,
    /// Q16 mapping axes and five words per nonzero rounded sample clip.
    max_coordinates: u32,
};

/// Exact status and physical extent of a retained image.
pub const TargetInfo = struct {
    extent: render.Extent,
    image_bytes: u64,
    ready: bool,
    published: bool,
    modifier: u64,
};

/// Caller-visible budget and usage snapshot.
pub const Info = struct {
    render_device: u64,
    targets: u32,
    target_bytes: u64,
    textures: render.Usage,
    command_bytes: usize,
    coordinate_bytes: usize,
    schedule_bytes: usize,
};

const Registry = render.texture_registry.Table(texture.Resource);
const Publication = enum { local, acquire_exported, published, released };
const Target = struct {
    generation: u64,
    image: target.Image,
    write: ?u64 = null,
    completion_fd: i32 = -1,
    publication: Publication = .local,

    fn clearWrite(self: *Target) void {
        device.close(self.completion_fd);
        self.completion_fd = -1;
        self.write = null;
        self.publication = .local;
    }
};

const Active = struct {
    serial: u64,
    target: TargetId,
    viewport: render.Viewport,
    load: ?pipeline.Load = null,
    used: usize = 0,
    coordinates: usize = 0,
};
const Pending = struct {
    const Kind = enum { synchronous, external };
    write: ExportWrite,
    kind: Kind,
};
const CentreKey = struct { logical: f64, physical: f64 };
const State = struct {
    allocator: std.mem.Allocator,
    options: Options,
    device: device.Device,
    pipeline: pipeline.Pipeline,
    resources: Registry,
    targets: []?Target,
    commands: []command.Instance,
    coordinates: []u32,
    centres: []f64,
    centre_keys: [2]?CentreKey = @splat(null),
    next_target: u64 = 1,
    next_frame: u64 = 1,
    target_bytes: u64 = 0,
    target_count: u32 = 0,
    usage: render.Usage = .{ .textures = 0, .texture_bytes = 0 },
    retired: u32 = 0,
    active: ?Active = null,
    pending: ?Pending = null,
    failed: bool = false,

    fn lookup(self: *State, id: TargetId) Error!*Target {
        if (id.owner_identity != self.resources.identity) return error.WrongOwner;
        if (id.slot >= self.targets.len) return error.StaleExport;
        if (self.targets[id.slot]) |*entry| {
            if (entry.generation == id.generation) return entry;
        }
        return error.StaleExport;
    }

    fn requireUsable(self: *State) Error!void {
        try self.device.requireThread();
        if (self.failed) return error.BackendFailed;
        if (self.pending != null) return error.GpuBusy;
    }

    fn exportEntry(self: *State, write: ExportWrite) Error!*Target {
        try self.device.requireThread();
        if (self.failed) return error.BackendFailed;
        if (self.active != null) return error.FrameActive;
        const entry = try self.lookup(write.image);
        if (entry.write != write.serial) return error.StaleExport;
        if (self.pending) |pending| {
            if (pending.kind != .external or !std.meta.eql(pending.write, write)) return error.GpuBusy;
        }
        return entry;
    }

    fn requireIdle(self: *State) Error!void {
        try self.requireUsable();
        if (self.active != null) return error.FrameActive;
    }

    fn textureLookup(self: *State, handle: render.Texture) Error!*texture.Resource {
        const resource = try self.resources.lookup(handle);
        if (resource.retired) return error.StaleTexture;
        return resource;
    }

    fn retireTexture(self: *State, handle: render.Texture, resource: *const texture.Resource) void {
        std.debug.assert(self.usage.textures > 0 and self.usage.texture_bytes >= resource.payload());
        gl.glDeleteTextures(1, &resource.name);
        self.usage.textures -= 1;
        self.usage.texture_bytes -= resource.payload();
        self.resources.remove(handle);
    }

    fn drain(self: *State) void {
        if (self.retired == 0) return;
        for (self.resources.slots, 0..) |*slot, index| {
            if (slot.*) |*resource| {
                if (!resource.retired) continue;
                self.retireTexture(.{ .owner_identity = self.resources.identity, .slot = @intCast(index), .generation = resource.generation }, resource);
                self.retired -= 1;
            }
        }
        std.debug.assert(self.retired == 0);
    }

    fn finishPending(self: *State) Error!void {
        const pending = self.pending orelse return;
        const write = pending.write;
        const entry = try self.lookup(write.image);
        std.debug.assert(entry.write == write.serial and entry.completion_fd >= 0);
        try device.wait(entry.completion_fd);
        self.pending = null;
        self.device.activate() catch |err| {
            self.failed = true;
            return err;
        };
        self.drain();
    }

    fn writeAxis(self: *State, lane: usize, axis: render.sampling_mapping.Axis, start: u32, output: []u32) void {
        const count: usize = @intFromFloat(axis.physical_extent);
        const reserve = if (lane == 0) self.options.max_extent.width else self.options.max_extent.height;
        const offset = if (lane == 0) 0 else self.options.max_extent.width;
        std.debug.assert(lane < 2 and count <= reserve and start + output.len <= count);
        const key: CentreKey = .{ .logical = axis.logical_extent, .physical = axis.physical_extent };
        const centres = self.centres[offset..][0..count];
        if (self.centre_keys[lane] == null or !std.meta.eql(self.centre_keys[lane].?, key)) {
            axis.writeCentres(0, centres);
            self.centre_keys[lane] = key;
        }
        axis.writeCoordinatesFromCentres(centres[start..][0..output.len], output);
    }
};

/// Opaque renderer authority. Its context, borrowed frames, targets and
/// textures remain exclusively owned for their admitted lifetimes.
// zig-audit: acknowledge opaque_type
// reason: The public renderer cannot mutate the stable owner or its leases.
pub const Renderer = opaque {
    fn state(self: *Renderer) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: This is the exact stable State allocation made at admission.
        // zig-audit: acknowledge align_cast
        // reason: The originating allocator establishes State alignment.
        return @ptrCast(@alignCast(self));
    }

    /// Reserve bounded host work and create one admitted headless GLES context.
    pub fn init(allocator: std.mem.Allocator, options: Options) Error!*Renderer {
        try validateOptions(options);
        const impl = try allocator.create(State);
        errdefer allocator.destroy(impl);
        const resources = try Registry.init(allocator, options.limits.max_textures);
        errdefer resources.deinit(allocator);
        const targets = try allocator.alloc(?Target, options.max_targets);
        errdefer allocator.free(targets);
        @memset(targets, null);
        const commands = try allocator.alloc(command.Instance, options.max_commands);
        errdefer allocator.free(commands);
        const coordinates = try allocator.alloc(u32, std.mem.alignForward(usize, options.max_coordinates, 1024));
        errdefer allocator.free(coordinates);
        const centres = try allocator.alloc(f64, @as(usize, options.max_extent.width) + options.max_extent.height);
        errdefer allocator.free(centres);
        var gpu = try device.Device.init(options.device);
        errdefer gpu.deinit();
        if (options.max_extent.width > gpu.max_texture_side or options.max_extent.height > gpu.max_texture_side or coordinates.len / 1024 > gpu.max_texture_side) return error.InvalidExtent;
        const drawing = try pipeline.Pipeline.init(&gpu, allocator, options.max_extent, options.max_commands);
        impl.* = .{
            .allocator = allocator,
            .options = options,
            .device = gpu,
            .pipeline = drawing,
            .resources = resources,
            .targets = targets,
            .commands = commands,
            .coordinates = coordinates,
            .centres = centres,
        };
        // zig-audit: acknowledge ptr_cast
        // reason: Hide the stable state allocation behind the opaque owner.
        return @ptrCast(impl);
    }

    /// Retire every local resource after exact completion. A published image
    /// or timed-out fence keeps this owner live until explicit retirement.
    pub fn deinit(self: *Renderer) Error!void {
        const impl = self.state();
        try impl.device.requireThread();
        for (impl.targets) |slot| if (slot) |entry| {
            if (entry.publication == .published) return error.ExportBusy;
        };
        if (impl.pending != null) try impl.finishPending();
        try impl.device.activate();
        for (impl.resources.slots) |slot| if (slot) |resource| gl.glDeleteTextures(1, &resource.name);
        for (impl.targets) |*slot| if (slot.*) |*entry| {
            entry.clearWrite();
            entry.image.deinit(&impl.device);
        };
        impl.pipeline.deinit(impl.allocator);
        impl.device.deinit();
        const allocator = impl.allocator;
        impl.resources.deinit(allocator);
        allocator.free(impl.targets);
        allocator.free(impl.commands);
        allocator.free(impl.coordinates);
        allocator.free(impl.centres);
        allocator.destroy(impl);
    }

    /// Admit a target with its exact caller-selected extent and modifier.
    pub fn createTarget(self: *Renderer, extent: render.Extent, modifier: u64) Error!TargetId {
        const impl = self.state();
        try impl.requireIdle();
        try validateExtent(impl.options.max_extent, extent);
        if (impl.next_target == std.math.maxInt(u64)) return error.IdentityExhausted;
        const index = for (impl.targets, 0..) |slot, index| {
            if (slot == null) break index;
        } else return error.TargetLimit;
        try impl.device.activate();
        const image = try target.Image.init(&impl.device, extent, modifier, impl.options.max_target_bytes - impl.target_bytes);
        const generation = impl.next_target;
        impl.targets[index] = .{ .generation = generation, .image = image };
        impl.target_count += 1;
        impl.target_bytes += image.info.allocation_bytes;
        impl.next_target += 1;
        return .{ .owner_identity = impl.resources.identity, .slot = @intCast(index), .generation = generation };
    }

    /// Replace a local target transactionally, retaining its exact identity.
    pub fn resizeTarget(self: *Renderer, id: TargetId, extent: render.Extent) Error!void {
        const impl = self.state();
        try impl.requireIdle();
        try validateExtent(impl.options.max_extent, extent);
        const entry = try impl.lookup(id);
        if (entry.publication == .published) return error.ExportBusy;
        if (std.meta.eql(entry.image.info.extent, extent)) return;
        try impl.device.activate();
        const replacement = try target.Image.init(&impl.device, extent, entry.image.info.modifier, impl.options.max_target_bytes - impl.target_bytes);
        impl.target_bytes -= entry.image.info.allocation_bytes;
        entry.clearWrite();
        entry.image.deinit(&impl.device);
        entry.image = replacement;
        impl.target_bytes += replacement.info.allocation_bytes;
    }

    /// Retire one exact local target after its write and any release complete.
    pub fn destroyTarget(self: *Renderer, id: TargetId) Error!void {
        const impl = self.state();
        try impl.requireIdle();
        const entry = try impl.lookup(id);
        if (entry.publication == .published) return error.ExportBusy;
        try impl.device.activate();
        impl.target_bytes -= entry.image.info.allocation_bytes;
        impl.target_count -= 1;
        entry.clearWrite();
        entry.image.deinit(&impl.device);
        impl.targets[id.slot] = null;
    }

    /// Report the selected target's actual admitted allocation metadata.
    pub fn targetInfo(self: *Renderer, id: TargetId) Error!TargetInfo {
        const impl = self.state();
        try impl.device.requireThread();
        const entry = try impl.lookup(id);
        return .{
            .extent = entry.image.info.extent,
            .image_bytes = entry.image.info.allocation_bytes,
            .ready = entry.write != null and (impl.pending == null or !std.meta.eql(impl.pending.?.write.image, id)),
            .published = entry.publication == .published,
            .modifier = entry.image.info.modifier,
        };
    }

    /// Report the actual selected render node and EGL-proven primary node.
    pub fn dmabufDevice(self: *Renderer) Error!render.dmabuf.DmaBufDevice {
        const impl = self.state();
        try impl.device.requireThread();
        return impl.device.identity;
    }

    /// Query the exact renderable modifier on this selected device.
    pub fn supportsTargetModifier(self: *Renderer, extent: render.Extent, modifier: u64) Error!bool {
        const impl = self.state();
        try impl.requireIdle();
        try validateExtent(impl.options.max_extent, extent);
        return impl.device.supportsModifier(modifier);
    }

    /// Export allocation metadata and an owned fd, without granting access.
    pub fn exportMemory(self: *Renderer, id: TargetId) Error!render.dmabuf.ExportMemory {
        const impl = self.state();
        try impl.requireIdle();
        const entry = try impl.lookup(id);
        return .{ .info = entry.image.info, .fd = try device.duplicate(entry.image.fd) };
    }

    /// Observe committed payloads and actual explicit target bytes.
    pub fn info(self: *Renderer) Info {
        const impl = self.state();
        return .{
            .render_device = impl.device.identity.render,
            .targets = impl.target_count,
            .target_bytes = impl.target_bytes,
            .textures = impl.usage,
            .command_bytes = impl.pipeline.instance_bytes,
            .coordinate_bytes = impl.pipeline.coordinate_rows * 1024 * 4,
            .schedule_bytes = if (impl.pipeline.schedule) |schedule| schedule.bytes() else 0,
        };
    }

    /// Report retained texture payload accounting.
    pub fn usage(self: *Renderer) render.Usage {
        return self.state().usage;
    }

    /// Copy one checked source view into a retained texture.
    pub fn createTexture(self: *Renderer, source: render.PixelView) Error!render.Texture {
        const impl = self.state();
        try impl.requireUsable();
        try source.validate();
        if (source.extent.width > 4096 or source.extent.height > 4096 or source.extent.width > impl.device.max_texture_side or source.extent.height > impl.device.max_texture_side) return error.InvalidExtent;
        const bytes = @as(usize, source.extent.width) * source.extent.height * source.format.bytesPerPixel();
        if (bytes > impl.options.limits.max_texture_bytes or bytes > impl.options.limits.max_total_texture_bytes - impl.usage.texture_bytes) return error.TextureBudget;
        const handle = try impl.resources.next();
        try impl.device.activate();
        const name = texture.create(source) catch |err| {
            impl.failed = true;
            return err;
        };
        impl.resources.insert(handle, .{ .generation = handle.generation, .name = name, .extent = source.extent, .format = source.format });
        impl.usage.textures += 1;
        impl.usage.texture_bytes += bytes;
        return handle;
    }

    /// Update a contained retained texture before recording any dependent draw.
    pub fn updateTexture(self: *Renderer, handle: render.Texture, origin: render.Offset, source: render.PixelView) Error!void {
        const impl = self.state();
        try impl.requireIdle();
        const resource = try impl.textureLookup(handle);
        try source.validate();
        if (resource.format != source.format) return error.FormatMismatch;
        if (@as(u64, origin.x) + source.extent.width > resource.extent.width or @as(u64, origin.y) + source.extent.height > resource.extent.height) return error.InvalidSourceRegion;
        try impl.device.activate();
        texture.upload(resource.name, origin, source) catch |err| {
            impl.failed = true;
            return err;
        };
    }

    /// Revoke a texture immediately; retain its storage through admitted draws.
    pub fn destroyTexture(self: *Renderer, handle: render.Texture) Error!void {
        const impl = self.state();
        try impl.device.requireThread();
        const resource = try impl.textureLookup(handle);
        if (impl.active != null or impl.pending != null or impl.failed) {
            resource.retired = true;
            impl.retired += 1;
            return;
        }
        try impl.device.activate();
        impl.retireTexture(handle, resource);
    }

    /// Borrow one exact local target for recording.
    pub fn begin(self: *Renderer, id: TargetId, viewport: ?render.Viewport) Error!Frame {
        const impl = self.state();
        try impl.requireIdle();
        const entry = try impl.lookup(id);
        if (entry.publication == .published) return error.ExportBusy;
        if (impl.next_frame == std.math.maxInt(u64)) return error.IdentityExhausted;
        const geometry = try render.Geometry.root(entry.image.info.extent, viewport);
        const serial = impl.next_frame;
        impl.next_frame += 1;
        impl.active = .{ .serial = serial, .target = id, .viewport = geometry.viewport };
        return .{ .owner = self, .owner_identity = impl.resources.identity, .serial = serial };
    }

    /// Explicitly observe any retained timed-out producer completion.
    pub fn recover(self: *Renderer) Error!void {
        const impl = self.state();
        try impl.device.requireThread();
        if (impl.active != null) return error.FrameActive;
        if (impl.pending) |pending| if (pending.kind == .external) return error.GpuBusy;
        try impl.finishPending();
        if (impl.failed) return error.BackendFailed;
    }

    /// Report the exact completed local target occurrence.
    pub fn completedWrite(self: *Renderer, id: TargetId) Error!ExportWrite {
        const impl = self.state();
        try impl.requireIdle();
        const entry = try impl.lookup(id);
        return .{ .image = id, .serial = entry.write orelse return error.ImageUnavailable };
    }

    /// Borrow the exact queued or completed write's acquire fence.
    pub fn exportCompletion(self: *Renderer, write: ExportWrite) Error!i32 {
        const entry = try self.state().exportEntry(write);
        switch (entry.publication) {
            .published => return error.ExportBusy,
            .released => return error.StaleExport,
            .local, .acquire_exported => {},
        }
        const fd = try device.duplicate(entry.completion_fd);
        entry.publication = .acquire_exported;
        return fd;
    }

    /// Record an exact external read only after exporting its acquire fence.
    pub fn publishExport(self: *Renderer, write: ExportWrite) Error!void {
        const entry = try self.state().exportEntry(write);
        switch (entry.publication) {
            .local => return error.ExportCompletionRequired,
            .published => return error.ExportBusy,
            .released => return error.StaleExport,
            .acquire_exported => entry.publication = .published,
        }
    }

    /// Observe only the specified producer fence, preserving publication.
    pub fn finishExport(self: *Renderer, write: ExportWrite) Error!void {
        const impl = self.state();
        // zig-audit: acknowledge discard
        // reason: Validation binds the wait to this exact producer occurrence.
        _ = try impl.exportEntry(write);
        try impl.finishPending();
    }

    /// Retire an exact unpublished write without inventing a consumer release.
    pub fn cancelExport(self: *Renderer, write: ExportWrite) Error!void {
        const impl = self.state();
        const entry = try impl.exportEntry(write);
        if (entry.publication == .published) return error.ExportReleaseRequired;
        if (entry.publication == .released) return error.StaleExport;
        try impl.finishPending();
        entry.clearWrite();
    }

    /// Reclaim a published image using only its matching signaled release.
    pub fn release(self: *Renderer, receipt: ExportRelease) Error!void {
        const impl = self.state();
        try impl.device.requireThread();
        const entry = try impl.lookup(receipt.write.image);
        if (entry.publication != .published or entry.write != receipt.write.serial) return error.StaleExport;
        try render.dmabuf.requireSignaled(receipt.fd);
        entry.publication = .released;
    }

    /// Capture a completed local image to a caller-owned padded XRGB target.
    /// Failure leaves caller storage untouched.
    pub fn capture(self: *Renderer, id: TargetId, destination: render.Target) Error!void {
        const impl = self.state();
        try impl.requireIdle();
        const entry = try impl.lookup(id);
        if (entry.publication == .published) return error.ExportBusy;
        if (entry.write == null) return error.ImageUnavailable;
        try destination.validate();
        const size = entry.image.info.extent;
        if (destination.width_px != size.width or destination.height_px != size.height) return error.InvalidExtent;
        try impl.device.activate();
        const buffer = try impl.allocator.alloc(u8, @as(usize, size.width) * size.height * 4);
        defer impl.allocator.free(buffer);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, entry.image.view.framebuffer);
        gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);
        gl.glReadPixels(0, 0, @intCast(size.width), @intCast(size.height), gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, buffer.ptr);
        result.check() catch |err| {
            impl.failed = true;
            return err;
        };
        for (0..size.height) |y| for (0..size.width) |x| {
            const rgba = buffer[(y * size.width + x) * 4 ..][0..4];
            const ink: render.Rgb = .{ .red = rgba[0], .green = rgba[1], .blue = rgba[2] };
            destination.pixels[y * destination.stride_bytes + x * 4 ..][0..4].* = std.mem.toBytes(ink.word());
        };
    }
};

fn validateOptions(options: Options) Error!void {
    try options.max_extent.validate();
    if (options.max_extent.width > 4096 or options.max_extent.height > 4096) return error.InvalidExtent;
    if (options.max_targets == 0 or options.max_targets > 64 or options.max_target_bytes == 0) return error.MemoryBudget;
    if (options.limits.max_textures > 4096 or options.limits.max_texture_bytes > options.limits.max_total_texture_bytes) return error.TextureBudget;
    if (options.max_commands == 0 or options.max_commands > 65536) return error.CommandBudget;
    if (options.max_coordinates == 0 or options.max_coordinates > 2 * 1024 * 1024) return error.MappingBudget;
}

fn validateExtent(maximum: render.Extent, extent: render.Extent) Error!void {
    try extent.validate();
    if (extent.width > maximum.width or extent.height > maximum.height) return error.InvalidExtent;
}

/// Copyable identity of one exclusive recording lease.
pub const Frame = struct {
    owner: *Renderer,
    owner_identity: u64,
    serial: u64,

    fn live(self: Frame) Error!*State {
        const impl = self.owner.state();
        try impl.device.requireThread();
        if (self.owner_identity != impl.resources.identity) return error.WrongOwner;
        if (impl.active == null or impl.active.?.serial != self.serial) return error.StaleFrame;
        return impl;
    }

    fn recording(self: Frame) Error!*State {
        const impl = try self.live();
        try impl.requireUsable();
        return impl;
    }

    /// Borrow the admitted logical mapping of this exact frame.
    pub fn canvas(self: Frame) Error!Canvas {
        const impl = try self.recording();
        const active = impl.active.?;
        const image = try impl.lookup(active.target);
        return Canvas.fromGeometry(self, try render.Geometry.root(image.image.info.extent, active.viewport));
    }

    /// Clear the entire selected target, discarding previous unsubmitted operations.
    pub fn clear(self: Frame, color: render.Rgb) Error!void {
        const impl = try self.recording();
        impl.active.?.load = .{ .clear = color };
        impl.active.?.used = 0;
        impl.active.?.coordinates = 0;
    }

    /// Retain the exact last completed local contents of this target.
    pub fn preserve(self: Frame) Error!void {
        const impl = try self.recording();
        const entry = try impl.lookup(impl.active.?.target);
        if (entry.write == null) return error.ImageUnavailable;
        impl.active.?.load = .preserve;
        impl.active.?.used = 0;
        impl.active.?.coordinates = 0;
    }

    fn queue(impl: *State, kind: Pending.Kind) Error!void {
        std.debug.assert(impl.active != null);
        std.debug.assert(impl.pending == null);
        const active = impl.active.?;
        const load = active.load orelse return error.ImageUnavailable;
        const entry = try impl.lookup(active.target);
        const padded = std.mem.alignForward(usize, active.coordinates, 1024);
        @memset(impl.coordinates[active.coordinates..padded], 0);
        try impl.device.activate();
        entry.clearWrite();
        impl.pipeline.draw(&impl.device, &entry.image, load, impl.commands[0..active.used], impl.coordinates[0..padded]) catch |err| {
            impl.failed = true;
            return err;
        };
        entry.completion_fd = impl.device.completion() catch |err| {
            impl.failed = true;
            return err;
        };
        entry.write = active.serial;
        impl.pending = .{ .write = .{ .image = active.target, .serial = active.serial }, .kind = kind };
    }

    /// Record once and observe the exact native fence before returning.
    /// On timeout the owner retains the pending write for explicit recovery.
    pub fn end(self: Frame) Error!void {
        const impl = try self.recording();
        try queue(impl, .synchronous);
        try impl.finishPending();
        impl.active = null;
    }

    /// Queue the selected target and close its recording lease. No new
    /// recording or resource mutation is admitted before exact completion.
    pub fn submitExport(self: Frame) Error!ExportWrite {
        const impl = try self.recording();
        try queue(impl, .external);
        const write = impl.pending.?.write;
        impl.active = null;
        return write;
    }

    /// End the recording lease without changing an unsubmitted image.
    /// A timed-out producer stays owned until recovery.
    pub fn abort(self: Frame) Error!void {
        const impl = try self.live();
        impl.active = null;
        if (impl.pending == null and !impl.failed and impl.retired != 0) {
            try impl.device.activate();
            impl.drain();
        }
    }
};

/// A retained-only canvas with the same checked geometry as CPU and Vulkan.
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

    fn live(self: Canvas) Error!*State {
        const impl = try self.frame.recording();
        if (!std.meta.eql(self.viewport, impl.active.?.viewport)) return error.InvalidGeometry;
        return impl;
    }

    /// Validate the exact retained owner, lifetime and inherited geometry.
    pub fn validateOwner(self: Canvas, owner: *Renderer) Error!void {
        const impl = try self.live();
        if (self.frame.owner != owner) return error.WrongOwner;
        const entry = try impl.lookup(impl.active.?.target);
        try self.geometry().validate(entry.image.info.extent);
    }

    /// Derive a child view without allocation or mutable clip state.
    pub fn child(self: Canvas, local: render.Rect) Error!Canvas {
        const impl = try self.live();
        const entry = try impl.lookup(impl.active.?.target);
        return fromGeometry(self.frame, try self.geometry().child(entry.image.info.extent, local));
    }

    /// Fill the admitted visible bounds.
    pub fn fill(self: Canvas, color: render.Rgb) Error!void {
        try self.fillRect(.{ .x = 0, .y = 0, .width = self.bounds.width, .height = self.bounds.height }, color);
    }

    /// Fill a contained local integer rectangle.
    pub fn fillRect(self: Canvas, local: render.Rect, color: render.Rgb) Error!void {
        try local.validate();
        try self.fillFractionalRect(render.FractionalRect.fromRect(local), color);
    }

    /// Project exact fractional edges and append one painter-ordered fill.
    pub fn fillFractionalRect(self: Canvas, local: render.FractionalRect, color: render.Rgb) Error!void {
        const impl = try self.live();
        const active = &impl.active.?;
        const entry = try impl.lookup(active.target);
        const visible = (try self.geometry().project(entry.image.info.extent, local)) orelse return;
        if (active.used == impl.commands.len) return error.CommandBudget;
        impl.commands[active.used] = .{ .visible = rectangle(visible), .crop = @splat(0), .metadata = .{ 0, 8, 255, color.word() }, .texture = 0 };
        active.used += 1;
    }

    /// Draw the exact analytic rounded fill or inset border.
    pub fn roundedRect(self: Canvas, local: render.FractionalRect, style: render.RoundedPaint) Error!void {
        const impl = try self.live();
        const active = &impl.active.?;
        const entry = try impl.lookup(active.target);
        const projection = (try self.geometry().roundedProjection(entry.image.info.extent, local, style)) orelse return;
        if (style.opacity == 0) return;
        if (active.used == impl.commands.len) return error.CommandBudget;
        const shape = projection.shape;
        // Geometry admission bounds radii at 2048 and shape sides at 8192.
        // Two packed pairs keep the existing 52-byte instance representation.
        std.debug.assert(shape.rx <= 2048 and shape.ry <= 2048);
        std.debug.assert(shape.inset_x <= 8192 and shape.inset_y <= 8192);
        const radii = shape.rx | (shape.ry << 16);
        const insets = shape.inset_x | (shape.inset_y << 16);
        const mode = (@as(u32, 1) << 31) | (@as(u32, @backingInt(shape.corner_style)) << 30);
        impl.commands[active.used] = .{
            .visible = rectangle(projection.visible),
            .crop = rectangle(shape.bounds),
            .metadata = .{ radii, mode | insets, style.opacity, style.color.word() },
            .texture = 0,
        };
        active.used += 1;
    }

    /// Borrow the completed local pixels of a distinct sibling target.
    /// Target mutation is excluded while the frame or its fence is owned.
    pub fn drawTarget(self: Canvas, id: TargetId, options: render.Sample) Error!void {
        const impl = try self.live();
        const source = try impl.lookup(id);
        if (std.meta.eql(impl.active.?.target, id)) return error.TargetActive;
        if (source.publication == .published) return error.ExportBusy;
        if (source.write == null) return error.ImageUnavailable;
        try self.appendSample(impl, .{ .name = source.image.view.texture, .extent = source.image.info.extent, .format = .xrgb8888 }, options, .{ .red = 255, .green = 255, .blue = 255 });
    }

    /// Sample a retained colour image.
    pub fn drawTexture(self: Canvas, handle: render.Texture, options: render.Sample) Error!void {
        try self.sample(handle, options, .{ .red = 255, .green = 255, .blue = 255 }, false);
    }

    /// Sample a retained coverage image with explicit tint.
    pub fn drawTextureMask(self: Canvas, handle: render.Texture, options: render.Sample, tint: render.Rgb) Error!void {
        try self.sample(handle, options, tint, true);
    }

    fn sample(self: Canvas, handle: render.Texture, options: render.Sample, tint: render.Rgb, mask: bool) Error!void {
        const impl = try self.live();
        const resource = try impl.textureLookup(handle);
        if ((resource.format == .alpha8) != mask) return error.FormatMismatch;
        try self.appendSample(impl, .{ .name = resource.name, .extent = resource.extent, .format = resource.format }, options, tint);
    }

    /// Nearest one-to-one coverage crop in canvas-local coordinates.
    pub const Mask = render.Mask;

    /// Record an ordered mask run with atomic list-counter admission.
    pub fn drawTextureMasks(self: Canvas, handle: render.Texture, items: []const Mask) Error!void {
        const impl = try self.live();
        const resource = try impl.textureLookup(handle);
        if (resource.format != .alpha8) return error.FormatMismatch;
        if (items.len > impl.commands.len) return error.CommandBudget;
        const active = &impl.active.?;
        const used = active.used;
        const coordinates = active.coordinates;
        errdefer {
            active.used = used;
            active.coordinates = coordinates;
        }
        const source: SampleSource = .{ .name = resource.name, .extent = resource.extent, .format = resource.format };
        const mapping = self.geometry();
        const vp = mapping.viewport;
        if (vp.logical.width == vp.physical.width and vp.logical.height == vp.physical.height) {
            if (items.len == 0) return;
            const entry = try impl.lookup(active.target);
            try mapping.validate(entry.image.info.extent);
            for (items) |item| {
                const crop = try source.extent.crop(item.source);
                const local: render.Rect = .{ .x = item.x, .y = item.y, .width = crop.width, .height = crop.height };
                const absolute = try local.translated(mapping.bounds);
                const clipped = absolute.intersect(mapping.clip orelse continue) orelse continue;
                if (item.opacity == 0) continue;
                if (active.used == impl.commands.len) return error.CommandBudget;
                const visible = try clipped.translated(vp.physical);
                appendDirect(impl, source, visible, directCrop(crop, absolute, clipped), item.opacity, item.tint);
            }
            return;
        }
        for (items) |item| {
            try self.appendSample(impl, source, .{
                .source = item.source,
                .destination = .{ .x = @floatFromInt(item.x), .y = @floatFromInt(item.y), .width = @floatFromInt(item.source.width), .height = @floatFromInt(item.source.height) },
                .opacity = item.opacity,
                .filter = .nearest,
            }, item.tint);
        }
    }

    const SampleSource = struct { name: gl.GLuint, extent: render.Extent, format: render.PixelFormat };

    fn directCrop(crop: render.Rect, original: render.Rect, visible: render.Rect) render.Rect {
        std.debug.assert(crop.width == original.width and crop.height == original.height);
        std.debug.assert(original.containsRect(visible));
        const clipped: render.Rect = .{
            .x = @intCast(@as(i64, crop.x) + visible.x - original.x),
            .y = @intCast(@as(i64, crop.y) + visible.y - original.y),
            .width = visible.width,
            .height = visible.height,
        };
        std.debug.assert(crop.containsRect(clipped));
        return clipped;
    }

    fn appendDirect(impl: *State, source: SampleSource, visible: render.Rect, crop: render.Rect, opacity: u32, tint: render.Rgb) void {
        const active = &impl.active.?;
        std.debug.assert(active.used < impl.commands.len and opacity & 255 != 0);
        std.debug.assert(visible.width == crop.width and visible.height == crop.height);
        impl.commands[active.used] = .{
            .visible = rectangle(visible),
            .crop = rectangle(crop),
            .metadata = .{ 0, texture.sampleCode(source.format) | 16, opacity, tint.word() },
            .texture = source.name,
        };
        active.used += 1;
    }

    fn appendSample(self: Canvas, impl: *State, source: SampleSource, options: render.Sample, tint: render.Rgb) Error!void {
        const active = &impl.active.?;
        const entry = try impl.lookup(active.target);
        const crop = try source.extent.crop(options.source);
        const rounded = if (options.rounded_clip) |clip| try clip.project(entry.image.info.extent) else null;
        const projection = (try self.geometry().samplingProjection(entry.image.info.extent, options.destination)) orelse return;
        if (options.opacity == 0) return;
        var visible = projection.visible;
        if (options.rounded_clip != null) visible = visible.intersect((rounded orelse return).visible) orelse return;
        if (active.used == impl.commands.len) return error.CommandBudget;
        const start_coordinates = active.coordinates;
        errdefer active.coordinates = start_coordinates;
        var opacity: u32 = options.opacity;
        if (rounded) |clip| {
            if (clip.shape.rx != 0) {
                const start = active.coordinates;
                if (5 > impl.options.max_coordinates - start) return error.MappingBudget;
                std.debug.assert(start + 1 < 1 << 24);
                impl.coordinates[start..][0..4].* = @bitCast(rectangle(clip.shape.bounds));
                impl.coordinates[start + 4] = clip.shape.clipCurve();
                active.coordinates += 5;
                // The byte opacity stays in the low eight bits. The rest
                // directly addresses the five original physical clip words.
                opacity |= @as(u32, @intCast(start + 1)) << 8;
            }
        }
        if (options.filter == .nearest) if (projection.integral) |physical| {
            if (physical.width == crop.width and physical.height == crop.height) {
                appendDirect(impl, source, visible, directCrop(crop, physical, visible), opacity, tint);
                return;
            }
            if (physical.width <= scaled_nearest_side_limit and physical.height <= scaled_nearest_side_limit) {
                // Integral unit-scale spans <=4096 cannot cross a nearest
                // texel boundary during Q16 rounding. The shader divides
                // the exact integer centre numerator by twice the span.
                std.debug.assert(crop.width <= scaled_nearest_side_limit and crop.height <= scaled_nearest_side_limit);
                std.debug.assert(physical.containsRect(visible));
                const offset_x: u32 = @intCast(@as(i64, visible.x) - physical.x);
                const offset_y: u32 = @intCast(@as(i64, visible.y) - physical.y);
                std.debug.assert(offset_x < scaled_nearest_side_limit and offset_y < scaled_nearest_side_limit);
                // The two 12-bit clipped offsets occupy bits 6..29 of
                // the sampling flags. The original spans occupy two u16s.
                impl.commands[active.used] = .{
                    .visible = rectangle(visible),
                    .crop = rectangle(crop),
                    .metadata = .{
                        physical.width | (physical.height << 16),
                        texture.sampleCode(source.format) | 32 | (offset_x << 6) | (offset_y << 18),
                        opacity,
                        tint.word(),
                    },
                    .texture = source.name,
                };
                active.used += 1;
                return;
            }
        };
        const count = @as(usize, visible.width) + visible.height;
        const start = active.coordinates;
        if (count > impl.options.max_coordinates - start) return error.MappingBudget;
        const mapping = render.sampling_mapping.Mapping.init(projection.viewport, projection.absolute, crop);
        const x: u32 = @intCast(visible.x - projection.viewport.physical.x);
        const y: u32 = @intCast(visible.y - projection.viewport.physical.y);
        impl.writeAxis(0, mapping.horizontal, x, impl.coordinates[start..][0..visible.width]);
        impl.writeAxis(1, mapping.vertical, y, impl.coordinates[start + visible.width ..][0..visible.height]);
        impl.commands[active.used] = .{
            .visible = rectangle(visible),
            .crop = rectangle(crop),
            .metadata = .{ @intCast(start), texture.sampleCode(source.format) | (@as(u32, @intFromBool(options.filter == .linear)) << 2), opacity, tint.word() },
            .texture = source.name,
        };
        active.coordinates += count;
        active.used += 1;
    }
};

fn rectangle(value: render.Rect) [4]i32 {
    return .{ value.x, value.y, @intCast(value.width), @intCast(value.height) };
}

test {
    // zig-audit: acknowledge discard
    // reason: Include the exact allocation layout and extension admission proofs.
    _ = target;
    // zig-audit: acknowledge discard
    // reason: Include the exact extension matching proof.
    _ = result;
}

test "bounded integer nearest selects the shared Q16 texel" {
    const t = std.testing;
    // For a span of at most 4096 the next integer texel is at least
    // 1/8192 away unless the centre lies exactly on the boundary.
    // Q16 rounds by at most 1/131072, with binary64 error far smaller.
    for (1..129) |span| {
        for (1..129) |source| {
            const axis: render.sampling_mapping.Axis = .{
                .logical_extent = 4096,
                .physical_extent = 4096,
                .destination_origin = 17,
                .destination_span = @floatFromInt(span),
                .source_extent = @intCast(source),
            };
            for (0..span) |offset| {
                const nearest = ((2 * offset + 1) * source) / (2 * span);
                try t.expectEqual(@as(u64, nearest), axis.coordinate(@intCast(17 + offset)) >> 16);
            }
        }
    }
    var prng = std.Random.DefaultPrng.init(0xa77e128);
    const random = prng.random();
    for (0..65536) |_| {
        const span = random.intRangeAtMost(u32, 1, scaled_nearest_side_limit);
        const source = random.intRangeAtMost(u32, 1, scaled_nearest_side_limit);
        const offset = random.uintLessThan(u32, span);
        const pixel = random.uintLessThan(u32, scaled_nearest_side_limit);
        const origin = @as(i64, pixel) - offset;
        const axis: render.sampling_mapping.Axis = .{
            .logical_extent = 4096,
            .physical_extent = 4096,
            .destination_origin = @floatFromInt(origin),
            .destination_span = @floatFromInt(span),
            .source_extent = source,
        };
        const nearest = ((2 * offset + 1) * source) / (2 * span);
        try t.expectEqual(@as(u64, nearest), axis.coordinate(pixel) >> 16);
    }
}

fn testOptions(fd: i32, read: DestinationRead) Options {
    return .{
        .device = .{ .render_fd = fd, .destination_read = read },
        .max_extent = .{ .width = 96, .height = 64 },
        .max_targets = 2,
        .max_target_bytes = 1024 * 1024,
        .limits = .{ .max_textures = 4, .max_texture_bytes = 4096, .max_total_texture_bytes = 16384 },
        .max_commands = 8,
        .max_coordinates = 512,
    };
}

test "owner rejects impossible bounds and invalid descriptor before context creation" {
    var options = testOptions(-1, .texture_barrier);
    options.max_targets = 0;
    try std.testing.expectError(error.MemoryBudget, Renderer.init(std.testing.allocator, options));
    options.max_targets = 2;
    options.max_commands = 0;
    try std.testing.expectError(error.CommandBudget, Renderer.init(std.testing.allocator, options));
    options.max_commands = 8;
    try std.testing.expectError(error.DescriptorFailure, Renderer.init(std.testing.allocator, options));
}

test "owner host allocation failures unwind every acquired allocation" {
    const t = std.testing;
    for (0..6) |index| {
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        try t.expectError(error.OutOfMemory, Renderer.init(failing.allocator(), testOptions(-1, .texture_barrier)));
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

// zig-audit: acknowledge anytype
// reason: The actual same checked drawing sequence runs against CPU and GLES canvases.
fn paintProof(canvas: anytype, image: render.Texture, mask: render.Texture, packed_source: render.Texture) !void {
    const child = try canvas.child(.{ .x = -3, .y = 2, .width = 39, .height = 29 });
    try child.fillFractionalRect(.{ .x = 1.25, .y = 0.5, .width = 31.5, .height = 22.75 }, .{ .red = 16, .green = 40, .blue = 191 });
    try child.drawTexture(image, .{ .destination = .{ .x = 1.5, .y = 0.25, .width = 24.5, .height = 19 }, .filter = .linear, .opacity = 171, .rounded_clip = .{ .bounds = .{ .x = -2, .y = 6, .width = 45, .height = 35 }, .radius = 8, .corner_style = .continuous } });
    try canvas.drawTextureMask(mask, .{ .destination = .{ .x = 6.2, .y = 10, .width = 12, .height = 7 }, .filter = .nearest, .rounded_clip = .{ .bounds = .{ .x = 9, .y = 15, .width = 25, .height = 20 }, .radius = 7 } }, .{ .red = 231, .green = 41, .blue = 7 });
    try canvas.drawTexture(packed_source, .{ .destination = .{ .x = 9, .y = 12, .width = 15.5, .height = 11.25 }, .filter = .linear, .opacity = 217, .rounded_clip = .{ .bounds = .{ .x = 16, .y = 21, .width = 28, .height = 21 }, .radius = 6 } });
}

test "real GLES exact retained textures and independent published DMA-BUF pixels" {
    if (!@import("gles_selection").hardware_tests) return error.SkipZigTest;
    const t = std.testing;
    const linux = std.os.linux;
    const node = t.environ.getPosix("WATTLE_GLES_RENDER_NODE") orelse return error.DeviceUnavailable;
    const modifier_text = t.environ.getPosix("WATTLE_GLES_MODIFIER") orelse return error.AllocationRefused;
    const read_text = t.environ.getPosix("WATTLE_GLES_READ") orelse return error.ExtensionUnavailable;
    const modifier = try std.fmt.parseInt(u64, modifier_text, 0);
    const read = std.meta.stringToEnum(DestinationRead, read_text) orelse return error.ExtensionUnavailable;
    const direct = linux.openat(linux.AT.FDCWD, node.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(direct) != .SUCCESS) return error.DeviceUnavailable;
    const fd: i32 = @intCast(direct);
    defer device.close(fd);
    const options = testOptions(fd, read);
    const gpu = try Renderer.init(t.allocator, options);
    defer gpu.deinit() catch |err| std.debug.panic("GLES test retirement: {t}", .{err});
    var attached: gl.GLint = -1;
    gl.glGetProgramiv(gpu.state().pipeline.program, gl.GL_ATTACHED_SHADERS, &attached);
    try result.check();
    try t.expectEqual(@as(gl.GLint, 0), attached);
    const command_bytes = @as(usize, options.max_commands) * @sizeOf(command.Instance);
    try t.expectEqual(command_bytes, gpu.info().command_bytes);
    const size: render.Extent = .{ .width = 96, .height = 64 };
    const id = try gpu.createTarget(size, modifier);
    const sibling = try gpu.createTarget(.{ .width = 32, .height = 24 }, modifier);
    try t.expectEqual(@as(u32, 2), gpu.info().targets);
    try t.expectError(error.TargetLimit, gpu.createTarget(size, modifier));
    try t.expectError(error.ImageUnavailable, gpu.completedWrite(id));

    const cpu = try render.Renderer.init(t.allocator, .{ .limits = testOptions(fd, read).limits });
    defer cpu.deinit();
    const rgba = try render.PixelView.init(&.{ 255, 0, 5, 255, 16, 128, 31, 97, 0xcc, 51, 25, 233, 3, 220, 88, 33, 172, 0xdd }, .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 9,
        .max_bytes = 18,
        .format = .rgba8,
    });
    const alpha = try render.PixelView.init(&.{ 0, 255, 127, 211 }, .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 2,
        .max_bytes = 4,
        .format = .alpha8,
    });
    const words = [_]u32{ 0x80ff4020, 0xff11d030, 0x00010203, 0x10203040 };
    const packed_source = try render.PixelView.init(std.mem.sliceAsBytes(&words), .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 8,
        .max_bytes = 16,
        .format = .argb8888_premultiplied,
    });
    const a = try gpu.createTexture(rgba);
    const b = try gpu.createTexture(alpha);
    const c = try gpu.createTexture(packed_source);
    const ca = try cpu.createTexture(rgba);
    const cb = try cpu.createTexture(alpha);
    const cc = try cpu.createTexture(packed_source);
    var expected: [96 * 64 * 4]u8 = undefined;
    var actual: [96 * 64 * 4]u8 = undefined;
    const cpu_target = try render.Target.init(&expected, .{ .width_px = 96, .height_px = 64, .stride_bytes = 384, .max_bytes = expected.len });
    const gpu_target = try render.Target.init(&actual, .{ .width_px = 96, .height_px = 64, .stride_bytes = 384, .max_bytes = actual.len });
    const viewport = try render.Viewport.fitExtent(size, .{ .width = 48, .height = 36 });
    const color: render.Rgb = .{ .red = 70, .green = 100, .blue = 18 };
    const cpu_frame = try cpu.begin(cpu_target, viewport);
    try cpu_frame.clear(color);
    try paintProof(try cpu_frame.canvas(), ca, cb, cc);
    try cpu_frame.end();
    const frame = try gpu.begin(id, viewport);
    try t.expectError(error.FrameActive, gpu.begin(sibling, null));
    try t.expectError(error.FrameActive, gpu.updateTexture(a, .{ .x = 0, .y = 0 }, rgba));
    try frame.clear(color);
    try paintProof(try frame.canvas(), a, b, c);
    try gpu.destroyTexture(c);
    try t.expectError(error.StaleTexture, (try frame.canvas()).drawTexture(c, .{ .destination = .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .filter = .nearest }));
    try frame.end();
    try t.expectError(error.StaleFrame, frame.clear(color));
    try t.expectEqual(@as(u32, 2), gpu.usage().textures);
    try gpu.capture(id, gpu_target);
    try t.expectEqualSlices(u8, &expected, &actual);
    try provePublished(gpu, id, expected[0..]);
    try proveTargetLifetimes(gpu, id, sibling, modifier, gpu_target, expected[0..]);
    try proveRetainedTargets(gpu, id, sibling, gpu_target);
    try proveDirectSamples(gpu, id, sibling, gpu_target);
    try proveQueuedExport(gpu, id, sibling);
    try gpu.destroyTarget(sibling);
    try gpu.destroyTarget(id);
    try t.expectEqual(@as(u64, 0), gpu.info().target_bytes);
    try t.expectEqual(command_bytes, gpu.info().command_bytes);
    try t.expectError(error.StaleExport, gpu.targetInfo(id));
}

fn provePublished(gpu: *Renderer, id: TargetId, expected: []const u8) !void {
    const t = std.testing;
    const write = try gpu.completedWrite(id);
    const memory = try gpu.exportMemory(id);
    defer device.close(memory.fd);
    const acquire = try gpu.exportCompletion(write);
    defer device.close(acquire);
    try t.expect(try render.dmabuf.syncFileReady(acquire));
    try gpu.publishExport(write);
    try t.expectError(error.ExportBusy, gpu.begin(id, null));
    try t.expectError(error.ExportBusy, gpu.destroyTarget(id));
    try t.expectError(error.ExportBusy, gpu.deinit());
    try t.expectError(error.StaleExport, gpu.release(.{ .write = .{ .image = id, .serial = write.serial + 1 }, .fd = -1 }));
    try provePeerRead(gpu, write, memory, expected);
}

fn provePeerRead(gpu: *Renderer, write: ExportWrite, memory: render.dmabuf.ExportMemory, expected: []const u8) !void {
    const t = std.testing;
    const impl = gpu.state();
    const peer = try impl.device.createContext();
    defer result.egl(gl.eglDestroyContext(impl.device.display, peer)) catch |err| std.debug.panic("peer context retirement: {t}", .{err});
    try result.egl(gl.eglMakeCurrent(impl.device.display, null, null, peer));
    defer impl.device.activate() catch |err| std.debug.panic("producer context restore: {t}", .{err});
    var view = try target.View.init(&impl.device, memory.info, memory.fd);
    defer view.deinit(&impl.device);
    var actual: [96 * 64 * 4]u8 = undefined;
    gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);
    gl.glReadPixels(0, 0, 96, 64, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, &actual);
    try result.check();
    for (0..96 * 64) |index| {
        const rgba = actual[index * 4 ..][0..4];
        const ink: render.Rgb = .{ .red = rgba[0], .green = rgba[1], .blue = rgba[2] };
        try t.expectEqualSlices(u8, expected[index * 4 ..][0..4], &std.mem.toBytes(ink.word()));
    }
    const release = try impl.device.completion();
    defer device.close(release);
    try device.wait(release);
    try gpu.release(.{ .write = write, .fd = release });
    try t.expectError(error.StaleExport, gpu.release(.{ .write = write, .fd = release }));
}

fn proveQueuedExport(gpu: *Renderer, id: TargetId, sibling: TargetId) !void {
    const t = std.testing;
    const memory = try gpu.exportMemory(id);
    defer device.close(memory.fd);
    var expected: [96 * 64 * 4]u8 = undefined;
    const cpu = try render.Target.init(&expected, .{ .width_px = 96, .height_px = 64, .stride_bytes = 96 * 4, .max_bytes = expected.len });
    const background: render.Rgb = .{ .red = 11, .green = 137, .blue = 73 };
    const ink: render.Rgb = .{ .red = 171, .green = 21, .blue = 83 };
    const rect: render.Rect = .{ .x = 2, .y = 3, .width = 91, .height = 54 };
    try cpu.clear(background);
    try (try render.Canvas.root(cpu)).fillRect(rect, ink);

    const frame = try gpu.begin(id, null);
    try frame.clear(background);
    try (try frame.canvas()).fillRect(rect, ink);
    const write = try frame.submitExport();
    try t.expectError(error.StaleFrame, frame.abort());
    try t.expectError(error.GpuBusy, gpu.begin(sibling, null));
    try t.expectError(error.GpuBusy, gpu.completedWrite(id));
    try t.expectError(error.GpuBusy, gpu.recover());
    try t.expect(!(try gpu.targetInfo(id)).ready);
    const stale: ExportWrite = .{ .image = id, .serial = write.serial + 1 };
    try t.expectError(error.StaleExport, gpu.finishExport(stale));
    try t.expectError(error.StaleExport, gpu.cancelExport(stale));
    try t.expectError(error.ExportCompletionRequired, gpu.publishExport(write));
    const acquire = try gpu.exportCompletion(write);
    defer device.close(acquire);
    try gpu.publishExport(write);
    try t.expectError(error.ExportReleaseRequired, gpu.cancelExport(write));
    try t.expectError(error.ExportBusy, gpu.deinit());

    // The independent peer observes the acquire before the producer retires
    // its command storage. Its release cannot retire that storage.
    try device.wait(acquire);
    try provePeerRead(gpu, write, memory, &expected);
    try t.expect(!(try gpu.targetInfo(id)).ready);
    try gpu.finishExport(write);
    try gpu.finishExport(write);
    try t.expect((try gpu.targetInfo(id)).ready);
    try t.expectError(error.StaleExport, gpu.publishExport(write));
    try t.expectError(error.StaleExport, gpu.exportCompletion(write));
    try t.expectError(error.StaleExport, gpu.cancelExport(write));

    const abandoned = try gpu.begin(sibling, null);
    try abandoned.clear(background);
    const cancelled = try abandoned.submitExport();
    try gpu.cancelExport(cancelled);
    try t.expectError(error.ImageUnavailable, gpu.completedWrite(sibling));
    try t.expectError(error.StaleExport, gpu.exportCompletion(cancelled));
    try t.expectError(error.StaleExport, gpu.finishExport(cancelled));
}

fn proveTargetLifetimes(gpu: *Renderer, first: TargetId, sibling: TargetId, modifier: u64, destination: render.Target, expected: []const u8) !void {
    const t = std.testing;
    const color: render.Rgb = .{ .red = 3, .green = 7, .blue = 13 };
    const other = try gpu.begin(sibling, null);
    try t.expectError(error.ImageUnavailable, other.preserve());
    try other.clear(color);
    const canvas = try other.canvas();
    try canvas.fillRect(.{ .x = 1, .y = 1, .width = 5, .height = 5 }, .{ .red = 123, .green = 17, .blue = 0 });
    try other.end();
    const preserve = try gpu.begin(sibling, null);
    try preserve.preserve();
    try (try preserve.canvas()).fillRect(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, color);
    try preserve.end();
    try gpu.capture(first, destination);
    try t.expectEqualSlices(u8, expected, destination.pixels);
    try gpu.resizeTarget(sibling, .{ .width = 48, .height = 32 });
    try t.expectError(error.ImageUnavailable, gpu.completedWrite(sibling));
    try t.expectEqual(modifier, (try gpu.targetInfo(sibling)).modifier);
    const abandoned = try gpu.begin(first, null);
    try abandoned.clear(color);
    try abandoned.abort();
    try gpu.capture(first, destination);
    try t.expectEqualSlices(u8, expected, destination.pixels);
}

// zig-audit: acknowledge anytype
// reason: Both actual CPU and GLES canvases must execute the same rounded geometry.
fn paintRounded(canvas: anytype) !void {
    const clipped = try canvas.child(.{ .x = -4, .y = 3, .width = 43, .height = 25 });
    try clipped.roundedRect(.{ .x = 0.5, .y = -1.5, .width = 38.25, .height = 24 }, .{
        .color = .{ .red = 241, .green = 78, .blue = 19 },
        .radius = 10.25,
        .corner_style = .continuous,
        .opacity = 191,
        .stroke = 3.25,
    });
    try canvas.roundedRect(.{ .x = 7.75, .y = 8, .width = 27.5, .height = 21.25 }, .{
        .color = .{ .red = 18, .green = 231, .blue = 118 },
        .radius = 8,
        .opacity = 203,
    });
}

fn proveRetainedTargets(gpu: *Renderer, first: TargetId, sibling: TargetId, destination: render.Target) !void {
    const t = std.testing;
    const background: render.Rgb = .{ .red = 33, .green = 7, .blue = 93 };
    const pending = try gpu.begin(first, null);
    const before = try pending.canvas();
    const sample: render.Sample = .{ .destination = .{ .x = 7.5, .y = 6.25, .width = 34.5, .height = 29.75 }, .source = .{ .x = 1, .y = 2, .width = 46, .height = 29 }, .filter = .linear, .opacity = 191 };
    try t.expectError(error.TargetActive, before.drawTarget(first, sample));
    try t.expectError(error.ImageUnavailable, before.drawTarget(sibling, sample));
    try pending.abort();

    var source_bytes: [48 * 32 * 4]u8 = undefined;
    var sibling_bytes: [48 * 32 * 4]u8 = undefined;
    const source = try render.Target.init(&source_bytes, .{ .width_px = 48, .height_px = 32, .stride_bytes = 48 * 4, .max_bytes = source_bytes.len });
    const captured = try render.Target.init(&sibling_bytes, .{ .width_px = 48, .height_px = 32, .stride_bytes = 48 * 4, .max_bytes = sibling_bytes.len });
    try source.clear(background);
    try paintRounded(try render.Canvas.root(source));
    const recording = try gpu.begin(sibling, null);
    try recording.clear(background);
    try paintRounded(try recording.canvas());
    try recording.end();
    try gpu.capture(sibling, captured);
    try t.expectEqualSlices(u8, &source_bytes, &sibling_bytes);

    const write = try gpu.completedWrite(sibling);
    const external = try gpu.exportMemory(sibling);
    defer device.close(external.fd);
    const acquire = try gpu.exportCompletion(write);
    defer device.close(acquire);
    try gpu.publishExport(write);
    const blocked = try gpu.begin(first, null);
    try t.expectError(error.ExportBusy, (try blocked.canvas()).drawTarget(sibling, sample));
    try blocked.abort();
    try gpu.release(.{ .write = write, .fd = -1 });

    var expected: [96 * 64 * 4]u8 = undefined;
    const cpu = try render.Target.init(&expected, .{ .width_px = 96, .height_px = 64, .stride_bytes = 96 * 4, .max_bytes = expected.len });
    const view = try render.PixelView.init(&source_bytes, .{ .extent = .{ .width = 48, .height = 32 }, .stride_bytes = 48 * 4, .max_bytes = source_bytes.len, .format = .xrgb8888 });
    const second: render.Sample = .{ .destination = .{ .x = 15.75, .y = 17.5, .width = 52.5, .height = 24.5 }, .filter = .nearest, .opacity = 165 };
    const viewport = try render.Viewport.fitExtent(.{ .width = 96, .height = 64 }, .{ .width = 68, .height = 48 });
    try cpu.clear(background);
    const cpu_canvas = try render.Canvas.rootMapped(cpu, viewport);
    try cpu_canvas.drawImage(view, sample);
    try cpu_canvas.drawImage(view, second);
    try paintRounded(cpu_canvas);

    const frame = try gpu.begin(first, viewport);
    try frame.clear(background);
    const canvas = try frame.canvas();
    try canvas.drawTarget(sibling, sample);
    try t.expectError(error.FrameActive, gpu.resizeTarget(sibling, .{ .width = 16, .height = 16 }));
    try t.expectError(error.FrameActive, gpu.destroyTarget(sibling));
    try canvas.drawTarget(sibling, second);
    try paintRounded(canvas);
    try frame.end();
    try gpu.capture(first, destination);
    try t.expectEqualSlices(u8, &expected, destination.pixels);
}

fn proveDirectSamples(gpu: *Renderer, first: TargetId, sibling: TargetId, destination: render.Target) !void {
    const t = std.testing;
    const background: render.Rgb = .{ .red = 7, .green = 15, .blue = 61 };
    var source_bytes: [48 * 32 * 4]u8 = undefined;
    const source = try render.Target.init(&source_bytes, .{ .width_px = 48, .height_px = 32, .stride_bytes = 48 * 4, .max_bytes = source_bytes.len });
    try gpu.capture(sibling, source);
    const view = try render.PixelView.init(&source_bytes, .{ .extent = .{ .width = 48, .height = 32 }, .stride_bytes = 48 * 4, .max_bytes = source_bytes.len, .format = .xrgb8888 });
    const alpha = try render.PixelView.init(&.{ 0, 210, 250, 128, 33, 255 }, .{
        .extent = .{ .width = 3, .height = 2 },
        .stride_bytes = 3,
        .max_bytes = 6,
        .format = .alpha8,
    });
    const mask = try gpu.createTexture(alpha);
    defer gpu.destroyTexture(mask) catch |err| std.debug.panic("direct mask retirement: {t}", .{err});
    const rgba = try render.PixelView.init(&.{
        14,  70,  180, 255, 251, 30,  5,  91,  122, 9,  211, 0,
        218, 120, 33,  177, 3,   242, 83, 255, 98,  12, 153, 63,
    }, .{ .extent = .{ .width = 3, .height = 2 }, .stride_bytes = 12, .max_bytes = 24, .format = .rgba8 });
    const color_texture = try gpu.createTexture(rgba);
    defer gpu.destroyTexture(color_texture) catch |err| std.debug.panic("direct color retirement: {t}", .{err});
    const items = [_]render.Mask{
        .{ .source = .{ .x = 0, .y = 0, .width = 3, .height = 2 }, .x = -1, .y = 3, .tint = .{ .red = 255, .green = 80, .blue = 40 }, .opacity = 121 },
        .{ .source = .{ .x = 1, .y = 0, .width = 2, .height = 2 }, .x = 1, .y = 3, .tint = .{ .red = 15, .green = 220, .blue = 70 } },
    };
    const invalid = [_]render.Mask{ items[0], .{ .source = .{ .x = 3, .y = 0, .width = 1, .height = 1 }, .x = 999, .y = 3, .tint = background, .opacity = 0 } };
    const sample: render.Sample = .{ .destination = .{ .x = -3, .y = -1, .width = 12, .height = 8 }, .source = .{ .x = 1, .y = 2, .width = 12, .height = 8 }, .filter = .nearest, .opacity = 177 };
    const enlarged: render.Sample = .{ .destination = .{ .x = -5, .y = 12, .width = 17, .height = 9 }, .source = .{ .x = 1, .y = 0, .width = 2, .height = 2 }, .filter = .nearest, .opacity = 193 };
    const reduced: render.Sample = .{ .destination = .{ .x = 89, .y = 57, .width = 13, .height = 9 }, .source = .{ .x = 2, .y = 3, .width = 31, .height = 25 }, .filter = .nearest };
    const far: render.Sample = .{ .destination = .{ .x = -4094, .y = -4094, .width = 4096, .height = 4096 }, .filter = .nearest };
    const scaled_mask: render.Sample = .{ .destination = .{ .x = 7, .y = 5, .width = 11, .height = 5 }, .filter = .nearest, .opacity = 163 };
    const wide: render.Sample = .{ .destination = .{ .x = -4095, .y = 1, .width = 4097, .height = 5 }, .filter = .nearest };
    var expected: [96 * 64 * 4]u8 = undefined;
    const cpu = try render.Target.init(&expected, .{ .width_px = 96, .height_px = 64, .stride_bytes = 96 * 4, .max_bytes = expected.len });
    try cpu.clear(background);
    const cpu_canvas = try render.Canvas.root(cpu);
    try cpu_canvas.drawImage(view, sample);
    for (items) |item| {
        try cpu_canvas.drawMask(alpha, .{
            .source = item.source,
            .destination = .{ .x = @floatFromInt(item.x), .y = @floatFromInt(item.y), .width = @floatFromInt(item.source.width), .height = @floatFromInt(item.source.height) },
            .filter = .nearest,
            .opacity = item.opacity,
        }, item.tint);
    }
    try cpu_canvas.drawImage(rgba, enlarged);
    try cpu_canvas.drawImage(view, reduced);
    try cpu_canvas.drawImage(view, far);
    try cpu_canvas.drawMask(alpha, scaled_mask, background);
    try cpu_canvas.drawImage(view, wide);
    const frame = try gpu.begin(first, null);
    try frame.clear(background);
    const canvas = try frame.canvas();
    try canvas.drawTarget(sibling, sample);
    try t.expectError(error.InvalidSourceRegion, canvas.drawTextureMasks(mask, &invalid));
    try canvas.drawTextureMasks(mask, &items);
    try t.expectEqual(@as(usize, 3), gpu.state().active.?.used);
    try t.expectEqual(@as(usize, 0), gpu.state().active.?.coordinates);
    try canvas.drawTexture(color_texture, enlarged);
    try canvas.drawTarget(sibling, reduced);
    try canvas.drawTarget(sibling, far);
    try canvas.drawTextureMask(mask, scaled_mask, background);
    try t.expectEqual(@as(usize, 7), gpu.state().active.?.used);
    try t.expectEqual(@as(usize, 0), gpu.state().active.?.coordinates);
    // The first mask fits; the second must roll the entire run back.
    try t.expectError(error.CommandBudget, canvas.drawTextureMasks(mask, &items));
    try t.expectEqual(@as(usize, 7), gpu.state().active.?.used);
    try t.expectEqual(@as(usize, 0), gpu.state().active.?.coordinates);
    try canvas.drawTarget(sibling, wide);
    try t.expectEqual(@as(usize, 8), gpu.state().active.?.used);
    try t.expectEqual(@as(usize, 7), gpu.state().active.?.coordinates);
    try frame.end();
    try gpu.capture(first, destination);
    try t.expectEqualSlices(u8, &expected, destination.pixels);

    // Non-unit viewports continue to use the common mapped geometry.
    const viewport = try render.Viewport.fitExtent(.{ .width = 96, .height = 64 }, .{ .width = 48, .height = 36 });
    try cpu.clear(background);
    const mapped_cpu = try render.Canvas.rootMapped(cpu, viewport);
    for (items) |item| {
        try mapped_cpu.drawMask(alpha, .{
            .source = item.source,
            .destination = .{ .x = @floatFromInt(item.x), .y = @floatFromInt(item.y), .width = @floatFromInt(item.source.width), .height = @floatFromInt(item.source.height) },
            .filter = .nearest,
            .opacity = item.opacity,
        }, item.tint);
    }
    const mapped_frame = try gpu.begin(first, viewport);
    try mapped_frame.clear(background);
    const mapped = try mapped_frame.canvas();
    try t.expectError(error.InvalidSourceRegion, mapped.drawTextureMasks(mask, &invalid));
    try t.expectEqual(@as(usize, 0), gpu.state().active.?.used);
    try t.expectEqual(@as(usize, 0), gpu.state().active.?.coordinates);
    try mapped.drawTextureMasks(mask, &items);
    try t.expectEqual(@as(usize, 2), gpu.state().active.?.used);
    try t.expect(gpu.state().active.?.coordinates > 0);
    try mapped_frame.end();
    try gpu.capture(first, destination);
    try t.expectEqualSlices(u8, &expected, destination.pixels);

    // Rounded metadata shares bounded coordinate storage without expanding
    // ordinary instances. Prove direct, scaled and mapped draws, then fail
    // a mapping after clip reservation without losing the admitted prefix.
    try cpu.clear(background);
    const rounded_frame = try gpu.begin(first, null);
    try rounded_frame.clear(background);
    const rounded_canvas = try rounded_frame.canvas();
    var direct = sample;
    direct.rounded_clip = .{ .bounds = .{ .x = -2, .y = -2, .width = 12, .height = 10 }, .radius = 4 };
    try rounded_canvas.drawTarget(sibling, direct);
    try cpu_canvas.drawImage(view, direct);
    var scaled = enlarged;
    scaled.rounded_clip = .{ .bounds = .{ .x = -3, .y = 11, .width = 13, .height = 12 }, .radius = 4 };
    try rounded_canvas.drawTexture(color_texture, scaled);
    try cpu_canvas.drawImage(rgba, scaled);
    try t.expectEqual(@as(usize, 10), gpu.state().active.?.coordinates);
    const mapped_sample: render.Sample = .{
        .destination = .{ .x = -0.25, .y = -0.25, .width = 96.5, .height = 64.5 },
        .filter = .linear,
        .opacity = 173,
        .rounded_clip = .{ .bounds = .{ .x = 0, .y = 0, .width = 96, .height = 64 }, .radius = 9 },
    };
    for (0..3) |_| {
        try rounded_canvas.drawTexture(color_texture, mapped_sample);
        try cpu_canvas.drawImage(rgba, mapped_sample);
    }
    try t.expectEqual(@as(usize, 505), gpu.state().active.?.coordinates);
    try t.expectError(error.MappingBudget, rounded_canvas.drawTexture(color_texture, mapped_sample));
    try t.expectEqual(@as(usize, 5), gpu.state().active.?.used);
    try t.expectEqual(@as(usize, 505), gpu.state().active.?.coordinates);
    try rounded_frame.end();
    try gpu.capture(first, destination);
    try t.expectEqualSlices(u8, &expected, destination.pixels);
}
