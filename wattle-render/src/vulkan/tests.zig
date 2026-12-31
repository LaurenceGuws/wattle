const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");
const support = @import("test_support.zig");
const retire = support.retire;
const compute = @import("proof_selection").compute;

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
    const owner = try support.init(allocator, .{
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
    try support.drawFills(owner, background, &fills);
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, cpu, gpu);
    const invalid = [_]vulkan.Fill{.{ .rect = .{ .x = std.math.maxInt(i32), .y = 0, .width = 2, .height = 1 }, .color = background }};
    try std.testing.expectError(error.InvalidGeometry, support.drawFills(owner, background, &invalid));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, cpu, gpu);
    // Repeated submission and reuse of the exact image/command/fence owners.
    for (0..8) |frame| {
        const value: u8 = @intCast(frame * 31);
        const clear: render.Rgb = .{ .red = value, .green = value ^ 77, .blue = 255 - value };
        try expected.clear(clear);
        try support.drawFills(owner, clear, &.{});
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, cpu, gpu);
    }
}

test "invalid admission and insufficient actual allocation budget" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 32, .height = 32 };
    try std.testing.expectError(error.InvalidExtent, support.init(allocator, .{ .extent = .{ .width = 0, .height = 1 }, .max_allocation_bytes = 4096, .max_commands = 1 }));
    try std.testing.expectError(error.MemoryBudget, support.init(allocator, .{ .extent = extent, .max_allocation_bytes = 4096, .max_commands = 1 }));
    try std.testing.expectError(error.CommandBudget, support.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 65537 }));
    try std.testing.expectError(error.DeviceUnavailable, support.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1, .device_index = std.math.maxInt(u32) }));
    const owner = try support.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1 });
    const info = owner.info();
    try owner.deinit();
    try std.testing.expectError(error.MemoryBudget, support.init(allocator, .{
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
    const owner = try support.init(allocator, .{
        .extent = .{ .width = width, .height = height },
        .max_allocation_bytes = 128 * 1024 * 1024,
        .max_commands = 96,
    });
    defer retire(owner);
    const info = owner.info();
    try std.testing.expect(info.image_bytes + info.transfer_bytes <= 128 * 1024 * 1024);
    try std.testing.expect(info.transfer_bytes >= 1024 * 1024);
    try std.testing.expect(info.transfer_bytes < size);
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
        try support.drawFills(owner, background, &fills);
        try owner.readback(actual);
        try std.testing.expect(owner.info().transfer_bytes >= size);
        try std.testing.expectEqualSlices(u8, cpu, gpu);
    }
    const overflow: [97]vulkan.Fill = @splat(fills[0]);
    try std.testing.expectError(error.CommandBudget, support.drawFills(owner, background, &overflow));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, cpu, gpu);
}

