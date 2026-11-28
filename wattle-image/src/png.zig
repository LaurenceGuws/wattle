//! Strict static PNG admission before the private STB decoder can allocate.
const std = @import("std");
const image = @import("root.zig");

const signature = "\x89PNG\r\n\x1a\n";

/// Fully checked dimensions and exact filtered scanline extent.
pub const Geometry = struct {
    width: u32,
    height: u32,
    output_bytes: usize,
    inflated_bytes: usize,
};

const Pass = struct { x: u32, y: u32, dx: u32, dy: u32 };
const adam7 = [_]Pass{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 },
    .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 },
    .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
};

const Header = struct {
    geometry: Geometry,
    depth: u8,
    color: u8,

    fn sampleMaximum(self: Header) u32 {
        return (@as(u32, 1) << @as(u5, @intCast(self.depth))) - 1;
    }
};

fn passCount(side: u32, start: u32, step: u32) u32 {
    return if (side <= start) 0 else (side - start + step - 1) / step;
}

fn readHeader(data: []const u8, limits: image.Limits) image.Error!Header {
    if (data.len != 13) return error.InvalidImage;
    const width = std.mem.readInt(u32, data[0..4], .big);
    const height = std.mem.readInt(u32, data[4..8], .big);
    const depth = data[8];
    const color = data[9];
    const channels: u32 = switch (color) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return error.InvalidImage,
    };
    const valid_depth = switch (color) {
        0 => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        else => depth == 8 or depth == 16,
    };
    if (!valid_depth or width == 0 or height == 0 or data[10] != 0 or data[11] != 0 or data[12] > 1) return error.InvalidImage;
    if (width > @min(image.max_side, limits.max_side) or height > @min(image.max_side, limits.max_side)) return error.LimitExceeded;
    const pixels = @as(u64, width) * height;
    if (pixels > @min(image.max_pixels, limits.max_pixels)) return error.LimitExceeded;
    const output_bytes = pixels * 4;
    if (output_bytes > limits.max_output_bytes or output_bytes > limits.max_allocated_bytes) return error.LimitExceeded;
    const passes = if (data[12] == 1) adam7[0..] else &[_]Pass{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
    var inflated: u64 = 0;
    for (passes) |pass| {
        const w = passCount(width, pass.x, pass.dx);
        const h = passCount(height, pass.y, pass.dy);
        if (w == 0 or h == 0) continue;
        const row_bytes = (@as(u64, w) * channels * depth + 7) / 8;
        inflated += (row_bytes + 1) * h;
    }
    // STB's internal buffer lengths are signed int. Hard side/pixel ceilings
    // bound these calculations on every supported 32- or 64-bit target.
    if (inflated > std.math.maxInt(c_int) or inflated > limits.max_allocated_bytes) return error.LimitExceeded;
    return .{ .geometry = .{
        .width = width,
        .height = height,
        .output_bytes = @intCast(output_bytes),
        .inflated_bytes = @intCast(inflated),
    }, .depth = depth, .color = color };
}

fn tag(comptime name: *const [4]u8) u32 {
    return std.mem.readInt(u32, name, .big);
}

/// Check full chunk framing, CRCs, required ordering and admitted geometry
/// without allocating. Unknown ancillary chunks have no pixel semantics here.
pub fn inspect(encoded: []const u8, limits: image.Limits) image.Error!Geometry {
    if (!std.mem.startsWith(u8, encoded, signature)) return error.InvalidImage;
    var remaining = encoded[signature.len..];
    var header: ?Header = null;
    var palette_count: usize = 0;
    var transparency = false;
    var idat = false;
    var after_idat = false;
    var compressed_bytes: usize = 0;
    var chunks: usize = 0;
    while (remaining.len != 0) {
        if (chunks == limits.max_chunks) return error.LimitExceeded;
        chunks += 1;
        if (remaining.len < 12) return error.InvalidImage;
        const len: usize = std.mem.readInt(u32, remaining[0..4], .big);
        if (len > remaining.len - 12 or len > std.math.maxInt(i32)) return error.InvalidImage;
        const kind = remaining[4..8];
        for (kind) |byte| {
            if (!std.ascii.isAlphabetic(byte)) return error.InvalidImage;
        }
        if (kind[2] & 0x20 != 0) return error.InvalidImage;
        const data = remaining[8..][0..len];
        const checksum = std.mem.readInt(u32, remaining[8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(remaining[4..][0 .. len + 4]) != checksum) return error.InvalidImage;
        remaining = remaining[len + 12 ..];
        const chunk = std.mem.readInt(u32, kind, .big);
        if (header == null) {
            if (chunk != tag("IHDR")) return error.InvalidImage;
            header = try readHeader(data, limits);
            continue;
        }
        const h = header.?;
        switch (chunk) {
            tag("IHDR") => return error.InvalidImage,
            tag("PLTE") => {
                if (palette_count != 0 or transparency or idat or len == 0 or len > 768 or len % 3 != 0 or h.color == 0 or h.color == 4) return error.InvalidImage;
                palette_count = len / 3;
                if (h.color == 3 and palette_count > h.sampleMaximum() + 1) return error.InvalidImage;
            },
            tag("tRNS") => {
                if (transparency or idat) return error.InvalidImage;
                switch (h.color) {
                    0, 2 => {
                        if (len != @as(usize, if (h.color == 0) 2 else 6)) return error.InvalidImage;
                        var i: usize = 0;
                        while (i < len) : (i += 2) {
                            if (std.mem.readInt(u16, data[i..][0..2], .big) > h.sampleMaximum()) return error.InvalidImage;
                        }
                    },
                    3 => if (len == 0 or len > palette_count) return error.InvalidImage,
                    else => return error.InvalidImage,
                }
                transparency = true;
            },
            tag("IDAT") => {
                if (after_idat or (h.color == 3 and palette_count == 0)) return error.InvalidImage;
                idat = true;
                // Sum is bounded by the original encoded slice.
                compressed_bytes += len;
            },
            tag("IEND") => {
                if (!idat or compressed_bytes < 6 or len != 0 or remaining.len != 0) return error.InvalidImage;
                return h.geometry;
            },
            else => {
                if (kind[0] & 0x20 == 0) return error.UnsupportedFormat;
            },
        }
        if (idat and chunk != tag("IDAT")) after_idat = true;
    }
    return error.InvalidImage;
}
