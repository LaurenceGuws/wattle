//! Explicit missing-font presentation, not a replacement of source text.
//! One unsupported extended grapheme becomes one ASCII question mark.
//! Both source and display edges remain checked and independently named.
const std = @import("std");
const unicode = @import("wattle_unicode");
const text = @import("wattle_text");
const visual = @import("wattle_text_visual");

/// One exact source/display grapheme-boundary correspondence.
pub const Edge = struct { source: u32, display: u32 };

/// Borrowed display-only substitution result. The caller retains the
/// original bytes and uses only these mapped boundaries for interaction.
/// Replacement may change bidi order; this is the layout of the displayed
/// value, not a claim about unavailable source glyphs.
pub const Projection = struct {
    bytes: []const u8,
    edges: []const Edge,
    replaced: u32,

    /// Map an original grapheme boundary to its display byte offset.
    pub fn displayOffset(self: Projection, source: u32) error{UnavailableBoundary}!u32 {
        for (self.edges) |edge| if (edge.source == source) return edge.display;
        return error.UnavailableBoundary;
    }

    /// Map a displayed grapheme boundary back to original source bytes.
    pub fn sourceOffset(self: Projection, display: u32) error{UnavailableBoundary}!u32 {
        for (self.edges) |edge| if (edge.display == display) return edge.source;
        return error.UnavailableBoundary;
    }
};

/// Exact checked projection refusal reasons.
pub const Error = error{ InvalidUtf8, DisplayLimit, AliasedStorage, UnsupportedFormatting, SubstitutionBoundary, MissingGlyph, InvalidText, TextTooLong };

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

/// Explicit replacement on missing whole-grapheme coverage. Output is
/// caller-owned scratch, unpublished on failure. Unsupported formatting
/// is not erased. Reject any substitution which changes the grapheme
/// boundary partition. No font discovery or mutation.
pub fn projectMissing(font: *text.FontSet, bytes: []const u8, output: []u8, edges: []Edge) Error!Projection {
    if (bytes.len > visual.max_bytes or edges.len == 0) return error.DisplayLimit;
    const map_bytes = std.mem.sliceAsBytes(edges);
    if (overlap(bytes, output) or overlap(bytes, map_bytes) or overlap(output, map_bytes)) return error.AliasedStorage;
    var it = unicode.Iterator.init(bytes) catch return error.InvalidUtf8;
    var count: usize = 1;
    var length: usize = 0;
    var replaced: u32 = 0;
    var total: usize = 0;
    edges[0] = .{ .source = 0, .display = 0 };
    var scalars: [visual.max_runs]u32 = undefined;
    while (it.next()) |range| {
        if (count >= edges.len or count == visual.max_boundaries) return error.DisplayLimit;
        const cluster = bytes[range.start..range.end];
        var cps = (std.unicode.Utf8View.init(cluster) catch return error.InvalidUtf8).iterator();
        var n: usize = 0;
        while (cps.nextCodepoint()) |cp| {
            if (total == visual.max_runs) return error.DisplayLimit;
            if (!visual.admitsControl(cp)) return error.UnsupportedFormatting;
            scalars[n] = cp;
            n += 1;
            total += 1;
        }
        const part = if (try font.faceFor(scalars[0..n]) != null) cluster else blk: {
            if (try font.faceFor(&.{'?'}) == null) return error.MissingGlyph;
            replaced += 1;
            break :blk "?";
        };
        if (part.len > output.len - length) return error.DisplayLimit;
        @memcpy(output[length..][0..part.len], part);
        length += part.len;
        edges[count] = .{ .source = @intCast(range.end), .display = @intCast(length) };
        count += 1;
    }
    // Substitution is only usable if every original grapheme still maps
    // to one complete displayed grapheme, including joining across edges.
    var check = unicode.Iterator.init(output[0..length]) catch return error.InvalidUtf8;
    for (edges[1..count]) |edge| {
        const range = check.next() orelse return error.SubstitutionBoundary;
        if (range.end != edge.display) return error.SubstitutionBoundary;
    }
    if (check.next() != null) return error.SubstitutionBoundary;
    return .{ .bytes = output[0..length], .edges = edges[0..count], .replaced = replaced };
}
