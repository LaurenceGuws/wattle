const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");
const support = @import("vulkan_test_support.zig");
const retire = support.retire;

test "fill-only compute needs no viewport centre cache" {
    var host = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const owner = try vulkan.Offscreen.init(host.allocator(), .{
        .extent = .{ .width = 1, .height = 1 },
        .max_commands = 1,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .compute_tiles = true,
    });
    defer retire(owner);
    try std.testing.expect(host.allocated_bytes < 64 * 1024);
    try owner.draw(.{ .red = 1, .green = 2, .blue = 3 }, &.{});
}

test "compute tile link overflow refuses before changing the previous capture" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 1024, .height = 1024 };
    const owner = try vulkan.Offscreen.init(allocator, .{
        .extent = extent,
        .max_commands = 257,
        .max_allocation_bytes = 32 * 1024 * 1024,
        .compute_tiles = true,
    });
    defer retire(owner);
    const ink: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    try owner.draw(ink, &.{});
    const bytes = try allocator.alloc(u8, 1024 * 1024 * 4);
    defer allocator.free(bytes);
    const target = try render.Target.init(bytes, .{
        .width_px = 1024,
        .height_px = 1024,
        .stride_bytes = 4096,
        .max_bytes = bytes.len,
    });
    // 4096 tiles per full-target fill. The 257th would exceed 1Mi links.
    const command: vulkan.Command = .{ .fill = .{ .rect = extent.bounds(), .color = .{ .red = 255, .green = 0, .blue = 0 } } };
    const commands: [257]vulkan.Command = @splat(command);
    try std.testing.expectError(error.CommandBudget, owner.draw(command.fill.color, &commands));
    try owner.readback(target);
    for (0..1024 * 1024) |index| {
        try std.testing.expectEqualSlices(u8, &.{ 93, 47, 19, 0 }, bytes[index * 4 ..][0..4]);
    }
    try owner.draw(command.fill.color, &.{});
    try owner.readback(target);
    for (0..1024 * 1024) |index| {
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, bytes[index * 4 ..][0..4]);
    }
}

test "compute viewport centre reuse invalidates both exact axis keys" {
    const extent: render.Extent = .{ .width = 43, .height = 31 };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 1,
        .max_texture_bytes = 16,
        .max_commands = 4,
        .mapping_coordinates = 256,
        .composite = true,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .compute_tiles = true,
    });
    defer retire(owner);
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255, 0, 255, 0, 127, 0, 0, 255, 1, 255, 255, 0, 255 }, .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 8,
        .max_bytes = 16,
        .format = .rgba8,
    });
    const texture = try owner.allocateTexture(source.extent, source.format);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    var cpu: [43 * 31 * 4]u8 = undefined;
    var gpu: [cpu.len]u8 = undefined;
    const opts: render.Target.Options = .{ .width_px = 43, .height_px = 31, .stride_bytes = 172, .max_bytes = cpu.len };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const ink: render.Rgb = .{ .red = 31, .green = 59, .blue = 127 };
    // A and B differ in logical and physical extents; C shares B's
    // extent but moves its physical origin. A must be rebuilt again.
    const views = [_]render.Viewport{
        .{ .logical = .{ .width = 27, .height = 19 }, .physical = .{ .x = 0, .y = 0, .width = 43, .height = 31 } },
        .{ .logical = .{ .width = 13, .height = 11 }, .physical = .{ .x = 3, .y = 2, .width = 25, .height = 23 } },
        .{ .logical = .{ .width = 13, .height = 11 }, .physical = .{ .x = 7, .y = 5, .width = 25, .height = 23 } },
        .{ .logical = .{ .width = 27, .height = 19 }, .physical = .{ .x = 0, .y = 0, .width = 43, .height = 31 } },
    };
    const destination: render.FractionalRect = .{ .x = -0.375, .y = 0.125, .width = 12.5, .height = 10.75 };
    var logicals: [4]vulkan.LogicalDestination = undefined;
    var commands: [4]vulkan.Command = undefined;
    for (views, &logicals, &commands, 0..) |viewport, *logical, *command, index| {
        logical.* = .{ .geometry = try render.Geometry.root(extent, viewport), .rect = destination };
        command.* = .{ .sample = .{ .texture = texture, .destination = .{ .logical = logical }, .filter = if (index % 2 == 0) .linear else .nearest, .opacity = @intCast(120 + index * 31) } };
    }
    for (0..8) |frame| {
        try expected.clear(ink);
        for (0..4) |index| {
            const lane = (frame + index) % 4;
            const canvas = try render.Canvas.rootMapped(expected, views[lane]);
            try canvas.drawImage(source, .{ .destination = destination, .filter = commands[lane].sample.filter, .opacity = commands[lane].sample.opacity });
        }
        var ordered: [4]vulkan.Command = undefined;
        for (&ordered, 0..) |*op, index| op.* = commands[(frame + index) % 4];
        try owner.draw(ink, &ordered);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
    }
}

