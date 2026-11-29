const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");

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
        .max_commands = 300,
    });
    defer retire(owner);
    const info = owner.info();
    std.debug.print("Vulkan device {s} vendor=0x{x} device=0x{x} api=0x{x} queue={d} image={d} readback={d}\n", .{
        std.mem.sliceTo(&info.name, 0), info.vendor_id, info.device_id, info.api_version, info.queue_family, info.image_bytes, info.transfer_bytes,
    });
    try std.testing.expect(info.image_bytes + info.transfer_bytes <= 4 * 1024 * 1024);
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
    try std.testing.expectError(error.InvalidExtent, vulkan.Offscreen.init(allocator, .{ .extent = .{ .width = 0, .height = 1 }, .max_allocation_bytes = 4096, .max_commands = 1 }));
    try std.testing.expectError(error.MemoryBudget, vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 4096, .max_commands = 1 }));
    try std.testing.expectError(error.CommandBudget, vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 4097 }));
    try std.testing.expectError(error.DeviceUnavailable, vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1, .device_index = std.math.maxInt(u32) }));
    const owner = try vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1 });
    const info = owner.info();
    try owner.deinit();
    try std.testing.expectError(error.MemoryBudget, vulkan.Offscreen.init(allocator, .{
        .extent = extent,
        .max_allocation_bytes = info.image_bytes + info.transfer_bytes - 1,
        .max_commands = 1,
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
        .max_commands = 96,
    });
    defer retire(owner);
    const info = owner.info();
    try std.testing.expect(info.image_bytes + info.transfer_bytes <= 128 * 1024 * 1024);
    std.debug.print("4K allocations: image={d} readback={d}\n", .{ info.image_bytes, info.transfer_bytes });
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
        .max_commands = 1,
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

        const owner = try vulkan.Offscreen.init(std.testing.allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = fills.len });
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
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1 });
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
test "retained opaque texture upload and clipped mixed-filter sampling match CPU pixels" {
    const extent: render.Extent = .{ .width = 53, .height = 41 };
    const texture_extent: render.Extent = .{ .width = 19, .height = 13 };
    const pitch = extent.width * 4 + 5;
    const source_pitch = texture_extent.width * 4 + 3;
    var source_bytes: [source_pitch * texture_extent.height + 7]u8 = undefined;
    for (&source_bytes, 0..) |*byte, i| byte.* = @truncate(i * 71 + 29);
    var cpu: [pitch * extent.height + 7]u8 = @splat(0xa5);
    var gpu = cpu;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = pitch * extent.height };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const source = try render.PixelView.init(&source_bytes, .{
        .extent = texture_extent,
        .stride_bytes = source_pitch,
        .max_bytes = source_bytes.len,
        .format = .xrgb8888,
    });
    const allocator = std.testing.allocator;
    const owner = try vulkan.Offscreen.init(allocator, .{
        .extent = extent,
        .texture_extent = texture_extent,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 8,
    });
    defer retire(owner);
    const info = owner.info();
    try std.testing.expect(info.texture_bytes >= texture_extent.width * texture_extent.height * 4);
    try std.testing.expect(info.image_bytes + info.texture_bytes + info.transfer_bytes <= 4 * 1024 * 1024);
    const background: render.Rgb = .{ .red = 13, .green = 59, .blue = 87 };
    const fills = [_]vulkan.Fill{.{ .rect = .{ .x = 0, .y = 0, .width = 53, .height = 8 }, .color = .{ .red = 41, .green = 96, .blue = 127 } }};
    var samples = [_]vulkan.Sample{
        .{ .source = .{ .x = 0, .y = 0, .width = 19, .height = 13 }, .destination = .{ .x = -3, .y = 1, .width = 32, .height = 24 } },
        .{ .source = .{ .x = 2, .y = 3, .width = 13, .height = 8 }, .destination = .{ .x = 18, .y = 12, .width = 15, .height = 7 } },
        .{ .source = .{ .x = 1, .y = 1, .width = 17, .height = 11 }, .destination = .{ .x = 28, .y = 22, .width = 37, .height = 27 }, .clip = .{ .x = 34, .y = 24, .width = 16, .height = 14 } },
        .{ .source = .{ .x = 5, .y = 4, .width = 3, .height = 4 }, .destination = .{ .x = 7, .y = 34, .width = 3, .height = 4 } },
        .{ .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .destination = .{ .x = 500, .y = 0, .width = 2, .height = 2 } },
    };
    try std.testing.expectError(error.TextureUnavailable, owner.drawSampled(background, &fills, &samples));
    const patch_extent: render.Extent = .{ .width = 7, .height = 5 };
    const patch_pitch = patch_extent.width * 4 + 1;
    var patch: [patch_pitch * patch_extent.height]u8 = undefined;
    for (&patch, 0..) |*byte, i| byte.* = @truncate(i * 17 + 92);
    const patch_view = try render.PixelView.init(&patch, .{
        .extent = patch_extent,
        .stride_bytes = patch_pitch,
        .max_bytes = patch.len,
        .format = .xrgb8888,
    });
    try std.testing.expectError(error.TextureUnavailable, owner.updateTexture(.{ .x = 1, .y = 1 }, patch_view));
    try owner.updateTexture(.{ .x = 0, .y = 0 }, source);
    const cpu_owner = try render.Renderer.init(allocator, .{
        .limits = .{ .max_textures = 1, .max_texture_bytes = 4096, .max_total_texture_bytes = 4096 },
    });
    defer cpu_owner.deinit();
    const texture = try cpu_owner.createTexture(source);
    @memset(&source_bytes, 0x1f);
    for (0..5) |iteration| {
        for (&samples, 0..) |*sample, index| sample.filter = if (iteration == 0) .nearest else if (iteration == 1 or iteration == 2 or (index + iteration) % 2 == 0) .linear else .nearest;
        if (iteration == 1) {
            try owner.updateTexture(.{ .x = 4, .y = 5 }, patch_view);
            try cpu_owner.updateTexture(texture, .{ .x = 4, .y = 5 }, patch_view);
            @memset(&patch, 0x42);
        }
        const frame = try cpu_owner.begin(expected, null);
        errdefer frame.abort() catch |err| std.debug.panic("test retirement: {t}", .{err});
        try frame.clear(background);
        const root = try frame.canvas();
        for (fills) |fill| try root.fillRect(fill.rect, fill.color);
        for (samples) |sample| {
            var canvas = root;
            var destination = sample.destination;
            if (sample.clip) |clip| {
                canvas = try root.child(clip);
                destination.x -= clip.x;
                destination.y -= clip.y;
            }
            try canvas.drawTexture(texture, .{ .source = sample.source, .destination = render.FractionalRect.fromRect(destination), .filter = sample.filter });
        }
        try frame.end();
        try owner.drawSampled(background, &fills, &samples);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
    var invalid = samples;
    invalid[4].source.width = 20;
    try std.testing.expectError(error.InvalidSourceRegion, owner.drawSampled(background, &fills, &invalid));
    invalid = samples;
    invalid[4].destination.width = 8193;
    try std.testing.expectError(error.InvalidGeometry, owner.drawSampled(background, &fills, &invalid));
    try std.testing.expectError(error.InvalidSourceRegion, owner.updateTexture(.{ .x = 19, .y = 0 }, patch_view));
    var wrong = patch_view;
    wrong.format = .rgba8;
    try std.testing.expectError(error.FormatMismatch, owner.updateTexture(.{ .x = 0, .y = 0 }, wrong));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &cpu, &gpu);
}

