//! Retained pixel upload into one GLES context.
const std = @import("std");
const render = @import("wattle_render");
const gl = @import("gles_abi");
const result = @import("result.zig");
const target = @import("target.zig");
const Error = result.Error;

/// Exact retained image and logical byte commitment.
pub const Resource = struct {
    generation: u64,
    name: gl.GLuint,
    extent: render.Extent,
    format: render.PixelFormat,
    retired: bool = false,

    /// Tight admitted texture payload, excluding driver overhead.
    pub fn payload(self: Resource) usize {
        return @as(usize, self.extent.width) * self.extent.height * self.format.bytesPerPixel();
    }
};

/// Create one texture after its complete admission by the owner.
pub fn create(source: render.PixelView) Error!gl.GLuint {
    var name: gl.GLuint = 0;
    gl.glGenTextures(1, &name);
    if (name == 0) return error.GlesFailure;
    errdefer gl.glDeleteTextures(1, &name);
    gl.glActiveTexture(gl.GL_TEXTURE0);
    gl.glBindTexture(gl.GL_TEXTURE_2D, name);
    target.textureParameters();
    const internal: gl.GLenum = if (source.format == .alpha8) gl.GL_R8 else gl.GL_RGBA8;
    gl.glTexStorage2D(gl.GL_TEXTURE_2D, 1, internal, @intCast(source.extent.width), @intCast(source.extent.height));
    if (source.format == .xrgb8888 or source.format == .argb8888_premultiplied) {
        // A native-endian packed word can be uploaded directly. The texture
        // swizzle recovers logical RGBA without another allocation or copy.
        if (@import("builtin").cpu.arch.endian() == .little) {
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_SWIZZLE_R, gl.GL_BLUE);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_SWIZZLE_B, gl.GL_RED);
        } else {
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_SWIZZLE_R, gl.GL_GREEN);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_SWIZZLE_G, gl.GL_BLUE);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_SWIZZLE_B, gl.GL_ALPHA);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_SWIZZLE_A, gl.GL_RED);
        }
    }
    try result.check();
    try upload(name, .{ .x = 0, .y = 0 }, source);
    return name;
}

/// Copy a fully admitted contained source region. Unaligned byte strides
/// are uploaded in bounded rows, preserving the caller's padding.
pub fn upload(name: gl.GLuint, origin: render.Offset, source: render.PixelView) Error!void {
    gl.glActiveTexture(gl.GL_TEXTURE0);
    gl.glBindTexture(gl.GL_TEXTURE_2D, name);
    gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);
    const bpp = source.format.bytesPerPixel();
    const format: gl.GLenum = if (source.format == .alpha8) gl.GL_RED else gl.GL_RGBA;
    const row_pixels = source.stride_bytes / bpp;
    if (source.stride_bytes % bpp == 0 and row_pixels <= std.math.maxInt(gl.GLint)) {
        gl.glPixelStorei(gl.GL_UNPACK_ROW_LENGTH, @intCast(row_pixels));
        gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, @intCast(origin.x), @intCast(origin.y), @intCast(source.extent.width), @intCast(source.extent.height), format, gl.GL_UNSIGNED_BYTE, source.pixels.ptr);
    } else {
        gl.glPixelStorei(gl.GL_UNPACK_ROW_LENGTH, 0);
        for (0..source.extent.height) |row| {
            const bytes = source.pixels[row * source.stride_bytes ..][0 .. @as(usize, source.extent.width) * bpp];
            gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, @intCast(origin.x), @intCast(origin.y + row), @intCast(source.extent.width), 1, format, gl.GL_UNSIGNED_BYTE, bytes.ptr);
        }
    }
    gl.glPixelStorei(gl.GL_UNPACK_ROW_LENGTH, 0);
    try result.check();
}

/// Exact shader format code shared with the Vulkan fragment implementation.
pub fn sampleCode(format: render.PixelFormat) u32 {
    return switch (format) {
        .xrgb8888 => 0,
        .rgba8 => 1,
        .alpha8 => 2,
        .argb8888_premultiplied => 3,
    };
}
