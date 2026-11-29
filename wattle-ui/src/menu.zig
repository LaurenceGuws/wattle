//! Concrete vertical menu: one logical rectangle, row geometry and navigation.
//! Rows and action authority belong to the caller. Draw borrows one frame's
//! Canvas and label; the menu never retains text, protocol IDs or resources.
const std = @import("std");
const render = @import("wattle_render");
const Canvas = render.Canvas;
const Rect = render.Rect;
const Painter = @import("text.zig").Painter;
const RowLayout = @import("row_layout.zig").RowLayout;

/// Concrete menu geometry and navigation without owning action authority.
pub const Menu = struct {
    layout: RowLayout,
    hovered: ?usize = null,

    /// Non-wrapping keyboard movement.
    pub const Direction = enum { up, down };
    /// Borrowed visual row facts, not an action or retained label.
    pub const Row = struct {
        label: []const u8,
        enabled: bool = true,
        submenu: bool = false,
    };

    /// Fixed logical menu geometry, including the existing label/arrow space.
    /// Zero rows are valid; the caller bounds row count before construction.
    pub fn init(bounds: Rect, row_height: u16) !Menu {
        if (bounds.width < 28) return error.InvalidGeometry;
        return .{ .layout = try RowLayout.init(bounds, row_height, 0) };
    }

    /// Return the candidate row at a half-open logical point.
    pub fn at(self: Menu, x: f32, y: f32) ?usize {
        return self.layout.at(x, y);
    }

    /// Only a changed pointer target needs a redraw.
    pub fn hover(self: *Menu, x: f32, y: f32) bool {
        const next = self.at(x, y);
        if (next == self.hovered) return false;
        self.hovered = next;
        return true;
    }

    /// Preserve non-wrapping navigation, including disabled rows. Activation
    /// is a candidate row index; the application checks its authoritative row.
    pub fn move(self: *Menu, direction: Direction) bool {
        const rows = self.layout.count();
        if (rows == 0) return false;
        self.hovered = if (self.hovered) |current|
            switch (direction) {
                .up => current -| 1,
                .down => @min(rows - 1, current +| 1),
            }
        else if (direction == .up) rows - 1 else 0;
        return true;
    }

    /// Return the hovered row, or the first row when navigation is absent.
    pub fn selected(self: Menu) ?usize {
        const index = self.hovered orelse 0;
        return if (index < self.layout.count()) index else null;
    }

    /// A single concrete row, not a retained widget object. The caller owns
    /// the row data and decides whether the resulting choice is actionable.
    pub fn drawRow(self: Menu, panel: Canvas, painter: *Painter, index: usize, item: Row) !void {
        try self.drawRowWith(Painter, panel, painter, index, item);
    }

    /// Compose through the exact canvas of a specialized painter.
    pub fn drawRowWith(self: Menu, comptime PainterType: type, panel: PainterType.Canvas, painter: *PainterType, index: usize, item: Row) !void {
        const bounds = self.layout.row(index) orelse return error.MenuRowOutOfBounds;
        try painter.validateCanvas(panel);
        const row = try panel.child(bounds);
        try row.fill(if (self.hovered == index and item.enabled) .{ .red = 56, .green = 66, .blue = 83 } else .{ .red = 30, .green = 34, .blue = 44 });
        const label = try row.child(.{ .x = 8, .y = 0, .width = bounds.width - 28, .height = bounds.height });
        try painter.draw(label, item.label, if (item.enabled) .{ .red = 226, .green = 231, .blue = 241 } else .{ .red = 122, .green = 129, .blue = 145 }, 2, 4);
        if (item.submenu) try painter.draw(row, ">", .{ .red = 185, .green = 195, .blue = 215 }, @floatFromInt(bounds.width - 20), 4);
    }
};