test "retained texture actual allocation admission and absent texture" {
    const extent: render.Extent = .{ .width = 32, .height = 32 };
    const texture_extent: render.Extent = .{ .width = 71, .height = 39 };
    const allocator = std.testing.allocator;
    const owner = try vulkan.Offscreen.init(allocator, .{
        .extent = extent,
        .texture_extent = texture_extent,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 1,
    });
    const info = owner.info();
    try owner.deinit();
    try std.testing.expectError(error.MemoryBudget, vulkan.Offscreen.init(allocator, .{
        .extent = extent,
        .texture_extent = texture_extent,
        .max_allocation_bytes = info.image_bytes + info.texture_bytes + info.transfer_bytes - 1,
        .max_commands = 1,
    }));
    try std.testing.expectError(error.InvalidExtent, vulkan.Offscreen.init(allocator, .{
        .extent = extent,
        .texture_extent = .{ .width = 8193, .height = 1 },
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 1,
    }));
    const bare = try vulkan.Offscreen.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1 });
    defer retire(bare);
    try std.testing.expectEqual(@as(u64, 0), bare.info().texture_bytes);
    const ink: render.Rgb = .{ .red = 1, .green = 2, .blue = 3 };
    const sample: vulkan.Sample = .{ .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .destination = .{ .x = 0, .y = 0, .width = 1, .height = 1 } };
    try std.testing.expectError(error.TextureUnavailable, bare.drawSampled(ink, &.{}, &.{sample}));
    try std.testing.expectError(error.CommandBudget, bare.drawSampled(ink, &.{}, &.{ sample, sample }));
}

