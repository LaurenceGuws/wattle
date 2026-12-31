//! Exact EGL/GLES admission and operation failures.
const std = @import("std");
const render = @import("wattle_render");
const gl = @import("gles_abi");

/// Failures from the bounded GLES owner and its foreign interfaces.
pub const Error = render.Error || std.mem.Allocator.Error || error{
    DeviceUnavailable,
    WrongThread,
    ContextFailure,
    ExtensionUnavailable,
    AllocationRefused,
    FramebufferFailure,
    ShaderFailure,
    GlesFailure,
    DeviceLost,
    MemoryBudget,
    CommandBudget,
    MappingBudget,
    FenceFailure,
    GpuTimeout,
    GpuBusy,
    TargetLimit,
    TargetActive,
    StaleExport,
    ExportBusy,
    ExportCompletionRequired,
    ExportReleaseRequired,
    ImageUnavailable,
    DescriptorFailure,
    BackendFailed,
};

/// Admit an EGL operation and preserve its exact failure class.
pub fn egl(ok: gl.EGLBoolean) Error!void {
    if (ok != gl.EGL_FALSE) return;
    const code = gl.eglGetError();
    if (code == gl.EGL_CONTEXT_LOST) return error.DeviceLost;
    std.log.err("EGL error 0x{x}", .{code});
    return error.ContextFailure;
}

/// Check the result of an entire admitted GL operation.
pub fn check() Error!void {
    const code = gl.glGetError();
    if (code == gl.GL_NO_ERROR) return;
    if (code == gl.GL_CONTEXT_LOST_KHR) return error.DeviceLost;
    std.log.err("GLES error 0x{x}", .{code});
    return error.GlesFailure;
}

/// Resolve one explicitly admitted extension entrypoint.
pub fn extension(comptime T: type, name: [:0]const u8) Error!T {
    // zig-audit: acknowledge ptr_cast
    // reason: The admitted EGL extension name has this exact foreign function signature.
    return @ptrCast(gl.eglGetProcAddress(name.ptr) orelse return error.ExtensionUnavailable);
}

/// Match one complete extension name.
pub fn hasExtension(extensions: []const u8, name: []const u8) bool {
    var iter = std.mem.tokenizeScalar(u8, extensions, ' ');
    while (iter.next()) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

test "extension names require complete token equality" {
    try std.testing.expect(hasExtension("GL_abc GL_abc_other", "GL_abc"));
    try std.testing.expect(!hasExtension("GL_abc_other", "GL_abc"));
    try std.testing.expect(!hasExtension("", "GL_abc"));
}