test "owner admission refuses allocation failure without hiding an owner" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, support.init(allocator.allocator(), .{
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

        const owner = try support.init(std.testing.allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = fills.len });
        defer retire(owner);
        try support.drawFills(owner, background, &fills);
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
        try std.testing.expectError(error.InvalidGeometry, support.drawFills(owner, red, &invalid_list));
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
    const owner = try support.init(std.testing.allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1 });
    defer retire(owner);
    var bytes: [12]u8 = @splat(0x5a);
    const target = try render.Target.init(&bytes, .{ .width_px = 3, .height_px = 1, .stride_bytes = 12, .max_bytes = 12 });
    const background: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const ink: render.Rgb = .{ .red = 0xaa, .green = 0x55, .blue = 3 };
    var local: render.FractionalRect = .{ .x = 0, .y = 0, .width = 0.3333333333333333, .height = 1 };
    try support.drawFills(owner, background, &.{try mappedFill(geometry, extent, local, ink)});
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), &bytes);
    local.width = 0.33333333333333337;
    try support.drawFills(owner, background, &.{try mappedFill(geometry, extent, local, ink)});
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
    const owner = try support.init(allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = texture_extent.width * texture_extent.height * 4,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 8,
    });
    defer retire(owner);
    const gpu_texture = try owner.allocateTexture(texture_extent, .xrgb8888);
    const info = owner.info();
    try std.testing.expect(info.texture_bytes >= texture_extent.width * texture_extent.height * 4);
    try std.testing.expect(info.image_bytes + info.texture_bytes + info.transfer_bytes <= 4 * 1024 * 1024);
    const background: render.Rgb = .{ .red = 13, .green = 59, .blue = 87 };
    const fills = [_]vulkan.Fill{.{ .rect = .{ .x = 0, .y = 0, .width = 53, .height = 8 }, .color = .{ .red = 41, .green = 96, .blue = 127 } }};
    var samples = [_]vulkan.Sample{
        .{ .texture = gpu_texture, .source = .{ .x = 0, .y = 0, .width = 19, .height = 13 }, .destination = .{ .physical = .{ .x = -3, .y = 1, .width = 32, .height = 24 } } },
        .{ .texture = gpu_texture, .source = .{ .x = 2, .y = 3, .width = 13, .height = 8 }, .destination = .{ .physical = .{ .x = 18, .y = 12, .width = 15, .height = 7 } } },
        .{ .texture = gpu_texture, .source = .{ .x = 1, .y = 1, .width = 17, .height = 11 }, .destination = .{ .physical = .{ .x = 28, .y = 22, .width = 37, .height = 27 } }, .clip = .{ .x = 34, .y = 24, .width = 16, .height = 14 } },
        .{ .texture = gpu_texture, .source = .{ .x = 5, .y = 4, .width = 3, .height = 4 }, .destination = .{ .physical = .{ .x = 7, .y = 34, .width = 3, .height = 4 } } },
        .{ .texture = gpu_texture, .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .destination = .{ .physical = .{ .x = 500, .y = 0, .width = 2, .height = 2 } } },
    };
    try std.testing.expectError(error.TextureUnavailable, support.drawSamples(owner, background, &fills, &samples));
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
    try std.testing.expectError(error.TextureUnavailable, owner.updateTexture(gpu_texture, .{ .x = 1, .y = 1 }, patch_view));
    try owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, source);
    const cpu_owner = try render.Renderer.init(allocator, .{
        .limits = .{ .max_textures = 1, .max_texture_bytes = 4096, .max_total_texture_bytes = 4096 },
    });
    defer cpu_owner.deinit();
    const texture = try cpu_owner.createTexture(source);
    @memset(&source_bytes, 0x1f);
    for (0..5) |iteration| {
        for (&samples, 0..) |*sample, index| sample.filter = if (iteration == 0) .nearest else if (iteration == 1 or iteration == 2 or (index + iteration) % 2 == 0) .linear else .nearest;
        if (iteration == 1) {
            try owner.updateTexture(gpu_texture, .{ .x = 4, .y = 5 }, patch_view);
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
            var destination = sample.destination.physical;
            if (sample.clip) |clip| {
                canvas = try root.child(clip);
                destination.x -= clip.x;
                destination.y -= clip.y;
            }
            try canvas.drawTexture(texture, .{ .source = sample.source, .destination = render.FractionalRect.fromRect(destination), .filter = sample.filter });
        }
        try frame.end();
        try support.drawSamples(owner, background, &fills, &samples);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
    var invalid = samples;
    invalid[4].source.?.width = 20;
    try std.testing.expectError(error.InvalidSourceRegion, support.drawSamples(owner, background, &fills, &invalid));
    invalid = samples;
    invalid[4].destination.physical.width = 8193;
    try std.testing.expectError(error.InvalidGeometry, support.drawSamples(owner, background, &fills, &invalid));
    invalid = samples;
    invalid[4].rounded_clip = .{ .bounds = extent.bounds(), .radius = 5 };
    try std.testing.expectError(error.CompositeUnavailable, support.drawSamples(owner, background, &fills, &invalid));
    try std.testing.expectError(error.InvalidSourceRegion, owner.updateTexture(gpu_texture, .{ .x = 19, .y = 0 }, patch_view));
    var wrong = patch_view;
    wrong.format = .rgba8;
    try std.testing.expectError(error.FormatMismatch, owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, wrong));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &cpu, &gpu);
}