test "opaque bilinear seeded crops preserve exact Q16 edges and rounding" {
    const extent: render.Extent = .{ .width = 101, .height = 73 };
    const texture_extent: render.Extent = .{ .width = 31, .height = 29 };
    const pitch = extent.width * 4 + 7;
    var cpu: [pitch * extent.height]u8 = @splat(0x6b);
    var gpu = cpu;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = cpu.len };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .texture_extent = texture_extent,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 1,
    });
    defer retire(owner);
    var prng = std.Random.DefaultPrng.init(0x62756c6c66696e63);
    const random = prng.random();
    var source: [texture_extent.width * texture_extent.height * 4]u8 = undefined;
    random.bytes(&source);
    const view = try render.PixelView.init(&source, .{
        .extent = texture_extent,
        .stride_bytes = texture_extent.width * 4,
        .max_bytes = source.len,
        .format = .xrgb8888,
    });
    try owner.updateTexture(.{ .x = 0, .y = 0 }, view);
    const root = try render.Canvas.root(expected);
    const background: render.Rgb = .{ .red = 11, .green = 89, .blue = 173 };
    for (0..128) |index| {
        const x = random.intRangeAtMost(u32, 0, texture_extent.width - 1);
        const y = random.intRangeAtMost(u32, 0, texture_extent.height - 1);
        const crop: render.Rect = .{
            .x = @intCast(x),
            .y = @intCast(y),
            .width = random.intRangeAtMost(u32, 1, texture_extent.width - x),
            .height = random.intRangeAtMost(u32, 1, texture_extent.height - y),
        };
        const destination: render.Rect = .{
            .x = random.intRangeAtMost(i32, -30, 90),
            .y = random.intRangeAtMost(i32, -20, 65),
            .width = random.intRangeAtMost(u32, 1, 137),
            .height = random.intRangeAtMost(u32, 1, 113),
        };
        const clip: render.Rect = .{ .x = 7, .y = 11, .width = 87, .height = 53 };
        const clipped = index % 2 == 0;
        try expected.clear(background);
        var canvas = root;
        var local = destination;
        if (clipped) {
            canvas = try root.child(clip);
            local.x -= clip.x;
            local.y -= clip.y;
        }
        try canvas.drawImage(view, .{ .source = crop, .destination = render.FractionalRect.fromRect(local), .filter = .linear });
        try owner.drawSampled(background, &.{}, &.{.{
            .source = crop,
            .destination = destination,
            .clip = if (clipped) clip else null,
            .filter = .linear,
        }});
        try owner.readback(actual);
        errdefer std.debug.print("bilinear replay seed=0x62756c6c66696e63 case={d} crop={any} destination={any}\n", .{ index, crop, destination });
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
}

test "opaque bilinear maximum admitted width and independently known midpoint" {
    const extent: render.Extent = .{ .width = 8192, .height = 1 };
    const background: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .texture_extent = extent,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 1,
    });
    defer retire(owner);
    var source_bytes: [8192 * 4]u8 = undefined;
    for (&source_bytes, 0..) |*byte, index| byte.* = @truncate(index * 73 + 11);
    source_bytes[0..8].* = .{ 0, 1, 0, 0xff, 255, 254, 255, 0x11 };
    const source = try render.PixelView.init(&source_bytes, .{
        .extent = extent,
        .stride_bytes = extent.width * 4,
        .max_bytes = source_bytes.len,
        .format = .xrgb8888,
    });
    try owner.updateTexture(.{ .x = 0, .y = 0 }, source);
    var cpu: [8192 * 4]u8 = undefined;
    var gpu: [8192 * 4]u8 = undefined;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = 1, .stride_bytes = extent.width * 4, .max_bytes = cpu.len };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const canvas = try render.Canvas.root(expected);
    const pair: render.Rect = .{ .x = 0, .y = 0, .width = 2, .height = 1 };
    // Odd destination width gives an exact 0.5 fraction at its centre.
    for ([_]u32{ 8191, 8192 }) |width| {
        const destination: render.Rect = .{ .x = 0, .y = 0, .width = width, .height = 1 };
        try expected.clear(background);
        try canvas.drawImage(source, .{ .source = pair, .destination = render.FractionalRect.fromRect(destination), .filter = .linear });
        try owner.drawSampled(background, &.{}, &.{.{ .source = pair, .destination = destination, .filter = .linear }});
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        if (width == 8191) try std.testing.expectEqualSlices(u8, &.{ 128, 128, 128, 0 }, gpu[4095 * 4 ..][0..4]);
    }

    // Exercise the maximum numerator as well as denominator, and a
    // nonintegral reduction of the widest admitted texture.
    for ([_]u32{ 8192, 8191, 4097, 3, 1 }) |width| {
        const destination: render.Rect = .{ .x = 0, .y = 0, .width = width, .height = 1 };
        try expected.clear(background);
        try canvas.drawImage(source, .{ .destination = render.FractionalRect.fromRect(destination), .filter = .linear });
        try owner.drawSampled(background, &.{}, &.{.{ .source = extent.bounds(), .destination = destination, .filter = .linear }});
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
}
