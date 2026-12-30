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
    const formats = [_]render.PixelFormat{ .xrgb8888, .rgba8, .alpha8, .argb8888_premultiplied };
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
        const owner = try support.init(allocator, .{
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
    const owner = try support.init(std.testing.allocator, options);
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
    const unavailable = try support.init(std.testing.allocator, unavailable_options);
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
    try std.testing.expectError(error.MappingBudget, support.init(std.testing.allocator, options));
    options.mapping_coordinates = 64;
    try support.checkInitRollback(options);
}

test "ordered fills overwrite earlier samples and later blends see the fill" {
    const extent: render.Extent = .{ .width = 4, .height = 1 };
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: render.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const blue: render.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    const owner = try support.init(std.testing.allocator, .{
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
        const owner = try support.init(std.testing.allocator, .{
            .extent = extent,
            .max_textures = if (composite) 4 else 1,
            .max_texture_bytes = texture_extent.width * texture_extent.height * 4,
            .max_commands = 48,
            .max_allocation_bytes = 4 * 1024 * 1024,
            .mapping_coordinates = 4096,
            .composite = composite,
        });
        defer retire(owner);
        const formats = [_]render.PixelFormat{ .xrgb8888, .rgba8, .alpha8, .argb8888_premultiplied };
        const count: usize = if (composite) 4 else 1;
        var sources: [4][13 * 11 * 4]u8 = undefined;
        var views: [4]render.PixelView = undefined;
        var handles: [4]render.Texture = undefined;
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

test "target replacement preserves texture identities and exact pixels across sampling modes" {
    const allocator = std.testing.allocator;
    const small: render.Extent = .{ .width = 17, .height = 13 };
    const large: render.Extent = .{ .width = 59, .height = 41 };
    const source = try render.PixelView.init(&.{ 13, 31, 249, 255, 217, 71, 5, 91 }, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 8,
        .max_bytes = 8,
        .format = .xrgb8888,
    });
    const background: render.Rgb = .{ .red = 17, .green = 47, .blue = 79 };
    const pitch = large.width * 4 + 3;
    var cpu: [pitch * large.height + 5]u8 = undefined;
    var gpu: [cpu.len]u8 = undefined;
    for ([_]bool{ false, true }) |composite| {
        for ([_]bool{ false, true }) |mapped| {
            const owner = try support.init(allocator, .{
                .extent = small,
                .max_textures = 1,
                .max_texture_bytes = 8,
                .max_commands = 2,
                .mapping_coordinates = if (mapped) 128 else 0,
                .composite = composite,
                .max_allocation_bytes = 4 * 1024 * 1024,
            });
            defer retire(owner);
            const texture = try owner.allocateTexture(source.extent, source.format);
            try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
            const original = owner.info();
            const identity = owner.identity();
            for (0..6) |index| {
                const extent = if (index % 2 == 0) small else large;
                const changed = !std.meta.eql(extent, owner.targetExtent());
                try owner.resize(extent);
                try std.testing.expectEqual(extent, owner.targetExtent());
                try std.testing.expectEqual(identity, owner.identity());
                const info = owner.info();
                try std.testing.expectEqual(original.texture_bytes, info.texture_bytes);
                try std.testing.expectEqual(original.texture_payload_bytes, info.texture_payload_bytes);
                try std.testing.expectEqual(@as(u32, 1), info.texture_count);
                try std.testing.expect((try owner.textureInfo(texture)).ready);
                if (index % 2 == 0) {
                    try std.testing.expectEqual(original.image_bytes, info.image_bytes);
                    try std.testing.expectEqual(original.transfer_bytes, info.transfer_bytes);
                } else try std.testing.expect(info.transfer_bytes > original.transfer_bytes);
                const opts: render.Target.Options = .{
                    .width_px = extent.width,
                    .height_px = extent.height,
                    .stride_bytes = pitch,
                    .max_bytes = cpu.len,
                };
                @memset(&cpu, 0x53);
                @memset(&gpu, 0x53);
                const expected = try render.Target.init(&cpu, opts);
                const actual = try render.Target.init(&gpu, opts);
                if (changed) try std.testing.expectError(error.ImageUnavailable, owner.readback(actual));
                const viewport = try render.Viewport.fitExtent(extent, .{ .width = 37, .height = 29 });
                const logical: vulkan.LogicalDestination = .{
                    .geometry = try render.Geometry.root(extent, viewport),
                    .rect = .{ .x = -0.25, .y = 1.5, .width = 34.75, .height = 24.5 },
                };
                const physical: render.Rect = .{ .x = -2, .y = 1, .width = extent.width, .height = extent.height - 1 };
                const opacity: u8 = if (composite) 137 else 255;
                const sampling: render.Sample = .{
                    .destination = if (mapped) logical.rect else render.FractionalRect.fromRect(physical),
                    .filter = .linear,
                    .opacity = opacity,
                };
                const canvas = if (mapped) try render.Canvas.rootMapped(expected, viewport) else try render.Canvas.root(expected);
                try expected.clear(background);
                try canvas.drawImage(source, sampling);
                try owner.draw(background, &.{.{ .sample = .{
                    .texture = texture,
                    .source = source.extent.bounds(),
                    .destination = if (mapped) .{ .logical = &logical } else .{ .physical = physical },
                    .filter = sampling.filter,
                    .opacity = opacity,
                } }});
                try owner.readback(actual);
                try std.testing.expectEqualSlices(u8, &cpu, &gpu);
                // A same-size request retains the completed raster.
                try owner.resize(extent);
                try owner.readback(actual);
                try std.testing.expectEqualSlices(u8, &cpu, &gpu);
            }
        }
    }
}

test "replacement budget includes old storage and rolls back a late transfer refusal" {
    const allocator = std.testing.allocator;
    const small: render.Extent = .{ .width = 16, .height = 16 };
    const large: render.Extent = .{ .width = 193, .height = 129 };
    var options: vulkan.Options = .{
        .extent = small,
        .max_commands = 1,
        .max_allocation_bytes = 4 * 1024 * 1024,
    };
    const sizing = try support.init(allocator, options);
    const before = sizing.info();
    try sizing.resize(large);
    const after = sizing.info();
    try sizing.deinit();
    // Both targets fit individually, but not simultaneously with both
    // transfer buffers. The replacement image itself can be admitted.
    options.max_allocation_bytes = before.image_bytes + before.transfer_bytes + after.image_bytes + after.transfer_bytes - 1;
    const owner = try support.init(allocator, options);
    defer retire(owner);
    const color: render.Rgb = .{ .red = 11, .green = 59, .blue = 127 };
    try owner.draw(color, &.{});
    var pixels: [16 * 16 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = 16, .height_px = 16, .stride_bytes = 64, .max_bytes = pixels.len });
    try owner.readback(target);
    const completed = pixels;
    try std.testing.expectError(error.MemoryBudget, owner.resize(large));
    try std.testing.expectEqual(small, owner.targetExtent());
    try std.testing.expectEqual(before.image_bytes, owner.info().image_bytes);
    try std.testing.expectEqual(before.transfer_bytes, owner.info().transfer_bytes);
    try std.testing.expectError(error.InvalidExtent, owner.resize(.{ .width = 0, .height = 16 }));
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &completed, &pixels);
    // A rejected replacement does not poison the owner.
    try owner.resize(.{ .width = 9, .height = 7 });
    try owner.draw(color, &.{});
}

test "replacement reuses sufficient coordinate storage and rebinds uninitialized images" {
    const allocator = std.testing.allocator;
    const small: render.Extent = .{ .width = 7, .height = 5 };
    const large: render.Extent = .{ .width = 19, .height = 11 };
    const owner = try support.init(allocator, .{
        .extent = small,
        .max_textures = 1,
        .max_texture_bytes = 64,
        .max_commands = 1,
        .mapping_coordinates = 1024,
        .reserve_transfer_bytes = 8192,
        .composite = true,
        .max_allocation_bytes = 1024 * 1024,
    });
    defer retire(owner);
    const source = try render.PixelView.init(&.{128}, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 1,
        .max_bytes = 1,
        .format = .alpha8,
    });
    const handle = try owner.allocateTexture(source.extent, source.format);
    const before = owner.info();
    try owner.resize(large);
    try std.testing.expectEqual(before.transfer_bytes, owner.info().transfer_bytes);
    try std.testing.expectEqual(before.texture_bytes, owner.info().texture_bytes);
    try std.testing.expect(!(try owner.textureInfo(handle)).ready);
    const geometry = try render.Geometry.root(large, null);
    const logical: vulkan.LogicalDestination = .{
        .geometry = geometry,
        .rect = render.FractionalRect.fromRect(large.bounds()),
    };
    const command: vulkan.Command = .{ .sample = .{
        .texture = handle,
        .source = source.extent.bounds(),
        .destination = .{ .logical = &logical },
        .filter = .linear,
    } };
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    try std.testing.expectError(error.TextureUnavailable, owner.draw(black, &.{command}));
    try owner.updateTexture(handle, .{ .x = 0, .y = 0 }, source);
    try owner.draw(black, &.{command});
    var bytes: [19 * 11 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{
        .width_px = 19,
        .height_px = 11,
        .stride_bytes = 76,
        .max_bytes = bytes.len,
    });
    try owner.readback(target);
    for (0..19 * 11) |index| try std.testing.expectEqualSlices(u8, &.{ 128, 128, 128, 0 }, bytes[index * 4 ..][0..4]);
}

