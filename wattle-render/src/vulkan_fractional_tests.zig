const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");
const support = @import("vulkan_test_support.zig");
const retire = support.retire;

test "exact logical sampling with fractional viewport nested clips and mixed physical draws" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 107, .height = 83 };
    const texture_extent: render.Extent = .{ .width = 17, .height = 13 };
    const pitch = extent.width * 4 + 5;
    var cpu: [pitch * extent.height + 3]u8 = @splat(0x6d);
    var gpu = cpu;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = pitch * extent.height };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const seed: u64 = 0x716d617070656437;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const formats = [_]render.PixelFormat{ .xrgb8888, .rgba8, .alpha8 };
    for (formats) |pixel_format| {
        const bpp = pixel_format.bytesPerPixel();
        const stride = texture_extent.width * bpp + 3;
        var storage: [(17 * 4 + 3) * 13]u8 = undefined;
        const source = storage[0 .. stride * texture_extent.height];
        random.bytes(source);
        const view = try render.PixelView.init(source, .{
            .extent = texture_extent,
            .stride_bytes = stride,
            .max_bytes = source.len,
            .format = pixel_format,
        });
        const composite = pixel_format != .xrgb8888;
        const owner = try vulkan.Offscreen.init(allocator, .{
            .extent = extent,
            .max_textures = 1,
            .max_texture_bytes = source.len,
            .mapping_coordinates = 4096,
            .composite = composite,
            .max_commands = 17,
            .max_allocation_bytes = 4 * 1024 * 1024,
        });
        defer retire(owner);
        const handle = try owner.allocateTexture(texture_extent, pixel_format);
        try owner.updateTexture(handle, .{ .x = 0, .y = 0 }, view);
        const ink: render.Rgb = .{ .red = 21, .green = 97, .blue = 157 };
        for (0..48) |frame| {
            const viewport: render.Viewport = if (frame % 2 == 0)
                .{ .logical = .{ .width = 79, .height = 59 }, .physical = .{ .x = 5, .y = 7, .width = 99, .height = 73 } }
            else
                .{ .logical = .{ .width = 83, .height = 101 }, .physical = .{ .x = 11, .y = 3, .width = 85, .height = 79 } };
            const root = try render.Geometry.root(extent, viewport);
            const outer: render.Rect = .{ .x = 3, .y = -2, .width = 65, .height = 57 };
            const inner: render.Rect = .{ .x = -4, .y = 9, .width = 58, .height = 39 };
            const geometry = try (try root.child(extent, outer)).child(extent, inner);
            const canvas = try (try (try render.Canvas.rootMapped(expected, viewport)).child(outer)).child(inner);
            const physical_canvas = try render.Canvas.root(expected);
            var destinations: [16]vulkan.LogicalDestination = undefined;
            var samples: [17]vulkan.Sample = undefined;
            try expected.clear(ink);
            // Keep an integer physical draw in the same shader/descriptor
            // path as the logical tables, including the opaque variant.
            samples[0] = .{
                .texture = handle,
                .source = texture_extent.bounds(),
                .destination = .{ .physical = .{ .x = 1, .y = 1, .width = 19, .height = 11 } },
                .filter = .nearest,
                .opacity = if (composite) 111 else 255,
            };
            const first: render.Sample = .{
                .destination = render.FractionalRect.fromRect(samples[0].destination.physical),
                .filter = .nearest,
                .opacity = samples[0].opacity,
            };
            if (pixel_format == .alpha8) try physical_canvas.drawMask(view, first, samples[0].tint) else try physical_canvas.drawImage(view, first);
            for (&destinations, samples[1..], 0..) |*destination, *sample, index| {
                const x = random.intRangeAtMost(u32, 0, texture_extent.width - 1);
                const y = random.intRangeAtMost(u32, 0, texture_extent.height - 1);
                const crop: render.Rect = .{
                    .x = @intCast(x),
                    .y = @intCast(y),
                    .width = random.intRangeAtMost(u32, 1, texture_extent.width - x),
                    .height = random.intRangeAtMost(u32, 1, texture_extent.height - y),
                };
                destination.* = .{ .geometry = geometry, .rect = .{
                    .x = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -40, 180))) / 4,
                    .y = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -40, 132))) / 4,
                    .width = @as(f64, @floatFromInt(random.intRangeAtMost(u32, 0, 169))) / 4,
                    .height = @as(f64, @floatFromInt(random.intRangeAtMost(u32, 0, 137))) / 4,
                } };
                sample.* = .{
                    .texture = handle,
                    .source = crop,
                    .destination = .{ .logical = destination },
                    .filter = if ((index + frame) % 2 == 0) .linear else .nearest,
                    .opacity = if (composite) random.int(u8) else 255,
                    .tint = .{ .red = random.int(u8), .green = random.int(u8), .blue = random.int(u8) },
                };
                const sampling: render.Sample = .{
                    .source = crop,
                    .destination = destination.rect,
                    .filter = sample.filter,
                    .opacity = sample.opacity,
                };
                if (pixel_format == .alpha8) try canvas.drawMask(view, sampling, sample.tint) else try canvas.drawImage(view, sampling);
            }
            try support.drawSamples(owner, ink, &.{}, &samples);
            try owner.readback(actual);
            errdefer std.debug.print("fractional replay seed={x} format={t} frame={d}\n", .{ seed, pixel_format, frame });
            try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        }
    }
}

