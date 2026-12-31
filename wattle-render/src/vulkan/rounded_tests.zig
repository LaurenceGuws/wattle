//! Independent GPU process: exact rounded coverage, logical/physical
//! clipping, mixed painter order, preserve, refusal and resize.
const std = @import("std");
const render = @import("wattle_render");
const gpu = @import("frame");
const compute = @import("proof_selection").compute;

const ink: render.Rgb = .{ .red = 191, .green = 137, .blue = 229 };
const background: render.Rgb = .{ .red = 17, .green = 49, .blue = 81 };

// zig-audit: acknowledge anytype
// reason: Identical test scene uses the exact CPU and Vulkan canvas types.
fn scene(canvas: anytype, density_index: usize) !void {
    try canvas.roundedRect(.{ .x = 1.25, .y = 3.5, .width = 44, .height = 26 }, .{ .radius = 13, .color = ink, .opacity = 128 });
    try canvas.roundedRect(.{ .x = 39, .y = 8, .width = 34, .height = 22 }, .{ .radius = 4, .stroke = 1.25, .color = .{ .red = 241, .green = 61, .blue = 101 }, .opacity = 211 });
    try canvas.fillRect(.{ .x = 2, .y = 18, .width = 21, .height = 3 }, background);
    const clip = try canvas.child(.{ .x = 9, .y = 6, .width = 49, .height = 31 });
    try clip.roundedRect(.{ .x = -14.5, .y = -9.25, .width = 56.5, .height = 30.5 }, .{ .radius = 11, .corner_style = .continuous, .stroke = 2, .color = .{ .red = 7, .green = 243, .blue = 79 }, .opacity = 97 });
    try clip.roundedRect(.{ .x = 18.375, .y = 17.25, .width = 28.5, .height = 24.75 }, .{ .radius = 5.5, .corner_style = .continuous, .color = background });
    try canvas.roundedRect(.{ .x = 45.5, .y = 33.5, .width = 21.25, .height = 11.5 }, .{ .radius = 300, .stroke = if (density_index % 2 == 0) 20 else 0.5, .color = ink });
    try canvas.roundedRect(.{ .x = -0.5, .y = 44, .width = 9.5, .height = 8.25 }, .{ .radius = 0, .color = ink });
    try canvas.roundedRect(.{ .x = 67, .y = 45, .width = 7, .height = 8 }, .{ .radius = 3, .color = ink, .opacity = 0 });
}

