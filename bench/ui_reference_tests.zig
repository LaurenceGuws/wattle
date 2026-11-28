const std = @import("std");
const legacy = @import("wattle");
const ui = @import("wattle_ui");
const render = @import("wattle_render");

test "native UI exports the exact renderer types and preserves measured legacy text geometry" {
    comptime {
        std.debug.assert(ui.Canvas == render.Canvas);
        std.debug.assert(ui.Rect == render.Rect);
        std.debug.assert(ui.Rgb == render.Rgb);
    }
    const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 1024 * 1024,
    } });
    defer renderer.deinit();
    const surface = legacy.sdl.SDL_CreateSurface(720, 520, legacy.sdl.SDL_PIXELFORMAT_XRGB8888) orelse return error.ReferenceSurface;
    defer legacy.sdl.SDL_DestroySurface(surface);
    const reference = legacy.sdl.SDL_CreateSoftwareRenderer(surface) orelse return error.ReferenceRenderer;
    defer legacy.sdl.SDL_DestroyRenderer(reference);
    const field: ui.TextField = .{ .bounds = .{ .x = 8, .y = 46, .width = 704, .height = 36 } };
    const old_field: legacy.TextField = .{ .bounds = .{ .x = 8, .y = 46, .w = 704, .h = 36 } };
    const long: [700]u8 = @splat('W');
    const labels = [_][]const u8{ "", "Search applications   ·   Tab: windows", "aéλ漢", "AV fi office", "مرحبا", "one\ttwo", &long };
    for ([_]f32{ 1, 1.25, 1.5, 1.6, 1.75, 2 }) |scale| {
        const painter = try ui.Painter.init(std.testing.allocator, renderer, .{ .font_size = 16, .scale = scale });
        defer painter.deinit();
        var old = try legacy.Painter.initScaled(std.testing.allocator, reference, 16, scale);
        defer old.deinit();
        for (labels) |label| {
            try std.testing.expectEqual(try old.width(label), try painter.width(label));
            const a = try field.caret(painter, label);
            const b = try old_field.caret(&old, label);
            try std.testing.expectEqual(@as(f64, b.x), a.x);
            try std.testing.expectEqual(@as(f64, b.y), a.y);
            try std.testing.expectEqual(@as(f64, b.w), a.width);
            try std.testing.expectEqual(@as(f64, b.h), a.height);
        }
    }
}
