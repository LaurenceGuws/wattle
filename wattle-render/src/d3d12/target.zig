//! One independently fenced render target and its reusable command memory.
const std = @import("std");
const abi = @import("d3d12_abi");
const render = @import("wattle_render");
const driver = @import("device.zig");
const draw = @import("commands.zig");
const upload = @import("upload.zig");
const Device = driver.Device;

/// Exact target admission, retirement and diagnostic readback failures.
pub const Error = driver.Error || render.Error || error{
    TargetBudget,
    TargetFormat,
    TargetBusy,
    TargetFailed,
    WrongSubmission,
    ReadbackBudget,
    CopyLayout,
    PreserveBudget,
    TargetUninitialized,
};

/// A temporary row-pitched GPU copy, held until its exact fence.
const CopyBuffer = struct {
    buffer: *abi.ID3D12Resource,
    footprint: abi.D3D12_PLACED_SUBRESOURCE_FOOTPRINT,
    bytes: u64,
    allocation: u64,

    fn init(device: *Device, extent: render.Extent, limit: u64, heap_type: abi.D3D12_HEAP_TYPE) Error!CopyBuffer {
        const desc: abi.D3D12_RESOURCE_DESC = .{
            .Dimension = abi.D3D12_RESOURCE_DIMENSION_TEXTURE2D,
            .Width = extent.width,
            .Height = extent.height,
            .DepthOrArraySize = 1,
            .MipLevels = 1,
            .Format = abi.DXGI_FORMAT_R8G8B8A8_UNORM,
            .SampleDesc = .{ .Count = 1 },
            .Layout = abi.D3D12_TEXTURE_LAYOUT_UNKNOWN,
        };
        const budget_error: Error = if (heap_type == abi.D3D12_HEAP_TYPE_READBACK) error.ReadbackBudget else error.PreserveBudget;
        var footprint: abi.D3D12_PLACED_SUBRESOURCE_FOOTPRINT = undefined;
        var rows: u32 = undefined;
        var row_bytes: u64 = undefined;
        var bytes: u64 = undefined;
        device.device.lpVtbl.*.GetCopyableFootprints.?(device.device, &desc, 0, 1, 0, &footprint, &rows, &row_bytes, &bytes);
        const pitch = footprint.Footprint.RowPitch;
        if (footprint.Offset != 0 or rows != extent.height or row_bytes != @as(u64, extent.width) * 4 or
            footprint.Footprint.Width != extent.width or footprint.Footprint.Height != extent.height or
            footprint.Footprint.Depth != 1 or footprint.Footprint.Format != desc.Format or pitch < row_bytes or
            pitch % abi.D3D12_TEXTURE_DATA_PITCH_ALIGNMENT != 0 or bytes < @as(u64, pitch) * (rows - 1) + row_bytes)
            return error.CopyLayout;
        if (bytes > limit) return budget_error;
        const buffer_desc: abi.D3D12_RESOURCE_DESC = .{
            .Dimension = abi.D3D12_RESOURCE_DIMENSION_BUFFER,
            .Width = bytes,
            .Height = 1,
            .DepthOrArraySize = 1,
            .MipLevels = 1,
            .SampleDesc = .{ .Count = 1 },
            .Layout = abi.D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
        };
        const allocation = try allocationInfo(device, &buffer_desc);
        if (allocation < bytes or allocation > limit) return budget_error;
        const heap: abi.D3D12_HEAP_PROPERTIES = .{ .Type = heap_type, .CreationNodeMask = 1, .VisibleNodeMask = 1 };
        var pointer: [*c]abi.ID3D12Resource = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the interface pointer returned by COM.
        try driver.check(device.device.lpVtbl.*.CreateCommittedResource.?(device.device, &heap, abi.D3D12_HEAP_FLAG_NONE, &buffer_desc, abi.D3D12_RESOURCE_STATE_COPY_DEST, null, &abi.IID_ID3D12Resource, @ptrCast(&pointer)), error.ResourceCreation);
        return .{ .buffer = try driver.require(abi.ID3D12Resource, pointer, error.ResourceCreation), .footprint = footprint, .bytes = bytes, .allocation = allocation };
    }

    fn deinit(self: CopyBuffer) void {
        driver.release(abi.ID3D12Resource, self.buffer);
    }

    fn copy(self: CopyBuffer, destination: render.Target) Error!void {
        // zig-audit: acknowledge anyopaque
        // reason: COM Map returns a void pointer to the admitted readback allocation.
        var mapped: ?*anyopaque = null;
        const range: abi.D3D12_RANGE = .{ .Begin = 0, .End = @intCast(self.bytes) };
        try driver.check(self.buffer.lpVtbl.*.Map.?(self.buffer, 0, &range, &mapped), error.BufferMapping);
        defer self.buffer.lpVtbl.*.Unmap.?(self.buffer, 0, &.{ .Begin = 0, .End = 0 });
        // zig-audit: acknowledge ptr_cast
        // reason: Read exactly the admitted driver footprint after its fence.
        const pixels: [*]const u8 = @ptrCast(mapped orelse return error.BufferMapping);
        const source = pixels[0..@intCast(self.bytes)];
        const row_bytes = @as(usize, destination.width_px) * 4;
        for (0..destination.height_px) |y| {
            const from = source[y * self.footprint.Footprint.RowPitch ..][0..row_bytes];
            const to = destination.pixels[y * destination.stride_bytes ..][0..row_bytes];
            for (0..destination.width_px) |x| {
                const rgba = from[x * 4 ..][0..4];
                to[x * 4 ..][0..4].* = .{ rgba[2], rgba[1], rgba[0], 0 };
            }
        }
    }
};

