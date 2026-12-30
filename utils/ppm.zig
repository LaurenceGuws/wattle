//! Exact RGB capture comparison against native-endian XRGB8888 receipts.
const std = @import("std");

/// Verified finite PPM capture extent and native-word SHA-256.
pub const Capture = struct { width: u32, height: u32, xrgb_sha256: [64]u8 };

/// Decode Snowman's P6 capture envelope and hash its exact RGB pixels in XRGB form.
pub fn capture(bytes: []const u8) !Capture {
    if (!std.mem.startsWith(u8, bytes, "P6\n")) return error.PpmHeader;
    const dimensions_end = std.mem.indexOfScalarPos(u8, bytes, 3, '\n') orelse return error.PpmHeader;
    var dimensions = std.mem.tokenizeScalar(u8, bytes[3..dimensions_end], ' ');
    const width = try std.fmt.parseInt(u32, dimensions.next() orelse return error.PpmHeader, 10);
    const height = try std.fmt.parseInt(u32, dimensions.next() orelse return error.PpmHeader, 10);
    if (width == 0 or height == 0 or width > 8192 or height > 8192 or dimensions.next() != null or !std.mem.startsWith(u8, bytes[dimensions_end..], "\n255\n")) return error.PpmHeader;
    const data = bytes[dimensions_end + 5 ..];
    if (data.len != @as(usize, width) * height * 3) return error.PpmExtent;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var words: [4096]u32 = undefined;
    var offset: usize = 0;
    while (offset < data.len) {
        const count: usize = @min(words.len, (data.len - offset) / 3);
        for (words[0..count], 0..) |*word, i| {
            const rgb = data[offset + i * 3 ..][0..3];
            word.* = @as(u32, rgb[0]) << 16 | @as(u32, rgb[1]) << 8 | rgb[2];
        }
        hash.update(std.mem.sliceAsBytes(words[0..count]));
        offset += count * 3;
    }
    return .{ .width = width, .height = height, .xrgb_sha256 = std.fmt.bytesToHex(hash.finalResult(), .lower) };
}

test "PPM pixels may contain header-like bytes" {
    const capture_bytes = "P6\n2 1\n255\n" ++ [_]u8{ 10, 32, 255, 3, 17, 29 };
    const observed = try capture(capture_bytes);
    const expected = [_]u32{ 0x000a20ff, 0x0003111d };
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(&expected), &hash, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(hash, .lower), &observed.xrgb_sha256);
    try std.testing.expectError(error.PpmExtent, capture(capture_bytes[0 .. capture_bytes.len - 1]));
}

test "PPM hashes across a complete conversion chunk" {
    const header = "P6\n5000 1\n255\n";
    const bytes = try std.testing.allocator.alloc(u8, header.len + 5000 * 3);
    defer std.testing.allocator.free(bytes);
    @memcpy(bytes[0..header.len], header);
    @memset(bytes[header.len..], 0);
    const result = try capture(bytes);
    const expected = try std.testing.allocator.alloc(u8, 5000 * 4);
    defer std.testing.allocator.free(expected);
    @memset(expected, 0);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(expected, &hash, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(hash, .lower), &result.xrgb_sha256);
}