test "rounded-only GPU owner exactly matches CPU at six densities without a texture" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 162, .height = 118 };
    const owner = try gpu.Renderer.init(allocator, .{
        .extent = extent,
        .max_commands = 16,
        .composite = true,
        .rounded_geometry = true,
        .compute_tiles = compute,
        .max_allocation_bytes = 8 * 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    var expected: [162 * 118 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const opt: render.Target.Options = .{ .width_px = 162, .height_px = 118, .stride_bytes = 162 * 4, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, opt);
    const target = try render.Target.init(&actual, opt);
    for ([_]u32{ 120, 150, 180, 192, 210, 240 }, 0..) |density, i| {
        const viewport: render.Viewport = .{ .logical = .{ .width = 76, .height = 54 }, .physical = .{ .x = 3, .y = 2, .width = (76 * density + 60) / 120, .height = (54 * density + 60) / 120 } };
        const reference = try render.Canvas.rootMapped(cpu, viewport);
        const frame = try owner.begin(viewport);
        try frame.clear(background);
        try cpu.clear(background);
        try scene(reference, i);
        try scene(try frame.canvas(), i);
        const token = try frame.submit();
        try std.testing.expectError(error.GpuBusy, owner.capture(target));
        try token.wait();
        try owner.capture(target);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
        const p = try owner.begin(viewport);
        try p.preserve();
        const rect: render.FractionalRect = .{ .x = 11.5, .y = 18.25, .width = 31.5, .height = 19.75 };
        const style: render.RoundedPaint = .{ .radius = 8, .stroke = 1.25, .color = ink, .opacity = 103 };
        try (try p.canvas()).roundedRect(rect, style);
        try reference.roundedRect(rect, style);
        try p.end();
        try owner.capture(target);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
    }
    // Exercise 60-bit ellipse products near the actual diagonal boundary,
    // without allocating a 4096-square target or clipping away the curve.
    const large = try owner.begin(null);
    try large.clear(background);
    try cpu.clear(background);
    const large_rect: render.FractionalRect = .{ .x = -600, .y = -600, .width = 4096, .height = 4096 };
    const large_style: render.RoundedPaint = .{ .radius = 2048, .stroke = 1, .color = ink, .opacity = 177 };
    try (try large.canvas()).roundedRect(large_rect, large_style);
    try (try render.Canvas.root(cpu)).roundedRect(large_rect, large_style);
    try large.end();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    const continuous = try owner.begin(null);
    try continuous.clear(background);
    try cpu.clear(background);
    var continuous_style = large_style;
    continuous_style.corner_style = .continuous;
    const continuous_rect: render.FractionalRect = .{ .x = -325, .y = -325, .width = 4096, .height = 4096 };
    try (try continuous.canvas()).roundedRect(continuous_rect, continuous_style);
    try (try render.Canvas.root(cpu)).roundedRect(continuous_rect, continuous_style);
    try continuous.end();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try std.testing.expectEqual(@as(u32, 0), owner.usage().textures);
    const info = owner.info();
    try std.testing.expectEqual(@as(u64, 0), info.texture_bytes);
    const rejected = try owner.begin(null);
    try rejected.preserve();
    const c = try rejected.canvas();
    try std.testing.expectError(error.InvalidGeometry, c.roundedRect(.{ .x = 1, .y = 1, .width = 4, .height = 4 }, .{ .radius = std.math.nan(f64), .color = ink }));
    try std.testing.expectError(error.InvalidGeometry, c.roundedRect(.{ .x = -100, .y = -100, .width = 4, .height = 4 }, .{ .radius = 4, .stroke = -1, .color = ink }));
    try c.roundedRect(.{ .x = 7, .y = 6, .width = 22, .height = 20 }, .{ .radius = 6, .color = ink });
    try rejected.abort();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try owner.resize(.{ .width = 81, .height = 59 });
    const fresh = try owner.begin(null);
    try std.testing.expectError(error.ImageUnavailable, fresh.preserve());
    try fresh.clear(background);
    const rect: render.FractionalRect = .{ .x = 2, .y = 2, .width = 44, .height = 26 };
    const style: render.RoundedPaint = .{ .radius = 13, .color = ink, .opacity = 128 };
    try (try fresh.canvas()).roundedRect(rect, style);
    try fresh.end();
    var new_expected: [81 * 59 * 4]u8 = undefined;
    var new_actual: [new_expected.len]u8 = undefined;
    const resized_opt: render.Target.Options = .{ .width_px = 81, .height_px = 59, .stride_bytes = 324, .max_bytes = new_expected.len };
    const new_cpu = try render.Target.init(&new_expected, resized_opt);
    try new_cpu.clear(background);
    try (try render.Canvas.root(new_cpu)).roundedRect(rect, style);
    try owner.capture(try render.Target.init(&new_actual, resized_opt));
    try std.testing.expectEqualSlices(u8, &new_expected, &new_actual);
}

test "rounded commands interleave with retained alpha samples and use existing capacity" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 35, .height = 33 };
    const owner = try gpu.Renderer.init(allocator, .{
        .extent = extent,
        .max_commands = 4,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 128,
        .composite = true,
        .rounded_geometry = true,
        .compute_tiles = compute,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const source = try render.PixelView.init(&.{ 17, 255, 129, 0 }, .{ .extent = .{ .width = 2, .height = 2 }, .stride_bytes = 2, .max_bytes = 4, .format = .alpha8 });
    const texture = try owner.createTexture(source);
    var expected: [35 * 33 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const opt: render.Target.Options = .{ .width_px = 35, .height_px = 33, .stride_bytes = 140, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, opt);
    const target = try render.Target.init(&actual, opt);
    const ref = try render.Canvas.root(cpu);
    const frame = try owner.begin(null);
    try frame.clear(background);
    try cpu.clear(background);
    const c = try frame.canvas();
    const sample: render.Sample = .{ .destination = .{ .x = 6.25, .y = 5.5, .width = 17, .height = 20 }, .filter = .linear, .opacity = 151 };
    try c.drawTextureMask(texture, sample, ink);
    try ref.drawMask(source, sample, ink);
    const r: render.FractionalRect = .{ .x = 8, .y = 8, .width = 24, .height = 21 };
    const style: render.RoundedPaint = .{ .radius = 10, .stroke = 2, .opacity = 173, .color = ink };
    try c.roundedRect(r, style);
    try ref.roundedRect(r, style);
    try c.drawTextureMask(texture, sample, background);
    try ref.drawMask(source, sample, background);
    try c.roundedRect(r, .{ .radius = 9, .color = background, .opacity = 81 });
    try ref.roundedRect(r, .{ .radius = 9, .color = background, .opacity = 81 });
    try std.testing.expectError(error.CommandBudget, c.roundedRect(r, style));
    try owner.destroyTexture(texture);
    try frame.end();
    try std.testing.expectError(error.StaleFrame, c.roundedRect(r, style));
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try std.testing.expectEqual(@as(u32, 0), owner.usage().textures);

    // Clear selects the ordinary pipeline even after rounded admission.
    const reset = try owner.begin(null);
    try reset.preserve();
    try (try reset.canvas()).roundedRect(r, style);
    try reset.clear(ink);
    try reset.end();
    try cpu.clear(ink);
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "rounded capability is opt in" {
    const owner = try gpu.Renderer.init(std.testing.allocator, .{
        .extent = .{ .width = 8, .height = 8 },
        .max_commands = 1,
        .composite = true,
        .mapping_coordinates = 1,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .max_allocation_bytes = 1024 * 1024,
        .compute_tiles = compute,
    });
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const frame = try owner.begin(null);
    try frame.clear(background);
    try std.testing.expectError(error.BackendUnavailable, (try frame.canvas()).roundedRect(.{ .x = 0, .y = 0, .width = 8, .height = 8 }, .{ .radius = 4, .color = ink }));
    try frame.end();
}
