//! One physical adapter, direct queue, fence timeline and raster pipeline.
const std = @import("std");
const abi = @import("d3d12_abi");

/// Exact adapter, resource and submission admission failures.
pub const Error = error{
    AdapterUnavailable,
    SoftwareAdapter,
    UnsupportedDevice,
    DeviceCreation,
    DeviceLost,
    QueueCreation,
    FenceCreation,
    EventCreation,
    SignatureCreation,
    PipelineCreation,
    DescriptorCreation,
    ResourceCreation,
    CommandCreation,
    CommandRecording,
    FenceSignal,
    FenceWait,
    FenceTimeout,
    SerialExhausted,
    InvalidWait,
    InvalidAddress,
    BufferMapping,
    AbiReturn,
};

/// HRESULT failures are classified at the owning operation.
pub fn check(result: abi.HRESULT, failure: Error) Error!void {
    if (result < 0) return failure;
}

/// Admit a successful interface result before any dereference.
pub fn require(comptime Interface: type, pointer: [*c]Interface, failure: Error) Error!*Interface {
    return if (pointer == null) failure else pointer;
}

/// One explicitly owned native resource. All GPU references must be retired
/// before releasing its final reference.
pub fn release(comptime Interface: type, pointer: *Interface) void {
    // zig-audit: acknowledge discard
    // reason: Release retires one owned reference; other references may exist.
    _ = pointer.lpVtbl.*.Release.?(pointer);
}

