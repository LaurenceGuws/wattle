//! Bounded UTF-8 editing mechanics. No ownership of text storage,
//! focus, keyboard shortcuts, clipboard, IME transport or presentation.
const std = @import("std");

/// Exact logical byte range, validated against the supplied text on use.
pub const Range = struct { start: usize, end: usize };
/// Movement/deletion direction; not a physical key or visual direction.
pub const Direction = enum { previous, next };
/// All admission failures precede mutation of text, length and selection.
pub const Error = error{ InvalidLength, InvalidUtf8, InvalidSelection, InvalidRange, TextLimit, AliasedStorage, RejectedText };

/// Three synchronous borrows of the proposed complete value, without
/// copying it. The caller decides field syntax; the editor retains none.
pub const Candidate = struct {
    prefix: []const u8,
    inserted: []const u8,
    suffix: []const u8,

    /// Length after the admitted replacement.
    pub fn len(self: Candidate) usize {
        return self.prefix.len + self.inserted.len + self.suffix.len;
    }
};

/// Optional pure field constraint. Must not mutate the supplied storage
/// or retain the borrows. No event callback, IO or action authority.
pub const Constraint = *const fn (Candidate) bool;

fn boundary(text: []const u8, offset: usize) bool {
    return offset <= text.len and (offset == text.len or text[offset] & 0xc0 != 0x80);
}

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

fn adjacent(text: []const u8, point: usize, direction: Direction) usize {
    var next = point;
    switch (direction) {
        .previous => if (next != 0) {
            next -= 1;
            while (next != 0 and text[next] & 0xc0 == 0x80) next -= 1;
        },
        .next => if (next != text.len) {
            next += 1;
            while (next != text.len and text[next] & 0xc0 == 0x80) next += 1;
        },
    }
    return next;
}