test "paired sampling exact for equal adjacent and distant source columns and single covered lanes" {
    const extent: render.Extent = .{ .width = 37, .height = 13 };
    const source_extent: render.Extent = .{ .width = 19, .height = 5 };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_textures = 4,
        .max_texture_bytes = 512,
        .max_commands = 2,
        .mapping_coordinates = 128,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
    });
    defer retire(owner);
    const formats = [_]render.PixelFormat{ .rgba8, .xrgb8888, .alpha8, .argb8888_premultiplied };
    var prng = std.Random.DefaultPrng.init(0x706169722d636f6c);
    const random = prng.random();
    const pitch = extent.width * 4 + 5;
    var cpu: [pitch * extent.height + 3]u8 = @splat(0x53);
    var gpu = cpu;
    const opts: render.Target.Options = .{
        .width_px = extent.width,
        .height_px = extent.height,
        .stride_bytes = pitch,
        .max_bytes = pitch * extent.height,
    };
    const expected = try render.Target.init(&cpu, opts);
    const actual = try render.Target.init(&gpu, opts);
    const geometry = try render.Geometry.root(extent, null);
    const canvas = try render.Canvas.root(expected);
    const ink: render.Rgb = .{ .red = 197, .green = 7, .blue = 79 };
    const tint: render.Rgb = .{ .red = 1, .green = 213, .blue = 137 };
    for (formats) |pixel_format| {
        const stride = source_extent.width * pixel_format.bytesPerPixel() + 3;
        var storage: [(19 * 4 + 3) * 5]u8 = undefined;
        const bytes = storage[0 .. stride * source_extent.height];
        random.bytes(bytes);
        const source = try render.PixelView.init(bytes, .{
            .extent = source_extent,
            .stride_bytes = stride,
            .max_bytes = bytes.len,
            .format = pixel_format,
        });
        const texture = try owner.allocateTexture(source_extent, pixel_format);
        try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
        for ([_]u32{ 1, 2, 3, 5, 17, 31, 39 }) |width| {
            for ([_]i32{ -3, -1, 0, 1, 15, 35, 36 }) |x| {
                for ([_]render.Filter{ .nearest, .linear }) |filter| {
                    for ([_]bool{ false, true }) |mapped| {
                        const physical: render.Rect = .{ .x = x, .y = -1, .width = width, .height = 11 };
                        const crop: render.Rect = .{ .x = 1, .y = 1, .width = 17, .height = 4 };
                        var rect = render.FractionalRect.fromRect(physical);
                        if (mapped) {
                            rect.x += 0.125;
                            rect.width += 0.375;
                        }
                        const logical: vulkan.LogicalDestination = .{ .geometry = geometry, .rect = rect };
                        const opacity: u8 = if ((width & 1) != 0) 255 else 129;
                        const sample: render.Sample = .{
                            .source = crop,
                            .destination = rect,
                            .filter = filter,
                            .opacity = opacity,
                        };
                        const cmd: vulkan.Command = .{ .sample = .{
                            .texture = texture,
                            .source = crop,
                            .destination = if (mapped) .{ .logical = &logical } else .{ .physical = physical },
                            .filter = filter,
                            .opacity = opacity,
                            .tint = tint,
                        } };
                        try expected.clear(ink);
                        for (0..2) |_| {
                            if (pixel_format == .alpha8) try canvas.drawMask(source, sample, tint) else try canvas.drawImage(source, sample);
                        }
                        try owner.draw(ink, &.{ cmd, cmd });
                        try owner.readback(actual);
                        errdefer std.debug.print("paired sample replay format={t} x={d} width={d} filter={t} mapped={}\n", .{ pixel_format, x, width, filter, mapped });
                        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
                    }
                }
            }
        }
    }
}

