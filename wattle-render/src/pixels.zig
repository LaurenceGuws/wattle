//! Borrowed pixel formats, checked storage and allocation-free resizing.
const std = @import("std");
const render = @import("root.zig");
const sampling = @import("sampling.zig");
const Error = render.Error;
const Extent = render.Extent;
const Rect = render.Rect;
const FractionalRect = render.FractionalRect;

/// Opaque RGB ink; the initial XRGB8888 target writes a zero unused byte.
pub const Rgb = struct {
    red: u8,
    green: u8,
    blue: u8,

    /// Encode the native-endian opaque RGB word with a zero unused byte.
    pub fn word(self: Rgb) u32 {
        return (@as(u32, self.red) << 16) | (@as(u32, self.green) << 8) | self.blue;
    }
};

/// Checked complete strided byte span for a positive extent.
pub fn storageSpan(extent: Extent, stride_bytes: usize, bytes_per_pixel: usize) Error!usize {
    try extent.validate();
    const row_bytes = std.math.mul(usize, extent.width, bytes_per_pixel) catch return error.ArithmeticOverflow;
    if (stride_bytes < row_bytes) return error.InvalidStride;
    return std.math.mul(usize, stride_bytes, extent.height) catch error.ArithmeticOverflow;
}

/// Read-only sampled pixel representation.
pub const PixelFormat = enum {
    alpha8,
    rgba8,
    /// Native-endian 0xXXRRGGBB; X is ignored, every sample is opaque.
    xrgb8888,
    /// Native-endian 0xAARRGGBB with already-premultiplied colour.
    /// Channels exceeding alpha are clamped during sampling.
    argb8888_premultiplied,

    /// Byte size of one source pixel.
    pub fn bytesPerPixel(self: PixelFormat) usize {
        return switch (self) {
            .alpha8 => 1,
            .rgba8, .xrgb8888, .argb8888_premultiplied => 4,
        };
    }
};

/// Borrowed coverage, straight RGBA bytes or native-endian packed words.
/// The caller retains storage ownership and must not mutate or retire the
/// view during a synchronous draw.
/// Source and target must not alias, including through different mappings of
/// the same storage. Draw admission rejects overlapping virtual address spans.
pub const PixelView = struct {
    pixels: []const u8,
    extent: Extent,
    stride_bytes: usize,
    max_bytes: usize,
    format: PixelFormat,

    /// Positive pixel dimensions, byte stride and admitted storage budget.
    pub const Options = struct {
        extent: Extent,
        stride_bytes: usize,
        max_bytes: usize,
        format: PixelFormat,
    };

    /// Admit a read-only source view without allocating or copying.
    pub fn init(pixels: []const u8, options: Options) Error!PixelView {
        const self: PixelView = .{
            .pixels = pixels,
            .extent = options.extent,
            .stride_bytes = options.stride_bytes,
            .max_bytes = options.max_bytes,
            .format = options.format,
        };
        try self.validate();
        return self;
    }

    /// Reject malformed source storage before any sampling.
    pub fn validate(self: PixelView) Error!void {
        const size_bytes = try storageSpan(self.extent, self.stride_bytes, self.format.bytesPerPixel());
        if (size_bytes > self.max_bytes) return error.SourceTooLarge;
        if (size_bytes > self.pixels.len) return error.InvalidStorage;
    }
};

/// Resize a complete straight-RGBA8 source into caller-owned straight
/// RGBA8 pixels, using the existing alpha-aware Q16 bilinear weights.
/// Quantize alpha and unpremultiplied RGB once; alpha-zero output has
/// zero RGB. No allocation, compositing, retained state or colour transform.
/// Source and destination must be disjoint (including padding/aliases).
/// Rejected operations leave the destination untouched.
pub fn resizeRgba(source: PixelView, output: []u8, extent: Extent, stride_bytes: usize, max_bytes: usize) Error!void {
    try source.validate();
    if (source.format != .rgba8) return error.FormatMismatch;
    const span = try storageSpan(extent, stride_bytes, 4);
    if (span > max_bytes) return error.TargetTooLarge;
    if (span > output.len) return error.InvalidStorage;
    if (spansOverlap(source.pixels, output)) return error.AliasedStorage;
    sampling.resizeRgba(source, output, extent, stride_bytes);
}

/// Nearest texel or alpha-aware bilinear filtering, clamped to the source region.
/// Both use a source coordinate rounded to 16 fractional bits.
pub const Filter = enum { nearest, linear };

/// A source region mapped to an unclipped fractional local destination.
pub const Sample = struct {
    source: ?Rect = null,
    destination: FractionalRect,
    filter: Filter,
    opacity: u8 = 255,
    /// Target-relative physical clip independent of the canvas viewport.
    rounded_clip: ?render.RoundedClip = null,
};

/// One nearest, unscaled alpha crop. Destination size is the crop size.
pub const Mask = struct {
    source: Rect,
    x: i32,
    y: i32,
    tint: Rgb,
    opacity: u8 = 255,
};

/// Test whether two virtual address spans overlap; callers exclude distinct
/// mappings of the same storage separately.
pub fn spansOverlap(first: []const u8, second: []const u8) bool {
    if (first.len == 0 or second.len == 0) return false;
    const a = @intFromPtr(first.ptr);
    const b = @intFromPtr(second.ptr);
    // Subtract in address order, avoiding addition past the address range.
    return if (a <= b) b - a < first.len else a - b < second.len;
}

