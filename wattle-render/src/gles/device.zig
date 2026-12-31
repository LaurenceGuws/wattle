//! Thread-bound headless EGL device. The caller selects a real DRM render node.
const std = @import("std");
const linux = std.os.linux;
const render = @import("wattle_render");
const gl = @import("gles_abi");
const result = @import("result.zig");
const Error = result.Error;

/// Exact destination-read mechanism required for admission.
pub const DestinationRead = enum {
    texture_barrier,
    framebuffer_fetch,
};

/// Admit a borrowed render node, without inheriting a caller-owned context.
pub const Options = struct {
    render_fd: i32,
    destination_read: DestinationRead,
};

/// One owned DRM/GBM/EGL context, serialized by its originating thread.
pub const Device = struct {
    fd: i32 = -1,
    identity: render.dmabuf.DmaBufDevice = .{ .render = 0, .primary = null },
    thread: std.Thread.Id = 0,
    gbm: ?*gl.struct_gbm_device = null,
    display: gl.EGLDisplay = null,
    initialized: bool = false,
    context: gl.EGLContext = null,
    config: gl.EGLConfig = null,
    destination_read: DestinationRead,
    barrier: gl.PFNGLTEXTUREBARRIERNVPROC = null,
    query_modifiers: gl.PFNEGLQUERYDMABUFMODIFIERSEXTPROC = null,
    attach: gl.PFNGLEGLIMAGETARGETTEXTURE2DOESPROC = null,
    create_sync: gl.PFNEGLCREATESYNCKHRPROC = null,
    destroy_sync: gl.PFNEGLDESTROYSYNCKHRPROC = null,
    duplicate_fence: gl.PFNEGLDUPNATIVEFENCEFDANDROIDPROC = null,
    max_texture_side: u32 = 0,

    /// Duplicate the admitted render-node descriptor and create a surfaceless ES context.
    pub fn init(options: Options) Error!Device {
        var self: Device = .{ .thread = std.Thread.getCurrentId(), .destination_read = options.destination_read };
        errdefer self.deinit();
        self.fd = try duplicate(options.render_fd);
        self.identity.render = try deviceIdentity(self.fd);
        self.gbm = gl.gbm_create_device(self.fd) orelse return error.DeviceUnavailable;
        self.display = gl.eglGetPlatformDisplay(gl.EGL_PLATFORM_GBM_KHR, self.gbm, null) orelse return error.DeviceUnavailable;
        var major: gl.EGLint = 0;
        var minor: gl.EGLint = 0;
        try result.egl(gl.eglInitialize(self.display, &major, &minor));
        self.initialized = true;
        if (major < 1 or (major == 1 and minor < 5)) return error.ExtensionUnavailable;
        try self.admitDisplay();
        try self.admitIdentity();
        try result.egl(gl.eglBindAPI(gl.EGL_OPENGL_ES_API));
        const attributes = [_]gl.EGLint{
            gl.EGL_RENDERABLE_TYPE, gl.EGL_OPENGL_ES3_BIT,
            gl.EGL_SURFACE_TYPE,    0,
            gl.EGL_RED_SIZE,        8,
            gl.EGL_GREEN_SIZE,      8,
            gl.EGL_BLUE_SIZE,       8,
            gl.EGL_NONE,
        };
        var count: gl.EGLint = 0;
        try result.egl(gl.eglChooseConfig(self.display, &attributes, &self.config, 1, &count));
        if (count != 1 or self.config == null) return error.ContextFailure;
        self.context = try self.createContext();
        try self.activate();
        try self.admitContext();
        return self;
    }

    fn admitDisplay(self: *Device) Error!void {
        const extensions = std.mem.span(gl.eglQueryString(self.display, gl.EGL_EXTENSIONS) orelse return error.ExtensionUnavailable);
        for ([_][]const u8{
            "EGL_EXT_image_dma_buf_import",
            "EGL_EXT_image_dma_buf_import_modifiers",
            "EGL_ANDROID_native_fence_sync",
        }) |name| {
            if (!result.hasExtension(extensions, name)) return error.ExtensionUnavailable;
        }
        self.query_modifiers = try result.extension(gl.PFNEGLQUERYDMABUFMODIFIERSEXTPROC, "eglQueryDmaBufModifiersEXT");
        self.create_sync = try result.extension(gl.PFNEGLCREATESYNCKHRPROC, "eglCreateSyncKHR");
        self.destroy_sync = try result.extension(gl.PFNEGLDESTROYSYNCKHRPROC, "eglDestroySyncKHR");
        self.duplicate_fence = try result.extension(gl.PFNEGLDUPNATIVEFENCEFDANDROIDPROC, "eglDupNativeFenceFDANDROID");
    }

    fn admitIdentity(self: *Device) Error!void {
        const clients = std.mem.span(gl.eglQueryString(null, gl.EGL_EXTENSIONS) orelse return error.ExtensionUnavailable);
        if (!result.hasExtension(clients, "EGL_EXT_device_query") and !result.hasExtension(clients, "EGL_EXT_device_base")) return;
        const display_device = try result.extension(gl.PFNEGLQUERYDISPLAYATTRIBEXTPROC, "eglQueryDisplayAttribEXT");
        const device_string = try result.extension(gl.PFNEGLQUERYDEVICESTRINGEXTPROC, "eglQueryDeviceStringEXT");
        var attribute: gl.EGLAttrib = 0;
        try result.egl(display_device.?(self.display, gl.EGL_DEVICE_EXT, &attribute));
        if (attribute == 0) return error.DeviceUnavailable;
        // zig-audit: acknowledge ptr_from_int
        // reason: EGL returns this exact opaque EGLDeviceEXT through EGLAttrib.
        const selected: gl.EGLDeviceEXT = @ptrFromInt(@as(usize, @bitCast(attribute)));
        const extensions = std.mem.span(device_string.?(selected, gl.EGL_EXTENSIONS) orelse return error.ExtensionUnavailable);
        if (result.hasExtension(extensions, "EGL_EXT_device_drm_render_node")) {
            const path = device_string.?(selected, gl.EGL_DRM_RENDER_NODE_FILE_EXT) orelse return error.DeviceUnavailable;
            if (try nodeIdentity(path, true) != self.identity.render) return error.DeviceUnavailable;
        }
        if (result.hasExtension(extensions, "EGL_EXT_device_drm")) {
            const path = device_string.?(selected, gl.EGL_DRM_DEVICE_FILE_EXT) orelse return error.DeviceUnavailable;
            self.identity.primary = try nodeIdentity(path, false);
        }
    }

    fn admitContext(self: *Device) Error!void {
        var major: gl.GLint = 0;
        var minor: gl.GLint = 0;
        var side: gl.GLint = 0;
        gl.glGetIntegerv(gl.GL_MAJOR_VERSION, &major);
        gl.glGetIntegerv(gl.GL_MINOR_VERSION, &minor);
        gl.glGetIntegerv(gl.GL_MAX_TEXTURE_SIZE, &side);
        try result.check();
        if (major < 3 or (major == 3 and minor < 1) or side < 1024) return error.ExtensionUnavailable;
        self.max_texture_side = @intCast(side);
        const extensions = std.mem.span(gl.glGetString(gl.GL_EXTENSIONS) orelse return error.ExtensionUnavailable);
        if (!result.hasExtension(extensions, "GL_OES_EGL_image")) return error.ExtensionUnavailable;
        self.attach = try result.extension(gl.PFNGLEGLIMAGETARGETTEXTURE2DOESPROC, "glEGLImageTargetTexture2DOES");
        switch (self.destination_read) {
            .texture_barrier => {
                if (!result.hasExtension(extensions, "GL_NV_texture_barrier")) return error.ExtensionUnavailable;
                self.barrier = try result.extension(gl.PFNGLTEXTUREBARRIERNVPROC, "glTextureBarrierNV");
            },
            .framebuffer_fetch => {
                if (!result.hasExtension(extensions, "GL_EXT_shader_framebuffer_fetch")) return error.ExtensionUnavailable;
            },
        }
    }

    /// Check that the current thread owns this context.
    pub fn requireThread(self: *const Device) Error!void {
        if (std.Thread.getCurrentId() != self.thread) return error.WrongThread;
    }

    /// Make the exact context current on its owning thread.
    pub fn activate(self: *const Device) Error!void {
        try self.requireThread();
        if (gl.eglGetCurrentContext() == self.context) return;
        try result.egl(gl.eglMakeCurrent(self.display, null, null, self.context));
    }

    /// Create an unshared context on this exact device for independent import.
    pub fn createContext(self: *const Device) Error!gl.EGLContext {
        const attributes = [_]gl.EGLint{ gl.EGL_CONTEXT_CLIENT_VERSION, 3, gl.EGL_NONE };
        return gl.eglCreateContext(self.display, self.config, null, &attributes) orelse error.ContextFailure;
    }

    /// Admit the exact caller-selected ordinary renderable modifier.
    pub fn supportsModifier(self: *const Device, modifier: u64) Error!bool {
        var available: [256]gl.EGLuint64KHR = undefined;
        var external: [256]gl.EGLBoolean = undefined;
        var count: gl.EGLint = 0;
        try result.egl(self.query_modifiers.?(self.display, gl.GBM_FORMAT_XRGB8888, available.len, &available, &external, &count));
        if (count < 0 or count > available.len) return error.AllocationRefused;
        for (available[0..@intCast(count)], external[0..@intCast(count)]) |entry, only| {
            if (entry == modifier and only == gl.EGL_FALSE) return true;
        }
        return false;
    }

    /// Create a real native fence after the current command stream.
    pub fn completion(self: *const Device) Error!i32 {
        const sync = self.create_sync.?(self.display, gl.EGL_SYNC_NATIVE_FENCE_ANDROID, null) orelse return error.FenceFailure;
        defer result.egl(self.destroy_sync.?(self.display, sync)) catch |err| std.debug.panic("EGL fence retirement: {t}", .{err});
        gl.glFlush();
        try result.check();
        const fd = self.duplicate_fence.?(self.display, sync);
        if (fd < 0) return error.FenceFailure;
        errdefer close(fd);
        try render.dmabuf.normalizeCloexec(fd);
        return fd;
    }

    /// Retire the context, display, GBM device and exact owned descriptor.
    pub fn deinit(self: *Device) void {
        std.debug.assert(self.thread == std.Thread.getCurrentId());
        if (self.context != null) {
            if (gl.eglGetCurrentContext() == self.context)
                result.egl(gl.eglMakeCurrent(self.display, null, null, null)) catch |err| std.debug.panic("EGL context unbind: {t}", .{err});
            result.egl(gl.eglDestroyContext(self.display, self.context)) catch |err| std.debug.panic("EGL context retirement: {t}", .{err});
        }
        if (self.initialized) result.egl(gl.eglTerminate(self.display)) catch |err| std.debug.panic("EGL display retirement: {t}", .{err});
        if (self.gbm != null) gl.gbm_device_destroy(self.gbm);
        close(self.fd);
    }
};