test "retained texture actual allocation admission and absent texture" {
    const extent: render.Extent = .{ .width = 32, .height = 32 };
    const texture_extent: render.Extent = .{ .width = 71, .height = 39 };
    const allocator = std.testing.allocator;
    const options: vulkan.Options = .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = texture_extent.width * texture_extent.height * 4,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 1,
    };
    const owner = try support.init(allocator, options);
    const handle = try owner.allocateTexture(texture_extent, .xrgb8888);
    const info = owner.info();
    try owner.deinit();
    var tight_options = options;
    tight_options.max_allocation_bytes = info.image_bytes + info.texture_bytes + info.transfer_bytes - 1;
    const tight = try support.init(allocator, tight_options);
    defer retire(tight);
    try std.testing.expectError(error.MemoryBudget, tight.allocateTexture(texture_extent, .xrgb8888));
    try std.testing.expectEqual(@as(u32, 0), tight.info().texture_count);
    try std.testing.expectError(error.InvalidExtent, tight.allocateTexture(.{ .width = 8193, .height = 1 }, .xrgb8888));
    try std.testing.expectError(error.TextureBudget, tight.allocateTexture(.{ .width = 100, .height = 100 }, .xrgb8888));
    const bare = try support.init(allocator, .{ .extent = extent, .max_allocation_bytes = 1024 * 1024, .max_commands = 1 });
    defer retire(bare);
    try std.testing.expectEqual(@as(u64, 0), bare.info().texture_bytes);
    try std.testing.expectError(error.TextureLimit, bare.allocateTexture(texture_extent, .xrgb8888));
    const ink: render.Rgb = .{ .red = 1, .green = 2, .blue = 3 };
    const sample: vulkan.Sample = .{ .texture = handle, .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .destination = .{ .physical = .{ .x = 0, .y = 0, .width = 1, .height = 1 } } };
    try std.testing.expectError(error.WrongOwner, support.drawSamples(bare, ink, &.{}, &.{sample}));
    try std.testing.expectError(error.CommandBudget, support.drawSamples(bare, ink, &.{}, &.{ sample, sample }));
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
    const owner = try support.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = texture_extent.width * texture_extent.height * 4,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 1,
    });
    defer retire(owner);
    const gpu_texture = try owner.allocateTexture(texture_extent, .xrgb8888);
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
    try owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, view);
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
        try support.drawSamples(owner, background, &.{}, &.{.{
            .texture = gpu_texture,
            .source = crop,
            .destination = .{ .physical = destination },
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
    const owner = try support.init(std.testing.allocator, .{
        .extent = .{ .width = if (compute) 4096 else extent.width, .height = 1 },
        .max_textures = 1,
        .max_texture_bytes = extent.width * 4,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 1,
    });
    defer retire(owner);
    const gpu_texture = try owner.allocateTexture(extent, .xrgb8888);
    var source_bytes: [8192 * 4]u8 = undefined;
    for (&source_bytes, 0..) |*byte, index| byte.* = @truncate(index * 73 + 11);
    source_bytes[0..8].* = .{ 0, 1, 0, 0xff, 255, 254, 255, 0x11 };
    const source = try render.PixelView.init(&source_bytes, .{
        .extent = extent,
        .stride_bytes = extent.width * 4,
        .max_bytes = source_bytes.len,
        .format = .xrgb8888,
    });
    try owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, source);
    var cpu: [8192 * 4]u8 = @splat(0x53);
    var gpu = cpu;
    const opts: render.Target.Options = .{ .width_px = if (compute) 4096 else extent.width, .height_px = 1, .stride_bytes = extent.width * 4, .max_bytes = cpu.len };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const canvas = try render.Canvas.root(expected);
    const pair: render.Rect = .{ .x = 0, .y = 0, .width = 2, .height = 1 };
    // Odd destination width gives an exact 0.5 fraction at its centre.
    for ([_]u32{ 8191, 8192 }) |width| {
        const destination: render.Rect = .{ .x = 0, .y = 0, .width = width, .height = 1 };
        try expected.clear(background);
        try canvas.drawImage(source, .{ .source = pair, .destination = render.FractionalRect.fromRect(destination), .filter = .linear });
        try support.drawSamples(owner, background, &.{}, &.{.{ .texture = gpu_texture, .source = pair, .destination = .{ .physical = destination }, .filter = .linear }});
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
        try support.drawSamples(owner, background, &.{}, &.{.{ .texture = gpu_texture, .source = extent.bounds(), .destination = .{ .physical = destination }, .filter = .linear }});
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
}

// Exercise every alpha/opacity byte pair on the physical GPU. Each row is
// a distinct opacity and tint; all output channels have independent integer
// expectations, rather than relying solely on a second implementation.
test "GPU exact direct source-over for every alpha and opacity byte" {
    const extent: render.Extent = .{ .width = 256, .height = 256 };
    const texture_extent: render.Extent = .{ .width = 256, .height = 1 };
    const allocator = std.testing.allocator;
    const bytes = try allocator.alloc(u8, 256 * 256 * 4);
    defer allocator.free(bytes);
    const target = try render.Target.init(bytes, .{
        .width_px = 256,
        .height_px = 256,
        .stride_bytes = 1024,
        .max_bytes = bytes.len,
    });
    const background: render.Rgb = .{ .red = 17, .green = 149, .blue = 239 };
    const prior = [_]u32{ background.blue, background.green, background.red };
    var samples: [256]vulkan.Sample = undefined;
    var rgba: [256 * 4]u8 = undefined;
    var coverage: [256]u8 = undefined;
    for (0..256) |index| {
        const alpha: u8 = @intCast(index);
        coverage[index] = alpha;
        rgba[index * 4 ..][0..4].* = .{ alpha ^ 83, 255 - alpha, alpha ^ 197, alpha };
    }
    for ([_]render.PixelFormat{ .rgba8, .alpha8 }) |format_| {
        const owner = try support.init(allocator, .{
            .extent = extent,
            .max_textures = 1,
            .max_texture_bytes = texture_extent.width * format_.bytesPerPixel(),
            .composite = true,
            .max_allocation_bytes = 4 * 1024 * 1024,
            .max_commands = samples.len,
        });
        defer retire(owner);
        const gpu_texture = try owner.allocateTexture(texture_extent, format_);
        for (&samples, 0..) |*sample, index| {
            const opacity: u8 = @intCast(index);
            sample.* = .{
                .texture = gpu_texture,
                .source = texture_extent.bounds(),
                .destination = .{ .physical = .{ .x = 0, .y = @intCast(index), .width = 256, .height = 1 } },
                .opacity = opacity,
                .tint = .{ .red = opacity ^ 193, .green = 255 - opacity, .blue = opacity ^ 71 },
            };
        }

        const source: []const u8 = if (format_ == .rgba8) &rgba else &coverage;
        const view = try render.PixelView.init(source, .{
            .extent = texture_extent,
            .stride_bytes = source.len,
            .max_bytes = source.len,
            .format = format_,
        });
        try owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, view);
        if (compute) {
            var unavailable = samples[0];
            unavailable.destination = .{ .physical = .{ .x = 500, .y = 500, .width = 2, .height = 2 } };
            unavailable.rounded_clip = .{ .bounds = extent.bounds(), .radius = 5 };
            try std.testing.expectError(error.BackendUnavailable, support.drawSamples(owner, background, &.{}, &.{unavailable}));
        }
        try support.drawSamples(owner, background, &.{}, &samples);
        try owner.readback(target);
        for (samples, 0..) |sample, row| {
            for (0..256) |column| {
                const contribution = @as(u32, @intCast(column)) * sample.opacity;
                const foreground: [3]u32 = if (format_ == .rgba8)
                    .{ rgba[column * 4 + 2], rgba[column * 4 + 1], rgba[column * 4] }
                else
                    .{ sample.tint.blue, sample.tint.green, sample.tint.red };
                var expected: [4]u8 = @splat(0);
                for (0..3) |channel| {
                    expected[channel] = @intCast((foreground[channel] * contribution + prior[channel] * (65025 - contribution) + 32512) / 65025);
                }
                errdefer std.debug.print("source-over replay format={t} alpha={d} opacity={d}\n", .{ format_, column, row });
                try std.testing.expectEqualSlices(u8, &expected, bytes[(row * 256 + column) * 4 ..][0..4]);
            }
        }
    }
}

test "GPU exact alpha-aware bilinear preserves overlapping draws and partial updates" {
    const extent: render.Extent = .{ .width = 79, .height = 53 };
    const texture_extent: render.Extent = .{ .width = 17, .height = 13 };
    const pitch = extent.width * 4 + 5;
    var cpu: [pitch * extent.height + 7]u8 = @splat(0x51);
    var gpu = cpu;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = pitch * extent.height };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const root = try render.Canvas.root(expected);
    const background: render.Rgb = .{ .red = 31, .green = 89, .blue = 173 };
    const fills = [_]vulkan.Fill{
        .{ .rect = .{ .x = 3, .y = 6, .width = 51, .height = 25 }, .color = .{ .red = 189, .green = 12, .blue = 76 } },
        .{ .rect = .{ .x = 15, .y = 14, .width = 61, .height = 33 }, .color = .{ .red = 4, .green = 252, .blue = 18 } },
    };
    const seed: u64 = 0x616c7068612d7131;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    for ([_]render.PixelFormat{ .xrgb8888, .rgba8, .alpha8 }) |format_| {
        const bpp = format_.bytesPerPixel();
        const source_pitch = texture_extent.width * bpp + 3;
        var storage: [(17 * 4 + 3) * 13]u8 = undefined;
        const source = storage[0 .. source_pitch * texture_extent.height];
        random.bytes(source);
        // Include zero-coverage and fully covered texels beside arbitrary
        // saturated colour, including in the source region boundary.
        for (0..texture_extent.height) |row| {
            const alpha_index: usize = if (format_ == .alpha8) 0 else 3;
            source[row * source_pitch + alpha_index] = 0;
            source[row * source_pitch + bpp + alpha_index] = 255;
        }
        const view = try render.PixelView.init(source, .{
            .extent = texture_extent,
            .stride_bytes = source_pitch,
            .max_bytes = source.len,
            .format = format_,
        });
        const owner = try support.init(std.testing.allocator, .{
            .extent = extent,
            .max_textures = 1,
            .max_texture_bytes = texture_extent.width * texture_extent.height * bpp,
            .composite = true,
            .max_allocation_bytes = 4 * 1024 * 1024,
            .max_commands = 18,
        });
        defer retire(owner);
        const gpu_texture = try owner.allocateTexture(texture_extent, format_);
        try owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, view);
        var samples: [16]vulkan.Sample = undefined;
        for (0..32) |iteration| {
            if (iteration == 8) {
                const patch_extent: render.Extent = .{ .width = 7, .height = 3 };
                const patch_pitch = patch_extent.width * bpp + 1;
                var patch: [85 * 3]u8 = undefined;
                random.bytes(patch[0 .. patch_pitch * patch_extent.height]);
                const update = try render.PixelView.init(&patch, .{
                    .extent = patch_extent,
                    .stride_bytes = patch_pitch,
                    .max_bytes = patch.len,
                    .format = format_,
                });
                try owner.updateTexture(gpu_texture, .{ .x = 3, .y = 4 }, update);
                for (0..patch_extent.height) |row| {
                    const offset = (4 + row) * source_pitch + 3 * bpp;
                    @memcpy(source[offset..][0 .. patch_extent.width * bpp], patch[row * patch_pitch ..][0 .. patch_extent.width * bpp]);
                }
                @memset(&patch, 0x42);
            }
            try expected.clear(background);
            for (fills) |fill| try root.fillRect(fill.rect, fill.color);
            for (&samples, 0..) |*sample, index| {
                const x = random.intRangeAtMost(u32, 0, texture_extent.width - 1);
                const y = random.intRangeAtMost(u32, 0, texture_extent.height - 1);
                sample.* = .{
                    .texture = gpu_texture,
                    .source = .{ .x = @intCast(x), .y = @intCast(y), .width = random.intRangeAtMost(u32, 1, texture_extent.width - x), .height = random.intRangeAtMost(u32, 1, texture_extent.height - y) },
                    .destination = .{ .physical = .{ .x = random.intRangeAtMost(i32, -19, 61), .y = random.intRangeAtMost(i32, -13, 43), .width = random.intRangeAtMost(u32, 1, 85), .height = random.intRangeAtMost(u32, 1, 64) } },
                    .filter = if ((index + iteration) % 2 == 0) .linear else .nearest,
                    .opacity = if (index < 3) ([_]u8{ 0, 1, 255 })[index] else random.int(u8),
                    .tint = .{ .red = random.int(u8), .green = random.int(u8), .blue = random.int(u8) },
                };
                var canvas = root;
                var local = sample.destination.physical;
                if (index % 3 == 0) {
                    const clip: render.Rect = .{ .x = 7, .y = 9, .width = 63, .height = 37 };
                    sample.clip = clip;
                    canvas = try root.child(clip);
                    local.x -= clip.x;
                    local.y -= clip.y;
                }
                const options: render.Sample = .{ .source = sample.source, .destination = render.FractionalRect.fromRect(local), .filter = sample.filter, .opacity = sample.opacity };
                if (format_ == .alpha8) try canvas.drawMask(view, options, sample.tint) else try canvas.drawImage(view, options);
            }
            try support.drawSamples(owner, background, &fills, &samples);
            try owner.readback(actual);
            errdefer std.debug.print("alpha replay seed={x} format={t} frame={d}\n", .{ seed, format_, iteration });
            try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        }
        // Invalid final commands, including invisible/zero-opacity commands,
        // must not modify the last complete image or texture.
        var invalid = samples;
        invalid[15].opacity = 0;
        invalid[15].source.?.width = 18;
        try std.testing.expectError(error.InvalidSourceRegion, support.drawSamples(owner, background, &fills, &invalid));
        try std.testing.expectError(error.InvalidSourceRegion, owner.updateTexture(gpu_texture, .{ .x = 1, .y = 0 }, view));
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        try support.drawSamples(owner, background, &fills, &samples);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
}

