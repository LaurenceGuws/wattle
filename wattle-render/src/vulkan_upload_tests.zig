const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");
const support = @import("vulkan_test_support.zig");

test "cold uploads copy exact rows preserve abort and compact cancellation across resize" {
    const cases = [_]struct { pool_bytes: u64, reserve_bytes: usize }{
        .{ .pool_bytes = 0, .reserve_bytes = 0 },
        .{ .pool_bytes = 64 * 1024, .reserve_bytes = 0 },
        .{ .pool_bytes = 0, .reserve_bytes = 4 },
    };
    for (cases) |case| {
        const initial: render.Extent = .{ .width = 4, .height = 2 };
        const extent: render.Extent = .{ .width = 7, .height = 3 };
        const owner = try support.init(std.testing.allocator, .{
            .extent = initial,
            .max_commands = 4,
            .max_textures = 5,
            .max_texture_bytes = 16,
            .cold_upload_bytes = 16,
            .mapping_coordinates = 64,
            .composite = true,
            .max_allocation_bytes = 4 * 1024 * 1024,
            .texture_pool_bytes = case.pool_bytes,
            .grow_transfer = case.reserve_bytes != 0,
            .reserve_transfer_bytes = case.reserve_bytes,
        });
        defer support.retire(owner);
        const ink: render.Rgb = .{ .red = 19, .green = 53, .blue = 97 };
        const white: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
        try owner.draw(ink, &.{});
        var prior: [4 * 2 * 4]u8 = undefined;
        const previous = try render.Target.init(&prior, .{ .width_px = 4, .height_px = 2, .stride_bytes = 16, .max_bytes = prior.len });
        try owner.readback(previous);
        const completed = prior;
        const mask_opts: render.PixelView.Options = .{
            .extent = .{ .width = 1, .height = 2 },
            .stride_bytes = 3,
            .max_bytes = 6,
            .format = .alpha8,
        };
        var mask_bytes: [6]u8 = .{ 127, 0x66, 0x77, 255, 0x88, 0x99 };
        const mask_original = mask_bytes;
        const mask = try render.PixelView.init(&mask_bytes, mask_opts);
        const rgba = try render.PixelView.init(&.{ 255, 0, 0, 255, 0, 255, 0, 127, 0x66, 0x77, 0x88 }, .{
            .extent = .{ .width = 2, .height = 1 },
            .stride_bytes = 11,
            .max_bytes = 11,
            .format = .rgba8,
        });
        const xrgb_opts: render.PixelView.Options = .{
            .extent = .{ .width = 1, .height = 1 },
            .stride_bytes = 4,
            .max_bytes = 4,
            .format = .xrgb8888,
        };
        var xrgb_bytes: [4]u8 = .{ 91, 27, 211, 0x77 };
        const xrgb_original = xrgb_bytes;
        const xrgb = try render.PixelView.init(&xrgb_bytes, xrgb_opts);
        const first = try owner.beginList();
        try first.clear(ink);
        const a = try owner.createStagedTexture(mask);
        const b = try owner.createStagedTexture(rgba);
        const c = try owner.createStagedTexture(xrgb);
        const full_info = owner.info();
        try std.testing.expectError(error.TextureBudget, owner.createStagedTexture(xrgb));
        try std.testing.expectEqual(full_info, owner.info());
        try std.testing.expect(!(try owner.textureInfo(a)).ready);
        try std.testing.expect(!(try owner.textureInfo(c)).ready);
        try std.testing.expectError(error.FrameActive, owner.flushUploads());
        try std.testing.expectError(error.TextureUnavailable, owner.updateTexture(a, .{ .x = 0, .y = 0 }, mask));
        @memset(&mask_bytes, 0);
        @memset(&xrgb_bytes, 0);
        // Clear and abort discard drawing, not the owned initial bytes.
        try first.clear(white);
        try first.abort();
        try owner.readback(previous);
        try std.testing.expectEqualSlices(u8, &completed, &prior);
        try owner.destroyTexture(b);
        try std.testing.expectError(error.StaleTexture, owner.textureInfo(b));
        try owner.resize(extent);
        try std.testing.expect(!(try owner.textureInfo(a)).ready);
        try std.testing.expect(!(try owner.textureInfo(c)).ready);
        const next = try owner.beginList();
        try next.clear(ink);
        const d = try owner.createStagedTexture(rgba);
        try std.testing.expectEqual(b.slot, d.slot);
        try std.testing.expect(b.generation != d.generation);
        try std.testing.expectError(error.TextureBudget, owner.createStagedTexture(xrgb));
        const geometry = try render.Geometry.root(extent, null);
        const mask_sample: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 3, .height = 3 }, .filter = .linear };
        const xrgb_sample: render.Sample = .{ .destination = .{ .x = 3, .y = 0, .width = 2, .height = 3 }, .filter = .nearest };
        const rgba_sample: render.Sample = .{ .destination = .{ .x = 5, .y = 0, .width = 2, .height = 3 }, .filter = .linear };
        try next.sample(a, geometry, mask_sample, white, true);
        try next.sample(c, geometry, xrgb_sample, white, false);
        try next.sample(d, geometry, rgba_sample, white, false);
        try next.submit();
        // Even an already-signaled physical fence must be observed.
        try std.testing.expect(!(try owner.textureInfo(a)).ready);
        try std.testing.expectError(error.GpuBusy, owner.flushUploads());
        try std.testing.expectError(error.GpuBusy, owner.destroyTexture(d));
        try owner.wait();
        try std.testing.expect((try owner.textureInfo(a)).ready);
        try std.testing.expect((try owner.textureInfo(c)).ready);
        try std.testing.expect((try owner.textureInfo(d)).ready);
        var cpu: [31 * 3 + 2]u8 = @splat(0x53);
        var gpu = cpu;
        const opts: render.Target.Options = .{ .width_px = 7, .height_px = 3, .stride_bytes = 31, .max_bytes = 31 * 3 };
        const expected = try render.Target.init(&cpu, opts);
        const actual = try render.Target.init(&gpu, opts);
        try expected.clear(ink);
        const canvas = try render.Canvas.root(expected);
        try canvas.drawMask(try render.PixelView.init(&mask_original, mask_opts), mask_sample, white);
        try canvas.drawImage(try render.PixelView.init(&xrgb_original, xrgb_opts), xrgb_sample);
        try canvas.drawImage(rgba, rgba_sample);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        // The whole reservation is reusable after observed batch completion.
        const last = try owner.beginList();
        try last.clear(ink);
        const e = try owner.createStagedTexture(rgba);
        try last.abort();
        try std.testing.expect(!(try owner.textureInfo(e)).ready);
        try std.testing.expectError(error.TextureUnavailable, owner.updateTexture(e, .{ .x = 0, .y = 0 }, rgba));
        try owner.flushUploads();
        try std.testing.expect((try owner.textureInfo(e)).ready);
        try owner.readback(actual);
        try std.testing.expectEqualSlices(u8, &cpu, &gpu);
        try owner.updateTexture(e, .{ .x = 0, .y = 0 }, rgba);
    }
}

