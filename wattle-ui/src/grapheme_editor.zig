//! Optional logical extended-grapheme editing over the exact scalar editor.
//! No font, renderer, IME transport, or application shortcut ownership.
const std = @import("std");
const editor = @import("wattle_ui_editor");
const unicode = @import("wattle_unicode");

/// Refusals preserve caller text and editor state.
pub const Error = editor.Error || error{InteriorGrapheme};

/// Resolve an admitted scalar offset to a neighboring grapheme boundary.
/// An interior offset (e.g. after an explicit IME transaction) snaps in
/// the requested logical direction; an existing boundary moves one stop.
pub fn adjacent(bytes: []const u8, point: usize, direction: editor.Direction) Error!usize {
    const checked = try editor.Editor.init(bytes, point, null);
    // Printable ASCII has one grapheme per byte. CRLF and mixed input
    // use the same Unicode owner as visual layout.
    const ascii = for (bytes) |b| {
        if (b < 0x20 or b > 0x7e) break false;
    } else true;
    if (ascii) return if (direction == .previous) checked.cursor -| 1 else @min(checked.cursor + 1, bytes.len);
    var it = unicode.Iterator.init(bytes) catch return error.InvalidUtf8;
    while (it.next()) |range| {
        switch (direction) {
            .previous => if (point > range.start and point <= range.end) return range.start,
            .next => if (point >= range.start and point < range.end) return range.end,
        }
    }
    return point;
}

/// Check whether a logical byte position is an extended-grapheme edge.
pub fn isBoundary(bytes: []const u8, point: usize) Error!bool {
    const checked = try editor.Editor.init(bytes, point, null);
    if (checked.cursor == 0 or checked.cursor == bytes.len) return true;
    var it = unicode.Iterator.init(bytes) catch return error.InvalidUtf8;
    while (it.next()) |range| {
        if (range.end == point) return true;
        if (range.end > point) return false;
    }
    return false;
}

/// Move logically, not visually. A plain move collapses an active
/// selection toward the requested edge. Interior IME positions snap
/// outward; caller still owns keyboard and selection policy.
pub fn move(value: *editor.Editor, bytes: []const u8, direction: editor.Direction, extend: bool) Error!void {
    try value.validate(bytes);
    if (!extend) if (try value.selected(bytes)) |range| {
        const point = if (direction == .previous) range.start else range.end;
        try value.jump(bytes, if (try isBoundary(bytes, point)) point else try adjacent(bytes, point, direction), false);
        return;
    };
    try value.jump(bytes, try adjacent(bytes, value.cursor, direction), extend);
}

/// Delete a selection or adjacent complete grapheme through the exact
/// scalar editor's checked splice. Refuse interior selection/cursor
/// boundaries rather than implicitly deleting extra committed text.
/// Explicit IME byte replacements still use Editor.replaceRange.
pub fn erase(value: *editor.Editor, buffer: []u8, length: *usize, direction: editor.Direction, constraint: ?editor.Constraint) Error!void {
    if (length.* > buffer.len) return error.InvalidLength;
    const bytes = buffer[0..length.*];
    try value.validate(bytes);
    const range = if (try value.selected(bytes)) |selected| selected else blk: {
        const next = try adjacent(bytes, value.cursor, direction);
        break :blk editor.Range{ .start = @min(value.cursor, next), .end = @max(value.cursor, next) };
    };
    if (!try isBoundary(bytes, range.start) or !try isBoundary(bytes, range.end)) return error.InteriorGrapheme;
    try value.replaceRange(buffer, length, range, "", constraint);
}

test "logical whole-grapheme movement and deletion preserve joins and flags" {
    var buffer: [128]u8 = undefined;
    const initial = "ae\xcc\x81👩🏽‍💻🇿🇦";
    @memcpy(buffer[0..initial.len], initial);
    var length: usize = initial.len;
    var value = try editor.Editor.init(buffer[0..length], length, null);
    try erase(&value, &buffer, &length, .previous, null);
    try std.testing.expectEqualStrings("ae\xcc\x81👩🏽‍💻", buffer[0..length]);
    try erase(&value, &buffer, &length, .previous, null);
    try std.testing.expectEqualStrings("ae\xcc\x81", buffer[0..length]);
    try move(&value, buffer[0..length], .previous, true);
    try std.testing.expectEqual(@as(usize, 1), value.cursor);
    try erase(&value, &buffer, &length, .next, null);
    try std.testing.expectEqualStrings("a", buffer[0..length]);
}

test "explicit scalar IME edit remains distinct from whole grapheme deletion" {
    var buffer: [16]u8 = @splat(0x55);
    @memcpy(buffer[0..4], "e\xcc\x81z");
    var length: usize = 4;
    var value = try editor.Editor.init(buffer[0..length], 1, null);
    const before = buffer;
    const prior = value;
    try std.testing.expectError(error.InteriorGrapheme, erase(&value, &buffer, &length, .previous, null));
    try std.testing.expectEqual(before, buffer);
    try std.testing.expectEqual(prior, value);
    try move(&value, buffer[0..length], .next, false);
    try std.testing.expectEqual(@as(usize, 3), value.cursor);
    try value.replaceRange(&buffer, &length, .{ .start = 1, .end = 3 }, "", null);
    try std.testing.expectEqualStrings("ez", buffer[0..length]);
    try std.testing.expectEqual(@as(usize, 1), value.cursor);
}

test "ASCII controls preserve CRLF and selection refusal remains atomic" {
    const value = "a\r\nb";
    try std.testing.expectEqual(@as(usize, 1), try adjacent(value, 3, .previous));
    try std.testing.expectEqual(@as(usize, 3), try adjacent(value, 1, .next));
    try std.testing.expect(!try isBoundary(value, 2));
    var buffer: [16]u8 = @splat(0x55);
    @memcpy(buffer[0..value.len], value);
    var length: usize = value.len;
    var edit = try editor.Editor.init(buffer[0..length], 2, 0);
    const before = buffer;
    const saved = edit;
    try std.testing.expectError(error.InteriorGrapheme, erase(&edit, &buffer, &length, .previous, null));
    try std.testing.expectEqual(before, buffer);
    try std.testing.expectEqual(saved, edit);
    try move(&edit, buffer[0..length], .next, false);
    try std.testing.expectEqual(@as(usize, 3), edit.cursor);
    try std.testing.expect(edit.anchor == null);
    try std.testing.expectError(error.InvalidUtf8, adjacent("\xff", 0, .next));
}