/// The resource, exact adopted/owned resting state and one target's command
/// allocator are never reused until its own submission has retired.
pub const Target = struct {
    generation: u64,
    chain_owned: bool = false,
    extent: render.Extent,
    resource: *abi.ID3D12Resource,
    identity: usize,
    allocation: u64,
    resting: abi.D3D12_RESOURCE_STATES,
    descriptor: abi.D3D12_CPU_DESCRIPTOR_HANDLE,
    allocator: *abi.ID3D12CommandAllocator,
    commands: *abi.ID3D12GraphicsCommandList,
    event: abi.HANDLE,
    armed: bool = false,
    pending: ?u64 = null,
    readback: ?CopyBuffer = null,
    prior: ?CopyBuffer = null,
    frame_upload: ?upload.Upload = null,
    initialized: bool = false,
    failed: bool = false,

    /// Admit an owned offscreen target, or one same-device swapchain buffer.
    /// Adoption acquires a reference only after the native description agrees.
    pub fn init(device: *Device, extent: render.Extent, slot: u32, generation: u64, limit: u64, external: ?*abi.ID3D12Resource) Error!Target {
        try extent.validate();
        var desc = targetDescription(extent);
        if (external) |resource| {
            var owner_ptr: [*c]abi.ID3D12Device = null;
            // zig-audit: acknowledge ptr_cast
            // reason: The exact IID identifies the resource's device.
            if (resource.lpVtbl.*.GetDevice.?(resource, &abi.IID_ID3D12Device, @ptrCast(&owner_ptr)) < 0) return error.WrongOwner;
            const owner: *abi.ID3D12Device = if (owner_ptr == null) return error.WrongOwner else owner_ptr;
            defer driver.release(abi.ID3D12Device, owner);
            if (owner != device.device) return error.WrongOwner;
            if (resource.lpVtbl.*.GetDesc.?(resource, &desc) != &desc) return error.AbiReturn;
            if (desc.Dimension != abi.D3D12_RESOURCE_DIMENSION_TEXTURE2D or desc.Width != extent.width or desc.Height != extent.height or
                desc.DepthOrArraySize != 1 or desc.MipLevels != 1 or desc.SampleDesc.Count != 1 or desc.SampleDesc.Quality != 0 or
                desc.Format != abi.DXGI_FORMAT_R8G8B8A8_UNORM or desc.Flags & abi.D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET == 0)
                return error.TargetFormat;
        }
        const allocation = try allocationInfo(device, &desc);
        if (allocation > limit or allocation < @as(u64, extent.width) * extent.height * 4) return error.TargetBudget;
        const resting: abi.D3D12_RESOURCE_STATES = if (external == null) abi.D3D12_RESOURCE_STATE_RENDER_TARGET else abi.D3D12_RESOURCE_STATE_PRESENT;
        const resource = if (external) |borrowed| acquired: {
            // zig-audit: acknowledge discard
            // reason: Acquire one reference to a caller-owned exact backbuffer.
            _ = borrowed.lpVtbl.*.AddRef.?(borrowed);
            break :acquired borrowed;
        } else created: {
            const heap: abi.D3D12_HEAP_PROPERTIES = .{ .Type = abi.D3D12_HEAP_TYPE_DEFAULT, .CreationNodeMask = 1, .VisibleNodeMask = 1 };
            var pointer: [*c]abi.ID3D12Resource = null;
            // zig-audit: acknowledge ptr_cast
            // reason: The exact IID identifies the interface pointer returned by COM.
            try driver.check(device.device.lpVtbl.*.CreateCommittedResource.?(device.device, &heap, abi.D3D12_HEAP_FLAG_NONE, &desc, resting, null, &abi.IID_ID3D12Resource, @ptrCast(&pointer)), error.ResourceCreation);
            break :created try driver.require(abi.ID3D12Resource, pointer, error.ResourceCreation);
        };
        errdefer driver.release(abi.ID3D12Resource, resource);
        const identity = try resourceIdentity(resource);
        const descriptor = try device.descriptor(slot);
        var allocator_ptr: [*c]abi.ID3D12CommandAllocator = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the interface pointer returned by COM.
        try driver.check(device.device.lpVtbl.*.CreateCommandAllocator.?(device.device, abi.D3D12_COMMAND_LIST_TYPE_DIRECT, &abi.IID_ID3D12CommandAllocator, @ptrCast(&allocator_ptr)), error.CommandCreation);
        const allocator = try driver.require(abi.ID3D12CommandAllocator, allocator_ptr, error.CommandCreation);
        errdefer driver.release(abi.ID3D12CommandAllocator, allocator);
        var commands_ptr: [*c]abi.ID3D12GraphicsCommandList = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the interface pointer returned by COM.
        try driver.check(device.device.lpVtbl.*.CreateCommandList.?(device.device, 0, abi.D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null, &abi.IID_ID3D12GraphicsCommandList, @ptrCast(&commands_ptr)), error.CommandCreation);
        const commands = try driver.require(abi.ID3D12GraphicsCommandList, commands_ptr, error.CommandCreation);
        errdefer driver.release(abi.ID3D12GraphicsCommandList, commands);
        try driver.check(commands.lpVtbl.*.Close.?(commands), error.CommandRecording);
        const event = abi.CreateEventW(null, 0, 0, null) orelse return error.EventCreation;
        device.device.lpVtbl.*.CreateRenderTargetView.?(device.device, resource, null, descriptor);
        return .{
            .generation = generation,
            .extent = extent,
            .resource = resource,
            .identity = identity,
            .allocation = allocation,
            .resting = resting,
            .descriptor = descriptor,
            .allocator = allocator,
            .commands = commands,
            .event = event,
        };
    }

    /// GPU removal or completed work is admitted by the caller before retirement.
    pub fn deinit(self: Target) void {
        if (self.readback) |buffer| buffer.deinit();
        if (self.prior) |buffer| buffer.deinit();
        if (self.frame_upload) |buffer| buffer.deinit();
        driver.closeEvent(self.event);
        driver.release(abi.ID3D12GraphicsCommandList, self.commands);
        driver.release(abi.ID3D12CommandAllocator, self.allocator);
        driver.release(abi.ID3D12Resource, self.resource);
    }

    /// Only owned images have a lifetime and contents completely governed here.
    pub fn isAdopted(self: *const Target) bool {
        return self.resting == abi.D3D12_RESOURCE_STATE_PRESENT;
    }

    fn reset(self: *Target, pipeline: ?*abi.ID3D12PipelineState) Error!void {
        std.debug.assert(self.pending == null and !self.armed);
        if (self.failed) return error.TargetFailed;
        driver.check(self.allocator.lpVtbl.*.Reset.?(self.allocator), error.CommandRecording) catch |err| {
            self.failed = true;
            return err;
        };
        driver.check(self.commands.lpVtbl.*.Reset.?(self.commands, self.allocator, pipeline), error.CommandRecording) catch |err| {
            self.failed = true;
            return err;
        };
    }

    fn close(self: *Target) Error!void {
        driver.check(self.commands.lpVtbl.*.Close.?(self.commands), error.CommandRecording) catch |err| {
            self.failed = true;
            return err;
        };
    }

    fn transition(self: *Target, resource: *abi.ID3D12Resource, before: abi.D3D12_RESOURCE_STATES, after: abi.D3D12_RESOURCE_STATES) void {
        if (before == after) return;
        const barrier: abi.D3D12_RESOURCE_BARRIER = .{
            .Type = abi.D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
            .unnamed_0 = .{ .Transition = .{
                .pResource = resource,
                .Subresource = abi.D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                .StateBefore = before,
                .StateAfter = after,
            } },
        };
        self.commands.lpVtbl.*.ResourceBarrier.?(self.commands, 1, &barrier);
    }

    /// Render the immutable frame upload directly into the selected target.
    /// Preservation borrows one bounded region until this submission retires.
    pub fn submit(self: *Target, device: *Device, clear: ?render.Rgb, binding: ?draw.Binding, source_address: u64, damage: ?render.Rect) Error!u64 {
        if (self.pending != null) return error.TargetBusy;
        std.debug.assert(self.prior == null);
        std.debug.assert((damage != null) == (clear == null and binding != null));
        std.debug.assert(clear != null or (self.initialized and !self.isAdopted()));
        const serial = try device.next();
        const prior = if (damage) |region| try CopyBuffer.init(device, .{ .width = region.width, .height = region.height }, self.allocation, abi.D3D12_HEAP_TYPE_DEFAULT) else null;
        errdefer if (prior) |buffer| buffer.deinit();
        const prior_address = if (prior) |buffer| buffer.buffer.lpVtbl.*.GetGPUVirtualAddress.?(buffer.buffer) else source_address;
        if (prior != null and (prior_address == 0 or prior_address % 4 != 0)) return error.InvalidAddress;
        try self.reset(device.pipeline);
        const list = self.commands;
        if (prior) |buffer| {
            const region = damage.?;
            self.transition(self.resource, self.resting, abi.D3D12_RESOURCE_STATE_COPY_SOURCE);
            const source: abi.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = self.resource, .Type = abi.D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .unnamed_0 = .{ .SubresourceIndex = 0 } };
            const to: abi.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer.buffer, .Type = abi.D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .unnamed_0 = .{ .PlacedFootprint = buffer.footprint } };
            const box: abi.D3D12_BOX = .{
                .left = @intCast(region.x),
                .top = @intCast(region.y),
                .right = @as(u32, @intCast(region.x)) + region.width,
                .bottom = @as(u32, @intCast(region.y)) + region.height,
                .back = 1,
            };
            list.lpVtbl.*.CopyTextureRegion.?(list, &to, 0, 0, 0, &source, &box);
            self.transition(buffer.buffer, abi.D3D12_RESOURCE_STATE_COPY_DEST, abi.D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE);
            self.transition(self.resource, abi.D3D12_RESOURCE_STATE_COPY_SOURCE, abi.D3D12_RESOURCE_STATE_RENDER_TARGET);
        } else if (binding != null or clear != null) {
            self.transition(self.resource, self.resting, abi.D3D12_RESOURCE_STATE_RENDER_TARGET);
        }
        if (binding) |value| {
            var parameters = value;
            std.debug.assert(self.frame_upload != null and source_address != 0);
            list.lpVtbl.*.SetGraphicsRootSignature.?(list, device.signature);
            list.lpVtbl.*.OMSetRenderTargets.?(list, 1, &self.descriptor, 0, null);
            const viewport: abi.D3D12_VIEWPORT = .{ .Width = @floatFromInt(self.extent.width), .Height = @floatFromInt(self.extent.height), .MaxDepth = 1 };
            const region = damage orelse self.extent.bounds();
            const scissor: abi.D3D12_RECT = .{ .left = region.x, .top = region.y, .right = region.x + @as(i32, @intCast(region.width)), .bottom = region.y + @as(i32, @intCast(region.height)) };
            if (prior) |buffer| {
                parameters.prior_x = @intCast(region.x);
                parameters.prior_y = @intCast(region.y);
                parameters.prior_pitch = buffer.footprint.Footprint.RowPitch;
            }
            list.lpVtbl.*.RSSetViewports.?(list, 1, &viewport);
            list.lpVtbl.*.RSSetScissorRects.?(list, 1, &scissor);
            list.lpVtbl.*.IASetPrimitiveTopology.?(list, abi.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            list.lpVtbl.*.SetGraphicsRoot32BitConstants.?(list, 0, @sizeOf(draw.Binding) / 4, &parameters, 0);
            list.lpVtbl.*.SetGraphicsRootShaderResourceView.?(list, 1, self.frame_upload.?.address);
            list.lpVtbl.*.SetGraphicsRootShaderResourceView.?(list, 2, source_address);
            list.lpVtbl.*.SetGraphicsRootShaderResourceView.?(list, 3, prior_address);
            list.lpVtbl.*.DrawInstanced.?(list, 3, 1, 0, 0);
        } else if (clear) |color| {
            const rgba = [4]f32{ @as(f32, @floatFromInt(color.red)) / 255, @as(f32, @floatFromInt(color.green)) / 255, @as(f32, @floatFromInt(color.blue)) / 255, 1 };
            list.lpVtbl.*.ClearRenderTargetView.?(list, self.descriptor, &rgba, 0, null);
        }
        if (binding != null or clear != null) self.transition(self.resource, abi.D3D12_RESOURCE_STATE_RENDER_TARGET, self.resting);
        try self.close();
        self.prior = prior;
        self.pending = serial;
        device.execute(list, serial);
        return serial;
    }

    /// A finite wait owns the exact submitted occurrence until success.
    pub fn wait(self: *Target, device: *Device, serial: u64, timeout_ms: u32) Error!void {
        if (self.pending != serial or self.readback != null) return error.WrongSubmission;
        try device.wait(serial, self.event, &self.armed, timeout_ms);
        self.pending = null;
        if (self.prior) |buffer| buffer.deinit();
        self.prior = null;
        self.initialized = true;
    }

    /// Consume any pending diagnostic copy without mapping its pixels.
    pub fn discardCapture(self: *Target, device: *Device, timeout_ms: u32) Error!void {
        const buffer = self.readback orelse return error.WrongSubmission;
        try device.wait(self.pending.?, self.event, &self.armed, timeout_ms);
        self.pending = null;
        self.readback = null;
        buffer.deinit();
    }

    /// Start one explicit readback. A timeout preserves its fenced storage
    /// and the next capture call on this target resumes the wait.
    pub fn capture(self: *Target, device: *Device, destination: render.Target, limit: u64, timeout_ms: u32) Error!void {
        try destination.validate();
        if (destination.width_px != self.extent.width or destination.height_px != self.extent.height) return error.InvalidExtent;
        if (!self.initialized) return error.TargetUninitialized;
        if (timeout_ms == std.math.maxInt(u32)) return error.InvalidWait;
        if (self.readback == null) {
            if (self.pending != null) return error.TargetBusy;
            const serial = try device.next();
            const buffer = try CopyBuffer.init(device, self.extent, limit, abi.D3D12_HEAP_TYPE_READBACK);
            errdefer buffer.deinit();
            try self.reset(null);
            self.transition(self.resource, self.resting, abi.D3D12_RESOURCE_STATE_COPY_SOURCE);
            const source: abi.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = self.resource, .Type = abi.D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .unnamed_0 = .{ .SubresourceIndex = 0 } };
            const to: abi.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer.buffer, .Type = abi.D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .unnamed_0 = .{ .PlacedFootprint = buffer.footprint } };
            self.commands.lpVtbl.*.CopyTextureRegion.?(self.commands, &to, 0, 0, 0, &source, null);
            self.transition(self.resource, abi.D3D12_RESOURCE_STATE_COPY_SOURCE, self.resting);
            try self.close();
            self.readback = buffer;
            self.pending = serial;
            device.execute(self.commands, serial);
        }
        const buffer = self.readback.?;
        try device.wait(self.pending.?, self.event, &self.armed, timeout_ms);
        self.pending = null;
        self.readback = null;
        defer buffer.deinit();
        try buffer.copy(destination);
    }
};