test "logical coordinate budget and exact boundary rejection preserve completed image" {
    const extent: render.Extent = .{ .width = 3, .height = 1 };
    const ink: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const options: vulkan.Options = .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 8,
        .max_commands = 2,
        .max_allocation_bytes = 1024 * 1024,
        .mapping_coordinates = 4,
    };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, options);
    defer retire(owner);
    const source = try render.PixelView.init(&.{ 0, 0, 255, 0, 255, 0, 0, 0 }, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 8,
        .max_bytes = 8,
        .format = .xrgb8888,
    });
    const texture = try owner.allocateTexture(source.extent, source.format);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    const geometry = try render.Geometry.root(extent, .{
        .logical = .{ .width = 2, .height = 1 },
        .physical = extent.bounds(),
    });
    var logical: vulkan.LogicalDestination = .{ .geometry = geometry, .rect = .{ .x = 0, .y = 0, .width = 0.3333333333333333, .height = 1 } };
    const sample: vulkan.Sample = .{
        .texture = texture,
        .source = source.extent.bounds(),
        .destination = .{ .logical = &logical },
        .filter = .nearest,
    };
    var bytes: [12]u8 = undefined;
    const actual = try render.Target.init(&bytes, .{ .width_px = 3, .height_px = 1, .stride_bytes = 12, .max_bytes = 12 });
    try support.drawSamples(owner, ink, &.{}, &.{sample});
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), &bytes);
    logical.rect.width = 0.33333333333333337;
    try support.drawSamples(owner, ink, &.{}, &.{sample});
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &bytes);
    const before = bytes;
    logical.rect.width = 2;
    try std.testing.expectError(error.MappingBudget, support.drawSamples(owner, ink, &.{}, &.{ sample, sample }));
    logical.rect.x = std.math.nan(f64);
    try std.testing.expectError(error.InvalidGeometry, support.drawSamples(owner, ink, &.{}, &.{sample}));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &before, &bytes);
    logical.rect.x = 0;
    try support.drawSamples(owner, ink, &.{}, &.{sample}); // exact capacity admitted
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0, 255, 0, 0, 0, 255, 0, 0, 0 }, &bytes);
    var unavailable_options = options;
    unavailable_options.mapping_coordinates = 0;
    const unavailable = try vulkan.Offscreen.init(std.testing.allocator, unavailable_options);
    defer retire(unavailable);
    const other = try unavailable.allocateTexture(source.extent, source.format);
    try unavailable.updateTexture(other, .{ .x = 0, .y = 0 }, source);
    var invalid = sample;
    invalid.texture = other;
    try std.testing.expectError(error.MappingUnavailable, support.drawSamples(unavailable, ink, &.{}, &.{invalid}));
}

test "mapping capacity admission and preparation allocation rollback" {
    const extent: render.Extent = .{ .width = 16, .height = 16 };
    var options: vulkan.Options = .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 256,
        .mapping_coordinates = 2 * 1024 * 1024 + 1,
        .max_commands = 2,
        .max_allocation_bytes = 8 * 1024 * 1024,
    };
    try std.testing.expectError(error.MappingBudget, vulkan.Offscreen.init(std.testing.allocator, options));
    options.mapping_coordinates = 64;
    // State, registry and prepared-list allocations have independent rollback.
    for (0..3) |index| {
        var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        try std.testing.expectError(error.OutOfMemory, vulkan.Offscreen.init(allocator.allocator(), options));
    }
}

test "ordered fills overwrite earlier samples and later blends see the fill" {
    const extent: render.Extent = .{ .width = 4, .height = 1 };
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: render.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const blue: render.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 1,
        .max_commands = 8,
        .max_allocation_bytes = 1024 * 1024,
        .composite = true,
    });
    defer retire(owner);
    const source = try render.PixelView.init(&.{128}, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 1,
        .max_bytes = 1,
        .format = .alpha8,
    });
    const texture = try owner.allocateTexture(source.extent, source.format);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    const left: render.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const right: render.Rect = .{ .x = 3, .y = 0, .width = 1, .height = 1 };
    const sample: vulkan.Sample = .{ .texture = texture, .source = source.extent.bounds(), .destination = .{ .physical = left } };
    var remote = sample;
    remote.destination.physical = right;
    var commands = [_]vulkan.Command{
        .{ .fill = .{ .rect = left, .color = red } },
        .{ .sample = sample },
        .{ .sample = remote },
        .{ .fill = .{ .rect = left, .color = green } },
        .{ .sample = sample },
        .{ .fill = .{ .rect = .{ .x = 1, .y = 0, .width = 1, .height = 1 }, .color = blue } },
        .{ .fill = .{ .rect = right, .color = red } },
    };
    var bytes: [16]u8 = undefined;
    const actual = try render.Target.init(&bytes, .{ .width_px = 4, .height_px = 1, .stride_bytes = 16, .max_bytes = 16 });
    try owner.draw(black, &commands);
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &.{ 128, 255, 128, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 0 }, &bytes);
    const before = bytes;
    // A malformed late fill must refuse the entire list, not only that fill.
    commands[6].fill.rect = .{ .x = std.math.maxInt(i32), .y = 0, .width = 2, .height = 1 };
    try std.testing.expectError(error.InvalidGeometry, owner.draw(red, &commands));
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &before, &bytes);
}