/// Caller-owned selection state over one bounded text buffer. Positions
/// are UTF-8 scalar boundaries in logical order, not grapheme, glyph or
/// visual coordinates. Future shaped layout can supply a checked jump.
pub const Editor = struct {
    cursor: usize = 0,
    anchor: ?usize = null,

    /// Bind an existing value and checked logical selection. No text is
    /// copied or retained by the editor.
    pub fn init(text: []const u8, cursor: usize, anchor: ?usize) Error!Editor {
        const result: Editor = .{ .cursor = cursor, .anchor = anchor };
        try result.validate(text);
        return result;
    }

    /// Verify current text and both positions before any edit or movement.
    pub fn validate(self: Editor, text: []const u8) Error!void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (!boundary(text, self.cursor)) return error.InvalidSelection;
        if (self.anchor) |anchor| if (!boundary(text, anchor)) return error.InvalidSelection;
    }

    /// Return the selected logical range only after validating the value
    /// and both endpoints. No caller slice may rely on unchecked positions.
    pub fn selected(self: Editor, text: []const u8) Error!?Range {
        try self.validate(text);
        return self.selectedAdmitted();
    }

    fn selectedAdmitted(self: Editor) ?Range {
        const anchor = self.anchor orelse return null;
        if (anchor == self.cursor) return null;
        return .{ .start = @min(anchor, self.cursor), .end = @max(anchor, self.cursor) };
    }

    /// Adopt a caller-selected scalar boundary, extending from a stable
    /// anchor when requested. Refusal leaves both positions unchanged.
    pub fn jump(self: *Editor, text: []const u8, point: usize, extend: bool) Error!void {
        try self.validate(text);
        if (!boundary(text, point)) return error.InvalidRange;
        self.jumpAdmitted(point, extend);
    }

    fn jumpAdmitted(self: *Editor, point: usize, extend: bool) void {
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else self.anchor = null;
        self.cursor = point;
    }

    /// Select the complete admitted value, including the empty case.
    pub fn selectAll(self: *Editor, text: []const u8) Error!void {
        try self.validate(text);
        self.cursor = text.len;
        self.anchor = 0;
    }

    /// Logical scalar navigation. A plain arrow first collapses a
    /// selection in the requested direction, preserving Howl behavior.
    pub fn moveScalar(self: *Editor, text: []const u8, direction: Direction, extend: bool) Error!void {
        try self.validate(text);
        if (!extend) if (self.selectedAdmitted()) |range| {
            self.jumpAdmitted(if (direction == .previous) range.start else range.end, false);
            return;
        };
        self.jumpAdmitted(adjacent(text, self.cursor, direction), extend);
    }

    fn admit(self: *Editor, buffer: []u8, length: *usize, inserted: []const u8) Error![]const u8 {
        // No in-place source alias or metadata alias is admitted. This
        // permits one bounded memmove without staging or hidden allocation.
        const state_bytes = std.mem.asBytes(self);
        const length_bytes = std.mem.asBytes(length);
        if (overlap(buffer, inserted) or overlap(buffer, state_bytes) or
            overlap(buffer, length_bytes) or overlap(state_bytes, length_bytes) or
            overlap(inserted, state_bytes) or overlap(inserted, length_bytes)) return error.AliasedStorage;
        if (length.* > buffer.len) return error.InvalidLength;
        const text = buffer[0..length.*];
        try self.validate(text);
        if (!std.unicode.utf8ValidateSlice(inserted)) return error.InvalidUtf8;
        return text;
    }

    fn replaceAdmitted(self: *Editor, buffer: []u8, length: *usize, text: []const u8, range: Range, bytes: []const u8, constraint: ?Constraint) Error!void {
        if (range.end < range.start or !boundary(text, range.start) or !boundary(text, range.end)) return error.InvalidRange;
        const retained = text.len - (range.end - range.start);
        if (bytes.len > buffer.len - retained) return error.TextLimit;
        const next = retained + bytes.len;
        if (constraint) |accept| {
            if (!accept(.{ .prefix = text[0..range.start], .inserted = bytes, .suffix = text[range.end..] })) return error.RejectedText;
        }
        const after = range.start + bytes.len;
        const destination = buffer[after..next];
        const tail = text[range.end..];
        if (after > range.end) std.mem.copyBackwards(u8, destination, tail) else std.mem.copyForwards(u8, destination, tail);
        @memcpy(buffer[range.start..after], bytes);
        length.* = next;
        self.cursor = after;
        self.anchor = null;
    }

    /// Replace an explicit logical range and collapse at the inserted end.
    /// A caller can convert a validated IME transaction to this operation.
    /// The range is independent of the current selection, by design.
    pub fn replaceRange(self: *Editor, buffer: []u8, length: *usize, range: Range, bytes: []const u8, constraint: ?Constraint) Error!void {
        const text = try self.admit(buffer, length, bytes);
        try self.replaceAdmitted(buffer, length, text, range, bytes, constraint);
    }

    /// Insert at the caret or replace the complete active selection.
    pub fn insert(self: *Editor, buffer: []u8, length: *usize, bytes: []const u8, constraint: ?Constraint) Error!void {
        const text = try self.admit(buffer, length, bytes);
        try self.replaceAdmitted(buffer, length, text, self.selectedAdmitted() orelse .{ .start = self.cursor, .end = self.cursor }, bytes, constraint);
    }

    /// Delete the active selection or one adjacent logical scalar.
    pub fn eraseScalar(self: *Editor, buffer: []u8, length: *usize, direction: Direction, constraint: ?Constraint) Error!void {
        const text = try self.admit(buffer, length, "");
        const range = self.selectedAdmitted() orelse blk: {
            const next = adjacent(text, self.cursor, direction);
            break :blk Range{ .start = @min(self.cursor, next), .end = @max(self.cursor, next) };
        };
        try self.replaceAdmitted(buffer, length, text, range, "", constraint);
    }
};

