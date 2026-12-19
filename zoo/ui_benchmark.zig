//! Real shaped-text picker-like scene, separate from render-only executables.
const std = @import("std");
const harness = @import("harness");
const ui = @import("wattle_ui");
const render = @import("wattle_render");
const logical_width = 720;
const logical_height = 520;
const rounds = 200;

const Extent = struct {
    width: u32,
    height: u32,

    fn scale(self: Extent) f32 {
        return @min(@as(f32, @floatFromInt(self.width)) / logical_width, @as(f32, @floatFromInt(self.height)) / logical_height);
    }
};

fn rect(x: i32, y: i32, width: u32, height: u32) ui.Rect {
    return .{ .x = x, .y = y, .width = width, .height = height };
}

const Color = render.Rgb;
fn rgb(red: u8, green: u8, blue: u8) Color {
    return .{ .red = red, .green = green, .blue = blue };
}

fn label(canvas: ui.Canvas, painter: *ui.Painter, bytes: []const u8, color: Color, x: f32, y: f32) !void {
    try painter.draw(canvas, bytes, color, x, y);
}

fn scene(root: ui.Canvas, painter: *ui.Painter, iteration: usize) !void {
    const header = try root.child(rect(8, 8, 704, 30));
    try header.fill(rgb(29, 33, 43));
    try label(header, painter, "Wattle • Applications and windows", rgb(235, 235, 240), 12, 5);
    const field: ui.TextField = .{ .bounds = rect(8, 46, 704, 36) };
    try field.draw(root, painter, .{ .committed = "aéλ", .display = "ignored", .preedit = "é漢字", .cursor = .{ 5, 2 } });
    const labels = [_][]const u8{
        "Terminal",          "Web browser",        "Files",        "Text editor",
        "Display settings",  "Network monitor",    "Audio mixer",  "Calendar",
        "Clipboard history", "System information", "Build output",
        "Font preview λ",
        "Image viewer",      "Power options",
    };
    const bounds = rect(8, 90, 704, 27 * labels.len);
    const rows = try ui.RowLayout.init(bounds, 27, 0);
    const panel = try root.child(bounds);
    for (labels, 0..) |bytes, index| {
        const slot = rows.row(index) orelse return error.InvalidGeometry;
        const row = try panel.child(slot);
        const enabled = index != 10;
        try row.fill(if (index == iteration % labels.len and enabled) rgb(56, 66, 83) else rgb(30, 34, 44));
        const caption = try row.child(rect(8, 0, slot.width - 28, slot.height));
        try label(caption, painter, bytes, if (enabled) rgb(226, 231, 241) else rgb(122, 129, 145), 2, 4);
        if (index == labels.len - 1) try label(row, painter, ">", rgb(185, 195, 215), @floatFromInt(slot.width - 20), 4);
    }
    const footer = try root.child(rect(8, 476, 704, 40));
    const body = "A bounded native UI keeps its application state and presentation outside the renderer. Shaped text wraps through inherited clipping.";
    try painter.drawWrapped(footer, body, rgb(190, 192, 202), 4, 2, 520, 40);
}

const Drawing = struct {
    renderer: *render.Renderer,
    painter: *ui.Painter,
    target: render.Target,
    viewport: render.Viewport,

    /// Report exact renderer-owned glyph payload.
    pub fn payload(self: Drawing) ?usize {
        return self.renderer.usage().texture_bytes;
    }

    /// Draw a complete synchronous UI frame.
    pub fn draw(self: Drawing, iteration: usize) !void {
        const frame = try self.renderer.begin(self.target, self.viewport);
        errdefer frame.abort() catch |err| std.log.err("benchmark frame abort failed: {t}", .{err});
        try frame.clear(rgb(18, 18, 24));
        try scene(try frame.canvas(), self.painter, iteration);
        try frame.end();
    }
};

fn exercise(tracker: *harness.Tracker, allocator: std.mem.Allocator, extent: Extent) !void {
    const pixels = try allocator.alloc(u8, @as(usize, extent.width) * extent.height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    const target = try render.Target.init(pixels, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = pixels.len });
    const renderer = try render.Renderer.init(allocator, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 4 * 1024 * 1024,
    } });
    defer renderer.deinit();
    const painter = try ui.Painter.init(allocator, renderer, .{ .font_size = 16, .scale = extent.scale() });
    defer painter.deinit();
    try harness.measure(Drawing, tracker, pixels, rounds, .{
        .renderer = renderer,
        .painter = painter,
        .target = target,
        .viewport = try render.Viewport.fit(target, .{ .width = logical_width, .height = logical_height }),
    });
}

/// Run one finite UI scene in the existing fresh-process measurement protocol.
pub fn main() !void {
    var tracker: harness.Tracker = .{ .backing = std.heap.smp_allocator };
    try harness.stage("cold", &tracker, 0);
    const extent: Extent = switch (try harness.readByte()) {
        't' => .{ .width = 720, .height = 520 },
        'v' => .{ .width = 900, .height = 650 },
        else => return error.Scenario,
    };
    try exercise(&tracker, tracker.allocator(), extent);
    try harness.stage("released", &tracker, 0);
    if (try harness.readByte() != 'q') return error.Protocol;
}
