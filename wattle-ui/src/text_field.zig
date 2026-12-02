//! Concrete append-only search presentation. The application owns editing,
//! matching, focus and IME protocol state. This value owns only geometry;
//! committed text, placeholder/error text and preedit are frame-local borrows.
const std = @import("std");
const render = @import("wattle_render");
const visual = @import("wattle_text_visual");
const Canvas = render.Canvas;
const Painter = @import("text.zig").Painter;

/// Borrowed search field presentation with caller-owned editor state.
pub const TextField = struct {
    bounds: render.Rect,

    const text_x = 3;
    const text_y = 5;
    const caret_height = 20;
    const underline_y = 27;
    const accent: render.Rgb = .{ .red = 130, .green = 190, .blue = 255 };

    /// Frame-local display, committed text, and UTF-8 composition byte offsets.
    pub const Content = struct {
        committed: []const u8,
        display: []const u8,
        preedit: []const u8 = "",
        cursor: [2]i32 = .{ -1, -1 },
    };

    fn contentBounds(self: TextField) !render.Rect {
        try self.bounds.validate();
        if (self.bounds.width < 24 or self.bounds.height < 30) return error.InvalidGeometry;
        return .{ .x = 9, .y = 1, .width = self.bounds.width - 20, .height = self.bounds.height - 2 };
    }

    /// The committed caret anchors candidate-window geometry. This is
    /// logical UI geometry, never a Wayland request or an editing decision.
    pub fn caret(self: TextField, painter: *Painter, committed: []const u8) !render.FractionalRect {
        const content = try self.contentBounds();
        const start: f32 = @floatFromInt(@as(i64, self.bounds.x) + content.x + text_x);
        const end: f32 = @floatFromInt(@as(i64, self.bounds.x) + content.x + content.width - 1);
        return .{
            .x = @min(end, start + try painter.width(committed)),
            .y = @floatFromInt(@as(i64, self.bounds.y) + content.y + text_y),
            .width = 1,
            .height = caret_height,
        };
    }

    /// Explicit logical caret affinity in the prepared displayed value.
    pub const Caret = struct { byte: u32, affinity: visual.Affinity = .downstream };

    /// Frame-local visual presentation. The caller supplies already
    /// projected display offsets, not committed or IME protocol offsets.
    pub const VisualContent = struct {
        line: visual.Line,
        anchor: Caret,
        show_caret: bool = true,
        selection: ?[2]u32 = null,
        composition: ?[2]u32 = null,
    };

    /// Draw a prepared field and return the exact root-logical candidate
    /// anchor. Scroll is caller-owned and published only on success.
    /// Selection and composition use the same shaped visual intervals.
    pub fn drawVisual(self: TextField, root: Canvas, painter: *Painter, value: VisualContent, scroll: *f32) !render.FractionalRect {
        return self.drawVisualWith(Painter, root, painter, value, scroll);
    }

    /// The same retained field composition for an exact painter/canvas pair.
    pub fn drawVisualWith(self: TextField, comptime PainterType: type, root: PainterType.Canvas, painter: *PainterType, value: VisualContent, scroll: *f32) !render.FractionalRect {
        const bounds = try self.contentBounds();
        try painter.validateCanvas(root);
        try painter.validateVisual(value.line);
        if (!std.math.isFinite(scroll.*)) return error.InvalidGeometry;
        const advance = painter.logicalPosition(try value.line.width());
        const caret_x = painter.logicalPosition((try value.line.caret(value.anchor.byte, value.anchor.affinity)).x);
        var selection_space: [visual.max_runs]visual.Interval = undefined;
        var composition_space: [visual.max_runs]visual.Interval = undefined;
        const selection = if (value.selection) |range| try value.line.selection(range[0], range[1], &selection_space) else selection_space[0..0];
        const composition = if (value.composition) |range| try value.line.selection(range[0], range[1], &composition_space) else composition_space[0..0];
        const available: f32 = @floatFromInt(bounds.width - text_x);
        const max_scroll = @max(0, advance + 1 - available);
        var next = std.math.clamp(scroll.*, 0, max_scroll);
        if (caret_x < next) next = caret_x;
        if (caret_x + 1 > next + available) next = caret_x + 1 - available;
        next = std.math.clamp(next, 0, max_scroll);
        const panel = try root.child(self.bounds);
        try panel.fill(.{ .red = 30, .green = 31, .blue = 39 });
        const content = try panel.child(bounds);
        const x = text_x - next;
        for (selection) |interval| {
            const left = painter.logicalPosition(interval.left);
            const right = painter.logicalPosition(interval.right);
            try content.fillFractionalRect(.{ .x = x + left, .y = text_y, .width = right - left, .height = caret_height }, .{ .red = 64, .green = 92, .blue = 134 });
        }
        try painter.drawVisual(content, value.line, .{ .red = 235, .green = 235, .blue = 240 }, x, text_y);
        for (composition) |interval| {
            const left = painter.logicalPosition(interval.left);
            const right = painter.logicalPosition(interval.right);
            try content.fillFractionalRect(.{ .x = x + left, .y = underline_y, .width = right - left, .height = 1 }, accent);
        }
        if (value.show_caret) try content.fillFractionalRect(.{ .x = x + caret_x, .y = text_y, .width = 1, .height = caret_height }, accent);
        scroll.* = next;
        return .{
            .x = @as(f64, @floatFromInt(@as(i64, self.bounds.x) + bounds.x)) + x + caret_x,
            .y = @floatFromInt(@as(i64, self.bounds.y) + bounds.y + text_y),
            .width = 1,
            .height = caret_height,
        };
    }

    fn boundary(bytes: []const u8, offset: i32) bool {
        if (offset < 0 or offset > bytes.len) return false;
        return offset == bytes.len or bytes[@intCast(offset)] & 0xc0 != 0x80;
    }

    /// Paint one field through inherited Canvas clips.
    pub fn draw(self: TextField, root: Canvas, painter: *Painter, value: Content) !void {
        try self.drawWith(Painter, root, painter, value);
    }

    /// Compose through the exact canvas of a specialized painter.
    pub fn drawWith(self: TextField, comptime PainterType: type, root: PainterType.Canvas, painter: *PainterType, value: Content) !void {
        const content_bounds = try self.contentBounds();
        try painter.validateCanvas(root);
        const panel = try root.child(self.bounds);
        try panel.fill(.{ .red = 30, .green = 31, .blue = 39 });
        const content = try panel.child(content_bounds);
        try painter.draw(content, if (value.preedit.len == 0) value.display else value.committed, .{ .red = 235, .green = 235, .blue = 240 }, text_x, text_y);
        if (value.preedit.len == 0) return;
        const x = text_x + try painter.width(value.committed);
        try painter.draw(content, value.preedit, accent, x, text_y);
        try content.fillFractionalRect(.{ .x = x, .y = underline_y, .width = try painter.width(value.preedit), .height = 1 }, accent);
        const cursor = value.cursor;
        // The editor already checks these byte boundaries. Refuse to slice
        // malformed presentation facts too, without changing editor state.
        if (!boundary(value.preedit, cursor[0]) or !boundary(value.preedit, cursor[1])) return;
        const left = x + try painter.width(value.preedit[0..@intCast(@min(cursor[0], cursor[1]))]);
        const right = x + try painter.width(value.preedit[0..@intCast(@max(cursor[0], cursor[1]))]);
        const collapsed = left == right;
        try content.fillFractionalRect(.{ .x = left, .y = if (collapsed) text_y else underline_y + 1, .width = @max(1, right - left), .height = if (collapsed) caret_height else 2 }, accent);
    }
};

