//! Deterministic pinned Unicode input admission and two-level page encoding.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Complete scalar-indexed Unicode property inventory extent (including surrogates).
pub const codepoints = 0x110000;
/// Lowercase SHA-256 hex identity.
pub const Hash = [64]u8;
/// Name-keyed SHA-256 evidence for pinned input and generated output files.
pub const Hashes = std.json.ArrayHashMap(Hash);

/// Compute the exact byte identity of a finite input or generated table.
pub fn digest(bytes: []const u8) Hash {
    var result: [32]u8 = undefined;
    Sha256.hash(bytes, &result, .{});
    return std.fmt.bytesToHex(result, .lower);
}

/// One generation invocation. Both data roots are explicit and output is fresh.
pub const Generation = struct {
    a: Allocator,
    io: Io,
    source: Io.Dir,
    output: Io.Dir,
    input_sha256: Hashes = .{},
    output_sha256: Hashes = .{},

    /// Admit exact version-pinned bytes before looking at their content.
    pub fn read(self: *Generation, name: []const u8, expected: []const u8) ![]const u8 {
        const data = try self.source.readFileAlloc(self.io, name, self.a, .limited(32 * 1024 * 1024));
        const hash = digest(data);
        if (!std.mem.eql(u8, &hash, expected)) {
            std.log.err("Unicode input identity differs: {s}", .{name});
            return error.InputIdentity;
        }
        try self.input_sha256.map.put(self.a, name, hash);
        return data;
    }

    /// Write the exact table and retain its identity in the generation manifest.
    pub fn write(self: *Generation, name: []const u8, bytes: []const u8) !void {
        try self.output.writeFile(self.io, .{ .sub_path = name, .data = bytes });
        try self.output_sha256.map.put(self.a, name, digest(bytes));
    }

    /// Return output identities in lexical filename order for stable manifests.
    pub fn sortedOutputHashes(self: *Generation) !Hashes {
        const keys = try self.a.dupe([]const u8, self.output_sha256.map.keys());
        std.mem.sort([]const u8, keys, {}, struct {
            fn less(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.order(u8, left, right) == .lt;
            }
        }.less);
        var result: Hashes = .{};
        for (keys) |key| try result.map.put(self.a, key, self.output_sha256.map.get(key) orelse return error.MissingOutputIdentity);
        return result;
    }

    /// Emit the complete typed generation manifest.
    // zig-audit: acknowledge anytype
    // reason: Each Unicode property owner declares its own manifest fields.
    pub fn manifest(self: *Generation, name: []const u8, value: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(self.a, value, .{ .whitespace = .indent_2 });
        const file = try self.output.createFile(self.io, name, .{ .exclusive = true });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, bytes);
        try file.writeStreamingAll(self.io, "\n");
    }
};

/// Strip UCD comment syntax and surrounding ASCII whitespace.
pub fn content(line: []const u8) []const u8 {
    return std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len], " \t\r");
}

/// Split one UCD semicolon record, retaining empty fields.
pub fn fields(line: []const u8, storage: *[16][]const u8) ![]const []const u8 {
    var iterator = std.mem.splitScalar(u8, line, ';');
    var count: usize = 0;
    while (iterator.next()) |part| {
        if (count == storage.len) return error.FieldLimit;
        storage[count] = std.mem.trim(u8, part, " \t\r");
        count += 1;
    }
    return storage[0..count];
}

/// Parse an inclusive UCD codepoint range into a half-open array slice boundary.
pub fn bounds(text: []const u8) !struct { start: usize, end: usize } {
    const separator = std.mem.indexOf(u8, text, "..");
    const start = try std.fmt.parseInt(u32, if (separator) |i| text[0..i] else text, 16);
    const last = if (separator) |i| try std.fmt.parseInt(u32, text[i + 2 ..], 16) else start;
    if (start > last or last >= codepoints) return error.CodepointRange;
    return .{ .start = start, .end = last + 1 };
}

/// Write an explicitly little-endian integer to a generated corpus.
pub fn writeInt(writer: *Io.Writer, comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try writer.writeAll(&bytes);
}

/// One candidate page representation's exact extent and index width.
pub const Choice = struct { bytes: usize, shift: u8, index_width: u8 };
/// Smallest first-occurrence-deduplicated page representation.
pub const Pages = struct { data: []const u8, shift: u8, index_width: u8, count: usize, choices: [5]Choice };

/// Evaluate page shifts 5..9 in order; equal sizes retain the first candidate.
pub fn pages(a: Allocator, raw: []const u8, record_width: usize) !Pages {
    if (record_width == 0 or raw.len != codepoints * record_width) return error.InventoryExtent;
    var best: ?Pages = null;
    var choices: [5]Choice = undefined;
    for (5..10) |shift| {
        const page_size = (@as(usize, 1) << @intCast(shift)) * record_width;
        const count = raw.len / page_size;
        var unique: std.StringHashMapUnmanaged(u16) = .empty;
        var ordered: std.ArrayList([]const u8) = .empty;
        const indices = try a.alloc(u16, count);
        for (indices, 0..) |*index, page| {
            const bytes = raw[page * page_size ..][0..page_size];
            const entry = try unique.getOrPut(a, bytes);
            if (!entry.found_existing) {
                entry.value_ptr.* = std.math.cast(u16, ordered.items.len) orelse return error.PageLimit;
                try ordered.append(a, bytes);
            }
            index.* = entry.value_ptr.*;
        }
        const width: u8 = if (ordered.items.len <= 256) 1 else 2;
        const size = count * width + ordered.items.len * page_size;
        choices[shift - 5] = .{ .bytes = size, .shift = @intCast(shift), .index_width = width };
        if (best == null or size < best.?.data.len) {
            const bytes = try a.alloc(u8, size);
            for (indices, 0..) |index, i| {
                if (width == 1) bytes[i] = @intCast(index) else std.mem.writeInt(u16, bytes[i * 2 ..][0..2], index, .little);
            }
            for (ordered.items, 0..) |page, i| @memcpy(bytes[count * width + i * page_size ..][0..page_size], page);
            best = .{ .data = bytes, .shift = @intCast(shift), .index_width = width, .count = count, .choices = undefined };
        }
    }
    var result = best orelse return error.InventoryExtent;
    result.choices = choices;
    return result;
}

test "UCD range parser rejects reversed and out-of-range codepoints" {
    const range = try bounds("0041..005A");
    try std.testing.expectEqual(@as(usize, 0x41), range.start);
    try std.testing.expectEqual(@as(usize, 0x5b), range.end);
    try std.testing.expectError(error.CodepointRange, bounds("005A..0041"));
    try std.testing.expectError(error.CodepointRange, bounds("110000"));
}
