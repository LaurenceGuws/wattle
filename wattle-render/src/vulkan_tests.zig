const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan.zig");

fn retire(owner: *vulkan.Offscreen) void {
    owner.deinit() catch |err| {
        // zig-audit: acknowledge panic
        // reason: Fail the test rather than hide an unretired GPU owner.
        @panic(@errorName(err));
    };
}

test "real GPU clear and clipped overlapping fills match CPU pixels and preserve padding" {
    const width = 257;
    const height = 19;
    const stride = width * 4 + 7;
    const size = stride * height + 3;
    const allocator = std.testing.allocator;
    const cpu = try allocator.alloc(u8, size);
    defer allocator.free(cpu);
    const gpu = try allocator.alloc(u8, size);
    defer allocator.free(gpu);
    @memset(cpu, 0xa5);
    @memset(gpu, 0xa5);
    const opts: render.Target.Options = .{ .width_px = width, .height_px = height, .stride_bytes = stride, .max_bytes = stride * height };
    const expected = try render.Target.init(cpu, opts);
    const actual = try render.Target.init(gpu, opts);
    const owner = try vulkan.Offscreen.init(allocator, .{
        .extent = .{ .width = width, .height = height },
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_fills = 300,
    });
    defer retire(owner);
    const info = owner.info();
    std.debug.print("Vulkan device {s} vendor=0x{x} device=0x{x} api=0x{x} queue={d} image={d} readback={d}\n", .{
        std.mem.sliceTo(&info.name, 0), info.vendor_id, info.device_id, info.api_version, info.queue_family, info.image_bytes, info.readback_bytes,
    });
    try std.testing.expect(info.image_bytes + info.readback_bytes <= 4 * 1024 * 1024);
    try std.testing.expectError(error.ImageUnavailable, owner.readback(actual));
    for (gpu) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);

    // Every 8-bit component through the attachment's UNORM conversion.
    var fills: [260]vulkan.Fill = undefined;
    for (0..256) |x| {
        const value: u8 = @intCast(x);
        fills[x] = .{ .rect = .{ .x = @intCast(x), .y = 0, .width = 1, .height = 7 }, .color = .{ .red = value, .green = 255 - value, .blue = value ^ 0x53 } };
    }
    fills[256] = .{ .rect = .{ .x = -4, .y = 8, .width = 12, .height = 20 }, .color = .{ .red = 41, .green = 173, .blue = 9 } };
    fills[257] = .{ .rect = .{ .x = 3, .y = 10, .width = 14, .height = 4 }, .color = .{ .red = 191, .green = 2, .blue = 78 } };
    fills[258] = .{ .rect = .{ .x = 100, .y = 3, .width = 0, .height = 3 }, .color = .{ .red = 1, .green = 2, .blue = 3 } };
    fills[259] = .{ .rect = .{ .x = 900, .y = 0, .width = 2, .height = 5 }, .color = .{ .red = 1, .green = 2, .blue = 3 } };
    const background: render.Rgb = .{ .red = 14, .green = 37, .blue = 89 };
    const canvas = try render.Canvas.root(expected);
    try expected.clear(background);
    for (fills) |fill| try canvas.fillRect(fill.rect, fill.color);
    try owner.draw(background, &fills);
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, cpu, gpu);
    const invalid = [_]vulkan.Fill{.{ .rect = .{ .x = std.math.maxInt(i32), .y = 0, .width = 2, .height = 1 }, .color = background }};
    try std.testing.expectError(error.InvalidGeometry, owner.draw(background, &invalid));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, cpu, gpu);
    // Repeated submission and reuse of the exact image/command/fence owners.
    for (0..8) |frame| {
        const value: u8 = @intCast(frame * 31);
        const clear: render.Rgb = .{ .red = value, .green = value ^ 77, .blue = 255 - value };
        try expected.clear(clear);
        try owner.draw(clear, &.{});
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, cpu, gpu);
    }
}

test "invalid admission and insufficient actual allocation budget" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 32, .height = 32 };
    try std.testing.expectError(error.InvalidExtent, vulkan.Offscreen.init(allocator, .{ .extent = .{ .width = 0, .height = 1 }, .max_allocation_bytes = 4096, .max_fills = 1 }));
    try std.testing.expectError(error.MemoryBudget, vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 4096, .max_fills = 1 }));
    try std.testing.expectError(error.CommandBudget, vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_fills = 4097 }));
    try std.testing.expectError(error.DeviceUnavailable, vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_fills = 1, .device_index = std.math.maxInt(u32) }));
    const owner = try vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_fills = 1 });
    const info = owner.info();
    try owner.deinit();
    try std.testing.expectError(error.MemoryBudget, vulkan.Offscreen.init(allocator, .{
        .extent = extent,
        .max_allocation_bytes = info.image_bytes + info.readback_bytes - 1,
        .max_fills = 1,
    }));
}

test "4K GPU raster and bounded repeated submission" {
    const width = 3840;
    const height = 2160;
    const size = width * height * 4;
    const allocator = std.testing.allocator;
    const cpu = try allocator.alloc(u8, size);
    defer allocator.free(cpu);
    const gpu = try allocator.alloc(u8, size);
    defer allocator.free(gpu);
    const opts: render.Target.Options = .{ .width_px = width, .height_px = height, .stride_bytes = width * 4, .max_bytes = size };
    const expected = try render.Target.init(cpu, opts);
    const actual = try render.Target.init(gpu, opts);
    const owner = try vulkan.Offscreen.init(allocator, .{
        .extent = .{ .width = width, .height = height },
        .max_allocation_bytes = 128 * 1024 * 1024,
        .max_fills = 96,
    });
    defer retire(owner);
    const info = owner.info();
    try std.testing.expect(info.image_bytes + info.readback_bytes <= 128 * 1024 * 1024);
    std.debug.print("4K allocations: image={d} readback={d}\n", .{ info.image_bytes, info.readback_bytes });
    const canvas = try render.Canvas.root(expected);
    var fills: [96]vulkan.Fill = undefined;
    const background: render.Rgb = .{ .red = 32, .green = 64, .blue = 96 };
    for (0..4) |frame| {
        try expected.clear(background);
        for (&fills, 0..) |*fill, i| {
            fill.* = .{
                .rect = .{ .x = @intCast((i * 373) % 3500), .y = @intCast((i * 241) % 1960), .width = 350, .height = 200 },
                .color = .{ .red = @truncate(i * 37 + frame), .green = @truncate(i * 71 + 32), .blue = @truncate(i * 11 + 96) },
            };
            try canvas.fillRect(fill.rect, fill.color);
        }
        try owner.draw(background, &fills);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, cpu, gpu);
    }
    const overflow: [97]vulkan.Fill = @splat(fills[0]);
    try std.testing.expectError(error.CommandBudget, owner.draw(background, &overflow));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, cpu, gpu);
}

test "owner admission refuses allocation failure without hiding an owner" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, vulkan.Offscreen.init(allocator.allocator(), .{
        .extent = .{ .width = 32, .height = 32 },
        .max_allocation_bytes = 1024 * 1024,
        .max_fills = 1,
    }));
}
