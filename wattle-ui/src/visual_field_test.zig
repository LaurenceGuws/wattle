//! Exact retained field/painter integration; no platform or editing authority.
const std = @import("std");
const ui = @import("wattle_ui");
const render = @import("wattle_render");
const visual = @import("wattle_text_visual");
const text = @import("wattle_text");
const composition = @import("wattle_ui_composition");
const testing = std.testing;
const caret_font = @embedFile("caret.ttf");
const colour_font = @embedFile("colour.ttf");

const Workspace = struct {
    bytes: [256]u8 = undefined,
    glyphs: [256]text.Glyph = undefined,
    runs: [128]visual.Run = undefined,
    stops: [256]visual.Stop = undefined,
    boundaries: [129]visual.Boundary = undefined,
    storage: visual.Storage = undefined,
    scratch: visual.Scratch = .{},
    composed: [256]u8 = undefined,
    displayed: [256]u8 = undefined,
    edges: [129]ui.display.Edge = undefined,

    fn init(self: *Workspace) !void {
        self.storage = try visual.Storage.init(&self.bytes, &self.glyphs, &self.runs, &self.stops, &self.boundaries);
    }
};

test "missing font projection keeps source boundaries and rejects unsupported controls" {
    const r = try render.Renderer.init(testing.allocator, .{ .limits = .{
        .max_textures = 192,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 1024 * 1024,
    } });
    defer r.deinit();
    const painter = try ui.Painter.init(testing.allocator, r, .{ .font_size = 16 });
    defer painter.deinit();
    var w: Workspace = .{};
    try w.init();
    const source = "a漢👩‍💻e\xcc\x81";
    const before = source;
    try testing.expectError(error.MissingGlyph, painter.prepareVisual(&w.storage, &w.scratch, source, .{}));
    const projected = try painter.projectMissing(source, &w.displayed, &w.edges);
    try testing.expectEqualStrings("a??e\xcc\x81", projected.bytes);
    try testing.expectEqual(@as(u32, 2), projected.replaced);
    try testing.expectEqualSlices(ui.display.Edge, &.{
        .{ .source = 0, .display = 0 },
        .{ .source = 1, .display = 1 },
        .{ .source = 4, .display = 2 },
        .{ .source = 15, .display = 3 },
        .{ .source = 18, .display = 6 },
    }, projected.edges);
    try testing.expectEqual(@as(u32, 15), try projected.sourceOffset(3));
    try testing.expectEqual(@as(u32, 3), try projected.displayOffset(15));
    try testing.expectError(error.UnavailableBoundary, projected.displayOffset(7));
    const value = try painter.prepareVisual(&w.storage, &w.scratch, projected.bytes, .{ .missing_carets = .interpolate });
    try testing.expect(try value.complete());
    try testing.expect(try painter.matchesVisual(value, projected.bytes, .{ .missing_carets = .interpolate }));
    const hit = try value.hitTest((try value.caret(3, .downstream)).x);
    try testing.expectEqual(@as(u32, 15), try projected.sourceOffset(hit.byte));
    try testing.expectEqualStrings(before, source);
    try testing.expectError(error.UnsupportedFormatting, painter.projectMissing("a\xe2\x80\xae", &w.displayed, &w.edges));
    try testing.expectError(error.UnsupportedFormatting, painter.projectMissing("漢\xc2\xad", &w.displayed, &w.edges));
    try testing.expectError(error.AliasedStorage, painter.projectMissing(w.displayed[0..1], &w.displayed, &w.edges));
}