test "explicit transfer reservation survives shrink and is admitted against budget" {
    const allocator = std.testing.allocator;
    const small: render.Extent = .{ .width = 16, .height = 16 };
    const large: render.Extent = .{ .width = 73, .height = 49 };
    var options: vulkan.Options = .{
        .extent = small,
        .max_commands = 1,
        .max_allocation_bytes = 1024 * 1024,
        .reserve_transfer_bytes = 8192,
    };
    const owner = try support.init(allocator, options);
    defer retire(owner);
    const original = owner.info();
    try std.testing.expect(original.transfer_bytes >= options.reserve_transfer_bytes);
    try owner.resize(.{ .width = 9, .height = 7 });
    try std.testing.expectEqual(original.transfer_bytes, owner.info().transfer_bytes);
    try owner.resize(large);
    try std.testing.expectEqual(original.transfer_bytes, owner.info().transfer_bytes);
    const ink: render.Rgb = .{ .red = 9, .green = 33, .blue = 91 };
    try owner.draw(ink, &.{});
    var large_bytes: [large.width * large.height * 4]u8 = undefined;
    try owner.readback(try render.Target.init(&large_bytes, .{
        .width_px = large.width,
        .height_px = large.height,
        .stride_bytes = large.width * 4,
        .max_bytes = large_bytes.len,
    }));
    try std.testing.expect(owner.info().transfer_bytes >= @as(u64, large.width) * large.height * 4);
    try std.testing.expect(owner.info().transfer_bytes > original.transfer_bytes);
    try owner.resize(small);
    try std.testing.expectEqual(original.transfer_bytes, owner.info().transfer_bytes);
    try owner.draw(ink, &.{});
    var bytes: [16 * 16 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{
        .width_px = 16,
        .height_px = 16,
        .stride_bytes = 64,
        .max_bytes = bytes.len,
    });
    try owner.readback(target);
    for (0..16 * 16) |index| try std.testing.expectEqualSlices(u8, &.{ 91, 33, 9, 0 }, bytes[index * 4 ..][0..4]);
    options.reserve_transfer_bytes = @intCast(options.max_allocation_bytes);
    try std.testing.expectError(error.MemoryBudget, support.init(allocator, options));
}

