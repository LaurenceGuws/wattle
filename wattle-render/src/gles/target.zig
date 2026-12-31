//! Single-plane XRGB DMA-BUF allocation, texture and framebuffer ownership.
const std = @import("std");
const linux = std.os.linux;
const render = @import("wattle_render");
const gl = @import("gles_abi");
const result = @import("result.zig");
const device = @import("device.zig");
const Error = result.Error;
const Device = device.Device;

/// One EGL image and its rendering view, held in a current context.
pub const View = struct {
    image: gl.EGLImage = null,
    texture: gl.GLuint = 0,
    framebuffer: gl.GLuint = 0,

    /// Bind the exact admitted packed layout into the current context.
    pub fn init(owner: *const Device, info: render.dmabuf.ExportInfo, fd: i32) Error!View {
        var self: View = .{};
        errdefer self.deinit(owner);
        const attributes = [_]gl.EGLAttrib{
            gl.EGL_WIDTH,                          @intCast(info.extent.width),        gl.EGL_HEIGHT,                         @intCast(info.extent.height),
            gl.EGL_LINUX_DRM_FOURCC_EXT,           gl.GBM_FORMAT_XRGB8888,             gl.EGL_DMA_BUF_PLANE0_FD_EXT,          fd,
            gl.EGL_DMA_BUF_PLANE0_OFFSET_EXT,      info.offset,                        gl.EGL_DMA_BUF_PLANE0_PITCH_EXT,       info.stride,
            gl.EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, @as(u32, @truncate(info.modifier)), gl.EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, @as(u32, @truncate(info.modifier >> 32)),
            gl.EGL_NONE,
        };
        self.image = gl.eglCreateImage(owner.display, null, gl.EGL_LINUX_DMA_BUF_EXT, null, &attributes) orelse return error.AllocationRefused;
        gl.glGenTextures(1, &self.texture);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.texture);
        owner.attach.?(gl.GL_TEXTURE_2D, self.image);
        textureParameters();
        gl.glGenFramebuffers(1, &self.framebuffer);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.framebuffer);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.texture, 0);
        try result.check();
        if (self.texture == 0 or self.framebuffer == 0 or gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER) != gl.GL_FRAMEBUFFER_COMPLETE)
            return error.FramebufferFailure;
        return self;
    }

    /// Retire the exact view while its owning context is current.
    pub fn deinit(self: *View, owner: *const Device) void {
        if (self.framebuffer != 0) gl.glDeleteFramebuffers(1, &self.framebuffer);
        if (self.texture != 0) gl.glDeleteTextures(1, &self.texture);
        if (self.image != null)
            result.egl(gl.eglDestroyImage(owner.display, self.image)) catch |err| std.debug.panic("EGL image retirement: {t}", .{err});
    }
};

/// DMA-BUF and exact import view; backing is independently owned by this target.
pub const Image = struct {
    bo: ?*gl.struct_gbm_bo = null,
    fd: i32 = -1,
    info: render.dmabuf.ExportInfo,
    view: View = .{},

    /// Admit the exact extent/modifier and commit only the actual exported allocation.
    pub fn init(owner: *const Device, extent: render.Extent, modifier: u64, budget: u64) Error!Image {
        try extent.validate();
        if (extent.width > owner.max_texture_side or extent.height > owner.max_texture_side) return error.InvalidExtent;
        const minimum = @as(u64, extent.width) * extent.height * 4;
        if (minimum > budget) return error.MemoryBudget;
        if (!try owner.supportsModifier(modifier)) return error.AllocationRefused;
        var self: Image = .{ .info = .{
            .extent = extent,
            .modifier = modifier,
            .stride = 0,
            .offset = 0,
            .allocation_bytes = 0,
            .fd_bytes = 0,
        } };
        errdefer self.deinit(owner);
        self.bo = gl.gbm_bo_create_with_modifiers2(owner.gbm, extent.width, extent.height, gl.GBM_FORMAT_XRGB8888, &modifier, 1, gl.GBM_BO_USE_RENDERING | gl.GBM_BO_USE_SCANOUT) orelse return error.AllocationRefused;
        if (gl.gbm_bo_get_plane_count(self.bo) != 1 or gl.gbm_bo_get_modifier(self.bo) != modifier) return error.AllocationRefused;
        self.info.stride = gl.gbm_bo_get_stride_for_plane(self.bo, 0);
        self.info.offset = gl.gbm_bo_get_offset(self.bo, 0);
        self.fd = gl.gbm_bo_get_fd_for_plane(self.bo, 0);
        if (self.fd < 0) return error.AllocationRefused;
        try render.dmabuf.normalizeCloexec(self.fd);
        const bytes = linux.lseek(self.fd, 0, linux.SEEK.END);
        if (linux.errno(bytes) != .SUCCESS or bytes == 0) return error.AllocationRefused;
        if (bytes > budget) return error.MemoryBudget;
        self.info.fd_bytes = bytes;
        self.info.allocation_bytes = bytes;
        try validateLayout(self.info);
        self.view = try View.init(owner, self.info, self.fd);
        return self;
    }

    /// Retire the exact image view and backing descriptor.
    pub fn deinit(self: *Image, owner: *const Device) void {
        self.view.deinit(owner);
        device.close(self.fd);
        if (self.bo != null) gl.gbm_bo_destroy(self.bo);
    }
};

fn validateLayout(info: render.dmabuf.ExportInfo) Error!void {
    const row = @as(u64, info.extent.width) * 4;
    if (info.stride < row) return error.AllocationRefused;
    const span = @as(u64, info.stride) * info.extent.height;
    if (info.offset > info.fd_bytes or span > info.fd_bytes - info.offset) return error.AllocationRefused;
}

/// Set exact nearest/repeat-independent sampling state on the bound texture.
pub fn textureParameters() void {
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
}

test "packed export layout refuses short stride and backing" {
    var info: render.dmabuf.ExportInfo = .{
        .extent = .{ .width = 32, .height = 16 },
        .modifier = 0,
        .stride = 128,
        .offset = 16,
        .allocation_bytes = 2064,
        .fd_bytes = 2064,
    };
    try validateLayout(info);
    info.stride = 127;
    try std.testing.expectError(error.AllocationRefused, validateLayout(info));
    info.stride = 128;
    info.fd_bytes -= 1;
    try std.testing.expectError(error.AllocationRefused, validateLayout(info));
}