/// Device-scoped native mechanisms and one shared descriptor heap.
pub const Device = struct {
    factory: *abi.IDXGIFactory4,
    device: *abi.ID3D12Device,
    queue: *abi.ID3D12CommandQueue,
    fence: *abi.ID3D12Fence,
    signature: *abi.ID3D12RootSignature,
    pipeline: *abi.ID3D12PipelineState,
    descriptors: *abi.ID3D12DescriptorHeap,
    descriptor_base: abi.D3D12_CPU_DESCRIPTOR_HANDLE,
    descriptor_increment: u32,
    serial: u64 = 0,
    unsignalled: ?u64 = null,

    /// Explicitly select the adapter and allocate bounded RTV descriptors.
    pub fn init(adapter_index: u32, targets: u32) Error!Device {
        var factory_ptr: [*c]abi.IDXGIFactory4 = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the interface pointer returned by COM.
        try check(abi.CreateDXGIFactory1(&abi.IID_IDXGIFactory4, @ptrCast(&factory_ptr)), error.AdapterUnavailable);
        const factory = try require(abi.IDXGIFactory4, factory_ptr, error.AdapterUnavailable);
        errdefer release(abi.IDXGIFactory4, factory);
        var adapter_ptr: [*c]abi.IDXGIAdapter1 = null;
        try check(factory.lpVtbl.*.EnumAdapters1.?(factory, adapter_index, &adapter_ptr), error.AdapterUnavailable);
        const adapter = try require(abi.IDXGIAdapter1, adapter_ptr, error.AdapterUnavailable);
        defer release(abi.IDXGIAdapter1, adapter);
        var adapter_desc: abi.DXGI_ADAPTER_DESC1 = undefined;
        try check(adapter.lpVtbl.*.GetDesc1.?(adapter, &adapter_desc), error.AdapterUnavailable);
        if (adapter_desc.Flags & abi.DXGI_ADAPTER_FLAG_SOFTWARE != 0) return error.SoftwareAdapter;
        var device_ptr: [*c]abi.ID3D12Device = null;
        // zig-audit: acknowledge ptr_cast
        // reason: COM accepts an IUnknown adapter.
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the device interface returned by COM.
        try check(abi.D3D12CreateDevice(@ptrCast(adapter), abi.D3D_FEATURE_LEVEL_11_0, &abi.IID_ID3D12Device, @ptrCast(&device_ptr)), error.DeviceCreation);
        const device = try require(abi.ID3D12Device, device_ptr, error.DeviceCreation);
        errdefer release(abi.ID3D12Device, device);
        if (device.lpVtbl.*.GetNodeCount.?(device) != 1) return error.UnsupportedDevice;
        var luid: abi.LUID = undefined;
        if (device.lpVtbl.*.GetAdapterLuid.?(device, &luid) != &luid) return error.AbiReturn;
        if (!std.meta.eql(luid, adapter_desc.AdapterLuid)) return error.UnsupportedDevice;
        var model: abi.D3D12_FEATURE_DATA_SHADER_MODEL = .{ .HighestShaderModel = abi.D3D_SHADER_MODEL_6_0 };
        try check(device.lpVtbl.*.CheckFeatureSupport.?(device, abi.D3D12_FEATURE_SHADER_MODEL, &model, @sizeOf(@TypeOf(model))), error.UnsupportedDevice);
        if (model.HighestShaderModel < abi.D3D_SHADER_MODEL_6_0) return error.UnsupportedDevice;
        var format: abi.D3D12_FEATURE_DATA_FORMAT_SUPPORT = .{ .Format = abi.DXGI_FORMAT_R8G8B8A8_UNORM };
        try check(device.lpVtbl.*.CheckFeatureSupport.?(device, abi.D3D12_FEATURE_FORMAT_SUPPORT, &format, @sizeOf(@TypeOf(format))), error.UnsupportedDevice);
        const needed = abi.D3D12_FORMAT_SUPPORT1_TEXTURE2D | abi.D3D12_FORMAT_SUPPORT1_RENDER_TARGET;
        if (format.Support1 & needed != needed) return error.UnsupportedDevice;

        const queue_desc: abi.D3D12_COMMAND_QUEUE_DESC = .{ .Type = abi.D3D12_COMMAND_LIST_TYPE_DIRECT };
        var queue_ptr: [*c]abi.ID3D12CommandQueue = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the interface pointer returned by COM.
        try check(device.lpVtbl.*.CreateCommandQueue.?(device, &queue_desc, &abi.IID_ID3D12CommandQueue, @ptrCast(&queue_ptr)), error.QueueCreation);
        const queue = try require(abi.ID3D12CommandQueue, queue_ptr, error.QueueCreation);
        errdefer release(abi.ID3D12CommandQueue, queue);
        var fence_ptr: [*c]abi.ID3D12Fence = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the interface pointer returned by COM.
        try check(device.lpVtbl.*.CreateFence.?(device, 0, abi.D3D12_FENCE_FLAG_NONE, &abi.IID_ID3D12Fence, @ptrCast(&fence_ptr)), error.FenceCreation);
        const fence = try require(abi.ID3D12Fence, fence_ptr, error.FenceCreation);
        errdefer release(abi.ID3D12Fence, fence);

        const signature = try createSignature(device);
        errdefer release(abi.ID3D12RootSignature, signature);
        const pipeline = try createPipeline(device, signature);
        errdefer release(abi.ID3D12PipelineState, pipeline);
        const heap_desc: abi.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = abi.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = targets };
        var heap_ptr: [*c]abi.ID3D12DescriptorHeap = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the interface pointer returned by COM.
        try check(device.lpVtbl.*.CreateDescriptorHeap.?(device, &heap_desc, &abi.IID_ID3D12DescriptorHeap, @ptrCast(&heap_ptr)), error.DescriptorCreation);
        const descriptors = try require(abi.ID3D12DescriptorHeap, heap_ptr, error.DescriptorCreation);
        errdefer release(abi.ID3D12DescriptorHeap, descriptors);
        var base: abi.D3D12_CPU_DESCRIPTOR_HANDLE = undefined;
        if (descriptors.lpVtbl.*.GetCPUDescriptorHandleForHeapStart.?(descriptors, &base) != &base) return error.AbiReturn;
        const increment = device.lpVtbl.*.GetDescriptorHandleIncrementSize.?(device, abi.D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
        if (base.ptr == 0 or increment == 0) return error.DescriptorCreation;
        return .{
            .factory = factory,
            .device = device,
            .queue = queue,
            .fence = fence,
            .signature = signature,
            .pipeline = pipeline,
            .descriptors = descriptors,
            .descriptor_base = base,
            .descriptor_increment = increment,
        };
    }

    /// The renderer proves no remaining target or submitted resource.
    pub fn deinit(self: Device) void {
        release(abi.ID3D12DescriptorHeap, self.descriptors);
        release(abi.ID3D12PipelineState, self.pipeline);
        release(abi.ID3D12RootSignature, self.signature);
        release(abi.ID3D12Fence, self.fence);
        release(abi.ID3D12CommandQueue, self.queue);
        release(abi.ID3D12Device, self.device);
        release(abi.IDXGIFactory4, self.factory);
    }

    /// Check a device removal before resource admission or retirement.
    pub fn lost(self: *const Device) bool {
        return self.device.lpVtbl.*.GetDeviceRemovedReason.?(self.device) < 0;
    }

    /// Observe the shared queue completion value. UINT64_MAX indicates removal.
    pub fn completedValue(self: *const Device) u64 {
        return self.fence.lpVtbl.*.GetCompletedValue.?(self.fence);
    }

    /// Query whether the exact resource's last GPU use is complete.
    pub fn completed(self: *const Device, serial: u64) bool {
        if (serial == 0) return true;
        const value = self.completedValue();
        return value != std.math.maxInt(u64) and value >= serial;
    }

    /// Resolve one admitted descriptor slot without allocating another heap.
    pub fn descriptor(self: *const Device, slot: u32) Error!abi.D3D12_CPU_DESCRIPTOR_HANDLE {
        const offset = @as(u64, slot) * self.descriptor_increment;
        return .{ .ptr = std.math.add(usize, self.descriptor_base.ptr, @intCast(offset)) catch return error.InvalidAddress };
    }

    /// Admit a serial before execution. Retry an unfenced signal before any
    /// later queue submission, preserving the monotonic timeline.
    pub fn next(self: *Device) Error!u64 {
        if (self.lost()) return error.DeviceLost;
        try self.signal();
        if (self.serial == std.math.maxInt(u64) - 1) return error.SerialExhausted;
        return self.serial + 1;
    }

    /// Record the actual execution occurrence even if signalling fails. The
    /// receipt still owns the submitted work and wait can retry the signal.
    pub fn execute(self: *Device, commands: *abi.ID3D12GraphicsCommandList, serial: u64) void {
        std.debug.assert(self.unsignalled == null);
        std.debug.assert(serial == self.serial + 1);
        // zig-audit: acknowledge ptr_cast
        // reason: ID3D12GraphicsCommandList inherits ID3D12CommandList.
        const lists = [_][*c]abi.ID3D12CommandList{@ptrCast(commands)};
        self.queue.lpVtbl.*.ExecuteCommandLists.?(self.queue, lists.len, &lists);
        self.recordPoint(serial);
    }

    /// Fence the exact queue prefix, including earlier DXGI Present calls.
    pub fn point(self: *Device) Error!u64 {
        const serial = try self.next();
        self.recordPoint(serial);
        return serial;
    }

    fn recordPoint(self: *Device, serial: u64) void {
        std.debug.assert(self.unsignalled == null and serial == self.serial + 1);
        self.serial = serial;
        self.unsignalled = serial;
        // Signal failure leaves the exact serial owned by unsignalled; wait
        // retries it, and next cannot admit a later serial until it succeeds.
        // zig-audit: acknowledge empty_catch
        // reason: The exact unsignalled receipt remains owned for retry.
        self.signal() catch {};
    }

    fn signal(self: *Device) Error!void {
        const serial = self.unsignalled orelse return;
        const result = self.queue.lpVtbl.*.Signal.?(self.queue, self.fence, serial);
        if (result < 0) return if (self.lost()) error.DeviceLost else error.FenceSignal;
        self.unsignalled = null;
    }

    /// Wait only for the target's exact timeline point. The target retains
    /// its one event registration across any timeout until it is consumed.
    pub fn wait(self: *Device, serial: u64, event: abi.HANDLE, armed: *bool, timeout_ms: u32) Error!void {
        if (timeout_ms == std.math.maxInt(u32)) return error.InvalidWait;
        std.debug.assert(serial > 0 and serial <= self.serial);
        if (self.lost()) return error.DeviceLost;
        const value = self.fence.lpVtbl.*.GetCompletedValue.?(self.fence);
        if (value == std.math.maxInt(u64)) return error.DeviceLost;
        if (!armed.* and value >= serial) return;
        if (self.unsignalled == serial) try self.signal();
        if (!armed.*) {
            try check(self.fence.lpVtbl.*.SetEventOnCompletion.?(self.fence, serial, event), error.FenceWait);
            armed.* = true;
        }
        switch (abi.WaitForSingleObject(event, timeout_ms)) {
            abi.WAIT_OBJECT_0 => {},
            abi.WAIT_TIMEOUT => return error.FenceTimeout,
            else => return error.FenceWait,
        }
        armed.* = false;
        const after = self.fence.lpVtbl.*.GetCompletedValue.?(self.fence);
        if (after == std.math.maxInt(u64)) return error.DeviceLost;
        if (after < serial) return error.FenceWait;
    }
};