test "GPU bilinear ignores transparent colour and reads the prior rounded pixel" {
    const extent: render.Extent = .{ .width = 1, .height = 1 };
    const owner = try support.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 8,
        .composite = true,
        .max_allocation_bytes = 1024 * 1024,
        .max_commands = 2,
    });
    defer retire(owner);
    const gpu_texture = try owner.allocateTexture(.{ .width = 2, .height = 1 }, .rgba8);
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255, 0, 255, 255, 0 }, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 8,
        .max_bytes = 8,
        .format = .rgba8,
    });
    try owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, source);
    var bytes: [4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 1, .height_px = 1, .stride_bytes = 4, .max_bytes = 4 });
    const background: render.Rgb = .{ .red = 0, .green = 100, .blue = 0 };
    const sample: vulkan.Sample = .{ .texture = gpu_texture, .source = source.extent.bounds(), .destination = .{ .physical = extent.bounds() }, .filter = .linear };
    try support.drawSamples(owner, background, &.{}, &.{sample});
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &.{ 0, 50, 128, 0 }, &bytes);
    try support.drawSamples(owner, background, &.{}, &.{ sample, sample });
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &.{ 0, 25, 192, 0 }, &bytes);
}

test "composite grouping orders an overlap with any earlier draw in the group" {
    const extent: render.Extent = .{ .width = 4, .height = 1 };
    const texture_extent: render.Extent = .{ .width = 1, .height = 1 };
    const owner = try support.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 1,
        .composite = true,
        .max_allocation_bytes = 1024 * 1024,
        .max_commands = 4,
    });
    defer retire(owner);
    const gpu_texture = try owner.allocateTexture(texture_extent, .alpha8);
    const source = try render.PixelView.init(&.{128}, .{
        .extent = texture_extent,
        .stride_bytes = 1,
        .max_bytes = 1,
        .format = .alpha8,
    });
    try owner.updateTexture(gpu_texture, .{ .x = 0, .y = 0 }, source);
    const background: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const white: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const left: vulkan.Sample = .{
        .texture = gpu_texture,
        .source = texture_extent.bounds(),
        .destination = .{ .physical = .{ .x = 0, .y = 0, .width = 1, .height = 1 } },
        .tint = white,
    };
    var right = left;
    right.destination.physical.x = 3;
    var invisible = left;
    invisible.opacity = 0;
    // The first two visible draws are disjoint; the last overlaps only the
    // first. A zero-opacity command must not reset the dependency region.
    try support.drawSamples(owner, background, &.{}, &.{ left, right, invisible, left });
    var bytes: [16]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 4, .height_px = 1, .stride_bytes = 16, .max_bytes = bytes.len });
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &.{ 192, 192, 192, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 128, 128, 0 }, &bytes);

    const opaque_owner = try support.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .max_allocation_bytes = 1024 * 1024,
        .max_commands = 4,
    });
    defer retire(opaque_owner);
    try std.testing.expectError(error.CompositeUnavailable, opaque_owner.allocateTexture(texture_extent, .alpha8));
}

