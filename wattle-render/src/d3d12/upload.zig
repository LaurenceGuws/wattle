//! Explicit mapped upload storage, with driver-reflected allocation admission.
const std = @import("std");
const abi = @import("d3d12_abi");
const driver = @import("device.zig");

/// Allocation and CPU address admission for one buffer.
pub const Error = driver.Error || error{UploadBudget};

/// Persistent write-only CPU mapping. Owners fence each GPU-read range
/// before reuse or retirement.
pub const Upload = struct {
    resource: *abi.ID3D12Resource,
    bytes: []u8,
    allocation: u64,
    address: u64,

    /// Admit the exact driver allocation before mapping the buffer.
    pub fn init(device: *driver.Device, capacity: u64, limit: u64) Error!Upload {
        if (capacity == 0 or capacity > limit or capacity > std.math.maxInt(u32)) return error.UploadBudget;
        const desc: abi.D3D12_RESOURCE_DESC = .{
            .Dimension = abi.D3D12_RESOURCE_DIMENSION_BUFFER,
            .Width = capacity,
            .Height = 1,
            .DepthOrArraySize = 1,
            .MipLevels = 1,
            .SampleDesc = .{ .Count = 1 },
            .Layout = abi.D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
        };
        var allocation: abi.D3D12_RESOURCE_ALLOCATION_INFO = undefined;
        if (device.device.lpVtbl.*.GetResourceAllocationInfo.?(device.device, &allocation, 0, 1, &desc) != &allocation) return error.AbiReturn;
        if (allocation.SizeInBytes < capacity or allocation.SizeInBytes > limit) return error.UploadBudget;
        const heap: abi.D3D12_HEAP_PROPERTIES = .{ .Type = abi.D3D12_HEAP_TYPE_UPLOAD, .CreationNodeMask = 1, .VisibleNodeMask = 1 };
        var pointer: [*c]abi.ID3D12Resource = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the buffer interface returned by COM.
        try driver.check(device.device.lpVtbl.*.CreateCommittedResource.?(device.device, &heap, abi.D3D12_HEAP_FLAG_NONE, &desc, abi.D3D12_RESOURCE_STATE_GENERIC_READ, null, &abi.IID_ID3D12Resource, @ptrCast(&pointer)), error.ResourceCreation);
        const resource = try driver.require(abi.ID3D12Resource, pointer, error.ResourceCreation);
        errdefer driver.release(abi.ID3D12Resource, resource);
        const address = resource.lpVtbl.*.GetGPUVirtualAddress.?(resource);
        if (address == 0 or address % 4 != 0) return error.InvalidAddress;
        // zig-audit: acknowledge anyopaque
        // reason: Map returns a void pointer to the admitted upload allocation.
        var mapped: ?*anyopaque = null;
        try driver.check(resource.lpVtbl.*.Map.?(resource, 0, &.{ .Begin = 0, .End = 0 }, &mapped), error.BufferMapping);
        errdefer resource.lpVtbl.*.Unmap.?(resource, 0, &.{ .Begin = 0, .End = 0 });
        // zig-audit: acknowledge ptr_cast
        // reason: Write exactly the capacity validated against the native buffer.
        const pixels: [*]u8 = @ptrCast(mapped orelse return error.BufferMapping);
        return .{ .resource = resource, .bytes = pixels[0..@intCast(capacity)], .allocation = allocation.SizeInBytes, .address = address };
    }

    /// Unmap and release only after all submitted reads have retired.
    pub fn deinit(self: Upload) void {
        self.resource.lpVtbl.*.Unmap.?(self.resource, 0, &.{ .Begin = 0, .End = self.bytes.len });
        driver.release(abi.ID3D12Resource, self.resource);
    }
};
