//! Public retained line geometry and exact font identity proofs.
const std = @import("std");
const text = @import("wattle_text");
const visual = @import("wattle_text_visual");
const fonts = @import("test_fonts");
const testing = std.testing;

const Fixture = struct {
    bytes: [256]u8 = undefined,
    glyphs: [256]text.Glyph = undefined,
    runs: [128]visual.Run = undefined,
    stops: [256]visual.Stop = undefined,
    boundaries: [129]visual.Boundary = undefined,
    storage: visual.Storage = undefined,
    scratch: visual.Scratch = .{},

    fn init(self: *Fixture) !void {
        self.storage = try visual.Storage.init(&self.bytes, &self.glyphs, &self.runs, &self.stops, &self.boundaries);
    }
};

test "strict and estimated ligature carets share exact retained glyphs" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    const strict = try f.storage.prepare(font, shaper, &f.scratch, "fi", .{});
    try testing.expect(!try strict.complete());
    try testing.expectEqual(@as(u32, 0), try strict.estimatedCount());
    try testing.expectError(error.UnavailableCaret, strict.caret(1, .upstream));
    const width = try strict.width();
    const glyph = (try strict.drawing(font)).glyphs[0];
    const estimated = try f.storage.prepare(font, shaper, &f.scratch, "fi", .{ .missing_carets = .interpolate });
    try testing.expectError(error.RetiredLayout, strict.width());
    try testing.expect(try estimated.complete());
    try testing.expectEqual(@as(u32, 1), try estimated.estimatedCount());
    try testing.expectEqual(width, try estimated.width());
    try testing.expectEqual(glyph, (try estimated.drawing(font)).glyphs[0]);
    const stop = try estimated.caret(1, .upstream);
    try testing.expectEqual(.interpolated, stop.kind);
    try testing.expectEqual(@divFloor(width, 2), stop.x);
    const exact = try f.storage.prepare(font, shaper, &f.scratch, "ffi", .{ .missing_carets = .interpolate });
    try testing.expect(try exact.complete());
    try testing.expectEqual(@as(u32, 0), try exact.estimatedCount());
    try testing.expectEqual(@as(i32, 269), (try exact.caret(1, .downstream)).x);
    try testing.expectEqual(@as(i32, 934), (try exact.caret(2, .upstream)).x);
    try testing.expectEqual(.font_caret, (try exact.caret(1, .downstream)).kind);
}

test "mixed line preserves dual affinity and disjoint logical selection" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.primary_font, .fallbacks = &.{fonts.caret_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    const value = try f.storage.prepare(font, shaper, &f.scratch, "abc אב 12", .{ .missing_carets = .interpolate });
    const drawing = try value.drawing(font);
    try testing.expectEqual(@as(usize, 3), drawing.runs.len);
    try testing.expectEqualStrings("Latn", &drawing.runs[0].script);
    try testing.expectEqual(@as(u8, 2), drawing.runs[1].level);
    try testing.expectEqualStrings("Hebr", &drawing.runs[2].script);
    const a = try value.caret(4, .upstream);
    const b = try value.caret(4, .downstream);
    try testing.expectEqual(drawing.runs[1].x, a.x);
    try testing.expectEqual(try value.width(), b.x);
    try testing.expect(a.x < b.x);
    var intervals: [4]visual.Interval = undefined;
    const selected = try value.selection(2, 8, &intervals);
    try testing.expectEqual(@as(usize, 2), selected.len);
    try testing.expectEqual(a.x, selected[0].right);
    try testing.expectEqual(b.x, selected[1].right);
    try testing.expect(selected[0].right < selected[1].left);
    const before: [1]visual.Interval = .{.{ .left = 123, .right = 456 }};
    var short = before;
    try testing.expectError(error.InsufficientIntervals, value.selection(2, 8, &short));
    try testing.expectEqual(before, short);
    try testing.expectEqual(@as(usize, 1), (try value.selection(0, 11, &intervals)).len);
    try testing.expect(try value.complete());
    const stops = try value.visualStops();
    for (stops[1..], stops[0 .. stops.len - 1]) |x, y| try testing.expect(x.x >= y.x);
    std.debug.print("VISUAL_DUAL up={d} down={d} runs={d} stops={d}\n", .{ a.x, b.x, drawing.runs.len, stops.len });
}

