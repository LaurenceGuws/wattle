//! Independent GPU lifetime for dense capacity and coordinate-storage proofs.
const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");
const support = @import("vulkan_test_support.zig");
const retire = support.retire;

test "aligned logical samples preserve clipped crop and offset viewport without axis capacity" {
    const extent: render.Extent = .{ .width = 11, .height = 9 };
    const owner = try support.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 4,
        .max_textures = 1,
        .max_texture_bytes = 64,
        .mapping_coordinates = 1,
        .composite = true,
        .max_allocation_bytes = 2 * 1024 * 1024,
    });
    defer retire(owner);
    const texture_extent: render.Extent = .{ .width = 4, .height = 4 };
    const viewport: render.Viewport = .{
        .logical = .{ .width = 7, .height = 7 },
        .physical = .{ .x = 2, .y = 1, .width = 7, .height = 7 },
    };
    const root = try render.Geometry.root(extent, viewport);
    const child: render.Rect = .{ .x = 1, .y = 2, .width = 3, .height = 3 };
    const geometry = try root.child(extent, child);
    const ink: render.Rgb = .{ .red = 47, .green = 131, .blue = 19 };
    const tint: render.Rgb = .{ .red = 7, .green = 229, .blue = 199 };
    var expected: [11 * 9 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const options: render.Target.Options = .{ .width_px = 11, .height_px = 9, .stride_bytes = 44, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, options);
    const gpu = try render.Target.init(&actual, options);
    var pixels: [64]u8 = undefined;
    for (&pixels, 0..) |*byte, index| byte.* = @truncate(index * 41 + 13);
    for ([_]render.PixelFormat{ .alpha8, .rgba8, .xrgb8888 }) |format| {
        const source = try render.PixelView.init(pixels[0 .. 16 * format.bytesPerPixel()], .{
            .extent = texture_extent,
            .stride_bytes = 4 * format.bytesPerPixel(),
            .max_bytes = pixels.len,
            .format = format,
        });
        const texture = try owner.allocateTexture(texture_extent, format);
        defer owner.destroyTexture(texture) catch |err| std.debug.panic("proof texture retirement: {t}", .{err});
        try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
        const canvas = try (try render.Canvas.rootMapped(cpu, viewport)).child(child);
        var local: render.Sample = .{
            .source = .{ .x = 1, .y = 1, .width = 3, .height = 3 },
            .destination = .{ .x = -1, .y = -1, .width = 3, .height = 3 },
            .filter = .nearest,
            .opacity = 147,
        };
        for ([_]render.Filter{ .nearest, .linear }) |filter| {
            local.filter = filter;
            try cpu.clear(ink);
            if (format == .alpha8) try canvas.drawMask(source, local, tint) else try canvas.drawImage(source, local);
            const list = try owner.beginList();
            try list.clear(ink);
            try list.sample(texture, geometry, local, tint, format == .alpha8);
            try list.submit();
            try owner.wait();
            try owner.readback(gpu);
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
        // A fractional original origin is not an aligned destination even
        // if its clipped pixel footprint happens to match. With one mapping
        // coordinate it must refuse before changing the last capture.
        const before = actual;
        local.destination.x = -0.75;
        const list = try owner.beginList();
        try list.clear(ink);
        try list.sample(texture, geometry, local, tint, format == .alpha8);
        try std.testing.expectError(error.MappingBudget, list.submit());
        try list.abort();
        try owner.readback(gpu);
        try std.testing.expectEqualSlices(u8, &before, &actual);
    }
}

test "mapped axis lane retains painter order across aligned operations and clear after overflow" {
    const extent: render.Extent = .{ .width = 6, .height = 4 };
    const owner = try support.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 8,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 12,
        .composite = true,
        .max_allocation_bytes = 2 * 1024 * 1024,
    });
    defer retire(owner);
    const source = try render.PixelView.init(&.{ 1, 71, 137, 255 }, .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 2,
        .max_bytes = 4,
        .format = .alpha8,
    });
    const texture = try owner.allocateTexture(source.extent, source.format);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    const geometry = try render.Geometry.root(extent, null);
    const ink: render.Rgb = .{ .red = 9, .green = 17, .blue = 31 };
    const tint: render.Rgb = .{ .red = 211, .green = 179, .blue = 101 };
    const scaled: render.Sample = .{ .destination = .{ .x = 0.25, .y = 0, .width = 3, .height = 3 }, .filter = .linear };
    const other: render.Sample = .{ .destination = .{ .x = 2.25, .y = 1, .width = 3, .height = 3 }, .filter = .nearest };
    const aligned: render.Sample = .{ .destination = .{ .x = 1, .y = 1, .width = 2, .height = 2 }, .filter = .nearest, .opacity = 137 };
    var expected: [6 * 4 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const options: render.Target.Options = .{ .width_px = 6, .height_px = 4, .stride_bytes = 24, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, options);
    const gpu = try render.Target.init(&actual, options);
    try owner.draw(ink, &.{});
    const list = try owner.beginList();
    try list.clear(ink);
    for (0..3) |_| try list.sample(texture, geometry, scaled, tint, true);
    try std.testing.expectError(error.MappingBudget, list.submit());
    // Reuse exactly the same lease and axis storage, not any stale prefix.
    try list.clear(ink);
    try list.sample(texture, geometry, other, tint, true);
    try list.sample(texture, geometry, aligned, tint, true);
    try list.sample(texture, geometry, scaled, tint, true);
    try list.submit();
    try owner.wait();
    try cpu.clear(ink);
    const canvas = try render.Canvas.root(cpu);
    try canvas.drawMask(source, other, tint);
    try canvas.drawMask(source, aligned, tint);
    try canvas.drawMask(source, scaled, tint);
    try owner.readback(gpu);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "64K command ceiling admits the complete ordered grid and refuses overflow without mutation" {
    const extent: render.Extent = .{ .width = 256, .height = 256 };
    const allocator = std.testing.allocator;
    const owner = try support.init(allocator, .{
        .extent = extent,
        .max_commands = 65536,
        .max_allocation_bytes = 16 * 1024 * 1024,
    });
    defer retire(owner);
    const commands = try allocator.alloc(vulkan.Command, 65537);
    defer allocator.free(commands);
    const bytes = try allocator.alloc(u8, 256 * 256 * 4);
    defer allocator.free(bytes);
    const target = try render.Target.init(bytes, .{ .width_px = 256, .height_px = 256, .stride_bytes = 1024, .max_bytes = bytes.len });
    const ink: render.Rgb = .{ .red = 9, .green = 17, .blue = 31 };
    for (commands[0..65536], 0..) |*command, index| {
        command.* = .{ .fill = .{
            .rect = .{ .x = @intCast(index % 256), .y = @intCast(index / 256), .width = 1, .height = 1 },
            .color = .{ .red = @truncate(index), .green = @truncate(index >> 8), .blue = 113 },
        } };
    }
    commands[65536] = .{ .fill = .{ .rect = extent.bounds(), .color = ink } };
    try owner.draw(ink, commands[0..65536]);
    try std.testing.expectError(error.CommandBudget, owner.draw(ink, commands));
    try owner.readback(target);
    for (0..65536) |index| {
        const expected: [4]u8 = .{ 113, @truncate(index >> 8), @truncate(index), 0 };
        try std.testing.expectEqualSlices(u8, &expected, bytes[index * 4 ..][0..4]);
    }
}

test "GPU registry constructor rolls back every host allocation" {
    try support.checkInitRollback(.{
        .extent = .{ .width = 16, .height = 16 },
        .max_textures = 3,
        .max_texture_bytes = 4096,
        .max_allocation_bytes = 1024 * 1024,
        .max_commands = 1,
    });
}
