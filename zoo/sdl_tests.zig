//! Independent tiny raster expectations for the benchmark-only SDL lanes.
const std = @import("std");
const render = @import("wattle_render");
const sdl = @import("sdl_reference");

test "SDL reference owns real colour and coverage textures with clipped nearest drawing" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 8, .height = 4 };
    const owner = try sdl.Renderer.init(allocator, extent, .{
        .max_textures = 2,
        .max_texture_bytes = 64,
        .max_total_texture_bytes = 64,
    }, if (@import("selection").sdl == .vulkan) .vulkan else .software);
    defer owner.deinit();
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255, 0, 0, 255, 255 }, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 8,
        .max_bytes = 8,
        .format = .rgba8,
    });
    const texture = try owner.createStreamingTexture(source);
    const coverage = try render.PixelView.init(&.{255}, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 1,
        .max_bytes = 1,
        .format = .alpha8,
    });
    const mask = try owner.createTexture(coverage);
    const ink: render.Rgb = .{ .red = 11, .green = 22, .blue = 33 };
    const frame = try owner.begin(null);
    errdefer frame.abort() catch |err| std.debug.panic("SDL proof abort: {t}", .{err});
    try frame.clear(ink);
    const root = try frame.canvas();
    const child = try root.child(.{ .x = 1, .y = 1, .width = 4, .height = 2 });
    try child.drawTexture(texture, .{
        .destination = .{ .x = -1, .y = 0, .width = 4, .height = 2 },
        .filter = .nearest,
    });
    try root.drawTextureMask(mask, .{
        .destination = .{ .x = 6, .y = 0, .width = 1, .height = 1 },
        .filter = .nearest,
    }, .{ .red = 77, .green = 155, .blue = 233 });
    try frame.end();
    var bytes: [4 * 35 + 3]u8 = @splat(0x4b);
    const target = try render.Target.init(&bytes, .{
        .width_px = 8,
        .height_px = 4,
        .stride_bytes = 35,
        .max_bytes = 140,
    });
    try owner.capture(target);
    for (0..4) |y| {
        for (0..8) |x| {
            const expected: [4]u8 = if (x == 6 and y == 0) .{ 233, 155, 77, 0 } else if ((y == 1 or y == 2) and x == 1) .{ 0, 0, 255, 0 } else if ((y == 1 or y == 2) and (x == 2 or x == 3)) .{ 255, 0, 0, 0 } else .{ 33, 22, 11, 0 };
            try std.testing.expectEqualSlices(u8, &expected, bytes[y * 35 + x * 4 ..][0..4]);
        }
        try std.testing.expectEqualSlices(u8, &.{ 0x4b, 0x4b, 0x4b }, bytes[y * 35 + 32 ..][0..3]);
    }
    try std.testing.expectEqualSlices(u8, &.{ 0x4b, 0x4b, 0x4b }, bytes[140..]);
    try std.testing.expectError(error.StaleFrame, root.fill(ink));
    try owner.destroyTexture(texture);
    try std.testing.expectError(error.StaleTexture, owner.destroyTexture(texture));
    try owner.destroyTexture(mask);
    try std.testing.expectEqual(@as(u32, 0), owner.usage().textures);
}