test "cold reservation constructor and exact admission failure roll back" {
    var options: vulkan.Options = .{
        .extent = .{ .width = 7, .height = 3 },
        .max_commands = 2,
        .max_textures = 2,
        .max_texture_bytes = 4,
        .mapping_coordinates = 32,
        .cold_upload_bytes = 8,
        .composite = true,
        .max_allocation_bytes = 4 * 1024 * 1024,
    };
    try support.checkInitRollback(options);
    options.cold_upload_bytes = 7;
    try std.testing.expectError(error.TextureBudget, support.init(std.testing.allocator, options));
    options.cold_upload_bytes = 8;
    const owner = try support.init(std.testing.allocator, options);
    defer support.retire(owner);
    const source = try render.PixelView.init(&.{ 0, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    try std.testing.expectError(error.StaleFrame, owner.createStagedTexture(source));
    const info = owner.info();
    const list = try owner.beginList();
    const too_large = try render.PixelView.init(&.{ 0, 0, 0, 255, 0, 0, 0, 255 }, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 8,
        .max_bytes = 8,
        .format = .rgba8,
    });
    try std.testing.expectError(error.TextureBudget, owner.createStagedTexture(too_large));
    try std.testing.expectEqual(info, owner.info());
    const a = try owner.createStagedTexture(source);
    const b = try owner.createStagedTexture(source);
    try std.testing.expectError(error.TextureBudget, owner.createStagedTexture(source));
    try list.abort();
    try owner.destroyTexture(a);
    try owner.destroyTexture(b);
    try std.testing.expectEqual(info, owner.info());
    try owner.flushUploads();
    const next = try owner.beginList();
    const c = try owner.createStagedTexture(source);
    try next.abort();
    try owner.flushUploads();
    try std.testing.expect((try owner.textureInfo(c)).ready);
}

test "shared texture reservation refuses exact exhaustion and reuses retired generation" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 1, .height = 1 };
    var options: vulkan.Options = .{
        .extent = .{ .width = 4, .height = 2 },
        .max_textures = 3,
        .max_texture_bytes = 4,
        .max_commands = 4,
        .composite = true,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .cold_upload_bytes = 16,
        .mapping_coordinates = 64,
    };
    const probe = try support.init(allocator, options);
    const dedicated = try probe.allocateTexture(extent, .rgba8);
    const required = probe.info().texture_bytes;
    try probe.destroyTexture(dedicated);
    const dedicated_info = probe.info();
    try probe.deinit();
    try std.testing.expect(required >= 4);
    options.texture_pool_bytes = required - 1;
    {
        const small = try support.init(allocator, options);
        defer support.retire(small);
        const empty = small.info();
        try std.testing.expectError(error.MemoryBudget, small.allocateTexture(extent, .rgba8));
        try std.testing.expectEqual(empty, small.info());
    }
    options.texture_pool_bytes = required;
    options.max_allocation_bytes = dedicated_info.image_bytes + dedicated_info.transfer_bytes + required;
    const owner = try support.init(allocator, options);
    defer support.retire(owner);
    const reserved = owner.info();
    try std.testing.expectEqual(@as(u64, 0), reserved.texture_bytes);
    try std.testing.expectEqual(required, reserved.texture_pool_bytes);
    try std.testing.expectEqual(@as(?u32, null), reserved.texture_pool_memory_type);
    try std.testing.expectEqual(@as(u32, 0), reserved.texture_count);
    // The still-uncommitted reservation is unavailable to replacement
    // targets; refusal cannot consume it or change the current extent.
    try std.testing.expectError(error.MemoryBudget, owner.resize(.{ .width = 8, .height = 4 }));
    try std.testing.expectEqual(options.extent, owner.targetExtent());
    try std.testing.expectEqual(reserved, owner.info());
    const red = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{ .extent = extent, .stride_bytes = 4, .max_bytes = 4, .format = .rgba8 });
    const green = try render.PixelView.init(&.{ 0, 255, 0, 255 }, .{ .extent = extent, .stride_bytes = 4, .max_bytes = 4, .format = .rgba8 });
    const first = try owner.beginList();
    try first.clear(.{ .red = 0, .green = 0, .blue = 0 });
    const a = try owner.createStagedTexture(red);
    const full = owner.info();
    try std.testing.expectEqual(required, full.texture_bytes);
    try std.testing.expect(full.texture_pool_memory_type != null);
    var retired = full;
    retired.texture_count = 0;
    retired.texture_payload_bytes = 0;
    try std.testing.expectError(error.MemoryBudget, owner.createStagedTexture(green));
    try std.testing.expectEqual(full, owner.info());
    try first.abort();
    try owner.destroyTexture(a);
    try std.testing.expectEqual(retired, owner.info());
    const next = try owner.beginList();
    try next.clear(.{ .red = 0, .green = 0, .blue = 0 });
    const b = try owner.createStagedTexture(green);
    try std.testing.expectEqual(a.slot, b.slot);
    try std.testing.expect(a.generation != b.generation);
    try std.testing.expectError(error.StaleTexture, owner.textureInfo(a));
    const geometry = try render.Geometry.root(options.extent, null);
    try next.sample(b, geometry, .{ .destination = .{ .x = 0, .y = 0, .width = 4, .height = 2 }, .filter = .nearest }, .{ .red = 255, .green = 255, .blue = 255 }, false);
    try next.submit();
    try owner.wait();
    var pixels: [4 * 2 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = 4, .height_px = 2, .stride_bytes = 16, .max_bytes = pixels.len });
    try owner.readback(target);
    for (0..8) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0 }, pixels[i * 4 ..][0..4]);
    try owner.destroyTexture(b);
    try std.testing.expectEqual(retired, owner.info());
}