test "retained composition field paints independent shaped reference at six densities" {
    const r = try render.Renderer.init(testing.allocator, .{ .limits = .{
        .max_textures = 192,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 1024 * 1024,
    } });
    defer r.deinit();
    const w = try testing.allocator.create(Workspace);
    defer testing.allocator.destroy(w);
    w.* = .{};
    try w.init();
    const field: ui.TextField = .{ .bounds = .{ .x = 4, .y = 4, .width = 220, .height = 36 } };
    const bg: render.Rgb = .{ .red = 12, .green = 24, .blue = 36 };
    const ink: render.Rgb = .{ .red = 235, .green = 235, .blue = 240 };
    const accent: render.Rgb = .{ .red = 130, .green = 190, .blue = 255 };
    for ([_]f32{ 1, 1.25, 1.5, 1.6, 1.75, 2 }) |scale| {
        const p = try ui.Painter.init(testing.allocator, r, .{ .font_size = 16, .scale = scale, .primary = caret_font });
        defer p.deinit();
        const width: u32 = @intFromFloat(@round(240 * scale));
        const height: u32 = @intFromFloat(@round(48 * scale));
        const size = @as(usize, width) * height * 4;
        const a = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(a);
        const b = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(b);
        const options: render.Target.Options = .{ .width_px = width, .height_px = height, .stride_bytes = @as(usize, width) * 4, .max_bytes = size };
        const actual = try render.Target.init(a, options);
        const expected = try render.Target.init(b, options);
        const viewport = try render.Viewport.fit(actual, .{ .width = 240, .height = 48 });
        // The combining mark joins the committed base in a single glyph.
        const edit = try ui.Editor.init("e", 1, null);
        const projected = try composition.project("e", edit, .{ .bytes = "\xcc\x81", .cursor = .{ .start = 0, .end = 0 } }, &w.composed);
        try testing.expect(projected.rounded);
        const value = try p.prepareVisual(&w.storage, &w.scratch, projected.bytes, .{ .missing_carets = .interpolate });
        try testing.expect(try value.complete());
        const width_logical = try p.width("e\xcc\x81");
        var scroll: f32 = 0;
        const frame = try r.begin(actual, viewport);
        try frame.clear(bg);
        const rect = try field.drawVisual(try frame.canvas(), p, .{
            .line = value,
            .anchor = .{ .byte = @intCast(projected.cursor.?.end) },
            .composition = .{ @intCast(projected.highlight.start), @intCast(projected.highlight.end) },
        }, &scroll);
        try frame.end();
        try testing.expectEqual(@as(f32, 0), scroll);
        try testing.expectApproxEqAbs(@as(f64, 16) + width_logical, rect.x, 0.0001);
        try testing.expectEqual(@as(f64, 10), rect.y);
        const usage = r.usage();
        // Independent drawing of the complete composed grapheme, not
        // independent committed/preedit prefixes.
        const ref = try r.begin(expected, viewport);
        try ref.clear(bg);
        const panel = try (try ref.canvas()).child(field.bounds);
        try panel.fill(.{ .red = 30, .green = 31, .blue = 39 });
        const content = try panel.child(.{ .x = 9, .y = 1, .width = 200, .height = 34 });
        try p.draw(content, "e\xcc\x81", ink, 3, 5);
        try content.fillFractionalRect(.{ .x = 3, .y = 27, .width = width_logical, .height = 1 }, accent);
        try content.fillFractionalRect(.{ .x = 3 + width_logical, .y = 5, .width = 1, .height = 20 }, accent);
        try ref.end();
        try testing.expectEqualSlices(u8, b, a);
        try testing.expectEqualDeep(usage, r.usage());
        // Hidden preedit caret still has an explicit candidate anchor.
        const hidden = try r.begin(actual, viewport);
        try hidden.clear(bg);
        const hidden_rect = try field.drawVisual(try hidden.canvas(), p, .{ .line = value, .anchor = .{ .byte = 3 }, .show_caret = false, .composition = .{ 0, 3 } }, &scroll);
        try hidden.end();
        try testing.expectEqual(rect, hidden_rect);
        try testing.expectEqualDeep(usage, r.usage());
    }
}