test "dependency groups close at bounded capacity and preserve nonadjacent overlap" {
    const extent: render.Extent = .{ .width = 129, .height = 1 };
    const owner = try support.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 1,
        .max_commands = 132,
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
    const ink: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    var commands: [132]vulkan.Command = undefined;
    for (commands[0..129], 0..) |*command, x| {
        command.* = .{ .sample = .{
            .texture = texture,
            .source = source.extent.bounds(),
            .destination = .{ .physical = .{ .x = @intCast(x), .y = 0, .width = 1, .height = 1 } },
        } };
    }
    commands[129] = commands[0];
    commands[130] = .{ .fill = .{
        .rect = .{ .x = 128, .y = 0, .width = 1, .height = 1 },
        .color = .{ .red = 255, .green = 0, .blue = 0 },
    } };
    commands[131] = commands[128];
    try owner.draw(ink, &commands);
    var bytes: [129 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{
        .width_px = 129,
        .height_px = 1,
        .stride_bytes = 129 * 4,
        .max_bytes = bytes.len,
    });
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &.{ 192, 192, 192, 0 }, bytes[0..4]);
    for (1..128) |index| try std.testing.expectEqualSlices(u8, &.{ 128, 128, 128, 0 }, bytes[index * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 128, 128, 255, 0 }, bytes[128 * 4 ..][0..4]);
}

