//! Exact UAX24 revision 39 Script and Script_Extensions table generator.
const std = @import("std");
const ucd = @import("ucd.zig");
const Io = std.Io;
const Tag = [4]u8;
const Aliases = std.StringHashMapUnmanaged(u8);
fn tagLess(_: void, left: Tag, right: Tag) bool {
    return std.mem.order(u8, &left, &right) == .lt;
}
fn lowercase(tag: Tag) Tag {
    var result = tag;
    for (&result) |*byte| byte.* = std.ascii.toLower(byte.*);
    return result;
}
fn findTag(tags: []const Tag, text: []const u8) !u8 {
    for (tags, 0..) |tag, i| if (std.mem.eql(u8, &tag, text)) return @intCast(i);
    return error.ScriptTag;
}
const ScriptIds = struct { tags: []const Tag, aliases: Aliases };
fn scriptIds(a: std.mem.Allocator, bytes: []const u8) !ScriptIds {
    var tags: std.ArrayList(Tag) = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        var storage: [16][]const u8 = undefined;
        const parts = try ucd.fields(text, &storage);
        if (parts.len < 2 or !std.mem.eql(u8, parts[0], "sc")) continue;
        if (parts[1].len != 4 or tags.items.len >= 256) return error.ScriptTag;
        for (parts[1]) |byte| if (!std.ascii.isAlphabetic(byte)) return error.ScriptTag;
        try tags.append(a, parts[1][0..4].*);
    }
    std.mem.sort(Tag, tags.items, {}, tagLess);
    var aliases: Aliases = .empty;
    lines.reset();
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        var storage: [16][]const u8 = undefined;
        const parts = try ucd.fields(text, &storage);
        if (parts.len < 2 or !std.mem.eql(u8, parts[0], "sc")) continue;
        const id = try findTag(tags.items, parts[1]);
        for (parts[1..]) |alias| {
            if (alias.len == 0) continue;
            const found = try aliases.getOrPut(a, alias);
            if (found.found_existing and found.value_ptr.* != id) return error.ScriptAlias;
            found.value_ptr.* = id;
        }
    }
    return .{ .tags = tags.items, .aliases = aliases };
}
fn primaryInventory(a: std.mem.Allocator, aliases: Aliases, bytes: []const u8) ![]u8 {
    const primary = try a.alloc(u8, ucd.codepoints);
    @memset(primary, aliases.get("Zzzz") orelse return error.ScriptAlias);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        var storage: [16][]const u8 = undefined;
        const parts = try ucd.fields(text, &storage);
        if (parts.len != 2) return error.ScriptRecord;
        const range = try ucd.bounds(parts[0]);
        @memset(primary[range.start..range.end], aliases.get(parts[1]) orelse return error.ScriptAlias);
    }
    return primary;
}
const Extensions = struct { indices: []u16, sets: [][]const u8 };
fn extensionInventory(a: std.mem.Allocator, ids: ScriptIds, primary: []const u8, bytes: []const u8) !Extensions {
    var sets: std.ArrayList([]const u8) = .empty;
    var set_ids: std.StringHashMapUnmanaged(u16) = .empty;
    for (0..ids.tags.len) |id| {
        const singleton = try a.dupe(u8, &.{@intCast(id)});
        try set_ids.put(a, singleton, @intCast(id));
        try sets.append(a, singleton);
    }
    const indices = try a.alloc(u16, primary.len);
    for (primary, indices) |tag, *index| index.* = tag;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        var storage: [16][]const u8 = undefined;
        const parts = try ucd.fields(text, &storage);
        if (parts.len != 2) return error.ScriptRecord;
        const range = try ucd.bounds(parts[0]);
        var values: [255]u8 = undefined;
        var count: usize = 0;
        var names = std.mem.tokenizeAny(u8, parts[1], " \t");
        while (names.next()) |name| {
            if (count == values.len) return error.ExtensionLimit;
            values[count] = ids.aliases.get(name) orelse return error.ScriptAlias;
            count += 1;
        }
        if (count == 0) return error.ScriptRecord;
        std.mem.sort(u8, values[0..count], {}, std.sort.asc(u8));
        const index = if (set_ids.get(values[0..count])) |existing| existing else blk: {
            const copy = try a.dupe(u8, values[0..count]);
            const id = std.math.cast(u16, sets.items.len) orelse return error.ExtensionLimit;
            try set_ids.put(a, copy, id);
            try sets.append(a, copy);
            break :blk id;
        };
        @memset(indices[range.start..range.end], index);
    }
    return .{ .indices = indices, .sets = sets.items };
}
const Records = struct { values: []u32, raw: []const u8, width: u8 };
fn recordKey(primary: u8, set: u16) u32 {
    return @as(u32, primary) << 16 | set;
}
fn records(a: std.mem.Allocator, primary: []const u8, indices: []const u16) !Records {
    var ids: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    var values: std.ArrayList(u32) = .empty;
    for (primary, indices) |tag, index| {
        const key = recordKey(tag, index);
        const found = try ids.getOrPut(a, key);
        if (!found.found_existing) {
            found.value_ptr.* = 0;
            try values.append(a, key);
        }
    }
    std.mem.sort(u32, values.items, {}, std.sort.asc(u32));
    for (values.items, 0..) |key, i| {
        const ptr = ids.getPtr(key) orelse return error.RecordMissing;
        ptr.* = std.math.cast(u16, i) orelse return error.RecordLimit;
    }
    const width: u8 = if (values.items.len <= 256) 1 else 2;
    const raw = try a.alloc(u8, primary.len * width);
    for (primary, indices, 0..) |tag, index, i| {
        const id = ids.get(recordKey(tag, index)) orelse return error.RecordMissing;
        if (width == 1) raw[i] = @intCast(id) else std.mem.writeInt(u16, raw[i * 2 ..][0..2], id, .little);
    }
    return .{ .values = values.items, .raw = raw, .width = width };
}
const Offset = struct { start: u16, len: u8 };

