//! Independent Unicode corpus and complete property proof.
const std = @import("std");
const grapheme = @import("grapheme.zig");
const tables = @import("data/tables.zig");
const properties = @embedFile("data/properties.bin");
const corpus = @embedFile("data/tests.bin");

test "all Unicode 17 scalar properties reconstruct the independent UCD input" {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var block: [128]u8 = undefined;
    for (0..0x110000 / block.len) |p| {
        for (&block, 0..) |*value, low| {
            const cp = p * block.len + low;
            const page = properties[cp >> tables.page_shift];
            const at = tables.page_count + (@as(usize, page) << tables.page_shift) + (cp & ((1 << tables.page_shift) - 1));
            value.* = tables.symbols[properties[at]];
            if (cp < 0xd800 or cp > 0xdfff)
                try std.testing.expectEqual(properties[at], @backingInt(try grapheme.property(@intCast(cp))));
        }
        hash.update(&block);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(tables.property_digest, &hex);
}

test "Unicode 17 official corpus exact scalar and UTF8 boundaries" {
    const cases = std.mem.readInt(u16, corpus[0..2], .little);
    try std.testing.expectEqual(@as(u16, 766), cases);
    var offset: usize = 2;
    var total: usize = 0;
    for (0..cases) |_| {
        const n = corpus[offset];
        offset += 1;
        var state: grapheme.State = .{};
        var classified: grapheme.State = .{};
        var bytes: [1024]u8 = undefined;
        var expected: [256]usize = undefined;
        var output: [256]usize = undefined;
        var len: usize = 0;
        var count: usize = 0;
        for (0..n) |_| {
            const v = std.mem.readInt(u32, corpus[offset..][0..4], .little);
            offset += 4;
            const cp: u21 = @truncate(v);
            const boundary = v >> 31 != 0;
            try std.testing.expectEqual(boundary, try state.push(cp));
            try std.testing.expectEqual(boundary, classified.pushProperty(try grapheme.property(cp)));
            if (boundary) {
                expected[count] = len;
                count += 1;
            }
            len += try std.unicode.utf8Encode(cp, bytes[len..]);
            total += 1;
        }
        expected[count] = len;
        count += 1;
        const text = bytes[0..len];
        try std.testing.expectEqualSlices(usize, expected[0..count], try grapheme.boundaries(text, &output));
        var it = try grapheme.Iterator.init(text);
        for (0..count - 1) |i| try std.testing.expectEqual(grapheme.Range{ .start = expected[i], .end = expected[i + 1] }, it.next().?);
        try std.testing.expectEqual(@as(?grapheme.Range, null), it.next());
    }
    try std.testing.expectEqual(corpus.len, offset);
    std.debug.print("OFFICIAL cases={d} scalars={d}\n", .{ cases, total });
}

test "invalid scalars UTF8 and insufficient output refuse atomically" {
    var state: grapheme.State = .{};
    try std.testing.expect(try state.push('e'));
    const before = state;
    try std.testing.expectError(error.InvalidScalar, state.push(0xd800));
    try std.testing.expectError(error.InvalidScalar, state.push(0x110000));
    try std.testing.expectEqual(before, state);
    try std.testing.expect(!try state.push(0x301));
    var out: [5]usize = @splat(12345);
    const prior = out;
    for ([_][]const u8{ "\xff", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe2\x82" }) |bad| {
        try std.testing.expectError(error.InvalidUtf8, grapheme.boundaries(bad, &out));
        try std.testing.expectError(error.InvalidUtf8, grapheme.Iterator.init(bad));
    }
    try std.testing.expectError(error.InsufficientBoundaries, grapheme.boundaries("abcde", &out));
    try std.testing.expectEqual(prior, out);
    try std.testing.expectEqualSlices(usize, &.{0}, try grapheme.boundaries("", &out));
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 3, 4 }, try grapheme.boundaries("a\r\nb", &out));
}

test "long combining, flags, emoji and Indic sequences retain exact byte intervals" {
    var bytes: [8193]u8 = undefined;
    bytes[0] = 'e';
    for (0..4096) |i| @memcpy(bytes[1 + 2 * i ..][0..2], "\xcc\x81");
    var out: [16]usize = undefined;
    try std.testing.expectEqualSlices(usize, &.{ 0, bytes.len }, try grapheme.boundaries(&bytes, &out));
    for ([_][]const u8{ "👩🏽‍💻", "🇿🇦", "क्ष", "한", "e\xcc\x81", "✈️" }) |v|
        try std.testing.expectEqualSlices(usize, &.{ 0, v.len }, try grapheme.boundaries(v, &out));
    try std.testing.expectEqualSlices(usize, &.{ 0, 8, 16, 20 }, try grapheme.boundaries("🇿🇦🇺🇸🇬", &out));
}

test "every ASCII pair and control-boundary path agrees with streaming" {
    for (0..128) |a| for (0..128) |b| {
        const bytes = [_]u8{ @intCast(a), @intCast(b) };
        var state: grapheme.State = .{};
        try std.testing.expect(try state.push(@intCast(a)));
        const split = try state.push(@intCast(b));
        const expected: []const usize = if (split) &.{ 0, 1, 2 } else &.{ 0, 2 };
        var storage: [3]usize = @splat(99);
        try std.testing.expectEqualSlices(usize, expected, try grapheme.boundaries(&bytes, &storage));
        if (split) {
            storage = @splat(99);
            try std.testing.expectError(error.InsufficientBoundaries, grapheme.boundaries(&bytes, storage[0..2]));
            try std.testing.expectEqual(@as([3]usize, @splat(99)), storage);
        }
    };
}

test "RI parity starts anew after CR and does not inherit terminal stream state" {
    var storage: [8]usize = undefined;
    const bytes = "\r🇿🇦🇺";
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 9, 13 }, try grapheme.boundaries(bytes, &storage));
}

test "overlapping byte input and output storage are refused" {
    var storage: [8]usize = @splat(0x41414141);
    const prior = storage;
    const bytes = std.mem.sliceAsBytes(&storage);
    try std.testing.expectError(error.AliasedStorage, grapheme.boundaries(bytes[0..4], &storage));
    try std.testing.expectEqual(prior, storage);
}

test "sufficient and exact-fit general capacity agree" {
    const bytes = "a👩🏽‍💻e\xcc\x81\r\n🇿🇦";
    var large: [64]usize = undefined;
    var small: [6]usize = undefined;
    const expected = try grapheme.boundaries(bytes, &large);
    try std.testing.expectEqual(@as(usize, 6), expected.len);
    try std.testing.expectEqualSlices(usize, expected, try grapheme.boundaries(bytes, &small));
}
