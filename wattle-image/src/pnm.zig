//! Admission for one binary PGM/PPM image. The selected STB decoder
//! owns sample loading, normalization and RGBA conversion.
const std = @import("std");
const image = @import("root.zig");

fn whitespace(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n', 11, 12 => true,
        else => false,
    };
}

fn separator(rest: *[]const u8) image.Error!void {
    if (rest.*.len == 0 or (!whitespace(rest.*[0]) and rest.*[0] != '#')) return error.InvalidImage;
    while (rest.*.len != 0) {
        if (whitespace(rest.*[0])) {
            rest.* = rest.*[1..];
        } else if (rest.*[0] == '#') {
            const end = std.mem.indexOfAny(u8, rest.*, "\r\n") orelse return error.InvalidImage;
            rest.* = rest.*[end..];
        } else break;
    }
}

fn decimal(rest: *[]const u8) image.Error!u32 {
    if (rest.*.len == 0 or !std.ascii.isDigit(rest.*[0])) return error.InvalidImage;
    var value: u32 = 0;
    while (rest.*.len != 0 and std.ascii.isDigit(rest.*[0])) {
        const digit = rest.*[0] - '0';
        value = std.math.mul(u32, value, 10) catch return error.InvalidImage;
        value = std.math.add(u32, value, digit) catch return error.InvalidImage;
        rest.* = rest.*[1..];
    }
    return value;
}

/// Admit positive dimensions, Maxval 1..65535 and an exact single raster.
/// Only one final whitespace byte is consumed; raster bytes may themselves
/// be whitespace or '#'. Comments are header separators, not raster syntax.
pub fn inspect(bytes: []const u8, limits: image.Limits) image.Error!image.Geometry {
    if (bytes.len < 2 or bytes[0] != 'P') return error.InvalidImage;
    const channels: u32 = switch (bytes[1]) {
        '5' => 1,
        '6' => 3,
        else => return error.UnsupportedFormat,
    };
    var rest = bytes[2..];
    // The magic must be separated from the first token.
    if (rest.len == 0 or !whitespace(rest[0])) return error.InvalidImage;
    try separator(&rest);
    const width = try decimal(&rest);
    try separator(&rest);
    const height = try decimal(&rest);
    const geometry = try image.Geometry.init(width, height, limits);
    try separator(&rest);
    const maximum = try decimal(&rest);
    if (maximum == 0 or maximum > 65535 or rest.len == 0 or !whitespace(rest[0])) return error.InvalidImage;
    rest = rest[1..];
    const sample_bytes: u64 = if (maximum > 255) 2 else 1;
    const raster_bytes = @as(u64, width) * height * channels * sample_bytes;
    if (rest.len != raster_bytes) return error.InvalidImage;
    return geometry;
}