test "integer source formats preserve every byte and host-endian XRGB channel order" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 256, .height = 3 };
    const source_extent: render.Extent = .{ .width = 256, .height = 1 };
    const owner = try support.init(allocator, .{
        .extent = extent,
        .max_textures = 3,
        .max_texture_bytes = 1024,
        .max_commands = 3,
        .composite = true,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer retire(owner);
    var xrgb: [256 * 4 + 3]u8 = @splat(0x5e);
    var rgba: [256 * 4 + 5]u8 = @splat(0x7b);
    var alpha: [256 + 7]u8 = @splat(0x36);
    for (0..256) |index| {
        const v: u8 = @intCast(index);
        xrgb[index * 4 ..][0..4].* = .{ v, v ^ 91, 255 - v, v ^ 157 };
        rgba[index * 4 ..][0..4].* = .{ v, 255 - v, v ^ 179, v };
        alpha[index] = v;
    }
    const views = [_]render.PixelView{
        try render.PixelView.init(&xrgb, .{ .extent = source_extent, .stride_bytes = xrgb.len, .max_bytes = xrgb.len, .format = .xrgb8888 }),
        try render.PixelView.init(&rgba, .{ .extent = source_extent, .stride_bytes = rgba.len, .max_bytes = rgba.len, .format = .rgba8 }),
        try render.PixelView.init(&alpha, .{ .extent = source_extent, .stride_bytes = alpha.len, .max_bytes = alpha.len, .format = .alpha8 }),
    };
    var commands: [3]vulkan.Command = undefined;
    const tint: render.Rgb = .{ .red = 17, .green = 213, .blue = 127 };
    const background: render.Rgb = .{ .red = 31, .green = 73, .blue = 149 };
    for (views, &commands, 0..) |view, *command, row| {
        const texture = try owner.allocateTexture(view.extent, view.format);
        try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, view);
        command.* = .{ .sample = .{
            .texture = texture,
            .source = source_extent.bounds(),
            .destination = .{ .physical = .{ .x = 0, .y = @intCast(row), .width = 256, .height = 1 } },
            .filter = .nearest,
            .tint = tint,
        } };
    }
    const pitch = 256 * 4 + 3;
    var actual: [pitch * 3 + 5]u8 = @splat(0x53);
    const target = try render.Target.init(&actual, .{
        .width_px = 256,
        .height_px = 3,
        .stride_bytes = pitch,
        .max_bytes = pitch * 3,
    });
    try owner.draw(background, &commands);
    try owner.readback(target);
    for (0..256) |index| {
        const v: u32 = @intCast(index);
        const x: u8 = @intCast(v);
        try std.testing.expectEqualSlices(u8, &.{ x, x ^ 91, 255 - x, 0 }, actual[index * 4 ..][0..4]);
        const prior = [_]u32{ background.blue, background.green, background.red };
        const foregrounds = [_][3]u32{ .{ v ^ 179, 255 - v, v }, .{ tint.blue, tint.green, tint.red } };
        for (foregrounds, 1..) |foreground, row| {
            var expected: [4]u8 = @splat(0);
            for (foreground, prior, 0..) |channel, before, c| {
                expected[c] = @intCast((channel * v + before * (255 - v) + 127) / 255);
            }
            try std.testing.expectEqualSlices(u8, &expected, actual[row * pitch + index * 4 ..][0..4]);
        }
    }
    for (0..3) |row| try std.testing.expectEqualSlices(u8, &.{ 0x53, 0x53, 0x53 }, actual[row * pitch + 1024 ..][0..3]);
    try std.testing.expectEqualSlices(u8, &.{ 0x53, 0x53, 0x53, 0x53, 0x53 }, actual[pitch * 3 ..]);
}