test "whole grapheme fallback and contextual Arabic items retain original glyphs" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.item_beh_font, .fallbacks = &.{fonts.item_teh_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    const value = try f.storage.prepare(font, shaper, &f.scratch, "بتب", .{});
    const drawing = try value.drawing(font);
    try testing.expectEqual(@as(u8, 1), try value.paragraphLevel());
    try testing.expectEqual(@as(usize, 3), drawing.runs.len);
    for (drawing.glyphs, &[_]u32{ 6, 10, 4 }) |glyph, id| try testing.expectEqual(id, glyph.id);
    try testing.expectEqual(@as(u8, 0), drawing.runs[0].face_index);
    try testing.expectEqual(@as(u8, 1), drawing.runs[1].face_index);
    try testing.expectEqual(@as(u8, 0), drawing.runs[2].face_index);
    try testing.expectEqual(@as(u32, 6), (try value.hitTest(-1)).byte);
    try testing.expectEqual(@as(u32, 0), (try value.hitTest(std.math.maxInt(i64))).byte);
}

test "grapheme integrity source identity and refusal lifetime" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.caret_font, .fallbacks = &.{fonts.colour_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const other = try text.FontSet.init(testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer other.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    const bytes = "e\xcc\x81👩‍💻";
    const value = try f.storage.prepare(font, shaper, &f.scratch, bytes, .{ .missing_carets = .interpolate });
    try testing.expect(try value.complete());
    try testing.expectEqual(@as(usize, 3), (try value.logicalBoundaries()).len);
    try testing.expectEqual(@as(usize, 2), (try value.drawing(font)).glyphs.len);
    try testing.expectError(error.UnavailableCaret, value.caret(1, .upstream));
    try testing.expectError(error.UnavailableCaret, value.caret(7, .upstream));
    try testing.expectError(error.WrongFont, value.drawing(other));
    try testing.expect(try value.matches(font, bytes, .{ .missing_carets = .interpolate }));
    try testing.expect(!try value.matches(font, bytes, .{}));
    try testing.expectError(error.AliasedStorage, f.storage.prepare(font, shaper, &f.scratch, f.bytes[0..bytes.len], .{}));
    try testing.expect(try value.complete());
    try testing.expectError(error.UnsupportedFormatting, f.storage.prepare(font, shaper, &f.scratch, "e\xe2\x80\xae", .{}));
    try testing.expectError(error.RetiredLayout, value.width());
    try testing.expectError(error.MissingGlyph, f.storage.prepare(other, shaper, &f.scratch, "👩‍💻", .{}));
    const empty = try f.storage.prepare(font, shaper, &f.scratch, "", .{ .base = .right_to_left });
    try testing.expect(try empty.complete());
    try testing.expectEqual(@as(u8, 1), try empty.paragraphLevel());
    try testing.expectEqual(@as(i32, 0), try empty.width());
    try testing.expectEqual(@as(u32, 0), (try empty.hitTest(10)).byte);
    std.debug.print("VISUAL_STORAGE metadata={d} scratch={d} run={d} stop={d} boundary={d}\n", .{ @sizeOf(visual.Storage), @sizeOf(visual.Scratch), @sizeOf(visual.Run), @sizeOf(visual.Stop), @sizeOf(visual.Boundary) });
}

test "paired punctuation uses opener script and compatible spaces avoid face fragmentation" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.primary_font, .fallbacks = &.{fonts.caret_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    const value = try f.storage.prepare(font, shaper, &f.scratch, "a(λ)z", .{ .missing_carets = .interpolate });
    const drawing = try value.drawing(font);
    try testing.expectEqual(@as(usize, 3), drawing.runs.len);
    try testing.expectEqualStrings("Latn", &drawing.runs[0].script);
    try testing.expectEqualStrings("Grek", &drawing.runs[1].script);
    try testing.expectEqualStrings("Latn", &drawing.runs[2].script);
    try testing.expectEqual(@as(u32, 4), drawing.runs[2].start);
}

test "estimated geometry preserves adjusted glyphs and rejects incomplete strict selection" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.kerned_caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    const strict = try f.storage.prepare(font, shaper, &f.scratch, "ffie", .{});
    try testing.expect(!try strict.complete());
    var intervals: [3]visual.Interval = @splat(.{ .left = 13, .right = 27 });
    const before = intervals;
    try testing.expectError(error.UnavailableCaret, strict.selection(1, 1, &intervals));
    try testing.expectError(error.UnavailableCaret, strict.selection(1, 3, &intervals));
    try testing.expectEqual(before, intervals);
    const saved = (try strict.drawing(font)).glyphs[0];
    const estimated = try f.storage.prepare(font, shaper, &f.scratch, "ffie", .{ .missing_carets = .interpolate });
    try testing.expect(try estimated.complete());
    try testing.expectEqual(@as(u32, 2), try estimated.estimatedCount());
    try testing.expectEqual(saved, (try estimated.drawing(font)).glyphs[0]);
    try testing.expectEqual(@as(i32, 1344), saved.x_advance);
    try testing.expectEqual(@as(i32, 448), (try estimated.caret(1, .downstream)).x);
    try testing.expectEqual(@as(i32, 896), (try estimated.caret(2, .upstream)).x);
    try testing.expectEqualSlices(visual.Interval, &.{.{ .left = 448, .right = 896 }}, try estimated.selection(2, 1, &intervals));
}