test "seeded ordered solid and sampled draws preserve clipped fractional painter order" {
    const extent: render.Extent = .{ .width = 89, .height = 67 };
    const texture_extent: render.Extent = .{ .width = 13, .height = 11 };
    const pitch = extent.width * 4 + 3;
    var cpu: [pitch * extent.height + 5]u8 = @splat(0x4e);
    var gpu = cpu;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = pitch * extent.height };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const viewport: render.Viewport = .{ .logical = .{ .width = 69, .height = 51 }, .physical = .{ .x = 2, .y = 3, .width = 83, .height = 61 } };
    const child: render.Rect = .{ .x = 4, .y = 5, .width = 59, .height = 43 };
    const geometry = try (try render.Geometry.root(extent, viewport)).child(extent, child);
    const canvas = try (try render.Canvas.rootMapped(expected, viewport)).child(child);
    const seed: u64 = 0x6f72646572656431;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const ink: render.Rgb = .{ .red = 15, .green = 31, .blue = 63 };
    for ([_]bool{ false, true }) |composite| {
        const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
            .extent = extent,
            .max_textures = if (composite) 3 else 1,
            .max_texture_bytes = texture_extent.width * texture_extent.height * 4,
            .max_commands = 48,
            .max_allocation_bytes = 4 * 1024 * 1024,
            .mapping_coordinates = 4096,
            .composite = composite,
        });
        defer retire(owner);
        const formats = [_]render.PixelFormat{ .xrgb8888, .rgba8, .alpha8 };
        const count: usize = if (composite) 3 else 1;
        var sources: [3][13 * 11 * 4]u8 = undefined;
        var views: [3]render.PixelView = undefined;
        var handles: [3]render.Texture = undefined;
        for (formats[0..count], 0..) |pixel_format, i| {
            random.bytes(&sources[i]);
            views[i] = try render.PixelView.init(&sources[i], .{
                .extent = texture_extent,
                .stride_bytes = texture_extent.width * pixel_format.bytesPerPixel(),
                .max_bytes = sources[i].len,
                .format = pixel_format,
            });
            handles[i] = try owner.allocateTexture(texture_extent, pixel_format);
            try owner.updateTexture(handles[i], .{ .x = 0, .y = 0 }, views[i]);
        }
        var destinations: [48]vulkan.LogicalDestination = undefined;
        var commands: [48]vulkan.Command = undefined;
        for (0..32) |frame| {
            try expected.clear(ink);
            for (&commands, &destinations, 0..) |*command, *destination, i| {
                const rect: render.FractionalRect = .{
                    .x = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -16, 140))) / 4,
                    .y = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -16, 100))) / 4,
                    .width = @as(f64, @floatFromInt(random.intRangeAtMost(u32, 0, 109))) / 4,
                    .height = @as(f64, @floatFromInt(random.intRangeAtMost(u32, 0, 85))) / 4,
                };
                const color: render.Rgb = .{ .red = random.int(u8), .green = random.int(u8), .blue = random.int(u8) };
                if ((i + frame) % 3 == 0) {
                    try canvas.fillFractionalRect(rect, color);
                    command.* = .{ .fill = .{
                        .rect = (try geometry.project(extent, rect)) orelse .{ .x = 0, .y = 0, .width = 0, .height = 0 },
                        .color = color,
                    } };
                } else {
                    const resource = (i + frame) % count;
                    destination.* = .{ .geometry = geometry, .rect = rect };
                    const sampling: render.Sample = .{
                        .destination = rect,
                        .filter = if (i % 2 == 0) .linear else .nearest,
                        .opacity = if (composite) random.int(u8) else 255,
                    };
                    command.* = .{ .sample = .{
                        .texture = handles[resource],
                        .source = texture_extent.bounds(),
                        .destination = .{ .logical = destination },
                        .filter = sampling.filter,
                        .opacity = sampling.opacity,
                        .tint = color,
                    } };
                    if (formats[resource] == .alpha8) try canvas.drawMask(views[resource], sampling, color) else try canvas.drawImage(views[resource], sampling);
                }
            }
            try owner.draw(ink, &commands);
            try owner.readback(actual);
            errdefer std.debug.print("ordered replay seed={x} composite={} frame={d}\n", .{ seed, composite, frame });
            try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        }
    }
}