test "compute resize rolls back host work allocation after GPU replacement admission" {
    const small: render.Extent = .{ .width = 17, .height = 13 };
    const large: render.Extent = .{ .width = 193, .height = 129 };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const owner = try vulkan.Offscreen.init(failing.allocator(), .{
        .extent = small,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .max_commands = 4,
        .mapping_coordinates = 512,
        .max_allocation_bytes = 8 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
        .overlap_upload_bytes = 4,
    });
    defer retire(owner);
    const red = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const texture = try owner.allocateTexture(red.extent, red.format);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, red);
    const original = owner.info();
    const identity = owner.identity();
    const ink: render.Rgb = .{ .red = 11, .green = 43, .blue = 79 };
    try owner.draw(ink, &.{.{ .sample = .{ .texture = texture, .destination = .{ .physical = small.bounds() } } }});
    var prior: [17 * 13 * 4]u8 = undefined;
    const old = try render.Target.init(&prior, .{ .width_px = small.width, .height_px = small.height, .stride_bytes = small.width * 4, .max_bytes = prior.len });
    try owner.readback(old);
    const completed = prior;
    const old_live = failing.allocated_bytes - failing.freed_bytes;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, owner.resize(large));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(old_live, failing.allocated_bytes - failing.freed_bytes);
    try std.testing.expectEqual(original, owner.info());
    try std.testing.expectEqual(small, owner.targetExtent());
    try std.testing.expectEqual(identity, owner.identity());
    try owner.readback(old);
    try std.testing.expectEqualSlices(u8, &completed, &prior);
    try std.testing.expectError(error.InvalidExtent, owner.resize(.{ .width = 4097, .height = 1 }));
    try owner.resize(small);
    try owner.readback(old);
    try std.testing.expectEqualSlices(u8, &completed, &prior);
    failing.fail_index = std.math.maxInt(usize);
    try owner.resize(large);
    try std.testing.expectEqual(identity, owner.identity());
    try std.testing.expectEqual(original.texture_bytes, owner.info().texture_bytes);
    try std.testing.expect((try owner.textureInfo(texture)).ready);
    var pixels: [193 * 129 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = large.width, .height_px = large.height, .stride_bytes = large.width * 4, .max_bytes = pixels.len });
    try std.testing.expectError(error.ImageUnavailable, owner.readback(target));
    const list = try owner.beginOverlapList();
    try list.clear(ink);
    const green = try render.PixelView.init(&.{ 0, 255, 0, 255 }, .{
        .extent = red.extent,
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    try list.stageTexture(texture, green);
    const geometry = try render.Geometry.root(large, null);
    try list.sample(texture, geometry, .{ .destination = render.FractionalRect.fromRect(large.bounds()), .filter = .linear }, ink, false);
    try list.prepare();
    try list.submit();
    try owner.wait();
    try owner.readback(target);
    for (0..193 * 129) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0 }, pixels[i * 4 ..][0..4]);
    try owner.resize(small);
    try std.testing.expectEqual(original, owner.info());
    try std.testing.expectEqual(old_live, failing.allocated_bytes - failing.freed_bytes);
    try owner.draw(ink, &.{.{ .sample = .{ .texture = texture, .destination = .{ .physical = small.bounds() } } }});
    try owner.readback(old);
    for (0..17 * 13) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0 }, prior[i * 4 ..][0..4]);
}

