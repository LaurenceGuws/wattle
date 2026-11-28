//! Validate the static 8-bit Huffman JPEG container and scan declarations
//! before STB allocates any image planes. Entropy decoding remains STB's.
const std = @import("std");
const image = @import("root.zig");

const Component = struct {
    id: u8,
    horizontal: u8,
    vertical: u8,
    quantization: u8,
    // 255 means this coefficient band has not yet been transmitted.
    approximation: [64]u8 = @splat(255),
};

const Frame = struct {
    geometry: image.Geometry,
    progressive: bool,
    components: [4]Component = undefined,
    count: usize,
};

fn frameHeader(data: []const u8, code: u8, limits: image.Limits) image.Error!Frame {
    if (data.len < 6) return error.InvalidImage;
    if (data[0] != 8) return error.UnsupportedFormat;
    const height = std.mem.readInt(u16, data[1..3], .big);
    const width = std.mem.readInt(u16, data[3..5], .big);
    const count: usize = data[5];
    if (count != 1 and count != 3 and count != 4) return error.UnsupportedFormat;
    if (data.len != 6 + count * 3) return error.InvalidImage;
    var frame: Frame = .{ .geometry = try image.Geometry.init(width, height, limits), .progressive = code == 0xc2, .count = count };
    var max_h: u8 = 1;
    var max_v: u8 = 1;
    for (0..count) |i| {
        const offset = 6 + i * 3;
        const id = data[offset];
        for (frame.components[0..i]) |component| {
            if (component.id == id) return error.InvalidImage;
        }
        const h = data[offset + 1] >> 4;
        const v = data[offset + 1] & 15;
        const q = data[offset + 2];
        if (h == 0 or h > 4 or v == 0 or v > 4 or q > 3) return error.InvalidImage;
        max_h = @max(max_h, h);
        max_v = @max(max_v, v);
        frame.components[i] = .{ .id = id, .horizontal = h, .vertical = v, .quantization = q };
    }
    for (frame.components[0..count]) |component| {
        if (max_h % component.horizontal != 0 or max_v % component.vertical != 0) return error.UnsupportedFormat;
    }
    return frame;
}

fn quantizationTables(data: []const u8, tables: *[4]bool) image.Error!void {
    if (data.len == 0) return error.InvalidImage;
    var rest = data;
    while (rest.len != 0) {
        const precision = rest[0] >> 4;
        const index = rest[0] & 15;
        if (precision > 1 or index > 3) return error.InvalidImage;
        const bytes_per_value: usize = @as(usize, precision) + 1;
        const size = 1 + 64 * bytes_per_value;
        if (rest.len < size) return error.InvalidImage;
        for (0..64) |i| {
            const offset = 1 + i * bytes_per_value;
            if (bytes_per_value == 1) {
                if (rest[offset] == 0) return error.InvalidImage;
            } else if (std.mem.readInt(u16, rest[offset..][0..2], .big) == 0) return error.InvalidImage;
        }
        tables[index] = true;
        rest = rest[size..];
    }
}

fn huffmanTables(data: []const u8, tables: *[2][4]bool) image.Error!void {
    if (data.len == 0) return error.InvalidImage;
    var rest = data;
    while (rest.len != 0) {
        if (rest.len < 17) return error.InvalidImage;
        const class = rest[0] >> 4;
        const index = rest[0] & 15;
        if (class > 1 or index > 3) return error.InvalidImage;
        var count: usize = 0;
        var available: u32 = 1;
        for (rest[1..17]) |n| {
            available *= 2;
            // JPEG prohibits a complete tree: the all-ones code is reserved.
            if (n >= available) return error.InvalidImage;
            available -= n;
            count += n;
        }
        if (count == 0 or count > 256 or count > rest.len - 17) return error.InvalidImage;
        for (rest[17..][0..count]) |symbol| {
            if (class == 0 and symbol > 11 or class == 1 and symbol & 15 > 10) return error.InvalidImage;
        }
        tables[class][index] = true;
        rest = rest[17 + count ..];
    }
}

fn scanHeader(frame: *Frame, data: []const u8, quantization: [4]bool, huffman: [2][4]bool) image.Error!void {
    if (data.len < 4) return error.InvalidImage;
    const count: usize = data[0];
    if (count == 0 or count > frame.count or data.len != 4 + count * 2) return error.InvalidImage;
    const first = data[1 + count * 2];
    const last = data[2 + count * 2];
    const high = data[3 + count * 2] >> 4;
    const low = data[3 + count * 2] & 15;
    if (frame.progressive) {
        if (first > last or last > 63 or high > 13 or low > 13 or
            (first == 0 and last != 0) or (first != 0 and count != 1) or
            (high != 0 and high != low + 1)) return error.InvalidImage;
    } else if (first != 0 or last != 63 or high != 0 or low != 0) return error.InvalidImage;

    var selected: [4]bool = @splat(false);
    var blocks: u32 = 0;
    for (0..count) |i| {
        const id = data[1 + i * 2];
        const selector = data[2 + i * 2];
        const dc = selector >> 4;
        const ac = selector & 15;
        var index: usize = 0;
        while (index < frame.count and frame.components[index].id != id) : (index += 1) {}
        if (index == frame.count or selected[index] or dc > 3 or ac > 3) return error.InvalidImage;
        selected[index] = true;
        const component = &frame.components[index];
        blocks += @as(u32, component.horizontal) * component.vertical;
        if (!quantization[component.quantization]) return error.InvalidImage;
        if ((!frame.progressive or (first == 0 and high == 0)) and !huffman[0][dc]) return error.InvalidImage;
        if ((!frame.progressive or first != 0) and !huffman[1][ac]) return error.InvalidImage;
        if (first != 0 and component.approximation[0] == 255) return error.InvalidImage;
        for (component.approximation[first .. @as(usize, last) + 1]) |*prior| {
            if (prior.* != (if (high == 0) @as(u8, 255) else high)) return error.InvalidImage;
            prior.* = low;
        }
    }
    if (count > 1 and blocks > 10) return error.UnsupportedFormat;
}

