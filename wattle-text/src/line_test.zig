const std = @import("std");
const text = @import("wattle_text");
const line = @import("wattle_text_line");
const fonts = @import("test_fonts");

test "one shaped ffi line supplies font carets and exact glyph advance" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var bytes_storage: [line.max_bytes]u8 = undefined;
    var glyph_storage: [line.max_glyphs]text.Glyph = undefined;
    var caret_storage: [line.max_scalars + 1]line.Caret = undefined;
    var storage = try line.Storage.init(&bytes_storage, &glyph_storage, &caret_storage);
    var scratch: line.Scratch = .{};
    const value = try storage.prepare(font, buffer, &scratch, "ffi", .left_to_right);
    try std.testing.expect(try value.complete());
    try std.testing.expectEqual(@as(line.Unit, 1536), try value.width());
    try std.testing.expectEqualSlices(line.Caret, &.{
        .{ .byte = 0, .x = 0, .kind = .cluster_edge },
        .{ .byte = 1, .x = 269, .kind = .font_caret },
        .{ .byte = 2, .x = 934, .kind = .font_caret },
        .{ .byte = 3, .x = 1536, .kind = .cluster_edge },
    }, try value.carets());
    const run = try value.run(font);
    try std.testing.expectEqual(@as(usize, 1), run.glyphs.len);
    try std.testing.expectEqual(@as(line.Unit, run.glyphs[0].x_advance), try value.width());
    try std.testing.expectEqual(line.Interval{ .left = 269, .right = 934 }, try value.selection(2, 1));
    try std.testing.expectEqual(@as(u32, 0), (try value.hitTest(134)).byte);
    try std.testing.expectEqual(@as(u32, 1), (try value.hitTest(135)).byte);
    try std.testing.expectEqual(@as(u32, 3), (try value.hitTest(std.math.maxInt(i64))).byte);
    try std.testing.expectEqual(@as(u32, 0), (try value.hitTest(std.math.minInt(i64))).byte);
}

test "missing ligature carets and combining interiors remain explicit" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var bytes_storage: [line.max_bytes]u8 = undefined;
    var glyph_storage: [line.max_glyphs]text.Glyph = undefined;
    var caret_storage: [line.max_scalars + 1]line.Caret = undefined;
    var storage = try line.Storage.init(&bytes_storage, &glyph_storage, &caret_storage);
    var scratch: line.Scratch = .{};
    const fi = try storage.prepare(font, buffer, &scratch, "fi", .left_to_right);
    try std.testing.expect(!try fi.complete());
    try std.testing.expectError(error.UnavailableCaret, fi.caret(1));
    try std.testing.expectError(error.UnavailableCaret, fi.selection(0, 1));
    const combining = try storage.prepare(font, buffer, &scratch, "e\xcc\x81", .left_to_right);
    try std.testing.expect(try combining.complete());
    try std.testing.expectEqual(@as(usize, 2), (try combining.carets()).len);
    try std.testing.expectError(error.UnavailableCaret, combining.caret(1));
    try std.testing.expectError(error.UnavailableCaret, combining.caret(2));
    try std.testing.expectError(error.RetiredLayout, fi.width());
}

test "RTL visual order is reversed without guessing logical byte positions" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var bytes_storage: [line.max_bytes]u8 = undefined;
    var glyph_storage: [line.max_glyphs]text.Glyph = undefined;
    var caret_storage: [line.max_scalars + 1]line.Caret = undefined;
    var storage = try line.Storage.init(&bytes_storage, &glyph_storage, &caret_storage);
    var scratch: line.Scratch = .{};
    const rtl = try storage.prepare(font, buffer, &scratch, "אב", .right_to_left);
    try std.testing.expect(try rtl.complete());
    try std.testing.expectEqualSlices(line.Caret, &.{
        .{ .byte = 4, .x = 0, .kind = .cluster_edge },
        .{ .byte = 2, .x = 410, .kind = .font_caret },
        .{ .byte = 0, .x = 1280, .kind = .cluster_edge },
    }, try rtl.carets());
    try std.testing.expectEqual(line.Interval{ .left = 410, .right = 1280 }, try rtl.selection(0, 2));
    try std.testing.expectEqual(@as(u32, 4), (try rtl.hitTest(-5)).byte);
    try std.testing.expectEqual(@as(u32, 0), (try rtl.hitTest(2000)).byte);
    try std.testing.expectEqual(@as(line.Unit, 410), (try rtl.caret(2)).x);
}

