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
fn mappedFill(geometry: render.Geometry, extent: render.Extent, local: render.FractionalRect, color: render.Rgb) !vulkan.Fill {
    const physical = try geometry.project(extent, local);
    // Empty physical coverage is a legal no-op in the compact fill list.
    return .{ .rect = physical orelse .{ .x = 0, .y = 0, .width = 0, .height = 0 }, .color = color };
}

test "GPU and CPU share fractional viewport edges and inherited clipping" {
    const logical: render.Extent = .{ .width = 20, .height = 12 };
    const cases = [_]struct { extent: render.Extent, physical: render.Rect }{
        .{ .extent = .{ .width = 20, .height = 12 }, .physical = .{ .x = 0, .y = 0, .width = 20, .height = 12 } },
        .{ .extent = .{ .width = 25, .height = 15 }, .physical = .{ .x = 0, .y = 0, .width = 25, .height = 15 } },
        .{ .extent = .{ .width = 30, .height = 18 }, .physical = .{ .x = 0, .y = 0, .width = 30, .height = 18 } },
        .{ .extent = .{ .width = 32, .height = 19 }, .physical = .{ .x = 0, .y = 0, .width = 31, .height = 19 } },
        .{ .extent = .{ .width = 35, .height = 21 }, .physical = .{ .x = 0, .y = 0, .width = 35, .height = 21 } },
        .{ .extent = .{ .width = 40, .height = 24 }, .physical = .{ .x = 0, .y = 0, .width = 40, .height = 24 } },
        .{ .extent = .{ .width = 32, .height = 26 }, .physical = .{ .x = 0, .y = 3, .width = 32, .height = 19 } },
    };
    const background: render.Rgb = .{ .red = 17, .green = 34, .blue = 51 };
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: render.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const blue: render.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    const parent_bounds: render.Rect = .{ .x = 4, .y = 3, .width = 3, .height = 2 };
    const child_bounds: render.Rect = .{ .x = -2, .y = -1, .width = 6, .height = 5 };
    const outside_bounds: render.Rect = .{ .x = 50, .y = 40, .width = 2, .height = 2 };
    const back_bounds: render.Rect = .{ .x = -50, .y = -40, .width = 3, .height = 3 };
    const nested: render.FractionalRect = .{ .x = 0.5, .y = 0.25, .width = 6.75, .height = 4.5 };
    const thin: render.FractionalRect = .{ .x = 10.5, .y = 1.5, .width = 0.5, .height = 3.25 };
    for (cases) |case| {
        const extent = case.extent;
        const pitch = extent.width * 4 + 3;
        var cpu: [40 * 4 * 26 + 3 * 26 + 7]u8 = @splat(0x5a);
        var gpu = cpu;
        const opts: render.Target.Options = .{
            .width_px = extent.width,
            .height_px = extent.height,
            .stride_bytes = pitch,
            .max_bytes = pitch * extent.height,
        };
        const expected = try render.Target.init(&cpu, opts);
        const actual = try render.Target.init(&gpu, opts);
        const viewport: render.Viewport = .{ .logical = logical, .physical = case.physical };
        const root = try render.Canvas.rootMapped(expected, viewport);
        const parent = try root.child(parent_bounds);
        const child = try parent.child(child_bounds);
        const outside = try root.child(outside_bounds);
        const back = try outside.child(back_bounds);
        const geometry = try render.Geometry.root(extent, viewport);
        const parent_geometry = try geometry.child(extent, parent_bounds);
        const child_geometry = try parent_geometry.child(extent, child_bounds);
        const outside_geometry = try geometry.child(extent, outside_bounds);
        const back_geometry = try outside_geometry.child(extent, back_bounds);
        try std.testing.expectEqual(child.bounds, child_geometry.bounds);
        try std.testing.expectEqual(child.clip, child_geometry.clip);
        try std.testing.expectEqual(@as(?render.Rect, null), back_geometry.clip);
        var fills: [7]vulkan.Fill = undefined;
        try expected.clear(background);
        for ([_]render.Rgb{ red, green, blue, red }, 0..) |color, index| {
            const rect: render.Rect = .{ .x = @intCast(index), .y = 0, .width = 1, .height = 2 };
            try root.fillRect(rect, color);
            fills[index] = try mappedFill(geometry, extent, render.FractionalRect.fromRect(rect), color);
        }
        try child.fillFractionalRect(nested, blue);
        fills[4] = try mappedFill(child_geometry, extent, nested, blue);
        try root.fillFractionalRect(thin, green);
        fills[5] = try mappedFill(geometry, extent, thin, green);
        try back.fill(red);
        fills[6] = try mappedFill(back_geometry, extent, .{ .x = 0, .y = 0, .width = 3, .height = 3 }, red);

        const owner = try vulkan.Offscreen.init(std.testing.allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_fills = fills.len });
        defer retire(owner);
        try owner.draw(background, &fills);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);

        // Reject malformed geometry even when the requested region is
        // clipped; do not submit a partially admitted physical list.
        var forged = child_geometry;
        forged.clip = .{ .x = -1, .y = 0, .width = 1, .height = 1 };
        try std.testing.expectError(error.InvalidGeometry, mappedFill(forged, extent, nested, red));
        var invalid = nested;
        invalid.x = std.math.nan(f64);
        try std.testing.expectError(error.InvalidGeometry, mappedFill(back_geometry, extent, invalid, red));
        forged = geometry;
        forged.viewport.physical.width = extent.width + 1;
        try std.testing.expectError(error.InvalidGeometry, mappedFill(forged, extent, nested, red));
        var invalid_list = fills;
        invalid_list[6].rect = .{ .x = std.math.maxInt(i32), .y = 0, .width = 2, .height = 1 };
        try std.testing.expectError(error.InvalidGeometry, owner.draw(red, &invalid_list));
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
}

test "GPU projection preserves adjacent binary64 values around a pixel centre" {
    const extent: render.Extent = .{ .width = 3, .height = 1 };
    const geometry = try render.Geometry.root(extent, .{
        .logical = .{ .width = 2, .height = 1 },
        .physical = .{ .x = 0, .y = 0, .width = 3, .height = 1 },
    });
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_fills = 1 });
    defer retire(owner);
    var bytes: [12]u8 = @splat(0x5a);
    const target = try render.Target.init(&bytes, .{ .width_px = 3, .height_px = 1, .stride_bytes = 12, .max_bytes = 12 });
    const background: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const ink: render.Rgb = .{ .red = 0xaa, .green = 0x55, .blue = 3 };
    var local: render.FractionalRect = .{ .x = 0, .y = 0, .width = 0.3333333333333333, .height = 1 };
    try owner.draw(background, &.{try mappedFill(geometry, extent, local, ink)});
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), &bytes);
    local.width = 0.33333333333333337;
    try owner.draw(background, &.{try mappedFill(geometry, extent, local, ink)});
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &.{ 3, 0x55, 0xaa, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &bytes);
}
