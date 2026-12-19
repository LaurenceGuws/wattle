//! Actual UI composition through CPU and recorded GPU frame ownership.
const std = @import("std");
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const gpu = @import("wattle_render_vulkan_frame");

fn paint(comptime Owner: type, comptime Painter: type, owner: *Owner, target: render.Target) !void {
    const painter = try Painter.init(std.testing.allocator, owner, .{ .font_size = 16, .scale = 1.25 });
    defer painter.deinit();
    const viewport: render.Viewport = .{
        .logical = .{ .width = 160, .height = 100 },
        .physical = .{ .x = 2, .y = 3, .width = 200, .height = 125 },
    };
    const frame = if (Owner == gpu.Renderer) try owner.begin(viewport) else try owner.begin(target, viewport);
    errdefer frame.abort() catch |err| std.debug.panic("proof abort: {t}", .{err});
    try frame.clear(.{ .red = 19, .green = 31, .blue = 47 });
    const canvas = try frame.canvas();
    try painter.draw(canvas, "Earlier λ glyphs", .{ .red = 241, .green = 229, .blue = 177 }, 5, 4);
    const before = owner.usage();
    try std.testing.expect(before.textures != 0);
    // CPU consumes the masks now; GPU must retain them despite logical
    // revocation and new textures for the same glyphs later in this frame.
    painter.reset();
    if (Owner == render.Renderer) {
        try std.testing.expectEqual(@as(u32, 0), owner.usage().textures);
    } else {
        try std.testing.expectEqual(before, owner.usage());
    }
    try painter.draw(canvas, "Earlier λ glyphs", .{ .red = 117, .green = 228, .blue = 245 }, 5, 25);
    const bounds: ui.Rect = .{ .x = 8, .y = 44, .width = 144, .height = 27 };
    const rows = try ui.RowLayout.init(bounds, 27, 0);
    const panel = try canvas.child(bounds);
    const slot = rows.row(0) orelse return error.InvalidGeometry;
    const row = try panel.child(slot);
    try row.fill(.{ .red = 56, .green = 66, .blue = 83 });
    const caption = try row.child(.{ .x = 8, .y = 0, .width = slot.width - 28, .height = slot.height });
    try painter.draw(caption, "Reset cache", .{ .red = 226, .green = 231, .blue = 241 }, 2, 4);
    try painter.draw(row, ">", .{ .red = 185, .green = 195, .blue = 215 }, @floatFromInt(slot.width - 20), 4);
    try frame.end();
    if (Owner == gpu.Renderer) try owner.capture(target);
}

test "actual painter reset preserves recorded glyphs and primitive row composition" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 204, .height = 131 };
    const pitch = extent.width * 4 + 7;
    const len = pitch * extent.height + 5;
    const a = try allocator.alloc(u8, len);
    defer allocator.free(a);
    const b = try allocator.alloc(u8, len);
    defer allocator.free(b);
    @memset(a, 0x56);
    @memset(b, 0x56);
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = pitch * extent.height };
    const cpu = try render.Renderer.init(allocator, .{
        .limits = .{ .max_textures = 192, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 },
    });
    defer cpu.deinit();
    const vk_owner = try gpu.Renderer.init(allocator, .{
        .extent = extent,
        .max_textures = 384,
        .max_texture_bytes = 65536,
        .max_commands = 256,
        .mapping_coordinates = 16384,
        .composite = true,
        .max_allocation_bytes = 16 * 1024 * 1024,
    });
    defer vk_owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    try paint(render.Renderer, ui.Painter, cpu, try render.Target.init(a, opts));
    try paint(gpu.Renderer, ui.PainterFor(gpu.Renderer, gpu.Canvas), vk_owner, try render.Target.init(b, opts));
    try std.testing.expectEqualSlices(u8, a, b);
}