test "explicit tile and transfer reservations survive resize without host work allocation" {
    const small: render.Extent = .{ .width = 17, .height = 13 };
    const large: render.Extent = .{ .width = 193, .height = 129 };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var options: vulkan.Options = .{
        .extent = small,
        .max_commands = 4,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .reserve_transfer_bytes = large.width * large.height * 4,
        .reserve_tile_extent = large,
        .compute_tiles = true,
    };
    const owner = try vulkan.Offscreen.init(failing.allocator(), options);
    defer retire(owner);
    const before = owner.info();
    const color: render.Rgb = .{ .red = 11, .green = 43, .blue = 79 };
    const live = failing.allocated_bytes - failing.freed_bytes;
    failing.fail_index = failing.alloc_index;
    for (0..40) |index| {
        const size = if (index % 2 == 0) large else small;
        try owner.resize(size);
        try std.testing.expectEqual(before.transfer_bytes, owner.info().transfer_bytes);
        try std.testing.expectEqual(live, failing.allocated_bytes - failing.freed_bytes);
        try owner.draw(color, &.{});
    }
    try std.testing.expect(!failing.has_induced_failure);
    var pixels: [17 * 13 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = small.width, .height_px = small.height, .stride_bytes = small.width * 4, .max_bytes = pixels.len });
    try owner.readback(target);
    for (0..17 * 13) |i| try std.testing.expectEqualSlices(u8, &.{ 79, 43, 11, 0 }, pixels[i * 4 ..][0..4]);
    options.reserve_tile_extent = .{ .width = 4097, .height = 1 };
    try std.testing.expectError(error.InvalidExtent, vulkan.Offscreen.init(std.testing.allocator, options));
    options.reserve_tile_extent = .{ .width = 0, .height = 1 };
    try std.testing.expectError(error.InvalidExtent, vulkan.Offscreen.init(std.testing.allocator, options));
    options.reserve_tile_extent = large;
    options.compute_tiles = false;
    try std.testing.expectError(error.BackendUnavailable, vulkan.Offscreen.init(std.testing.allocator, options));
    options.compute_tiles = true;
    options.max_allocation_bytes = before.image_bytes + before.transfer_bytes - 1;
    try std.testing.expectError(error.MemoryBudget, vulkan.Offscreen.init(std.testing.allocator, options));
}

test "explicit sole-target execution resize preserves fixed multi-target admission" {
    const small: render.Extent = .{ .width = 17, .height = 13 };
    const large: render.Extent = .{ .width = 193, .height = 129 };
    const ink: render.Rgb = .{ .red = 11, .green = 43, .blue = 79 };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const owner = try vulkan.Offscreen.init(failing.allocator(), .{
        .extent = small,
        .max_targets = 2,
        .max_commands = 4,
        .max_allocation_bytes = 8 * 1024 * 1024,
        .compute_tiles = true,
    });
    defer retire(owner);
    const main = owner.currentTarget();
    const original = owner.info();
    try owner.draw(ink, &.{});
    try std.testing.expectError(error.MemoryBudget, owner.resize(large));
    const parked = try owner.createTarget(small);
    try std.testing.expectError(error.TargetActive, owner.resizeWithExecution(large));
    try owner.destroyTarget(parked);
    const before = try owner.targetInfo(main);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, owner.resizeWithExecution(large));
    try std.testing.expectEqual(before, try owner.targetInfo(main));
    try std.testing.expectEqual(original, owner.info());
    failing.fail_index = std.math.maxInt(usize);
    try owner.resizeWithExecution(large);
    try std.testing.expectEqual(main, owner.currentTarget());
    try std.testing.expect(!(try owner.targetInfo(main)).ready);
    try std.testing.expect(owner.info().transfer_bytes > original.transfer_bytes);
    const new = try owner.createTarget(large);
    try owner.selectTarget(new);
    try owner.draw(ink, &.{});
    try owner.selectTarget(main);
    try owner.destroyTarget(new);
    try owner.resizeWithExecution(small);
    try std.testing.expectEqual(original, owner.info());
    try owner.draw(ink, &.{});
    var pixels: [17 * 13 * 4]u8 = undefined;
    try owner.readback(try render.Target.init(&pixels, .{ .width_px = 17, .height_px = 13, .stride_bytes = 68, .max_bytes = pixels.len }));
    for (0..17 * 13) |i| try std.testing.expectEqualSlices(u8, &.{ 79, 43, 11, 0 }, pixels[i * 4 ..][0..4]);
}