test "owned list admits once, protects sources, and consumes its exact lease" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 4, .height = 2 };
    const options: vulkan.Options = .{
        .extent = extent,
        .max_textures = 2,
        .max_texture_bytes = 4,
        .max_commands = 2,
        .mapping_coordinates = 8,
        .composite = true,
        .max_allocation_bytes = 1024 * 1024,
    };
    const owner = try support.init(allocator, options);
    defer retire(owner);
    const other = try support.init(allocator, options);
    defer retire(other);
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const a = try owner.allocateTexture(source.extent, source.format);
    try owner.updateTexture(a, .{ .x = 0, .y = 0 }, source);
    const ink: render.Rgb = .{ .red = 11, .green = 23, .blue = 47 };
    const white: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const prior: render.Rgb = .{ .red = 2, .green = 3, .blue = 5 };
    try owner.draw(prior, &.{});
    var bytes: [4 * 2 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{
        .width_px = 4,
        .height_px = 2,
        .stride_bytes = 16,
        .max_bytes = bytes.len,
    });
    try owner.readback(target);
    const before = bytes;
    const list = try owner.beginList();
    try std.testing.expectError(error.FrameActive, owner.beginList());
    try std.testing.expectError(error.FrameActive, owner.draw(ink, &.{}));
    try std.testing.expectError(error.FrameActive, owner.readback(target));
    try std.testing.expectError(error.FrameActive, owner.resize(extent));
    try std.testing.expectError(error.FrameActive, owner.destroyTexture(a));
    try std.testing.expectError(error.FrameActive, owner.updateTexture(a, .{ .x = 0, .y = 0 }, source));

    var forged = list;
    forged.serial += 1;
    try std.testing.expectError(error.StaleFrame, forged.clear(ink));
    forged = list;
    forged.owner = other;
    try std.testing.expectError(error.WrongOwner, forged.abort());
    const geometry = try render.Geometry.root(extent, null);
    const left: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .filter = .linear };
    try std.testing.expectError(error.ImageUnavailable, list.sample(a, geometry, left, white, false));
    try list.clear(ink);
    try list.sample(a, geometry, left, white, false);

    // A cold glyph may be allocated and initialized while commands exist.
    // It cannot be used before initialization or modified afterward.
    const b = try owner.allocateTexture(source.extent, source.format);
    try std.testing.expectError(error.TextureUnavailable, list.sample(b, geometry, left, white, false));
    const green = try render.PixelView.init(&.{ 0, 255, 0, 255 }, .{
        .extent = source.extent,
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    try owner.updateTexture(b, .{ .x = 0, .y = 0 }, green);
    try std.testing.expectError(error.FrameActive, owner.updateTexture(b, .{ .x = 0, .y = 0 }, source));

    var invisible = left;
    invisible.opacity = 0;
    invisible.destination.x = 99;
    try list.sample(a, geometry, invisible, white, false);
    invisible.source = .{ .x = 0, .y = 0, .width = 2, .height = 1 };
    try std.testing.expectError(error.InvalidSourceRegion, list.sample(a, geometry, invisible, white, false));
    invisible.source = null;
    var invalid_geometry = geometry;
    invalid_geometry.clip.?.width = 5;
    try std.testing.expectError(error.InvalidGeometry, list.sample(a, invalid_geometry, invisible, white, false));
    try std.testing.expectError(error.FormatMismatch, list.sample(a, geometry, invisible, white, true));
    var right = left;
    right.destination.x = 2;
    try list.sample(b, geometry, right, white, false);
    // A visible zero-opacity mapping consumes neither a command nor
    // coordinates, even with both capacities exhausted.
    invisible.destination = left.destination;
    try list.sample(a, geometry, invisible, white, false);
    try std.testing.expectError(error.CommandBudget, list.sample(a, geometry, left, white, false));
    // Both valid samples exactly fill the coordinate capacity.
    try list.submit();
    try std.testing.expectError(error.StaleFrame, list.abort());
    try std.testing.expectError(error.StaleFrame, list.sample(a, geometry, left, white, false));
    try std.testing.expectError(error.GpuBusy, owner.beginList());
    try owner.wait();
    try owner.readback(target);
    for (0..2) |y| {
        for (0..4) |x| {
            const expected: [4]u8 = if (x < 2) .{ 0, 0, 255, 0 } else .{ 0, 255, 0, 0 };
            try std.testing.expectEqualSlices(u8, &expected, bytes[(y * 4 + x) * 4 ..][0..4]);
        }
    }
    const completed = bytes;
    const next = try owner.beginList();
    try std.testing.expectError(error.StaleFrame, list.submit());
    try next.clear(ink);
    // 6 + 4 coordinates, beyond the fixed budget. Refusal must
    // preserve the old image and retain the lease until clear/abort.
    var full = left;
    full.destination.width = 4;
    try next.sample(a, geometry, full, white, false);
    try next.sample(b, geometry, left, white, false);
    try std.testing.expectError(error.MappingBudget, next.submit());
    try next.abort();
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &completed, &bytes);
    const clear = try owner.beginList();
    try clear.clear(ink);
    try clear.sample(a, geometry, full, white, false);
    try clear.sample(b, geometry, left, white, false);
    try clear.clear(prior); // reset both command and coordinate budgets
    try clear.submit();
    try owner.wait();
    try owner.readback(target);
    try std.testing.expectEqualSlices(u8, &before, &bytes);
    try owner.destroyTexture(a);
    try owner.destroyTexture(b);
}

