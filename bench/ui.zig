//! Real shaped-text picker-like scene, separate from render-only executables.
const std = @import("std");
const harness = @import("harness.zig");
const native = @import("bench_options").native;
const ui = if (native) @import("wattle_ui") else @import("wattle");
const render = if (native) @import("wattle_render") else ui.sdl;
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
    return if (native)
        .{ .x = x, .y = y, .width = width, .height = height }
    else
        .{ .x = x, .y = y, .w = @intCast(width), .h = @intCast(height) };
}

const Color = if (native) render.Rgb else [3]u8;
fn rgb(red: u8, green: u8, blue: u8) Color {
    return if (native) .{ .red = red, .green = green, .blue = blue } else .{ red, green, blue };
}

fn label(canvas: ui.Canvas, painter: *ui.Painter, bytes: []const u8, color: Color, x: f32, y: f32) !void {
    if (native) {
        try painter.draw(canvas, bytes, color, x, y);
    } else {
        try canvas.text(painter, bytes, color, x, y);
    }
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
    var menu = if (native) try ui.Menu.init(bounds, 27) else ui.Menu.init(bounds, 27);
    menu.hovered = iteration % labels.len;
    const panel = try root.child(bounds);
    for (labels, 0..) |bytes, index| {
        try menu.drawRow(panel, painter, index, .{ .label = bytes, .enabled = index != 10, .submenu = index == labels.len - 1 });
    }
    const footer = try root.child(rect(8, 476, 704, 40));
    const body = "A bounded native UI keeps its application state and presentation outside the renderer. Shaped text wraps through inherited clipping.";
    if (native) {
        try painter.drawWrapped(footer, body, rgb(190, 192, 202), 4, 2, 520, 40);
    } else {
        try footer.wrappedText(painter, body, rgb(190, 192, 202), 4, 2, 520, 40);
    }
}

const NativeDrawing = struct {
    renderer: *render.Renderer,
    painter: *ui.Painter,
    target: render.Target,
    viewport: render.Viewport,

    /// Report exact renderer-owned glyph payload.
    pub fn payload(self: NativeDrawing) ?usize {
        return self.renderer.usage().texture_bytes;
    }

    /// Draw a complete synchronous native UI frame.
    pub fn draw(self: NativeDrawing, iteration: usize) !void {
        const frame = try self.renderer.begin(self.target, self.viewport);
        errdefer frame.abort() catch |err| std.log.err("benchmark frame abort failed: {t}", .{err});
        try frame.clear(rgb(18, 18, 24));
        try scene(try frame.canvas(), self.painter, iteration);
        try frame.end();
    }
};

const SdlDrawing = struct {
    renderer: *render.SDL_Renderer,
    painter: *ui.Painter,

    /// SDL's internal retained payload is not measured by the harness.
    pub fn payload(_: SdlDrawing) ?usize {
        return null;
    }

    /// Draw and flush the equivalent legacy UI frame.
    pub fn draw(self: SdlDrawing, iteration: usize) !void {
        if (!render.SDL_SetRenderDrawColor(self.renderer, 18, 18, 24, 255) or !render.SDL_RenderClear(self.renderer)) return error.Sdl;
        try scene(try ui.Canvas.root(self.renderer, logical_width, logical_height), self.painter, iteration);
        if (!render.SDL_FlushRenderer(self.renderer)) return error.Sdl;
    }
};

fn exercise(tracker: *harness.Tracker, allocator: std.mem.Allocator, extent: Extent) !void {
    const pixels = try allocator.alloc(u8, @as(usize, extent.width) * extent.height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    if (native) {
        const target = try render.Target.init(pixels, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = pixels.len });
        const renderer = try render.Renderer.init(allocator, .{ .limits = .{
            .max_textures = ui.glyph_cache_capacity,
            .max_texture_bytes = 65536,
            .max_total_texture_bytes = 4 * 1024 * 1024,
        } });
        defer renderer.deinit();
        const painter = try ui.Painter.init(allocator, renderer, .{ .font_size = 16, .scale = extent.scale() });
        defer painter.deinit();
        try harness.measure(NativeDrawing, tracker, pixels, rounds, .{
            .renderer = renderer,
            .painter = painter,
            .target = target,
            .viewport = try render.Viewport.fit(target, .{ .width = logical_width, .height = logical_height }),
        });
    } else {
        if (render.SDL_GetVersion() != 3004012) return error.Version;
        const surface = render.SDL_CreateSurfaceFrom(@intCast(extent.width), @intCast(extent.height), render.SDL_PIXELFORMAT_XRGB8888, pixels.ptr, @intCast(extent.width * 4)) orelse return error.Surface;
        defer render.SDL_DestroySurface(surface);
        const renderer = render.SDL_CreateSoftwareRenderer(surface) orelse return error.Renderer;
        defer render.SDL_DestroyRenderer(renderer);
        if (!render.SDL_SetRenderLogicalPresentation(renderer, logical_width, logical_height, render.SDL_LOGICAL_PRESENTATION_LETTERBOX)) return error.Sdl;
        var painter = try ui.Painter.initScaled(allocator, renderer, 16, extent.scale());
        defer painter.deinit();
        try harness.measure(SdlDrawing, tracker, pixels, rounds, .{ .renderer = renderer, .painter = &painter });
    }
}

/// Run one finite UI scene in the existing fresh-process measurement protocol.
pub fn main() !void {
    var tracker: harness.Tracker = .{};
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
