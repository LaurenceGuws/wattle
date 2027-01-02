//! Native DXGI flip-discard mechanics. The renderer owns every adopted
//! target and fence; the caller owns the HWND and presentation scheduling.
const abi = @import("d3d12_abi");
const std = @import("std");
const render = @import("wattle_render");
const driver = @import("device.zig");

/// Fixed double-buffered flip chain. Every buffer is an exact RTV target.
pub const buffer_count = 2;
/// Exact native chain creation, acquisition and presentation failures.
pub const Error = driver.Error || error{ SwapchainCreation, SwapchainBuffer, SwapchainResize, PresentationFailed, InvalidPresentInterval };

/// A nonblocking attempt leaves the pending frame owned on busy.
/// Other successful native statuses are returned verbatim.
pub const PresentResult = union(enum) { presented, busy, status: i32 };

/// One native chain, without an HWND or rendering allocation of its own.
pub const Chain = struct {
    native: *abi.IDXGISwapChain3,

    /// Admit the exact queue-backed HWND flip chain.
    pub fn init(device: *driver.Device, hwnd: std.os.windows.HWND, extent: render.Extent) Error!Chain {
        const desc: abi.DXGI_SWAP_CHAIN_DESC1 = .{
            .Width = extent.width,
            .Height = extent.height,
            .Format = abi.DXGI_FORMAT_R8G8B8A8_UNORM,
            .SampleDesc = .{ .Count = 1 },
            .BufferUsage = abi.DXGI_USAGE_RENDER_TARGET_OUTPUT,
            .BufferCount = buffer_count,
            .Scaling = abi.DXGI_SCALING_STRETCH,
            .SwapEffect = abi.DXGI_SWAP_EFFECT_FLIP_DISCARD,
        };
        var base_ptr: [*c]abi.IDXGISwapChain1 = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The queue inherits IUnknown and the borrowed HWND has the SDK HWND ABI.
        // zig-audit: acknowledge ptr_cast
        // reason: The caller retains the exact live native window.
        if (device.factory.lpVtbl.*.CreateSwapChainForHwnd.?(device.factory, @ptrCast(device.queue), @ptrCast(hwnd), &desc, null, null, &base_ptr) < 0) return error.SwapchainCreation;
        const base: *abi.IDXGISwapChain1 = base_ptr orelse return error.SwapchainCreation;
        defer driver.release(abi.IDXGISwapChain1, base);
        var native_ptr: [*c]abi.IDXGISwapChain3 = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The exact IID identifies the requested inherited chain interface.
        if (base.lpVtbl.*.QueryInterface.?(base, &abi.IID_IDXGISwapChain3, @ptrCast(&native_ptr)) < 0) return error.SwapchainCreation;
        const native: *abi.IDXGISwapChain3 = native_ptr orelse return error.SwapchainCreation;
        errdefer driver.release(abi.IDXGISwapChain3, native);
        // zig-audit: acknowledge ptr_cast
        // reason: The borrowed HWND retains its native SDK identity.
        if (device.factory.lpVtbl.*.MakeWindowAssociation.?(device.factory, @ptrCast(hwnd), abi.DXGI_MWA_NO_ALT_ENTER) < 0) return error.SwapchainCreation;
        return .{ .native = native };
    }

    /// Retire after all acquired target references and GPU use are released.
    pub fn deinit(self: Chain) void {
        driver.release(abi.IDXGISwapChain3, self.native);
    }

    /// Borrow a newly acquired COM reference to one exact indexed buffer.
    pub fn buffer(self: Chain, index: u32) Error!*abi.ID3D12Resource {
        std.debug.assert(index < buffer_count);
        var pointer: [*c]abi.ID3D12Resource = null;
        // zig-audit: acknowledge ptr_cast
        // reason: The IID identifies the exact resource returned by GetBuffer.
        if (self.native.lpVtbl.*.GetBuffer.?(self.native, index, &abi.IID_ID3D12Resource, @ptrCast(&pointer)) < 0) return error.SwapchainBuffer;
        return pointer orelse error.SwapchainBuffer;
    }

    /// DXGI owns current-buffer selection, including after resize.
    pub fn current(self: Chain) Error!u32 {
        const index = self.native.lpVtbl.*.GetCurrentBackBufferIndex.?(self.native);
        return if (index < buffer_count) index else error.SwapchainBuffer;
    }

    /// Resize only after all old buffer references and queue work retire.
    pub fn resize(self: Chain, device: *driver.Device, extent: render.Extent) Error!void {
        const result = self.native.lpVtbl.*.ResizeBuffers.?(self.native, buffer_count, extent.width, extent.height, abi.DXGI_FORMAT_R8G8B8A8_UNORM, 0);
        if (result < 0) return if (device.lost()) error.DeviceLost else error.SwapchainResize;
    }

    /// Queue an exact prepared image, with no implicit CPU wait on queue pressure.
    pub fn present(self: Chain, device: *driver.Device, interval: u32) Error!PresentResult {
        if (interval > 4) return error.InvalidPresentInterval;
        const result = self.native.lpVtbl.*.Present.?(self.native, interval, abi.DXGI_PRESENT_DO_NOT_WAIT);
        if (result == abi.DXGI_ERROR_WAS_STILL_DRAWING) return .busy;
        if (result < 0) return if (device.lost()) error.DeviceLost else error.PresentationFailed;
        return if (result == 0) .presented else .{ .status = result };
    }
};