test "compute transfer grows only at idle and charges both buffers before replacement" {
    const extent: render.Extent = .{ .width = 128, .height = 128 };
    var options: vulkan.Options = .{
        .extent = extent,
        .compute_tiles = true,
        .max_commands = 4,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .grow_transfer = true,
    };
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MemoryBudget, vulkan.Offscreen.init(allocator, options));
    options.reserve_transfer_bytes = 1024;
    const ink: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    const pixels = try allocator.alloc(u8, 128 * 128 * 4);
    defer allocator.free(pixels);
    const target = try render.Target.init(pixels, .{ .width_px = 128, .height_px = 128, .stride_bytes = 512, .max_bytes = pixels.len });
    const owner = try vulkan.Offscreen.init(allocator, options);
    defer retire(owner);
    const initial = owner.info();
    try owner.submitDraw(ink, &.{});
    try std.testing.expectError(error.GpuBusy, owner.readback(target));
    try owner.wait();
    try std.testing.expectEqual(initial.transfer_bytes, owner.info().transfer_bytes);
    try owner.readback(target);
    const grown = owner.info().transfer_bytes;
    try std.testing.expect(grown >= pixels.len);
    try owner.draw(ink, &.{});
    try owner.readback(target);
    try std.testing.expectEqual(grown, owner.info().transfer_bytes);
    for (0..128 * 128) |i| try std.testing.expectEqualSlices(u8, &.{ 93, 47, 19, 0 }, pixels[i * 4 ..][0..4]);

    options.max_allocation_bytes = initial.image_bytes + initial.transfer_bytes + pixels.len - 1;
    const tight = try vulkan.Offscreen.init(allocator, options);
    defer retire(tight);
    try tight.draw(ink, &.{});
    try std.testing.expectError(error.MemoryBudget, tight.readback(target));
    try std.testing.expectEqual(initial.transfer_bytes, tight.info().transfer_bytes);
    try tight.draw(ink, &.{});
}

test "compute transfer covers immediate and staged texture payloads across resize" {
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = .{ .width = 8, .height = 8 },
        .compute_tiles = true,
        .composite = true,
        .grow_transfer = true,
        .reserve_transfer_bytes = 64,
        .max_commands = 4,
        .max_textures = 2,
        .max_texture_bytes = 16384,
        .cold_upload_bytes = 16384,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer retire(owner);
    const pixels: [16384]u8 = @splat(255);
    const small = try render.PixelView.init(pixels[0..4096], .{
        .extent = .{ .width = 64, .height = 64 },
        .stride_bytes = 64,
        .max_bytes = 4096,
        .format = .alpha8,
    });
    const texture = try owner.allocateTexture(small.extent, small.format);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, small);
    try std.testing.expect(owner.info().transfer_bytes >= 4096);
    try owner.resize(.{ .width = 17, .height = 13 });
    const large = try render.PixelView.init(&pixels, .{
        .extent = .{ .width = 128, .height = 128 },
        .stride_bytes = 128,
        .max_bytes = pixels.len,
        .format = .alpha8,
    });
    const list = try owner.beginList();
    const staged = try owner.createStagedTexture(large);
    try list.abort();
    try owner.flushUploads();
    try std.testing.expect(owner.info().transfer_bytes >= pixels.len);
    try owner.destroyTexture(staged);
    try owner.destroyTexture(texture);
}