test "mixed retained textures share a device and preserve exact painter order through replacement" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 73, .height = 49 };
    const texture_extent: render.Extent = .{ .width = 11, .height = 7 };
    const pitch = extent.width * 4 + 3;
    const formats = [_]render.PixelFormat{ .xrgb8888, .rgba8, .alpha8 };
    var cpu: [pitch * extent.height + 5]u8 = @splat(0x5a);
    var gpu = cpu;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = pitch * extent.height };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const options: vulkan.Options = .{
        .extent = extent,
        .max_textures = 3,
        .max_texture_bytes = 4096,
        .composite = true,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .max_commands = 32,
    };
    const owner = try support.init(allocator, options);
    defer retire(owner);
    const cpu_owner = try render.Renderer.init(allocator, .{
        .limits = .{ .max_textures = 3, .max_texture_bytes = 4096, .max_total_texture_bytes = 12288 },
    });
    defer cpu_owner.deinit();

    const seed: u64 = 0x6d697865642d7235;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var handles: [3]render.Texture = undefined;
    var cpu_handles: [3]render.Texture = undefined;
    var storage: [3][(11 * 4 + 3) * 7]u8 = undefined;
    var views: [3]render.PixelView = undefined;
    for (formats, 0..) |pixel_format, index| {
        const source_pitch = texture_extent.width * pixel_format.bytesPerPixel() + 3;
        const bytes = storage[index][0 .. source_pitch * texture_extent.height];
        random.bytes(bytes);
        views[index] = try render.PixelView.init(bytes, .{
            .extent = texture_extent,
            .stride_bytes = source_pitch,
            .max_bytes = bytes.len,
            .format = pixel_format,
        });
        handles[index] = try owner.allocateTexture(texture_extent, pixel_format);
        try owner.updateTexture(handles[index], .{ .x = 0, .y = 0 }, views[index]);
        cpu_handles[index] = try cpu_owner.createTexture(views[index]);
    }
    const admitted = owner.info();
    try std.testing.expectEqual(@as(u32, 3), admitted.texture_count);
    try std.testing.expectEqual(@as(usize, 11 * 7 * 9), admitted.texture_payload_bytes);
    try std.testing.expectError(error.TextureLimit, owner.allocateTexture(texture_extent, .alpha8));
    try std.testing.expectError(error.WrongOwner, owner.updateTexture(cpu_handles[0], .{ .x = 0, .y = 0 }, views[0]));
    try std.testing.expectError(error.WrongOwner, cpu_owner.destroyTexture(handles[0]));
    const ink: render.Rgb = .{ .red = 19, .green = 53, .blue = 97 };
    var samples: [32]vulkan.Sample = undefined;
    for (0..24) |iteration| {
        // Churn one allocation without disturbing either of the other
        // two descriptors or images. Reuse the same slot, not generation.
        if (iteration % 4 == 1) {
            const index = (iteration / 4) % formats.len;
            const stale = handles[index];
            try owner.destroyTexture(stale);
            try cpu_owner.destroyTexture(cpu_handles[index]);
            try std.testing.expectError(error.StaleTexture, owner.destroyTexture(stale));
            handles[index] = try owner.allocateTexture(texture_extent, formats[index]);
            try std.testing.expectEqual(stale.slot, handles[index].slot);
            try std.testing.expect(stale.generation != handles[index].generation);
            try std.testing.expectError(error.StaleTexture, owner.updateTexture(stale, .{ .x = 0, .y = 0 }, views[index]));
            const uninitialized: vulkan.Sample = .{ .texture = handles[index], .source = texture_extent.bounds(), .destination = .{ .physical = extent.bounds() } };
            try std.testing.expectError(error.TextureUnavailable, support.drawSamples(owner, ink, &.{}, &.{uninitialized}));
            random.bytes(&storage[index]);
            try owner.updateTexture(handles[index], .{ .x = 0, .y = 0 }, views[index]);
            cpu_handles[index] = try cpu_owner.createTexture(views[index]);
        }
        const frame = try cpu_owner.begin(expected, null);
        errdefer frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
        try frame.clear(ink);
        const canvas = try frame.canvas();
        for (&samples, 0..) |*sample, index| {
            const resource = (index + iteration) % formats.len;
            const destination: render.Rect = .{
                .x = random.intRangeAtMost(i32, -8, 62),
                .y = random.intRangeAtMost(i32, -5, 41),
                .width = random.intRangeAtMost(u32, 1, 37),
                .height = random.intRangeAtMost(u32, 1, 25),
            };
            const tint: render.Rgb = .{ .red = random.int(u8), .green = random.int(u8), .blue = random.int(u8) };
            sample.* = .{
                .texture = handles[resource],
                .source = texture_extent.bounds(),
                .destination = .{ .physical = destination },
                .filter = if (index % 2 == 0) .linear else .nearest,
                .opacity = random.int(u8),
                .tint = tint,
            };
            const sampling: render.Sample = .{
                .destination = render.FractionalRect.fromRect(destination),
                .filter = sample.filter,
                .opacity = sample.opacity,
            };
            if (formats[resource] == .alpha8)
                try canvas.drawTextureMask(cpu_handles[resource], sampling, tint)
            else
                try canvas.drawTexture(cpu_handles[resource], sampling);
        }
        try frame.end();
        try support.drawSamples(owner, ink, &.{}, &samples);
        try owner.readback(actual);
        errdefer std.debug.print("mixed resource replay seed={x} frame={d}\n", .{ seed, iteration });
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        var invalid = samples;
        invalid[31].opacity = 0;
        invalid[31].texture = cpu_handles[0];
        try std.testing.expectError(error.WrongOwner, support.drawSamples(owner, ink, &.{}, &invalid));
        invalid[31].texture = handles[0];
        invalid[31].texture.slot = 3;
        try std.testing.expectError(error.StaleTexture, support.drawSamples(owner, ink, &.{}, &invalid));
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        try std.testing.expectEqual(admitted.texture_bytes, owner.info().texture_bytes);
    }
    for (handles) |handle| try owner.destroyTexture(handle);
    const retired = owner.info();
    try std.testing.expectEqual(@as(u32, 0), retired.texture_count);
    try std.testing.expectEqual(@as(u64, 0), retired.texture_bytes);
    try std.testing.expectEqual(@as(usize, 0), retired.texture_payload_bytes);
    try std.testing.expectEqual(admitted.image_bytes, retired.image_bytes);
    try std.testing.expectEqual(admitted.transfer_bytes, retired.transfer_bytes);
}