test "occurrence bytes and font identity survive caller edits and reject stale handles" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const other = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer other.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var bytes_storage: [line.max_bytes]u8 = undefined;
    var glyph_storage: [line.max_glyphs]text.Glyph = undefined;
    var caret_storage: [line.max_scalars + 1]line.Caret = undefined;
    var storage = try line.Storage.init(&bytes_storage, &glyph_storage, &caret_storage);
    var scratch: line.Scratch = .{};
    var bytes = [_]u8{ 'e', ' ', 'f' };
    const value = try storage.prepare(font, buffer, &scratch, &bytes, .left_to_right);
    bytes[0] = 'f';
    try std.testing.expect(!try value.matches(font, &bytes, .left_to_right));
    try std.testing.expect(try value.matches(font, "e f", .left_to_right));
    try std.testing.expect(!try value.matches(other, "e f", .left_to_right));
    try std.testing.expect(!try value.matches(font, "e f", .right_to_left));
    try std.testing.expectError(error.WrongFont, value.run(other));
    try std.testing.expectError(error.InvalidUtf8, storage.prepare(font, buffer, &scratch, "\xff", .left_to_right));
    try std.testing.expectError(error.RetiredLayout, value.caret(0));
    const empty = try storage.prepare(font, buffer, &scratch, "", .right_to_left);
    try std.testing.expect(try empty.complete());
    try std.testing.expectEqual(@as(line.Unit, 0), try empty.width());
    try std.testing.expectEqual(@as(u32, 0), (try empty.hitTest(-10)).byte);
    try std.testing.expectError(error.UnsupportedControl, storage.prepare(font, buffer, &scratch, "e\nf", .left_to_right));
    try std.testing.expectError(error.RetiredLayout, empty.width());
}

test "exact bounded scalar admission and stable geometry queries" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var bytes_storage: [line.max_bytes]u8 = undefined;
    var glyph_storage: [line.max_glyphs]text.Glyph = undefined;
    var caret_storage: [line.max_scalars + 1]line.Caret = undefined;
    var storage = try line.Storage.init(&bytes_storage, &glyph_storage, &caret_storage);
    var scratch: line.Scratch = .{};
    const full: [line.max_scalars]u8 = @splat('e');
    const value = try storage.prepare(font, buffer, &scratch, &full, .left_to_right);
    try std.testing.expect(try value.complete());
    const points = try value.carets();
    try std.testing.expectEqual(@as(usize, line.max_scalars + 1), points.len);
    for (points) |point| {
        try std.testing.expectEqual(point, try value.caret(point.byte));
        try std.testing.expectEqual(point, try value.hitTest(point.x));
    }
    const excess: [line.max_scalars + 1]u8 = @splat('e');
    try std.testing.expectError(error.LineLimit, storage.prepare(font, buffer, &scratch, &excess, .left_to_right));
    try std.testing.expectError(error.RetiredLayout, value.width());
}

test "independent transient scratch does not invalidate retained segments" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var scratch: line.Scratch = .{};
    var a_bytes: [32]u8 = undefined;
    var a_glyphs: [32]text.Glyph = undefined;
    var a_carets: [33]line.Caret = undefined;
    var b_bytes: [32]u8 = undefined;
    var b_glyphs: [32]text.Glyph = undefined;
    var b_carets: [33]line.Caret = undefined;
    var first = try line.Storage.init(&a_bytes, &a_glyphs, &a_carets);
    var second = try line.Storage.init(&b_bytes, &b_glyphs, &b_carets);
    const a = try first.prepare(font, buffer, &scratch, "ffi", .left_to_right);
    const b = try second.prepare(font, buffer, &scratch, "אב", .right_to_left);
    try std.testing.expectEqual(@as(line.Unit, 269), (try a.caret(1)).x);
    try std.testing.expectEqual(@as(line.Unit, 410), (try b.caret(2)).x);
    try std.testing.expect(try a.matches(font, "ffi", .left_to_right));
    try std.testing.expect(try b.matches(font, "אב", .right_to_left));
    const same = first.bytes[0..3];
    try std.testing.expectError(error.AliasedStorage, first.prepare(font, buffer, &scratch, same, .left_to_right));
    try std.testing.expectEqual(@as(line.Unit, 1536), try a.width());
    try std.testing.expectError(error.AliasedStorage, first.prepare(font, buffer, &scratch, std.mem.asBytes(&scratch.codepoints)[0..3], .left_to_right));
    try std.testing.expectEqual(@as(line.Unit, 1536), try a.width());
    try std.testing.expectError(error.UnsupportedControl, first.prepare(font, buffer, &scratch, "f\xe2\x80\xaei", .left_to_right));
    try std.testing.expectError(error.RetiredLayout, a.width());
    try std.testing.expectEqual(@as(line.Unit, 1280), try b.width());
    std.debug.print("STORAGE retained={d} scratch={d} caret={d} handle={d}\n", .{ @sizeOf(line.Storage), @sizeOf(line.Scratch), @sizeOf(line.Caret), @sizeOf(line.Line) });
}