test "bilinear signed corrections preserve exact extreme alpha and opacity" {
    const extent: render.Extent = .{ .width = 29, .height = 23 };
    const source_extent: render.Extent = .{ .width = 2, .height = 2 };
    const allocator = std.testing.allocator;
    const owner = try support.init(allocator, .{
        .extent = extent,
        .max_textures = 3,
        .max_texture_bytes = 16,
        .max_commands = 2,
        .mapping_coordinates = 128,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .composite = true,
    });
    defer retire(owner);
    // Opposite rows maximize the signed vertical difference. Transparent
    // saturated colours must not leak through premultiplication.
    const rgba = [_]u8{ 255, 255, 255, 255, 255, 0, 255, 255, 0, 0, 0, 255, 0, 255, 255, 0 };
    const xrgb = [_]u8{ 255, 255, 255, 0, 255, 0, 255, 17, 0, 0, 0, 9, 0, 255, 255, 254 };
    const mask = [_]u8{ 255, 254, 0, 1 };
    const views = [_]render.PixelView{
        try render.PixelView.init(&rgba, .{ .extent = source_extent, .stride_bytes = 8, .max_bytes = rgba.len, .format = .rgba8 }),
        try render.PixelView.init(&xrgb, .{ .extent = source_extent, .stride_bytes = 8, .max_bytes = xrgb.len, .format = .xrgb8888 }),
        try render.PixelView.init(&mask, .{ .extent = source_extent, .stride_bytes = 2, .max_bytes = mask.len, .format = .alpha8 }),
    };
    var handles: [3]render.Texture = undefined;
    for (views, &handles) |view, *handle| {
        handle.* = try owner.allocateTexture(view.extent, view.format);
        try owner.updateTexture(handle.*, .{ .x = 0, .y = 0 }, view);
    }
    var cpu: [29 * 23 * 4]u8 = undefined;
    var gpu: [cpu.len]u8 = undefined;
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = cpu.len };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const viewport = try render.Viewport.fitExtent(extent, .{ .width = 17, .height = 13 });
    const geometry = try render.Geometry.root(extent, viewport);
    const physical: render.Rect = .{ .x = -1, .y = -2, .width = 29, .height = 23 };
    const logical: vulkan.LogicalDestination = .{
        .geometry = geometry,
        .rect = .{ .x = -0.125, .y = -0.375, .width = 16.75, .height = 13.25 },
    };
    const backgrounds = [_]render.Rgb{
        .{ .red = 0, .green = 0, .blue = 0 },
        .{ .red = 255, .green = 255, .blue = 255 },
        .{ .red = 255, .green = 0, .blue = 129 },
    };
    const tint: render.Rgb = .{ .red = 1, .green = 254, .blue = 128 };
    for (views, handles) |view, handle| {
        for (backgrounds) |background| {
            for ([_]u8{ 1, 127, 128, 254, 255 }) |opacity| {
                for ([_]bool{ false, true }) |mapped| {
                    try expected.clear(background);
                    const canvas = if (mapped) try render.Canvas.rootMapped(expected, viewport) else try render.Canvas.root(expected);
                    const sample: render.Sample = .{
                        .destination = if (mapped) logical.rect else render.FractionalRect.fromRect(physical),
                        .filter = .linear,
                        .opacity = opacity,
                    };
                    const command: vulkan.Command = .{ .sample = .{
                        .texture = handle,
                        .source = source_extent.bounds(),
                        .destination = if (mapped) .{ .logical = &logical } else .{ .physical = physical },
                        .filter = .linear,
                        .opacity = opacity,
                        .tint = tint,
                    } };
                    // Two draws force both positive and negative prior
                    // corrections to see the previously rounded result.
                    for (0..2) |_| {
                        if (view.format == .alpha8) try canvas.drawMask(view, sample, tint) else try canvas.drawImage(view, sample);
                    }
                    try owner.draw(background, &.{ command, command });
                    try owner.readback(actual);
                    try std.testing.expectEqualSlices(u8, &cpu, &gpu);
                }
            }
        }
    }
}
