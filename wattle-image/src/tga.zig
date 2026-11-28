//! Static TGA framing. STB reconstructs samples; admission proves the
//! complete pixel/packet span before the codec can allocate.
const std = @import("std");
const image = @import("root.zig");

fn u16le(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn attributes(depth: u8, alpha: u8, gray: bool) bool {
    return if (gray)
        (depth == 8 and alpha == 0) or (depth == 16 and alpha == 8)
    else switch (depth) {
        8, 15, 24 => alpha == 0,
        16 => alpha <= 1,
        32 => alpha == 0 or alpha == 8,
        else => false,
    };
}

/// Validate the supported static raster subset, including an optional
/// TGA 2.0 footer without extension/developer areas.
pub fn inspect(bytes: []const u8, limits: image.Limits) image.Error!image.Geometry {
    if (bytes.len < 18) return error.InvalidImage;
    const map_type = bytes[1];
    const kind = bytes[2];
    const rle = kind == 9 or kind == 10 or kind == 11;
    const base = if (rle) kind - 8 else kind;
    if (base < 1 or base > 3) return error.UnsupportedFormat;
    if (map_type != @as(u8, if (base == 1) 1 else 0)) return error.InvalidImage;
    const geometry = try image.Geometry.init(u16le(bytes, 12), u16le(bytes, 14), limits);
    const depth = bytes[16];
    const descriptor = bytes[17];
    const alpha = descriptor & 15;
    if (descriptor & 0xc0 != 0) return error.UnsupportedFormat;
    const first: u32 = u16le(bytes, 3);
    const entries: u32 = u16le(bytes, 5);
    const palette_depth = bytes[7];
    var palette_bytes: usize = 0;
    if (base == 1) {
        if (depth != 8 and depth != 16) return error.UnsupportedFormat;
        if (entries == 0 or first + entries > (@as(u32, 1) << @as(u5, @intCast(depth)))) return error.InvalidImage;
        if (!attributes(palette_depth, alpha, false)) return error.UnsupportedFormat;
        palette_bytes = @as(usize, entries) * ((@as(usize, palette_depth) + 7) / 8);
    } else {
        if (first != 0 or entries != 0 or palette_depth != 0) return error.InvalidImage;
        if (base == 2 and depth == 8) return error.UnsupportedFormat;
        if (!attributes(depth, alpha, base == 3)) return error.UnsupportedFormat;
    }
    const start = 18 + @as(usize, bytes[0]) + palette_bytes;
    if (start > bytes.len) return error.InvalidImage;
    var rest = bytes[start..];
    const sample_bytes = (@as(usize, depth) + 7) / 8;
    var remaining = geometry.output_bytes / 4;
    if (rle) {
        var packets: usize = 0;
        while (remaining != 0) {
            if (packets == limits.max_chunks) return error.LimitExceeded;
            packets += 1;
            if (rest.len == 0) return error.InvalidImage;
            const command = rest[0];
            const count = @as(usize, command & 127) + 1;
            if (count > remaining) return error.InvalidImage;
            const payload = if (command & 128 != 0) sample_bytes else count * sample_bytes;
            if (payload > rest.len - 1) return error.InvalidImage;
            rest = rest[1 + payload ..];
            remaining -= count;
        }
    } else {
        const payload = remaining * sample_bytes;
        if (payload > rest.len) return error.InvalidImage;
        rest = rest[payload..];
    }
    if (rest.len == 0) return geometry;
    if (rest.len != 26 or !std.mem.eql(u8, rest[8..], "TRUEVISION-XFILE.\x00")) return error.InvalidImage;
    if (std.mem.readInt(u32, rest[0..4], .little) != 0 or std.mem.readInt(u32, rest[4..8], .little) != 0) return error.UnsupportedFormat;
    return geometry;
}