test "RGBA resize exact independent rational alpha oracle and padded output" {
    const prng_seed = 0x524742415245;
    var prng = std.Random.DefaultPrng.init(prng_seed);
    const Q: u64 = 65536;
    const D: u64 = Q * Q;
    const Oracle = struct {
        fn axis(src: u32, dst: u32, pixel: usize) [3]u64 {
            const edge = ((2 * @as(u64, pixel) + 1) * src * Q + dst) / (2 * @as(u64, dst));
            const centre = @min(@as(u64, src - 1) * Q, edge -| (Q / 2));
            const first = centre / Q;
            return .{ first, @min(first + 1, src - 1), centre % Q };
        }
    };
    var source_bytes: [19 * 85]u8 = undefined;
    var expected: [139 * 4 * 31 + 31 * 3 + 8]u8 = undefined;
    var actual = expected;
    for ([_]Extent{ .{ .width = 1, .height = 1 }, .{ .width = 3, .height = 19 }, .{ .width = 20, .height = 19 }, .{ .width = 17, .height = 7 } }) |src| {
        prng.random().bytes(&source_bytes);
        // Deliberate transparent color and full-alpha cases.
        for (0..src.height) |y| for (0..src.width) |x| {
            if ((x + y) % 3 == 0) source_bytes[y * 85 + x * 4 + 3] = 0 else if ((x + y) % 3 == 1) source_bytes[y * 85 + x * 4 + 3] = 255;
        };
        const source = try PixelView.init(&source_bytes, .{ .extent = src, .stride_bytes = 85, .max_bytes = source_bytes.len, .format = .rgba8 });
        for ([_]Extent{ .{ .width = 1, .height = 1 }, .{ .width = 22, .height = 22 }, .{ .width = 139, .height = 31 }, .{ .width = 3, .height = 2 }, src }) |dst| {
            const stride = @as(usize, dst.width) * 4 + 3;
            @memset(&actual, 0xa5);
            @memset(&expected, 0xa5);
            try resizeRgba(source, &actual, dst, stride, actual.len);
            for (0..dst.height) |y| {
                const ay = Oracle.axis(src.height, dst.height, y);
                for (0..dst.width) |x| {
                    const ax = Oracle.axis(src.width, dst.width, x);
                    var sum: [4]u64 = @splat(0);
                    for (0..2) |j| for (0..2) |i| {
                        const w = (if (i == 0) Q - ax[2] else ax[2]) * (if (j == 0) Q - ay[2] else ay[2]);
                        const rgba = source_bytes[ay[j] * 85 + ax[i] * 4 ..][0..4];
                        const a = @as(u64, rgba[3]) * w;
                        sum[3] += a;
                        for (0..3) |c| sum[c] += @as(u64, rgba[c]) * a;
                    };
                    const alpha: u8 = @intCast((sum[3] + D / 2) / D);
                    const pixel = expected[y * stride + x * 4 ..][0..4];
                    pixel.* = if (alpha == 0) @splat(0) else .{ @intCast((sum[0] + sum[3] / 2) / sum[3]), @intCast((sum[1] + sum[3] / 2) / sum[3]), @intCast((sum[2] + sum[3] / 2) / sum[3]), alpha };
                }
            }
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
    // A transparent saturated neighbor must never tint the opaque sample.
    const pair = [_]u8{ 255, 0, 255, 0, 0, 255, 0, 255 };
    const source = try PixelView.init(&pair, .{ .extent = .{ .width = 2, .height = 1 }, .stride_bytes = 8, .max_bytes = 8, .format = .rgba8 });
    var pixel: [4]u8 = undefined;
    try resizeRgba(source, &pixel, .{ .width = 1, .height = 1 }, 4, 4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 128 }, &pixel);
}

test "RGBA resize refuses bad storage format alias and budget before writing" {
    var bytes: [64]u8 = @splat(0x42);
    var output: [64]u8 = @splat(0xa5);
    const original = output;
    const extent: Extent = .{ .width = 4, .height = 4 };
    const source = try PixelView.init(&bytes, .{ .extent = extent, .stride_bytes = 16, .max_bytes = 64, .format = .rgba8 });
    try std.testing.expectError(error.InvalidStride, resizeRgba(source, &output, extent, 15, 64));
    try std.testing.expectError(error.TargetTooLarge, resizeRgba(source, &output, extent, 16, 63));
    try std.testing.expectError(error.InvalidStorage, resizeRgba(source, output[0..63], extent, 16, 64));
    try std.testing.expectError(error.InvalidExtent, resizeRgba(source, &output, .{ .width = 0, .height = 1 }, 16, 64));
    var wrong = source;
    wrong.format = .xrgb8888;
    try std.testing.expectError(error.FormatMismatch, resizeRgba(wrong, &output, extent, 16, 64));
    wrong = source;
    wrong.max_bytes = 63;
    try std.testing.expectError(error.SourceTooLarge, resizeRgba(wrong, &output, extent, 16, 64));
    try std.testing.expectError(error.AliasedStorage, resizeRgba(source, &bytes, extent, 16, 64));
    try std.testing.expectEqualSlices(u8, &original, &output);
    try std.testing.expectEqualSlices(u8, &(@as([64]u8, @splat(0x42))), &bytes);
}