/// Retire the target-owned event after its last GPU registration.
pub fn closeEvent(event: abi.HANDLE) void {
    // zig-audit: acknowledge panic
    // reason: This exact uniquely owned event must remain closable.
    if (abi.CloseHandle(event) == 0) @panic("D3D12 fence event retirement");
}

fn createSignature(device: *abi.ID3D12Device) Error!*abi.ID3D12RootSignature {
    const parameters = [_]abi.D3D12_ROOT_PARAMETER{
        .{
            .ParameterType = abi.D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS,
            .unnamed_0 = .{ .Constants = .{ .Num32BitValues = 9 } },
            .ShaderVisibility = abi.D3D12_SHADER_VISIBILITY_PIXEL,
        },
        .{
            .ParameterType = abi.D3D12_ROOT_PARAMETER_TYPE_SRV,
            .unnamed_0 = .{ .Descriptor = .{ .ShaderRegister = 0 } },
            .ShaderVisibility = abi.D3D12_SHADER_VISIBILITY_PIXEL,
        },
        .{
            .ParameterType = abi.D3D12_ROOT_PARAMETER_TYPE_SRV,
            .unnamed_0 = .{ .Descriptor = .{ .ShaderRegister = 1 } },
            .ShaderVisibility = abi.D3D12_SHADER_VISIBILITY_PIXEL,
        },
        .{
            .ParameterType = abi.D3D12_ROOT_PARAMETER_TYPE_SRV,
            .unnamed_0 = .{ .Descriptor = .{ .ShaderRegister = 2 } },
            .ShaderVisibility = abi.D3D12_SHADER_VISIBILITY_PIXEL,
        },
    };
    const desc: abi.D3D12_ROOT_SIGNATURE_DESC = .{ .NumParameters = parameters.len, .pParameters = &parameters };
    var blob: [*c]abi.ID3DBlob = null;
    var diagnostic: [*c]abi.ID3DBlob = null;
    const result = abi.D3D12SerializeRootSignature(&desc, abi.D3D_ROOT_SIGNATURE_VERSION_1, &blob, &diagnostic);
    defer if (diagnostic != null) release(abi.ID3DBlob, diagnostic);
    defer if (blob != null) release(abi.ID3DBlob, blob);
    try check(result, error.SignatureCreation);
    const data_blob = try require(abi.ID3DBlob, blob, error.SignatureCreation);
    const data = data_blob.lpVtbl.*.GetBufferPointer.?(data_blob) orelse return error.SignatureCreation;
    const length = data_blob.lpVtbl.*.GetBufferSize.?(data_blob);
    if (length == 0 or length > 65536) return error.SignatureCreation;
    var pointer: [*c]abi.ID3D12RootSignature = null;
    // zig-audit: acknowledge ptr_cast
    // reason: The exact IID identifies the interface pointer returned by COM.
    try check(device.lpVtbl.*.CreateRootSignature.?(device, 0, data, length, &abi.IID_ID3D12RootSignature, @ptrCast(&pointer)), error.SignatureCreation);
    return require(abi.ID3D12RootSignature, pointer, error.SignatureCreation);
}