fn countMarker(count: *usize, limit: usize) image.Error!void {
    if (count.* == limit) return error.LimitExceeded;
    count.* += 1;
}

/// Consume one marker outside entropy. Fill bytes are legal, stuffed zero
/// bytes and arbitrary junk outside entropy are not.
fn marker(rest: *[]const u8) image.Error!u8 {
    if (rest.*.len == 0 or rest.*[0] != 255) return error.InvalidImage;
    var i: usize = 1;
    while (i < rest.*.len and rest.*[i] == 255) : (i += 1) {}
    if (i == rest.*.len or rest.*[i] == 0) return error.InvalidImage;
    const value = rest.*[i];
    rest.* = rest.*[i + 1 ..];
    return value;
}

/// Traverse only the byte-level entropy envelope; STB verifies actual MCU
/// counts, restart boundaries and bit consumption. No second entropy decode.
fn scanData(rest: *[]const u8, restart: bool, count: *usize, limit: usize) image.Error!void {
    var data = rest.*;
    var next_restart: u8 = 0xd0;
    while (std.mem.indexOfScalar(u8, data, 255)) |offset| {
        var i = offset + 1;
        while (i < data.len and data[i] == 255) : (i += 1) {}
        if (i == data.len) return error.InvalidImage;
        const value = data[i];
        if (value == 0) {
            if (i != offset + 1) return error.InvalidImage;
        } else if (value >= 0xd0 and value <= 0xd7) {
            if (!restart or value != next_restart) return error.InvalidImage;
            try countMarker(count, limit);
            next_restart = if (next_restart == 0xd7) 0xd0 else next_restart + 1;
        } else {
            rest.* = data[offset..];
            return;
        }
        data = data[i + 1 ..];
    }
    return error.InvalidImage;
}

/// Require one complete, supported JPEG frame and terminal EOI. Metadata
/// segments are bounded and skipped; ICC and EXIF orientation are not applied.
pub fn inspect(encoded: []const u8, limits: image.Limits) image.Error!image.Geometry {
    if (!std.mem.startsWith(u8, encoded, &.{ 255, 0xd8 })) return error.InvalidImage;
    var rest = encoded[2..];
    var count: usize = 0;
    try countMarker(&count, limits.max_chunks);
    var frame: ?Frame = null;
    var quantization: [4]bool = @splat(false);
    var huffman: [2][4]bool = @splat(@splat(false));
    var restart = false;
    var saw_scan = false;
    while (rest.len != 0) {
        try countMarker(&count, limits.max_chunks);
        const code = try marker(&rest);
        if (code == 0xd9) {
            if (!saw_scan or rest.len != 0) return error.InvalidImage;
            const f = frame orelse return error.InvalidImage;
            for (f.components[0..f.count]) |component| {
                if (component.approximation[0] == 255) return error.InvalidImage;
            }
            return f.geometry;
        }
        if (code == 0xd8 or code == 1 or (code >= 0xd0 and code <= 0xd7)) return error.InvalidImage;
        if (rest.len < 2) return error.InvalidImage;
        const size: usize = std.mem.readInt(u16, rest[0..2], .big);
        if (size < 2 or size > rest.len) return error.InvalidImage;
        const data = rest[2..size];
        rest = rest[size..];
        switch (code) {
            0xc0, 0xc1, 0xc2 => {
                if (frame != null) return error.InvalidImage;
                frame = try frameHeader(data, code, limits);
            },
            0xc4 => try huffmanTables(data, &huffman),
            0xdb => {
                // STB applies one quantization table per component when
                // completing progressive scans. Redefinition after scans
                // is not part of this admitted subset.
                if (saw_scan) return error.UnsupportedFormat;
                try quantizationTables(data, &quantization);
            },
            0xdd => {
                if (data.len != 2) return error.InvalidImage;
                restart = std.mem.readInt(u16, data[0..2], .big) != 0;
            },
            0xda => {
                if (frame) |*f| try scanHeader(f, data, quantization, huffman) else return error.InvalidImage;
                saw_scan = true;
                try scanData(&rest, restart, &count, limits.max_chunks);
            },
            0xe0...0xef, 0xfe => {},
            else => return error.UnsupportedFormat,
        }
    }
    return error.InvalidImage;
}