test "caller capacities and source aliases refuse without publishing partial line" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    var storage = try visual.Storage.init(f.bytes[0..8], f.glyphs[0..2], f.runs[0..1], f.stops[0..4], f.boundaries[0..4]);
    const valid = try storage.prepare(font, shaper, &f.scratch, "fi", .{ .missing_carets = .interpolate });
    try testing.expect(try valid.complete());
    try testing.expectError(error.AliasedStorage, storage.prepare(font, shaper, &f.scratch, f.bytes[0..2], .{}));
    try testing.expect(try valid.complete());
    try testing.expectError(error.InsufficientGlyphs, storage.prepare(font, shaper, &f.scratch, "eee", .{}));
    try testing.expectError(error.RetiredLayout, valid.width());
    try testing.expectError(error.InsufficientRuns, storage.prepare(font, shaper, &f.scratch, "eאב", .{}));
    try testing.expectError(error.InsufficientCarets, storage.prepare(font, shaper, &f.scratch, "eeeee", .{}));
    try testing.expectError(error.LineLimit, storage.prepare(font, shaper, &f.scratch, "eeeeeeeee", .{}));
    try testing.expectError(error.InvalidUtf8, storage.prepare(font, shaper, &f.scratch, "\xff", .{}));
    const before = try storage.prepare(font, shaper, &f.scratch, "fi", .{ .missing_carets = .interpolate });
    const bad = std.mem.bytesAsSlice(visual.Interval, std.mem.sliceAsBytes(f.stops[0..2]));
    try testing.expectError(error.AliasedStorage, before.selection(0, 2, bad));
    try testing.expect(try before.complete());
}