/// Duplicate a borrowed descriptor with close-on-exec atomically.
pub fn duplicate(fd: i32) Error!i32 {
    if (fd < 0) return error.DescriptorFailure;
    const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.DescriptorFailure;
    return @intCast(rc);
}

/// Close an owned descriptor exactly once.
pub fn close(fd: i32) void {
    if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Linux consumes the owned descriptor; retry can close a reused number.
        _ = linux.close(fd);
    }
}

fn deviceIdentity(fd: i32) Error!u64 {
    var info: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &info);
    if (linux.errno(rc) != .SUCCESS or !info.mask.TYPE or !linux.S.ISCHR(info.mode)) return error.DeviceUnavailable;
    if (info.rdev_major != 226 or info.rdev_minor < 128) return error.DeviceUnavailable;
    return render.dmabuf.deviceNumber(info.rdev_major, info.rdev_minor);
}

fn nodeIdentity(path: [*:0]const u8, render_node: bool) Error!u64 {
    var info: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true }, &info);
    if (linux.errno(rc) != .SUCCESS or !info.mask.TYPE or !linux.S.ISCHR(info.mode)) return error.DeviceUnavailable;
    if (info.rdev_major != 226 or (info.rdev_minor >= 128) != render_node) return error.DeviceUnavailable;
    return render.dmabuf.deviceNumber(info.rdev_major, info.rdev_minor);
}

/// Observe the exact native completion with a bounded wait.
pub fn wait(fd: i32) Error!void {
    if (try render.dmabuf.syncFileReady(fd)) return;
    var descriptor: [1]linux.pollfd = .{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&descriptor, descriptor.len, 5000);
    if (linux.errno(rc) != .SUCCESS) return error.FenceFailure;
    if (rc == 0) return error.GpuTimeout;
    if (!try render.dmabuf.syncFileReady(fd)) return error.FenceFailure;
}

test "thread admission rejects a different live thread" {
    const t = std.testing;
    const owner: Device = .{ .thread = std.Thread.getCurrentId(), .destination_read = .texture_barrier };
    try owner.requireThread();
    const Worker = struct {
        fn check(value: *const Device, refused: *bool) void {
            value.requireThread() catch |err| {
                refused.* = err == error.WrongThread;
                return;
            };
        }
    };
    var refused = false;
    const thread = try std.Thread.spawn(.{}, Worker.check, .{ &owner, &refused });
    thread.join();
    try t.expect(refused);
}
