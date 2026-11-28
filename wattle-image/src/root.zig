//! Bounded static image decoding. Encoded storage remains borrowed; the
//! returned tight straight-RGBA8 allocation belongs to the caller.
const std = @import("std");
const png = @import("png.zig");
const native = @import("stb.zig");

/// All image admission and allocation bounds are explicit caller policy.
pub const Limits = struct {
    max_encoded_bytes: usize,
    max_side: u32,
    max_pixels: u64,
    max_output_bytes: usize,
    /// Peak simultaneous decoder allocations, including output, temporary
    /// allocations and allocation metadata. Excludes borrowed input and stack.
    max_allocated_bytes: usize,
    max_chunks: usize,
};

/// Only qualified encoded formats are admitted.
pub const Format = enum { png };

/// Malformed or unsupported input never transfers an image allocation.
pub const Error = error{
    InvalidImage,
    UnsupportedFormat,
    LimitExceeded,
    OutOfMemory,
    DecoderBusy,
    DecoderContract,
};

/// One uniquely owned, tightly packed top-down straight RGBA8 image.
/// Transfer this value, do not copy its ownership. The allocator must
/// outlive it; its pixels may be read or modified until deinit.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    allocator: std.mem.Allocator,
    storage: []align(native.alignment) u8,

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

/// Decode one static image. No file access, fallback, hidden allocation,
/// implicit color-management or presentation. PNG uses the default image
/// of APNG, not animation; metadata chunks are not applied to pixel values.
pub fn decode(allocator: std.mem.Allocator, format: Format, encoded: []const u8, limits: Limits) Error!Image {
    if (encoded.len > @min(max_encoded_bytes, limits.max_encoded_bytes)) return error.LimitExceeded;
    switch (format) {
        .png => {
            const geometry = try png.inspect(encoded, limits);
            return native.decodePng(allocator, encoded, limits, geometry);
        },
    }
}

test {
    // zig-audit: acknowledge discard
    // reason: Collect package-level decoder contract tests.
    _ = @import("tests.zig");
}
