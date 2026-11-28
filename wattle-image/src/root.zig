//! Bounded static image decoding. Encoded storage remains borrowed; the
//! returned tight straight-RGBA8 allocation belongs to the caller.
const std = @import("std");
const png = @import("png.zig");
const native = @import("stb.zig");
const jpeg = @import("jpeg.zig");
const bmp = @import("bmp.zig");
const tga = @import("tga.zig");
const pnm = @import("pnm.zig");
const gif = @import("gif.zig");

/// All image admission and allocation bounds are explicit caller policy.
pub const Limits = struct {
    max_encoded_bytes: usize,
    max_side: u32,
    max_pixels: u64,
    max_output_bytes: usize,
    /// Peak simultaneous decoder allocations, including output, temporary
    /// allocations and allocation metadata. Excludes borrowed input and stack.
    max_allocated_bytes: usize,
    /// Maximum PNG chunks, JPEG markers (including restarts), TGA RLE
    /// packets, or GIF blocks and variable sub-blocks.
    max_chunks: usize,
};

/// Only qualified encoded formats are admitted.
pub const Format = enum(u8) { png = 0, jpeg = 1, bmp = 2, tga = 3, pnm = 4, gif = 5 };

/// Malformed or unsupported input never transfers an image allocation.
pub const Error = error{
    InvalidImage,
    UnsupportedFormat,
    LimitExceeded,
    OutOfMemory,
    DecoderBusy,
    DecoderContract,
};

/// Pixel storage is explicit; no renderer-specific type dependency.
pub const PixelFormat = enum { rgba8, xrgb8888 };

/// An explicit opaque matte in encoded RGB space.
pub const Matte = struct { red: u8, green: u8, blue: u8 };

/// One uniquely owned, tightly packed top-down image.
/// Transfer this value, do not copy its ownership. The allocator must
/// outlive it; its pixels may be read or modified until deinit.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    format: PixelFormat = .rgba8,
    allocator: std.mem.Allocator,
    storage: []align(native.alignment) u8,

    /// Composite straight RGBA over the supplied opaque matte and convert
    /// in place to native-endian 0x00RRGGBB. Repeat conversion is refused.
    pub fn compositeXrgb(self: *Image, matte: Matte) Error!void {
        if (self.format != .rgba8) return error.InvalidImage;
        const count = @as(usize, self.width) * self.height;
        std.debug.assert(self.pixels.len == count * 4);
        for (0..count) |index| {
            const bytes = self.pixels[index * 4 ..][0..4];
            const rgba = bytes.*;
            const alpha: u32 = rgba[3];
            // Most photo pixels are opaque. Do not evaluate an identity
            // composition; the alpha-dependent rule remains exact for icons.
            const red = if (alpha == 255) @as(u32, rgba[0]) else composite(rgba[0], matte.red, alpha);
            const green = if (alpha == 255) @as(u32, rgba[1]) else composite(rgba[1], matte.green, alpha);
            const blue = if (alpha == 255) @as(u32, rgba[2]) else composite(rgba[2], matte.blue, alpha);
            std.mem.writeInt(u32, bytes, red << 16 | green << 8 | blue, @import("builtin").cpu.arch.endian());
        }
        self.format = .xrgb8888;
    }

    fn composite(source: u8, matte: u8, alpha: u32) u32 {
        return (@as(u32, source) * alpha + @as(u32, matte) * (255 - alpha) + 127) / 255;
    }

    /// Release the original Zig allocation, without calling back into STB.
    pub fn deinit(self: *Image) void {
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

/// Hard implementation ceilings, in addition to caller limits.
pub const max_encoded_bytes: usize = 64 * 1024 * 1024;
/// Maximum implemented side.
pub const max_side: u32 = 16384;
/// Maximum implemented pixel count.
pub const max_pixels: u64 = 67_108_864;

/// Checked dimensions shared by admitted codecs. The PNG inflater also
/// requires an exact filtered byte count; JPEG uses zero for that field.
pub const Geometry = struct {
    width: u32,
    height: u32,
    output_bytes: usize,
    inflated_bytes: usize = 0,

    /// Admit the shared decoded extent before any codec allocation.
    pub fn init(width: u32, height: u32, limits: Limits) Error!Geometry {
        if (width == 0 or height == 0) return error.InvalidImage;
        if (width > @min(max_side, limits.max_side) or height > @min(max_side, limits.max_side)) return error.LimitExceeded;
        const count = @as(u64, width) * height;
        if (count > @min(max_pixels, limits.max_pixels)) return error.LimitExceeded;
        const bytes = count * 4;
        if (bytes > limits.max_output_bytes or bytes > limits.max_allocated_bytes) return error.LimitExceeded;
        return .{ .width = width, .height = height, .output_bytes = @intCast(bytes) };
    }
};

/// Decode one static image. No file access, fallback, hidden allocation,
/// implicit color-management or presentation. PNG uses the default image
/// of APNG, not animation; metadata chunks are not applied to pixel values.
pub fn decode(allocator: std.mem.Allocator, format: Format, encoded: []const u8, limits: Limits) Error!Image {
    if (encoded.len > @min(max_encoded_bytes, limits.max_encoded_bytes)) return error.LimitExceeded;
    const geometry = switch (format) {
        .png => try png.inspect(encoded, limits),
        .jpeg => try jpeg.inspect(encoded, limits),
        .bmp => try bmp.inspect(encoded, limits),
        .tga => try tga.inspect(encoded, limits),
        .pnm => try pnm.inspect(encoded, limits),
        .gif => try gif.inspect(encoded, limits),
    };
    return native.decode(allocator, format, encoded, limits, geometry);
}

test {
    // zig-audit: acknowledge discard
    // reason: Collect package-level decoder contract tests.
    _ = @import("tests.zig");
}
