//! Uncompressed BMP admission. STB owns pixel reconstruction, not file
//! framing or unchecked dimensions. No allocation occurs here.
const std = @import("std");
const image = @import("root.zig");

fn u16le(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn u32le(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn validateMasks(bytes: []const u8, start: usize, count: usize, depth: u16) image.Error!void {
    var used: u32 = 0;
    const maximum = if (depth == 32) std.math.maxInt(u32) else (@as(u32, 1) << @as(u5, @intCast(depth))) - 1;
    for (0..count) |index| {
        const mask = u32le(bytes, start + index * 4);
        if (mask == 0) {
            if (index == 3) continue;
            return error.InvalidImage;
        }
        if (mask > maximum or mask & used != 0) return error.InvalidImage;
        const bits = @popCount(mask);
        if (bits > 8) return error.UnsupportedFormat;
        const normalized = mask >> @as(u5, @intCast(@ctz(mask)));
        if (normalized != (@as(u32, 1) << @as(u5, @intCast(bits))) - 1) return error.InvalidImage;
        used |= mask;
    }
}

/// Validate the exact complete file, pixel extent and supported DIB subset.
pub fn inspect(bytes: []const u8, limits: image.Limits) image.Error!image.Geometry {
    if (bytes.len < 26 or !std.mem.startsWith(u8, bytes, "BM")) return error.InvalidImage;
    if (u32le(bytes, 2) != bytes.len) return error.InvalidImage;
    const offset: usize = u32le(bytes, 10);
    const header: usize = u32le(bytes, 14);
    if (header != 12 and header != 40 and header != 56 and header != 108 and header != 124) return error.UnsupportedFormat;
    if (header > bytes.len - 14) return error.InvalidImage;
    var start = 14 + header;
    // zig-audit: acknowledge vague_name
    // reason: BITMAPCOREHEADER is the specified 12-byte DIB header layout.
    const bitmap_core_header = header == 12;
    const width = if (bitmap_core_header) @as(u32, u16le(bytes, 18)) else u32le(bytes, 18);
    const signed_height: i32 = if (bitmap_core_header) @intCast(u16le(bytes, 20)) else @bitCast(u32le(bytes, 22));
    if (width == 0 or width > std.math.maxInt(i32) or signed_height == 0 or signed_height == std.math.minInt(i32)) return error.InvalidImage;
    const height = @abs(signed_height);
    const geometry = try image.Geometry.init(width, height, limits);
    const planes = u16le(bytes, if (bitmap_core_header) 22 else 26);
    const depth = u16le(bytes, if (bitmap_core_header) 24 else 28);
    if (planes != 1) return error.InvalidImage;
    if (depth != 1 and depth != 4 and depth != 8 and depth != 16 and depth != 24 and depth != 32) return error.UnsupportedFormat;
    if (bitmap_core_header and (depth == 16 or depth == 32)) return error.UnsupportedFormat;
    const compression = if (bitmap_core_header) 0 else u32le(bytes, 30);
    if (compression != 0 and compression != 3) return error.UnsupportedFormat;
    if (compression == 3) {
        if (depth != 16 and depth != 32) return error.InvalidImage;
        if (header == 40) {
            if (bytes.len - start < 12) return error.InvalidImage;
            try validateMasks(bytes, start, 3, depth);
            start += 12;
        } else {
            try validateMasks(bytes, 54, 4, depth);
        }
    }
    // Embedded profiles are not a trailing-data escape hatch.
    if (header == 124 and (u32le(bytes, 126) != 0 or u32le(bytes, 130) != 0)) return error.UnsupportedFormat;
    if (offset < start or offset > bytes.len) return error.InvalidImage;
    const gap = offset - start;
    if (depth <= 8) {
        const entry_size: usize = if (bitmap_core_header) 3 else 4;
        if (gap == 0 or gap % entry_size != 0) return error.InvalidImage;
        const entries = gap / entry_size;
        if (entries > (@as(usize, 1) << @as(u4, @intCast(depth)))) return error.InvalidImage;
        if (!bitmap_core_header) {
            const colors = u32le(bytes, 46);
            if (colors != 0 and colors != entries) return error.InvalidImage;
        }
    } else if (gap > 1024) return error.UnsupportedFormat;
    const row_bytes = ((@as(u64, width) * depth + 31) / 32) * 4;
    const pixel_bytes = row_bytes * height;
    if (pixel_bytes != bytes.len - offset) return error.InvalidImage;
    if (!bitmap_core_header) {
        const declared = u32le(bytes, 34);
        if (declared != 0 and declared != pixel_bytes) return error.InvalidImage;
    }
    return geometry;
}
