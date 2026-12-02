//! Exact Unicode 17 Script and Script_Extensions classification.
//! These are Unicode properties, not a script-run itemization policy.
const std = @import("std");
const tables = @import("data/script_tables.zig");
const data = @embedFile("data/script-properties.bin");

/// Version-bound Unicode script identity.
pub const Script = tables.Script;
/// The complete finite script inventory.
pub const count = tables.tags.len;

/// Exact primary and extension-set properties for an admitted scalar.
/// Extensions always include at least one entry; implicit Common,
/// Inherited and Unknown are singleton defaults unless UCD overrides.
pub const Properties = struct {
    primary: Script,
    extensions: []const Script,
};

/// Canonical four-byte ISO 15924 short tag for an explicit shaping item.
pub fn tag(value: Script) [4]u8 {
    return tables.tags[@backingInt(value)];
}

/// Exact Unicode property classification, refusing invalid scalars.
pub fn properties(cp: u21) error{InvalidScalar}!Properties {
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return error.InvalidScalar;
    return admitted(cp);
}

fn admitted(cp: u21) Properties {
    const p = @as(usize, cp >> tables.page_shift) * tables.page_width;
    const page = if (tables.page_width == 1) @as(usize, data[p]) else @as(usize, std.mem.readInt(u16, data[p..][0..2], .little));
    const index = (page << tables.page_shift) + (cp & ((1 << tables.page_shift) - 1));
    const at = tables.page_bytes + index * tables.record_width;
    const id = if (tables.record_width == 1) @as(usize, data[at]) else @as(usize, std.mem.readInt(u16, data[at..][0..2], .little));
    const record = tables.records[id];
    return .{ .primary = record.primary, .extensions = tables.extensions[record.start..][0..record.len] };
}

test "complete Unicode script and extension inventory matches pinned source digest" {
    try std.testing.expectEqual(tables.property_bytes, data.len);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var encoded: [count + 2]u8 = undefined;
    for (0..0x110000) |scalar| {
        const cp: u21 = @intCast(scalar);
        const p = admitted(cp);
        encoded[0] = @backingInt(p.primary);
        encoded[1] = @intCast(p.extensions.len);
        for (p.extensions, 0..) |s, i| encoded[2 + i] = @backingInt(s);
        hash.update(encoded[0 .. p.extensions.len + 2]);
        if (cp < 0xd800 or cp > 0xdfff) {
            const actual = try properties(cp);
            try std.testing.expectEqual(p.primary, actual.primary);
            try std.testing.expectEqualSlices(Script, p.extensions, actual.extensions);
        }
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    try std.testing.expectEqualStrings(tables.property_digest, &std.fmt.bytesToHex(digest, .lower));
}

test "script identities are distinct from extension sets and blocks" {
    try std.testing.expectEqual(Script.latn, (try properties('a')).primary);
    try std.testing.expectEqual(Script.grek, (try properties(0x3bb)).primary);
    try std.testing.expectEqual(Script.arab, (try properties(0x628)).primary);
    try std.testing.expectEqual(Script.hebr, (try properties(0x5d0)).primary);
    try std.testing.expectEqual(Script.deva, (try properties(0x915)).primary);
    try std.testing.expectEqual(Script.zyyy, (try properties(' ')).primary);
    try std.testing.expectEqualSlices(Script, &.{.zyyy}, (try properties(' ')).extensions);
    try std.testing.expectEqual(Script.zinh, (try properties(0x301)).primary);
    try std.testing.expect(std.mem.indexOfScalar(Script, (try properties(0x301)).extensions, .latn) != null);
    const prolonged = try properties(0x30fc);
    try std.testing.expectEqual(Script.zyyy, prolonged.primary);
    try std.testing.expectEqualSlices(Script, &.{ .hira, .kana }, prolonged.extensions);
    try std.testing.expectEqual(Script.zzzz, (try properties(0xe000)).primary);
    try std.testing.expectEqualStrings("Arab", &tag(.arab));
    try std.testing.expectError(error.InvalidScalar, properties(0xd800));
    try std.testing.expectError(error.InvalidScalar, properties(0x110000));
}