test "glyph-sized texture capacity and aggregate budget retire and reuse exactly" {
    const allocator = std.testing.allocator;
    const count = 194;
    const extent: render.Extent = .{ .width = 16, .height = 12 };
    const options: vulkan.Options = .{
        .extent = extent,
        .max_textures = count,
        .max_texture_bytes = 4096,
        .composite = true,
        .max_allocation_bytes = 64 * 1024 * 1024,
        .max_commands = count,
    };
    const owner = try support.init(allocator, options);
    defer retire(owner);
    var handles: [count]render.Texture = undefined;
    var samples: [count]vulkan.Sample = undefined;
    var coverage: [16 * 12]u8 = @splat(128);
    const source = try render.PixelView.init(&coverage, .{
        .extent = extent,
        .stride_bytes = 16,
        .max_bytes = coverage.len,
        .format = .alpha8,
    });
    for (&handles, &samples, 0..) |*handle, *sample, index| {
        coverage[0] = @truncate(index);
        handle.* = try owner.allocateTexture(extent, .alpha8);
        try owner.updateTexture(handle.*, .{ .x = 0, .y = 0 }, source);
        sample.* = .{
            .texture = handle.*,
            .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
            .destination = .{ .physical = .{ .x = @intCast(index % 16), .y = @intCast(index / 16), .width = 1, .height = 1 } },
        };
        if (index >= 192) sample.destination.physical.y = 99;
    }
    try std.testing.expectEqual(@as(u32, count), owner.info().texture_count);
    try std.testing.expectError(error.TextureLimit, owner.allocateTexture(extent, .alpha8));
    const ink: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    var bytes: [16 * 12 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 16, .height_px = 12, .stride_bytes = 64, .max_bytes = bytes.len });
    try support.drawSamples(owner, ink, &.{}, &samples);
    try owner.readback(target);
    for (0..192) |index| {
        const value: u8 = @intCast(index);
        try std.testing.expectEqualSlices(u8, &.{ value, value, value, 0 }, bytes[index * 4 ..][0..4]);
    }
    const info = owner.info();
    for (handles) |handle| try owner.destroyTexture(handle);
    try std.testing.expectEqual(@as(u64, 0), owner.info().texture_bytes);
    // Admit two exact images, then refuse the next actual requirement;
    // freeing one permits replacement without changing other identities.
    var tight_options = options;
    tight_options.max_textures = 3;
    const per_image = info.texture_bytes / count;
    try std.testing.expectEqual(@as(u64, 0), info.texture_bytes % count);
    tight_options.max_allocation_bytes = info.image_bytes + info.transfer_bytes + per_image * 2;
    const tight = try support.init(allocator, tight_options);
    defer retire(tight);
    const a = try tight.allocateTexture(extent, .alpha8);
    const b = try tight.allocateTexture(extent, .alpha8);
    try std.testing.expectError(error.MemoryBudget, tight.allocateTexture(extent, .alpha8));
    try std.testing.expectEqual(@as(u32, 2), tight.info().texture_count);
    try tight.destroyTexture(a);
    const c = try tight.allocateTexture(extent, .alpha8);
    try std.testing.expectEqual(a.slot, c.slot);
    try std.testing.expect(a.generation != c.generation);
    try tight.destroyTexture(b);
    try tight.destroyTexture(c);
    try std.testing.expectEqual(@as(u64, 0), tight.info().texture_bytes);
    try std.testing.expectError(error.WrongOwner, tight.destroyTexture(handles[0]));
}