/// Encode the complete primary and extension inventories and their exact IDs.
pub fn generate(g: *ucd.Generation) !void {
    const aliases = try g.read("PropertyValueAliases.txt", "64e9a5f76f7a1e8b5a47d6a1f9a26522a251208f5276bdfa1559dac7cf2e827a");
    const ext = try g.read("ScriptExtensions.txt", "ec2107e58825a1586acee8e0911ce18260394ac8b87e535ca325f1ccbeb06bc6");
    const scripts = try g.read("Scripts.txt", "9f5e50d3abaee7d6ce09480f325c706f485ae3240912527e651954d2d6b035bf");
    const ids = try scriptIds(g.a, aliases);
    const primary = try primaryInventory(g.a, ids.aliases, scripts);
    const extensions = try extensionInventory(g.a, ids, primary, ext);
    const record_data = try records(g.a, primary, extensions.indices);
    const lookup = try ucd.pages(g.a, record_data.raw, record_data.width);
    try g.write("script-properties.bin", lookup.data);
    var flat: std.ArrayList(u8) = .empty;
    const offsets = try g.a.alloc(Offset, extensions.sets.len);
    for (extensions.sets, offsets) |set, *offset| {
        offset.* = .{ .start = std.math.cast(u16, flat.items.len) orelse return error.ExtensionLimit, .len = std.math.cast(u8, set.len) orelse return error.ExtensionLimit };
        try flat.appendSlice(g.a, set);
    }
    if (flat.items.len >= 65536) return error.ExtensionLimit;
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    for (primary, extensions.indices) |tag, index| {
        const set = extensions.sets[index];
        digest.update(&.{ tag, @intCast(set.len) });
        digest.update(set);
    }
    const inventory = std.fmt.bytesToHex(digest.finalResult(), .lower);
    var text: Io.Writer.Allocating = .init(g.a);
    const w = &text.writer;
    try w.writeAll("//! Generated Unicode 17.0.0 script property data.\n/// Version-bound script IDs with exact ISO 15924 aliases.\npub const Script = enum(u8) { ");
    for (ids.tags, 0..) |tag, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll(&lowercase(tag));
    }
    try w.writeAll(" };\n/// ISO 15924 canonical short tags, in Script ID order.\npub const tags = [_][4]u8{ ");
    for (ids.tags, 0..) |tag, i| {
        if (i != 0) try w.writeAll(", ");
        try w.print("\"{s}\".*", .{tag});
    }
    try w.print(" }};\n/// Exact data lookup bounds.\npub const page_shift = {d};\n/// Width of a generated page index in bytes.\npub const page_width = {d};\n/// Width of a generated property-record index in bytes.\npub const record_width = {d};\n/// Extent of the first lookup level.\npub const page_bytes = {d};\n/// Complete property-table byte extent.\npub const property_bytes = {d};\n/// SHA-256 of canonical per-codepoint primary and extension IDs.\npub const property_digest = \"{s}\";\n/// One primary script and the exact borrowed extension-set extent.\npub const Record = struct {{ primary: Script, start: u16, len: u8 }};\n/// Deduplicated script extension lists.\npub const extensions = [_]Script{{ ", .{ lookup.shift, lookup.index_width, record_data.width, lookup.count * lookup.index_width, lookup.data.len, inventory });
    for (flat.items, 0..) |id, i| {
        if (i != 0) try w.writeAll(", ");
        try w.print(".{s}", .{lowercase(ids.tags[id])});
    }
    try w.writeAll(" };\n/// Deduplicated primary/extension combinations.\npub const records = [_]Record{\n");
    for (record_data.values) |record| {
        const tag = ids.tags[record >> 16];
        const offset = offsets[@as(u16, @truncate(record))];
        try w.print("    .{{ .primary = .{s}, .start = {d}, .len = {d} }},\n", .{ lowercase(tag), offset.start, offset.len });
    }
    try w.writeAll("};\n");
    try g.write("script_tables.zig", text.written());
    try g.manifest("script-manifest.json", .{ .unicode = "17.0.0", .uax24_revision = @as(u8, 39), .input_sha256 = g.input_sha256, .scripts = ids.tags.len, .extension_sets = extensions.sets.len, .records = record_data.values.len, .lookup_bytes = lookup.data.len, .page_shift = lookup.shift, .page_width = lookup.index_width, .record_width = record_data.width, .inventory_sha256 = inventory, .output_sha256 = try g.sortedOutputHashes() });
}