test "intrinsic colour uses the same retained cache and is never tinted as alpha" {
    const r = try render.Renderer.init(testing.allocator, .{ .limits = .{
        .max_textures = 192,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 1024 * 1024,
    } });
    defer r.deinit();
    const p = try ui.Painter.init(testing.allocator, r, .{ .font_size = 20, .primary = caret_font, .fallbacks = &.{colour_font} });
    defer p.deinit();
    var w: Workspace = .{};
    try w.init();
    const bytes = "👩‍💻";
    const value = try p.prepareVisual(&w.storage, &w.scratch, bytes, .{ .missing_carets = .interpolate });
    try testing.expect(try value.complete());
    var a: [64 * 48 * 4]u8 = undefined;
    var b: [64 * 48 * 4]u8 = undefined;
    const opts: render.Target.Options = .{ .width_px = 64, .height_px = 48, .stride_bytes = 64 * 4, .max_bytes = a.len };
    const actual = try render.Target.init(&a, opts);
    const expected = try render.Target.init(&b, opts);
    const bg: render.Rgb = .{ .red = 12, .green = 24, .blue = 36 };
    const first = try r.begin(actual, null);
    try first.clear(bg);
    try p.drawVisual(try first.canvas(), value, .{ .red = 0, .green = 0, .blue = 0 }, 4, 3);
    try first.end();
    const usage = r.usage();
    const second = try r.begin(expected, null);
    try second.clear(bg);
    try p.drawVisual(try second.canvas(), value, .{ .red = 255, .green = 255, .blue = 255 }, 4, 3);
    try second.end();
    try testing.expectEqualSlices(u8, &a, &b);
    try testing.expectEqualDeep(usage, r.usage());
    // Independent actual glyph raster in the same selected face.
    const font = try text.FontSet.initMemory(testing.allocator, .{ .primary = caret_font, .fallbacks = &.{colour_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const shaper = try text.ShapeBuffer.init(testing.allocator, 16);
    defer shaper.deinit();
    var glyphs: [8]text.Glyph = undefined;
    const run = try font.shape(shaper, .{ .codepoints = &.{ 0x1f469, 0x200d, 0x1f4bb }, .clusters = &.{ 0, 4, 7 } }, &glyphs);
    try testing.expectEqual(@as(usize, 1), run.glyphs.len);
    var raster = try font.rasterizeGlyph(testing.allocator, run.face_index, run.glyphs[0].id);
    defer raster.deinit();
    try testing.expectEqual(.rgba8, raster.format);
    const raw = raster.raster;
    try testing.expectEqual(raw.pixels.len, usage.texture_bytes);
    const view = try render.PixelView.init(raw.pixels, .{ .extent = .{ .width = raw.width, .height = raw.height }, .stride_bytes = @as(usize, raw.width) * 4, .max_bytes = raw.pixels.len, .format = .rgba8 });
    const ref = try r.begin(expected, null);
    try ref.clear(bg);
    try (try ref.canvas()).drawImage(view, .{ .destination = .{
        .x = 4 + @as(f32, @floatFromInt(raw.left)) + @as(f32, @floatFromInt(run.glyphs[0].x_offset)) / 64,
        .y = 3 + @as(f32, @floatFromInt(font.metrics().baseline)) - @as(f32, @floatFromInt(raw.top)) - @as(f32, @floatFromInt(run.glyphs[0].y_offset)) / 64,
        .width = @floatFromInt(raw.width),
        .height = @floatFromInt(raw.height),
    }, .filter = .linear });
    try ref.end();
    try testing.expectEqualSlices(u8, &a, &b);
}

test "path painter matches copied font pixels and owns its lifetime" {
    const a = testing.allocator;
    const r = try render.Renderer.init(a, .{ .limits = .{
        .max_textures = 384,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 2 * 1024 * 1024,
    } });
    defer r.deinit();
    const path = @import("test_fonts").primary_font;
    const data = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(text.max_font_bytes));
    defer a.free(data);
    const paths = try a.dupe(u8, path);
    const p = ui.Painter.initPath(a, r, .{ .font_size = 15, .scale = 1.5, .primary = paths }) catch |err| {
        a.free(paths);
        return err;
    };
    a.free(paths);
    defer p.deinit();
    const m = try ui.Painter.init(a, r, .{ .font_size = 15, .scale = 1.5, .primary = data });
    defer m.deinit();
    const phrase = "e\xcc\x81 Wattle";
    var first: [240 * 48 * 4]u8 = undefined;
    var second: [240 * 48 * 4]u8 = undefined;
    for ([_]*ui.Painter{ p, m }, [_][]u8{ &first, &second }) |painter, pixels| {
        const target = try render.Target.init(pixels, .{ .width_px = 240, .height_px = 48, .stride_bytes = 960, .max_bytes = pixels.len });
        const frame = try r.begin(target, null);
        try frame.clear(.{ .red = 15, .green = 16, .blue = 17 });
        try painter.draw(try frame.canvas(), phrase, .{ .red = 235, .green = 225, .blue = 215 }, 4, 4);
        try frame.end();
    }
    try testing.expectEqual(try p.width(phrase), try m.width(phrase));
    try testing.expectEqualSlices(u8, &first, &second);
    try testing.expectError(error.InvalidTextScale, ui.Painter.initPath(a, r, .{ .font_size = 0, .primary = path }));
    try testing.expectError(error.FontOpen, ui.Painter.initPath(a, r, .{ .font_size = 15, .primary = "/wattle/nonexistent/font.ttf" }));
}

test "retained field cache shares source caret and hit across a missing grapheme" {
    const renderer = try render.Renderer.init(testing.allocator, .{ .limits = .{
        .max_textures = 8,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 1024 * 1024,
    } });
    defer renderer.deinit();
    const painter = try ui.Painter.init(testing.allocator, renderer, .{ .font_size = 14, .scale = 1.5 });
    defer painter.deinit();
    const cache = try testing.allocator.create(ui.field_line.Cache(128));
    defer testing.allocator.destroy(cache);
    try cache.init();
    const source = "a漢e\xcc\x81";
    const line = try cache.prepare(painter, source);
    const warm = try cache.prepare(painter, source);
    try testing.expectEqual(line.generation, warm.generation);
    const display_at = try cache.displayOffset(4);
    try testing.expectEqual(@as(u32, 2), display_at);
    const caret = try warm.caret(display_at, .downstream);
    try testing.expectEqual(@as(u32, 4), (try cache.hit(painter.logicalPosition(caret.x) * 1.5)).byte);
    const cold = try cache.prepare(painter, "shorter");
    try testing.expect(cold.generation != line.generation);
    try testing.expectError(error.RetiredLayout, line.width());
    try testing.expectEqual(@as(f32, 10), ui.field_line.reveal(51, 30, 20, 0));
    try testing.expectEqual(@as(f32, 10), ui.field_line.reveal(51, 24, 20, 10));
}
