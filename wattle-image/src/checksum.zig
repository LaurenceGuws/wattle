//! Exact PNG CRC-32 (IEEE) and zlib Adler-32. Process independent byte
//! groups without serializing every byte on the previous checksum state.
//! No allocation, target-specific instruction requirement or relaxed check.
const std = @import("std");

const crc_tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(20000);
    var tables: [8][256]u32 = undefined;
    for (0..256) |index| {
        var value: u32 = @intCast(index);
        for (0..8) |_| value = (value >> 1) ^ ((value & 1) * 0xedb88320);
        tables[0][index] = value;
    }
    for (1..8) |slice| {
        for (0..256) |index| {
            const prior = tables[slice - 1][index];
            tables[slice][index] = tables[0][@as(u8, @truncate(prior))] ^ (prior >> 8);
        }
    }
    break :blk tables;
};

/// CRC-32 with the PNG polynomial and initial/final complements.
/// Eight slices evaluate eight successive byte recurrences together.
pub fn crc32(bytes: []const u8) u32 {
    var rest = bytes;
    var state: u32 = 0xffffffff;
    while (rest.len >= 8) {
        const first = std.mem.readInt(u32, rest[0..4], .little) ^ state;
        const second = std.mem.readInt(u32, rest[4..8], .little);
        state = 0;
        inline for (0..4) |index| {
            state ^= crc_tables[7 - index][@as(u8, @truncate(first >> (index * 8)))] ^
                crc_tables[3 - index][@as(u8, @truncate(second >> (index * 8)))];
        }
        rest = rest[8..];
    }
    for (rest) |byte| state = crc_tables[0][@as(u8, @truncate(state ^ byte))] ^ (state >> 8);
    return ~state;
}

const adler_base: u32 = 65521;
const adler_lanes = 16;
const adler_block = 4096;
const Lanes = @Vector(adler_lanes, u32);
const lane_weights: Lanes = blk: {
    var weights: [adler_lanes]u32 = undefined;
    for (&weights, 0..) |*weight, index| weight.* = @intCast(adler_lanes - index);
    break :blk weights;
};
comptime {
    // Worst case for a block starting with both residues at base-1.
    const n: u64 = adler_block;
    std.debug.assert((n + 1) * (adler_base - 1) + 255 * n * (n + 1) / 2 <= std.math.maxInt(u32));
}

/// Exact Adler-32. For n bytes, the second residue advances by n*a
/// plus the sum of each byte weighted by its remaining prefix count.
/// Accumulate lane sums and preceding lane sums, reducing modulo the
/// base once per bounded block. All intermediates fit u32.
pub fn adler32(bytes: []const u8) u32 {
    var rest = bytes;
    var a: u32 = 1;
    var b: u32 = 0;
    while (rest.len >= adler_lanes) {
        const size = @min(adler_block, rest.len - rest.len % adler_lanes);
        var sums: Lanes = @splat(0);
        var preceding: Lanes = @splat(0);
        var offset: usize = 0;
        while (offset < size) : (offset += adler_lanes) {
            const values: @Vector(adler_lanes, u8) = rest[offset..][0..adler_lanes].*;
            preceding += sums;
            sums += @as(Lanes, values);
        }
        b = (b + @as(u32, @intCast(size)) * a +
            adler_lanes * @reduce(.Add, preceding) + @reduce(.Add, sums * lane_weights)) % adler_base;
        a = (a + @reduce(.Add, sums)) % adler_base;
        rest = rest[size..];
    }
    for (rest) |byte| {
        a += byte;
        b += a;
    }
    return a % adler_base | (b % adler_base) << 16;
}

test "PNG and zlib checksums match standard references at group boundaries" {
    var random = std.Random.DefaultPrng.init(0x504e47435243);
    var bytes: [16392]u8 = undefined;
    random.random().bytes(&bytes);
    for (0..8) |offset| {
        for (0..257) |size| {
            const data = bytes[offset..][0..size];
            try std.testing.expectEqual(std.hash.Crc32.hash(data), crc32(data));
            try std.testing.expectEqual(std.hash.Adler32.hash(data), adler32(data));
        }
        for ([_]usize{ 4095, 4096, 4097, 5551, 5552, 5553, 8191, 8192, 8193, 16383, 16384 }) |size| {
            const data = bytes[offset..][0..size];
            try std.testing.expectEqual(std.hash.Crc32.hash(data), crc32(data));
            try std.testing.expectEqual(std.hash.Adler32.hash(data), adler32(data));
        }
    }
}

test "checksum worst case repeated byte blocks and empty input" {
    var bytes: [16385]u8 = undefined;
    for (0..256) |value| {
        @memset(&bytes, @intCast(value));
        try std.testing.expectEqual(std.hash.Crc32.hash(&bytes), crc32(&bytes));
        try std.testing.expectEqual(std.hash.Adler32.hash(&bytes), adler32(&bytes));
    }
    try std.testing.expectEqual(@as(u32, 0), crc32(""));
    try std.testing.expectEqual(@as(u32, 1), adler32(""));
    try std.testing.expectEqual(@as(u32, 0xcbf43926), crc32("123456789"));
    try std.testing.expectEqual(@as(u32, 0x091e01de), adler32("123456789"));
}