test "independent retained visual lines survive scratch reuse and never wrap generations" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    var bytes: [16]u8 = undefined;
    var glyphs: [16]text.Glyph = undefined;
    var runs: [8]visual.Run = undefined;
    var stops: [16]visual.Stop = undefined;
    var boundaries: [9]visual.Boundary = undefined;
    var other = try visual.Storage.init(&bytes, &glyphs, &runs, &stops, &boundaries);
    const first = try f.storage.prepare(font, shaper, &f.scratch, "ffi", .{});
    other.generation = std.math.maxInt(u64) - 1;
    const last = try other.prepare(font, shaper, &f.scratch, "אב", .{});
    try testing.expectEqual(@as(i32, 269), (try first.caret(1, .downstream)).x);
    try testing.expectEqual(@as(i32, 410), (try last.caret(2, .upstream)).x);
    try testing.expectError(error.GenerationLimit, other.prepare(font, shaper, &f.scratch, "e", .{}));
    try testing.expectError(error.RetiredLayout, last.width());
    try testing.expect(try first.complete());
}

test "maximum admitted scalar and visual run inventory remains bounded" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.item_beh_font, .fallbacks = &.{fonts.item_teh_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var bytes: [visual.max_bytes]u8 = undefined;
    var glyphs: [visual.max_glyphs]text.Glyph = undefined;
    var runs: [visual.max_runs]visual.Run = undefined;
    var stops: [visual.max_stops]visual.Stop = undefined;
    var boundaries: [visual.max_boundaries]visual.Boundary = undefined;
    const scratch = try testing.allocator.create(visual.Scratch);
    defer testing.allocator.destroy(scratch);
    scratch.* = .{};
    var storage = try visual.Storage.init(&bytes, &glyphs, &runs, &stops, &boundaries);
    var input: [visual.max_runs * 2]u8 = undefined;
    for (0..visual.max_runs) |i| @memcpy(input[i * 2 ..][0..2], if (i % 2 == 0) "ب" else "ت");
    const value = try storage.prepare(font, shaper, scratch, &input, .{});
    try testing.expect(try value.complete());
    try testing.expectEqual(@as(usize, visual.max_runs), (try value.drawing(font)).runs.len);
    try testing.expectEqual(@as(usize, visual.max_stops), (try value.visualStops()).len);
    try testing.expectEqual(@as(usize, visual.max_boundaries), (try value.logicalBoundaries()).len);
    try testing.expectEqual(@as(u32, input.len), (try value.hitTest(-1)).byte);
    try testing.expectEqual(@as(u32, 0), (try value.hitTest(std.math.maxInt(i64))).byte);
}

test "private-use icon retains the original glyph and caret boundaries" {
    const font = try text.FontSet.init(testing.allocator, .{ .primary = fonts.primary_font, .fallbacks = &.{fonts.symbol_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, visual.max_glyphs);
    defer shaper.deinit();
    var f: Fixture = .{};
    try f.init();
    const value = try f.storage.prepare(font, shaper, &f.scratch, "a\u{ebca}z", .{});
    const drawing = try value.drawing(font);
    try testing.expect(try value.complete());
    try testing.expectEqual(@as(usize, 3), drawing.runs.len);
    try testing.expectEqualStrings("Zyyy", &drawing.runs[1].script);
    try testing.expectEqual(try font.glyphForCodepoint(1, 0xebca), drawing.glyphs[drawing.runs[1].glyph_first].id);
    try testing.expectEqual(@as(u8, 1), drawing.runs[1].face_index);
    const left = try value.caret(1, .downstream);
    const right = try value.caret(4, .upstream);
    try testing.expect(left.x < right.x);
    try testing.expectEqual(@as(u32, 1), (try value.hitTest(left.x)).byte);
    try testing.expectEqual(@as(u32, 4), (try value.hitTest(right.x)).byte);
    var intervals: [1]visual.Interval = undefined;
    try testing.expectEqualSlices(visual.Interval, &.{.{ .left = left.x, .right = right.x }}, try value.selection(1, 4, &intervals));
    try testing.expectError(error.UnavailableCaret, value.caret(2, .downstream));
    try testing.expectError(error.MissingGlyph, f.storage.prepare(font, shaper, &f.scratch, "a\u{10fffd}z", .{}));
    try testing.expectError(error.UnknownScript, f.storage.prepare(font, shaper, &f.scratch, "a\u{378}z", .{}));
}