fn targetDescription(extent: render.Extent) abi.D3D12_RESOURCE_DESC {
    return .{
        .Dimension = abi.D3D12_RESOURCE_DIMENSION_TEXTURE2D,
        .Width = extent.width,
        .Height = extent.height,
        .DepthOrArraySize = 1,
        .MipLevels = 1,
        .Format = abi.DXGI_FORMAT_R8G8B8A8_UNORM,
        .SampleDesc = .{ .Count = 1 },
        .Layout = abi.D3D12_TEXTURE_LAYOUT_UNKNOWN,
        .Flags = abi.D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET,
    };
}

/// Driver-reflected RTV requirement before committing a native pair.
pub fn targetAllocation(device: *Device, extent: render.Extent) Error!u64 {
    const desc = targetDescription(extent);
    const allocation = try allocationInfo(device, &desc);
    if (allocation < @as(u64, extent.width) * extent.height * 4) return error.TargetBudget;
    return allocation;
}

fn allocationInfo(device: *Device, desc: *const abi.D3D12_RESOURCE_DESC) Error!u64 {
    var allocation: abi.D3D12_RESOURCE_ALLOCATION_INFO = undefined;
    if (device.device.lpVtbl.*.GetResourceAllocationInfo.?(device.device, &allocation, 0, 1, desc) != &allocation) return error.AbiReturn;
    if (allocation.SizeInBytes == 0 or allocation.SizeInBytes == std.math.maxInt(u64)) return error.ResourceCreation;
    return allocation.SizeInBytes;
}

/// Canonical COM identity is stable for the lifetime of the resource.
pub fn resourceIdentity(resource: *abi.ID3D12Resource) Error!usize {
    var pointer: [*c]abi.IUnknown = null;
    // zig-audit: acknowledge ptr_cast
    // reason: The canonical IUnknown IID identifies this exact COM object.
    try driver.check(resource.lpVtbl.*.QueryInterface.?(resource, &abi.IID_IUnknown, @ptrCast(&pointer)), error.ResourceCreation);
    const identity = try driver.require(abi.IUnknown, pointer, error.ResourceCreation);
    defer driver.release(abi.IUnknown, identity);
    return @intFromPtr(identity);
}