test "shared texture arena participates in constructor budget and rollback" {
    const options: vulkan.Options = .{
        .extent = .{ .width = 7, .height = 3 },
        .max_textures = 2,
        .max_texture_bytes = 16,
        .max_commands = 2,
        .composite = true,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .texture_pool_bytes = 64 * 1024,
    };
    try support.checkInitRollback(options);
    var tight = options;
    tight.max_allocation_bytes = options.texture_pool_bytes;
    try std.testing.expectError(error.MemoryBudget, support.init(std.testing.allocator, tight));
}

test "independent targets reserve actual simultaneous image budget and retire exact generations" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 32, .height = 16 };
    var options: vulkan.Options = .{
        .extent = extent,
        .max_targets = 3,
        .max_commands = 2,
        .max_allocation_bytes = 8 * 1024 * 1024,
    };
    var invalid = options;
    invalid.max_targets = 0;
    try std.testing.expectError(error.TargetLimit, support.init(allocator, invalid));
    invalid.max_targets = 65;
    try std.testing.expectError(error.TargetLimit, support.init(allocator, invalid));
    const probe = try support.init(allocator, options);
    const measured = probe.info();
    try probe.deinit();
    options.max_allocation_bytes = measured.image_bytes * 2 + measured.transfer_bytes;
    const owner = try support.init(allocator, options);
    defer support.retire(owner);
    const initial = owner.currentTarget();
    const parked = try owner.createTarget(extent);
    const full = owner.info();
    const list = try owner.beginList();
    try std.testing.expectError(error.FrameActive, owner.createTarget(extent));
    try std.testing.expectError(error.FrameActive, owner.selectTarget(parked));
    try std.testing.expectError(error.FrameActive, owner.resizeTarget(parked, extent));
    try std.testing.expectError(error.FrameActive, owner.destroyTarget(parked));
    try list.abort();
    try std.testing.expectError(error.MemoryBudget, owner.createTarget(.{ .width = 4096, .height = 4096 }));
    try std.testing.expectEqual(full, owner.info());
    try std.testing.expectEqual(@as(u32, 2), full.target_count);
    try std.testing.expectEqual(measured.image_bytes * 2, full.image_bytes);
    try std.testing.expectEqual(options.max_allocation_bytes, full.image_bytes + full.transfer_bytes);
    try std.testing.expectError(error.MemoryBudget, owner.createTarget(extent));
    try std.testing.expectEqual(full, owner.info());

    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const blue: render.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    try owner.draw(red, &.{});
    try owner.selectTarget(parked);
    try owner.draw(blue, &.{});
    try owner.selectTarget(initial);
    const initial_info = try owner.targetInfo(initial);
    const parked_info = try owner.targetInfo(parked);
    try owner.resizeTarget(initial, extent);
    try std.testing.expectEqual(initial_info, try owner.targetInfo(initial));
    try std.testing.expectError(error.MemoryBudget, owner.resizeTarget(parked, .{ .width = 16, .height = 16 }));
    try std.testing.expectEqual(initial_info, try owner.targetInfo(initial));
    try std.testing.expectEqual(parked_info, try owner.targetInfo(parked));
    try std.testing.expectEqual(full, owner.info());
    var pixels: [32 * 16 * 4]u8 = undefined;
    const capture = try render.Target.init(&pixels, .{ .width_px = 32, .height_px = 16, .stride_bytes = 128, .max_bytes = pixels.len });
    try owner.readback(capture);
    for (0..32 * 16) |index| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, pixels[index * 4 ..][0..4]);

    // Initial slot is not a privileged permanent image.
    try owner.selectTarget(parked);
    try owner.destroyTarget(initial);
    const next = try owner.createTarget(extent);
    try std.testing.expectEqual(initial.slot, next.slot);
    try std.testing.expect(initial.generation != next.generation);
    try std.testing.expectError(error.StaleTarget, owner.targetInfo(initial));
    try std.testing.expectError(error.StaleTarget, owner.destroyTarget(initial));
    try std.testing.expectError(error.WrongOwner, owner.selectTarget(.{
        .owner_identity = next.owner_identity +% 1,
        .slot = next.slot,
        .generation = next.generation,
    }));
    try owner.readback(capture);
    for (0..32 * 16) |index| try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0 }, pixels[index * 4 ..][0..4]);
    try owner.selectTarget(next);
    try std.testing.expectError(error.ImageUnavailable, owner.readback(capture));
    try owner.destroyTarget(parked);
    try std.testing.expectEqual(@as(u32, 1), owner.info().target_count);
    try owner.draw(red, &.{});
    try owner.resizeTarget(next, .{ .width = 16, .height = 16 });
    try std.testing.expect(!(try owner.targetInfo(next)).ready);
    try std.testing.expectEqual(next, owner.currentTarget());
    try owner.draw(blue, &.{});
    const smaller = try render.Target.init(pixels[0 .. 16 * 16 * 4], .{ .width_px = 16, .height_px = 16, .stride_bytes = 64, .max_bytes = 16 * 16 * 4 });
    try owner.readback(smaller);
    for (0..16 * 16) |index| try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0 }, pixels[index * 4 ..][0..4]);
}

