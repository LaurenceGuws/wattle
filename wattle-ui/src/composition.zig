//! Display-only UTF-8 composition. No committed mutation or platform
//! authority. Source byte ranges stay distinct from presentation edges.
const std = @import("std");
const editor = @import("wattle_ui_editor");
const unicode = @import("wattle_unicode");

/// Composition admission errors. Refusal leaves output unchanged.
pub const Error = editor.Error || error{ InvalidPreeditCursor, DisplayLimit };

/// Caller-owned preedit snapshot. A null cursor hides its caret.
/// Range endpoints are preedit-relative UTF-8 scalar byte offsets.
pub const Preedit = struct {
    bytes: []const u8,
    cursor: ?editor.Range = null,
};

/// A display projection borrows only the caller's output. Exact preedit
/// bytes and the outward-rounded grapheme highlight are both retained.
pub const Projection = struct {
    bytes: []const u8,
    composition: editor.Range,
    highlight: editor.Range,
    cursor: ?editor.Range,
    /// True when a scalar composition edge required grapheme rounding.
    rounded: bool,
};

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

fn enclosing(bytes: []const u8, range: editor.Range) Error!editor.Range {
    var it = unicode.Iterator.init(bytes) catch return error.InvalidUtf8;
    var result = range;
    while (it.next()) |cluster| {
        if (range.start > cluster.start and range.start < cluster.end) result.start = cluster.start;
        if (range.end > cluster.start and range.end < cluster.end) result.end = cluster.end;
    }
    return result;
}

/// Compose preedit over the exact selected range (or cursor). All input
/// is validated and capacity/alias checked before copying. Ordinary
/// selection is never changed. Preedit can join neighboring committed
/// graphemes; highlight expands outward and a collapsed cursor inside
/// a joined grapheme snaps to its logical end. Original bytes remain
/// exact. This is explicitly presentation policy, not an IME edit.
pub fn project(committed: []const u8, value: editor.Editor, preedit: Preedit, output: []u8) Error!Projection {
    const selection = (try value.selected(committed)) orelse editor.Range{ .start = value.cursor, .end = value.cursor };
    if (!std.unicode.utf8ValidateSlice(preedit.bytes)) return error.InvalidUtf8;
    if (preedit.cursor) |cursor| {
        if (cursor.start > cursor.end or cursor.end > preedit.bytes.len) return error.InvalidPreeditCursor;
        // zig-audit: acknowledge discard
        // reason: Validate preedit scalar offsets without adopting editor state.
        _ = editor.Editor.init(preedit.bytes, cursor.end, cursor.start) catch return error.InvalidPreeditCursor;
    }
    if (overlap(committed, output) or overlap(preedit.bytes, output)) return error.AliasedStorage;
    const retained = committed.len - (selection.end - selection.start);
    if (retained > output.len or preedit.bytes.len > output.len - retained) return error.DisplayLimit;
    const end = selection.start + preedit.bytes.len;
    const display = output[0 .. retained + preedit.bytes.len];
    @memcpy(display[0..selection.start], committed[0..selection.start]);
    @memcpy(display[selection.start..end], preedit.bytes);
    @memcpy(display[end..], committed[selection.end..]);
    const composition: editor.Range = .{ .start = selection.start, .end = end };
    const highlight = try enclosing(display, composition);
    var cursor: ?editor.Range = null;
    if (preedit.cursor) |source| {
        const exact: editor.Range = .{ .start = selection.start + source.start, .end = selection.start + source.end };
        const rounded = try enclosing(display, exact);
        cursor = if (source.start == source.end) .{ .start = rounded.end, .end = rounded.end } else rounded;
    }
    const rounded_cursor = if (preedit.cursor) |source| cursor.?.start != selection.start + source.start or cursor.?.end != selection.start + source.end else false;
    return .{ .bytes = display, .composition = composition, .highlight = highlight, .cursor = cursor, .rounded = highlight.start != composition.start or highlight.end != composition.end or rounded_cursor };
}

test "preedit replaces a visual selection without mutating committed bytes" {
    const committed = "aéz";
    const edit = try editor.Editor.init(committed, 3, 1);
    var output: [32]u8 = undefined;
    const result = try project(committed, edit, .{ .bytes = "漢字", .cursor = .{ .start = 3, .end = 6 } }, &output);
    try std.testing.expectEqualStrings("a漢字z", result.bytes);
    try std.testing.expectEqual(editor.Range{ .start = 1, .end = 7 }, result.composition);
    try std.testing.expectEqual(result.composition, result.highlight);
    try std.testing.expectEqual(editor.Range{ .start = 4, .end = 7 }, result.cursor.?);
    try std.testing.expect(!result.rounded);
    try std.testing.expectEqualStrings("aéz", committed);
}

test "preedit grapheme fusion has exact source range and outward presentation" {
    var output: [32]u8 = undefined;
    const edit = try editor.Editor.init("e", 1, null);
    const result = try project("e", edit, .{ .bytes = "\xcc\x81", .cursor = .{ .start = 0, .end = 0 } }, &output);
    try std.testing.expectEqualStrings("e\xcc\x81", result.bytes);
    try std.testing.expectEqual(editor.Range{ .start = 1, .end = 3 }, result.composition);
    try std.testing.expectEqual(editor.Range{ .start = 0, .end = 3 }, result.highlight);
    try std.testing.expectEqual(editor.Range{ .start = 3, .end = 3 }, result.cursor.?);
    try std.testing.expect(result.rounded);
    const hidden = try project("e", edit, .{ .bytes = "x" }, &output);
    try std.testing.expect(hidden.cursor == null);
}

test "composition refusal is atomic and never changes logical editor" {
    const bytes = "aé";
    const edit = try editor.Editor.init(bytes, bytes.len, null);
    var output: [8]u8 = @splat(0x55);
    const before = output;
    try std.testing.expectError(error.InvalidPreeditCursor, project(bytes, edit, .{ .bytes = "é", .cursor = .{ .start = 1, .end = 2 } }, &output));
    try std.testing.expectError(error.DisplayLimit, project(bytes, edit, .{ .bytes = "123456" }, &output));
    try std.testing.expectError(error.InvalidUtf8, project(bytes, edit, .{ .bytes = "\xff" }, &output));
    try std.testing.expectError(error.AliasedStorage, project(bytes, edit, .{ .bytes = output[0..1] }, &output));
    try std.testing.expectEqual(before, output);
}