test "menu row geometry and navigation share half-open bounds" {
    var menu = try Menu.init(.{ .x = 398, .y = 42, .width = 306, .height = 27 * 12 }, 27);
    for (0..menu.layout.count()) |index| {
        const row = menu.layout.row(index).?;
        const top: f32 = @floatFromInt(menu.layout.bounds.y + row.y);
        try std.testing.expectEqual(@as(?usize, index), menu.at(398, top));
        try std.testing.expectEqual(@as(?usize, index), menu.at(703.75, top + 26.75));
        try std.testing.expect(menu.at(398, top - 0.25) != index);
        try std.testing.expect(menu.at(398, top + 27) != index);
        try std.testing.expect(menu.at(704, top) == null);
    }
    try std.testing.expectEqual(@as(?Rect, null), menu.layout.row(12));
    try std.testing.expectEqual(@as(?usize, null), menu.at(398, std.math.nan(f32)));
    try std.testing.expectEqual(@as(?usize, null), menu.at(398, std.math.inf(f32)));
    try std.testing.expectEqual(@as(?usize, 0), menu.selected());
    try std.testing.expect(menu.move(.up));
    try std.testing.expectEqual(@as(?usize, 11), menu.selected());
    try std.testing.expect(menu.move(.down));
    try std.testing.expectEqual(@as(?usize, 11), menu.selected());
    try std.testing.expect(menu.hover(420, 42));
    try std.testing.expect(!menu.hover(420, 42));
    try std.testing.expect(menu.move(.up));
    try std.testing.expectEqual(@as(?usize, 0), menu.selected());
    try std.testing.expect(menu.hover(300, 42));
    try std.testing.expectEqual(@as(?usize, null), menu.hovered);
    try std.testing.expectEqual(@as(?usize, 0), menu.selected());
    menu = try Menu.init(.{ .x = 0, .y = 0, .width = 306, .height = 0 }, 27);
    try std.testing.expect(!menu.move(.down));
    try std.testing.expectEqual(@as(?usize, null), menu.selected());
    try std.testing.expectEqual(@as(?usize, null), menu.at(0, 0));
}

test "native menu paints enabled and disabled row state through the exact inherited clip" {
    const renderer = try render.Renderer.init(std.testing.allocator, .{
        .limits = .{ .max_textures = @import("text.zig").glyph_cache_capacity, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 },
    });
    defer renderer.deinit();
    const painter = try Painter.init(std.testing.allocator, renderer, .{ .font_size = 16 });
    defer painter.deinit();
    var pixels: [80 * 64 * 4]u8 = @splat(0);
    const target = try render.Target.init(&pixels, .{ .width_px = 80, .height_px = 64, .stride_bytes = 80 * 4, .max_bytes = pixels.len });
    const frame = try renderer.begin(target, null);
    const root = try frame.canvas();
    const panel = try root.child(.{ .x = 4, .y = 3, .width = 72, .height = 54 });
    var menu = try Menu.init(.{ .x = 4, .y = 3, .width = 72, .height = 54 }, 27);
    try std.testing.expect(menu.hover(5, 4));
    try menu.drawRow(panel, painter, 0, .{ .label = "Test", .submenu = true });
    try menu.drawRow(panel, painter, 1, .{ .label = "Off", .enabled = false });
    try std.testing.expectError(error.MenuRowOutOfBounds, menu.drawRow(panel, painter, 2, .{ .label = "missing" }));
    const endian = @import("builtin").cpu.arch.endian();
    try std.testing.expectEqual(@as(u32, 0x00384253), std.mem.readInt(u32, pixels[(3 * 80 + 4) * 4 ..][0..4], endian));
    try std.testing.expectEqual(@as(u32, 0x001e222c), std.mem.readInt(u32, pixels[(30 * 80 + 4) * 4 ..][0..4], endian));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, pixels[0..4], endian));
    var ink: usize = 0;
    for (3..57) |y| for (4..76) |x| {
        const word = std.mem.readInt(u32, pixels[(y * 80 + x) * 4 ..][0..4], endian);
        if (word != 0x00384253 and word != 0x001e222c) ink += 1;
    };
    try std.testing.expect(ink > 20);
    try frame.end();
}