test "transfer grows only at idle and charges both buffers before replacement" {
    const extent: render.Extent = .{ .width = 128, .height = 128 };
    var options: vulkan.Options = .{
        .extent = extent,
        .max_commands = 4,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .grow_transfer = true,
    };
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MemoryBudget, support.init(allocator, options));
    options.reserve_transfer_bytes = 1024;
    const ink: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    const pixels = try allocator.alloc(u8, 128 * 128 * 4);
    defer allocator.free(pixels);
    const target = try render.Target.init(pixels, .{ .width_px = 128, .height_px = 128, .stride_bytes = 512, .max_bytes = pixels.len });
    const owner = try support.init(allocator, options);
    defer support.retire(owner);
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
    const tight = try support.init(allocator, options);
    defer support.retire(tight);
    try tight.draw(ink, &.{});
    try std.testing.expectError(error.MemoryBudget, tight.readback(target));
    try std.testing.expectEqual(initial.transfer_bytes, tight.info().transfer_bytes);
    try tight.draw(ink, &.{});
}

test "transfer covers immediate and staged texture payloads across resize" {
    const owner = try support.init(std.testing.allocator, .{
        .extent = .{ .width = 8, .height = 8 },
        .composite = true,
        .grow_transfer = true,
        .reserve_transfer_bytes = 64,
        .max_commands = 4,
        .max_textures = 2,
        .max_texture_bytes = 16384,
        .cold_upload_bytes = 16384,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer support.retire(owner);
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

test "raster mapped growth refusal preserves the previous image and binding" {
    if (@import("proof_selection").compute) return error.SkipZigTest;
    const extent: render.Extent = .{ .width = 64, .height = 1 };
    const commands = 4;
    const coordinate_bytes = commands * (extent.width + extent.height) * @sizeOf(u32);
    var options: vulkan.Options = .{
        .extent = extent,
        .max_commands = commands,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = coordinate_bytes / @sizeOf(u32),
        .composite = true,
        .max_allocation_bytes = 4 * 1024 * 1024,
        .grow_transfer = true,
        .reserve_transfer_bytes = 16,
    };
    const geometry = try render.Geometry.root(extent, null);
    const sample: render.Sample = .{ .destination = render.FractionalRect.fromRect(extent.bounds()), .filter = .nearest };
    const white: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const background: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    var pixels: [64 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = 64, .height_px = 1, .stride_bytes = 256, .max_bytes = pixels.len });
    for (0..2) |attempt| {
        const owner = try support.init(std.testing.allocator, options);
        defer support.retire(owner);
        const texture = try owner.allocateTexture(.{ .width = 1, .height = 1 }, .rgba8);
        defer owner.destroyTexture(texture) catch |err| std.debug.panic("texture retirement: {t}", .{err});
        try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, try render.PixelView.init(
            &.{ 255, 0, 0, 255 },
            .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .rgba8 },
        ));
        try owner.draw(background, &.{});
        try owner.readback(target);
        const previous = pixels;
        const before = owner.info();
        if (attempt == 0) {
            // Leave enough memory for readback and a small mapped draw,
            // but one byte less than a full new coordinate buffer.
            options.max_allocation_bytes = before.image_bytes + before.texture_bytes +
                before.transfer_bytes + coordinate_bytes - 1;
            continue;
        }
        const refused = try owner.beginList();
        try refused.clear(white);
        for (0..commands) |_| try refused.sample(texture, geometry, sample, white, false);
        try std.testing.expectError(error.MemoryBudget, refused.submit());
        try std.testing.expectEqual(before, owner.info());
        try std.testing.expectError(error.FrameActive, owner.readback(target));
        try refused.abort();
        try owner.readback(target);
        try std.testing.expectEqualSlices(u8, &previous, &pixels);

        const admitted = try owner.beginList();
        try admitted.clear(background);
        try admitted.sample(texture, geometry, sample, white, false);
        try admitted.submit();
        try std.testing.expectError(error.GpuBusy, owner.readback(target));
        try owner.wait();
        try owner.readback(target);
        for (0..extent.width) |index|
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, pixels[index * 4 ..][0..4]);
    }
}