fn createPipeline(device: *abi.ID3D12Device, signature: *abi.ID3D12RootSignature) Error!*abi.ID3D12PipelineState {
    const vertex = @embedFile("draw.vs.dxil");
    const fragment = @embedFile("draw.ps.dxil");
    const blend: abi.D3D12_RENDER_TARGET_BLEND_DESC = .{
        .SrcBlend = abi.D3D12_BLEND_ONE,
        .DestBlend = abi.D3D12_BLEND_ZERO,
        .BlendOp = abi.D3D12_BLEND_OP_ADD,
        .SrcBlendAlpha = abi.D3D12_BLEND_ONE,
        .DestBlendAlpha = abi.D3D12_BLEND_ZERO,
        .BlendOpAlpha = abi.D3D12_BLEND_OP_ADD,
        .LogicOp = abi.D3D12_LOGIC_OP_NOOP,
        .RenderTargetWriteMask = abi.D3D12_COLOR_WRITE_ENABLE_ALL,
    };
    const stencil: abi.D3D12_DEPTH_STENCILOP_DESC = .{
        .StencilFailOp = abi.D3D12_STENCIL_OP_KEEP,
        .StencilDepthFailOp = abi.D3D12_STENCIL_OP_KEEP,
        .StencilPassOp = abi.D3D12_STENCIL_OP_KEEP,
        .StencilFunc = abi.D3D12_COMPARISON_FUNC_ALWAYS,
    };
    var desc: abi.D3D12_GRAPHICS_PIPELINE_STATE_DESC = .{
        .pRootSignature = signature,
        .VS = .{ .pShaderBytecode = vertex.ptr, .BytecodeLength = vertex.len },
        .PS = .{ .pShaderBytecode = fragment.ptr, .BytecodeLength = fragment.len },
        .BlendState = .{ .RenderTarget = @splat(blend) },
        .SampleMask = std.math.maxInt(u32),
        .RasterizerState = .{ .FillMode = abi.D3D12_FILL_MODE_SOLID, .CullMode = abi.D3D12_CULL_MODE_NONE, .DepthClipEnable = 1 },
        .DepthStencilState = .{
            .DepthWriteMask = abi.D3D12_DEPTH_WRITE_MASK_ZERO,
            .DepthFunc = abi.D3D12_COMPARISON_FUNC_ALWAYS,
            .FrontFace = stencil,
            .BackFace = stencil,
        },
        .PrimitiveTopologyType = abi.D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE,
        .NumRenderTargets = 1,
        .SampleDesc = .{ .Count = 1 },
    };
    desc.RTVFormats[0] = abi.DXGI_FORMAT_R8G8B8A8_UNORM;
    var pointer: [*c]abi.ID3D12PipelineState = null;
    // zig-audit: acknowledge ptr_cast
    // reason: The exact IID identifies the interface pointer returned by COM.
    try check(device.lpVtbl.*.CreateGraphicsPipelineState.?(device, &desc, &abi.IID_ID3D12PipelineState, @ptrCast(&pointer)), error.PipelineCreation);
    return require(abi.ID3D12PipelineState, pointer, error.PipelineCreation);
}