test "selection reverses, scalar movement collapses and range replacement is atomic" {
    var bytes: [32]u8 = @splat(0x5a);
    var length: usize = 0;
    var edit: Editor = .{};
    try edit.insert(&bytes, &length, "aé界z", null);
    try edit.moveScalar(bytes[0..length], .previous, true);
    try edit.moveScalar(bytes[0..length], .previous, true);
    try std.testing.expectEqualStrings("界z", bytes[(try edit.selected(bytes[0..length])).?.start..(try edit.selected(bytes[0..length])).?.end]);
    try edit.moveScalar(bytes[0..length], .next, true);
    try std.testing.expectEqualStrings("z", bytes[(try edit.selected(bytes[0..length])).?.start..(try edit.selected(bytes[0..length])).?.end]);
    try edit.jump(bytes[0..length], 0, true);
    try edit.insert(&bytes, &length, "Xé界tail", null);
    try edit.jump(bytes[0..length], 1, false);
    try edit.moveScalar(bytes[0..length], .next, true);
    try edit.moveScalar(bytes[0..length], .next, true);
    try edit.insert(&bytes, &length, "!", null);
    try std.testing.expectEqualStrings("X!tail", bytes[0..length]);
    try edit.jump(bytes[0..length], 1, false);
    try edit.moveScalar(bytes[0..length], .next, true);
    try edit.moveScalar(bytes[0..length], .previous, false);
    try std.testing.expectEqual(@as(usize, 1), edit.cursor);
    try edit.eraseScalar(&bytes, &length, .next, null);
    try std.testing.expectEqualStrings("Xtail", bytes[0..length]);
    try edit.replaceRange(&bytes, &length, .{ .start = 1, .end = 5 }, "漢字", null);
    try std.testing.expectEqualStrings("X漢字", bytes[0..length]);
    try edit.selectAll(bytes[0..length]);
    try edit.eraseScalar(&bytes, &length, .previous, null);
    try std.testing.expectEqual(@as(usize, 0), length);
    try std.testing.expectEqual(Editor{}, edit);
}