test "native committed and composition presentation matches direct drawing at six densities" {
    const testing = std.testing;
    const field: TextField = .{ .bounds = .{ .x = 8, .y = 46, .width = 704, .height = 36 } };
    for ([_]i32{ 0, 2, 5, 8 }) |offset| try testing.expect(TextField.boundary("é漢字", offset));
    for ([_]i32{ -1, 1, 3, 4, 6, 7, 9 }) |offset| try testing.expect(!TextField.boundary("é漢字", offset));
    const Reference = struct {
        fn draw(root: render.Canvas, painter: *Painter, value: TextField.Content) !void {
            try root.fillRect(.{ .x = 8, .y = 46, .width = 704, .height = 36 }, .{ .red = 30, .green = 31, .blue = 39 });
            const clip = try root.child(.{ .x = 17, .y = 47, .width = 684, .height = 34 });
            try painter.draw(clip, if (value.preedit.len == 0) value.display else value.committed, .{ .red = 235, .green = 235, .blue = 240 }, 3, 5);
            if (value.preedit.len == 0) return;
            const x = 3 + try painter.width(value.committed);
            const accent: render.Rgb = .{ .red = 130, .green = 190, .blue = 255 };
            try painter.draw(clip, value.preedit, accent, x, 5);
            try clip.fillFractionalRect(.{ .x = x, .y = 27, .width = try painter.width(value.preedit), .height = 1 }, accent);
            const cursor = value.cursor;
            if (cursor[0] >= 0 and cursor[1] >= 0 and cursor[0] <= value.preedit.len and cursor[1] <= value.preedit.len) {
                const left = x + try painter.width(value.preedit[0..@intCast(@min(cursor[0], cursor[1]))]);
                const right = x + try painter.width(value.preedit[0..@intCast(@max(cursor[0], cursor[1]))]);
                try clip.fillFractionalRect(.{ .x = left, .y = if (left == right) 5 else 28, .width = @max(1, right - left), .height = if (left == right) 20 else 2 }, accent);
            }
        }
        fn paint(renderer: *render.Renderer, target: render.Target, viewport: render.Viewport, painter: *Painter, value: TextField.Content, direct: bool) !void {
            const frame = try renderer.begin(target, viewport);
            errdefer frame.abort() catch |err| std.log.err("fixture frame abort failed: {t}", .{err});
            try frame.clear(.{ .red = 18, .green = 18, .blue = 24 });
            const root = try frame.canvas();
            if (direct) try draw(root, painter, value) else try field.draw(root, painter, value);
            try frame.end();
        }
    };
    const long: [180]u8 = @splat('W');
    const cases = [_]TextField.Content{
        .{ .committed = "", .display = "Search applications   ·   Tab: windows" },
        .{ .committed = "", .display = "Windows unavailable: Backend error  ·  Tab: applications" },
        .{ .committed = "aéλ漢", .display = "aéλ漢" },
        .{ .committed = &long, .display = &long },
        .{ .committed = "abc", .display = "ignored", .preedit = "é漢字" },
        .{ .committed = "aé", .display = "ignored", .preedit = "é漢字", .cursor = .{ 2, 2 } },
        .{ .committed = "Wλ", .display = "ignored", .preedit = "é漢字", .cursor = .{ 5, 2 } },
        .{ .committed = "", .display = "placeholder", .preedit = "漢字", .cursor = .{ 0, 0 } },
        .{ .committed = &long, .display = &long, .preedit = "λ", .cursor = .{ 2, 2 } },
    };
    const renderer = try render.Renderer.init(testing.allocator, .{
        .limits = .{ .max_textures = @import("text.zig").glyph_cache_capacity, .max_texture_bytes = 1024 * 1024, .max_total_texture_bytes = 4 * 1024 * 1024 },
    });
    defer renderer.deinit();
    for ([_]u32{ 120, 150, 180, 192, 210, 240 }) |density| {
        const width = (720 * density + 60) / 120;
        const height = (520 * density + 60) / 120 + @as(u32, if (density == 192) 7 else 0);
        const stride = width * 4 + 3;
        const actual = try testing.allocator.alloc(u8, stride * height + 7);
        defer testing.allocator.free(actual);
        const expected = try testing.allocator.alloc(u8, actual.len);
        defer testing.allocator.free(expected);
        const options: render.Target.Options = .{ .width_px = width, .height_px = height, .stride_bytes = stride, .max_bytes = stride * height };
        const a = try render.Target.init(actual, options);
        const e = try render.Target.init(expected, options);
        const viewport = try render.Viewport.fit(a, .{ .width = 720, .height = 520 });
        const scale = @min(@as(f32, @floatFromInt(viewport.physical.width)) / 720, @as(f32, @floatFromInt(viewport.physical.height)) / 520);
        const painter = try Painter.init(testing.allocator, renderer, .{ .font_size = 16, .scale = scale });
        defer painter.deinit();
        for (cases) |value| {
            @memset(actual, 0x5a);
            @memset(expected, 0x5a);
            try Reference.paint(renderer, e, viewport, painter, value, true);
            try Reference.paint(renderer, a, viewport, painter, value, false);
            try testing.expectEqualSlices(u8, expected, actual);
            const caret = try field.caret(painter, value.committed);
            try testing.expectEqual(@as(f64, @min(700, 20 + try painter.width(value.committed))), caret.x);
            try testing.expectEqual(@as(f64, 52), caret.y);
            try testing.expectEqual(@as(f64, 1), caret.width);
            try testing.expectEqual(@as(f64, 20), caret.height);
            for (0..height) |y| try testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a }, actual[y * stride + width * 4 ..][0..3]);
            try testing.expectEqualSlices(u8, &(@as([7]u8, @splat(0x5a))), actual[stride * height ..]);
        }
        try testing.expectError(error.InvalidGeometry, (TextField{ .bounds = .{ .x = 0, .y = 0, .width = 23, .height = 30 } }).caret(painter, "x"));
    }
    try testing.expectEqual(@as(u32, 0), renderer.usage().textures);
}