test "retained capacity is caller selected and exact failures retire only admitted attempts" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var scratch: line.Scratch = .{};
    var bytes: [8]u8 = undefined;
    var glyphs: [3]text.Glyph = undefined;
    var carets: [4]line.Caret = undefined;
    var storage = try line.Storage.init(&bytes, &glyphs, &carets);
    const value = try storage.prepare(font, buffer, &scratch, "ffi", .left_to_right);
    try std.testing.expectEqual(@as(line.Unit, 269), (try value.caret(1)).x);
    try std.testing.expectError(error.InsufficientCarets, storage.prepare(font, buffer, &scratch, "eeee", .left_to_right));
    try std.testing.expectError(error.RetiredLayout, value.width());
    try std.testing.expectError(error.LineLimit, storage.prepare(font, buffer, &scratch, "eeeeeeeee", .left_to_right));
    var tiny = try line.Storage.init(&bytes, glyphs[0..1], &carets);
    try std.testing.expectError(error.InsufficientGlyphs, tiny.prepare(font, buffer, &scratch, "eee", .left_to_right));
    try std.testing.expectError(error.AliasedStorage, line.Storage.init(std.mem.sliceAsBytes(&glyphs)[0..4], &glyphs, &carets));
}

test "adjusted shaped ligature refuses raw font interior positions" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.kerned_caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var scratch: line.Scratch = .{};
    var bytes: [32]u8 = undefined;
    var glyphs: [16]text.Glyph = undefined;
    var carets: [17]line.Caret = undefined;
    var storage = try line.Storage.init(&bytes, &glyphs, &carets);
    const plain = try storage.prepare(font, buffer, &scratch, "ffi", .left_to_right);
    try std.testing.expect(try plain.complete());
    const adjusted = try storage.prepare(font, buffer, &scratch, "ffie", .left_to_right);
    const run = try adjusted.run(font);
    try std.testing.expectEqual(@as(usize, 2), run.glyphs.len);
    try std.testing.expectEqual(@as(i32, 1536), try font.glyphHorizontalAdvance(run.face_index, run.glyphs[0].id));
    try std.testing.expectEqual(@as(i32, 1344), run.glyphs[0].x_advance);
    try std.testing.expect(!try adjusted.complete());
    try std.testing.expectError(error.UnavailableCaret, adjusted.caret(1));
    try std.testing.expectError(error.UnavailableCaret, adjusted.caret(2));
    try std.testing.expectEqual(@as(i32, 1344), (try adjusted.caret(3)).x);
    try std.testing.expectEqual(@as(i32, 1984), try adjusted.width());
}

test "a decomposed joined emoji has one logical grapheme even with multiple glyphs" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.decomposed_colour_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var source: [32]u8 = undefined;
    var glyphs: [16]text.Glyph = undefined;
    var carets: [17]line.Caret = undefined;
    var storage = try line.Storage.init(&source, &glyphs, &carets);
    var scratch: line.Scratch = .{};
    const bytes = "👩‍💻";
    const value = try storage.prepare(font, buffer, &scratch, bytes, .left_to_right);
    try std.testing.expect((try value.run(font)).glyphs.len > 1);
    try std.testing.expect(try value.complete());
    try std.testing.expectEqual(@as(usize, 2), (try value.carets()).len);
    try std.testing.expectError(error.UnavailableCaret, value.caret(4));
    try std.testing.expectError(error.UnavailableCaret, value.caret(7));
    try std.testing.expectEqual(@as(u32, @intCast(bytes.len)), (try value.hitTest(try value.width())).byte);
}

test "retirement generation cannot wrap into a prior occurrence" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, line.max_glyphs);
    defer buffer.deinit();
    var source: [8]u8 = undefined;
    var glyphs: [8]text.Glyph = undefined;
    var carets: [9]line.Caret = undefined;
    var storage = try line.Storage.init(&source, &glyphs, &carets);
    var scratch: line.Scratch = .{};
    storage.generation = std.math.maxInt(u64) - 1;
    const final = try storage.prepare(font, buffer, &scratch, "e", .left_to_right);
    try std.testing.expectError(error.GenerationLimit, storage.prepare(font, buffer, &scratch, "f", .left_to_right));
    try std.testing.expectError(error.RetiredLayout, final.width());
}