fn number(value: Candidate) bool {
    for ([_][]const u8{ value.prefix, value.inserted, value.suffix }) |part| {
        for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

test "hostile replacement leaves storage including tail and selection untouched" {
    var bytes: [12]u8 = @splat(0x5a);
    @memcpy(bytes[0..4], "a界");
    var length: usize = 4;
    var edit: Editor = .{ .cursor = 4, .anchor = 1 };
    const prior = bytes;
    const selection = edit;
    try std.testing.expectError(error.InvalidUtf8, edit.insert(&bytes, &length, "\xff", null));
    try std.testing.expectError(error.InvalidRange, edit.replaceRange(&bytes, &length, .{ .start = 2, .end = 4 }, "x", null));
    try std.testing.expectError(error.InvalidRange, edit.replaceRange(&bytes, &length, .{ .start = 4, .end = 1 }, "", null));
    try std.testing.expectError(error.TextLimit, edit.insert(&bytes, &length, "012345678901", null));
    try std.testing.expectError(error.AliasedStorage, edit.insert(&bytes, &length, bytes[0..1], null));
    try std.testing.expectError(error.RejectedText, edit.insert(&bytes, &length, "7", number));
    try std.testing.expectError(error.InvalidRange, edit.jump(bytes[0..length], 3, true));
    try std.testing.expectEqualSlices(u8, &prior, &bytes);
    try std.testing.expectEqual(@as(usize, 4), length);
    try std.testing.expectEqual(selection, edit);
    edit.cursor = 2;
    try std.testing.expectError(error.InvalidSelection, edit.eraseScalar(&bytes, &length, .previous, null));
    try std.testing.expectEqual(@as(usize, 2), edit.cursor);
    length = 13;
    try std.testing.expectError(error.InvalidLength, edit.insert(&bytes, &length, "a", null));
    try std.testing.expectEqual(@as(usize, 13), length);
    try std.testing.expectEqualSlices(u8, &prior, &bytes);
}

test "caller chooses syntax, explicit IME-style replacement and sentinel storage" {
    var bytes: [9]u8 = @splat(0x7b);
    var length: usize = 0;
    var edit: Editor = .{};
    try edit.insert(bytes[0..8], &length, "123", number);
    try edit.jump(bytes[0..length], 1, false);
    try std.testing.expectError(error.RejectedText, edit.insert(bytes[0..8], &length, "λ", number));
    try edit.insert(bytes[0..8], &length, "λ", null);
    // App may insert any valid UTF-8; no built-in numeric, single-line
    // or control-byte opinion is propagated to every editor.
    try edit.replaceRange(bytes[0..8], &length, .{ .start = 1, .end = 3 }, "漢", null);
    try std.testing.expectEqualStrings("1漢23", bytes[0..length]);
    try std.testing.expectEqual(@as(usize, 4), edit.cursor);
    try edit.insert(bytes[0..8], &length, "\n", null);
    try std.testing.expectEqualStrings("1漢\n23", bytes[0..length]);
    try std.testing.expectEqual(@as(u8, 0x7b), bytes[8]);
}

test "random exact range replacements agree with independent copied splice" {
    var storage: [128]u8 = @splat(0x9a);
    var expected: [128]u8 = @splat(0x9a);
    var scratch: [128]u8 = undefined;
    var length: usize = 0;
    var edit: Editor = .{};
    var rng = std.Random.DefaultPrng.init(0x454449544f52);
    const random = rng.random();
    const pieces = [_][]const u8{ "", "a", "é", "漢", "🧪", "e\xcc\x81", "\n" };
    for (0..4096) |_| {
        var points: [129]usize = undefined;
        var count: usize = 0;
        for (expected[0..length], 0..) |byte, i| {
            if (byte & 0xc0 != 0x80) {
                points[count] = i;
                count += 1;
            }
        }
        points[count] = length;
        count += 1;
        const a = points[random.uintLessThan(usize, count)];
        const b = points[random.uintLessThan(usize, count)];
        const range: Range = .{ .start = @min(a, b), .end = @max(a, b) };
        const bytes = pieces[random.uintLessThan(usize, pieces.len)];
        const next = length - (range.end - range.start) + bytes.len;
        if (next > storage.len) {
            const before = storage;
            const old = edit;
            try std.testing.expectError(error.TextLimit, edit.replaceRange(&storage, &length, range, bytes, null));
            try std.testing.expectEqual(before, storage);
            try std.testing.expectEqual(old, edit);
            continue;
        }
        @memcpy(scratch[0..range.start], expected[0..range.start]);
        @memcpy(scratch[range.start..][0..bytes.len], bytes);
        @memcpy(scratch[range.start + bytes.len .. next], expected[range.end..length]);
        @memcpy(expected[0..next], scratch[0..next]);
        try edit.replaceRange(&storage, &length, range, bytes, null);
        try std.testing.expectEqual(next, length);
        try std.testing.expectEqualStrings(expected[0..next], storage[0..length]);
        try std.testing.expectEqual(@as(?usize, null), edit.anchor);
        try std.testing.expectEqual(range.start + bytes.len, edit.cursor);
    }
}

test "initial binding and selection borrowing refuse malformed positions" {
    try std.testing.expectError(error.InvalidUtf8, Editor.init("\xff", 0, null));
    try std.testing.expectError(error.InvalidSelection, Editor.init("aé", 2, null));
    try std.testing.expectError(error.InvalidSelection, Editor.init("aé", 3, 2));
    try std.testing.expectError(error.InvalidSelection, Editor.init("aé", 4, null));
    const edit = try Editor.init("aé", 3, 1);
    try std.testing.expectEqual(@as(?Range, .{ .start = 1, .end = 3 }), try edit.selected("aé"));
    try std.testing.expectError(error.InvalidSelection, edit.selected("a"));
    try std.testing.expectError(error.InvalidUtf8, edit.selected("\xff"));
}
