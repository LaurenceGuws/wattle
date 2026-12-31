//! Independent lifetime: retained-target admission and exact sparse pixels.
const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");
const support = @import("test_support.zig");
const retire = support.retire;
const compute = @import("proof_selection").compute;

test "sparse preservation reuses initialized pixels and keeps unaddressed target bytes" {
    const extent: render.Extent = .{ .width = 35, .height = 33 };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 8,
        .max_textures = 1,
        .max_texture_bytes = 16,
        .max_targets = 2,
        .mapping_coordinates = 64,
        .composite = true,
        .rounded_geometry = true,
        .compute_tiles = compute,
        .max_allocation_bytes = 8 * 1024 * 1024,
    });
    defer retire(owner);
    const primary = owner.currentTarget();
    const other = try owner.createTarget(extent);
    const geometry = try render.Geometry.root(extent, null);
    const background: render.Rgb = .{ .red = 31, .green = 59, .blue = 127 };
    const ink: render.Rgb = .{ .red = 235, .green = 191, .blue = 83 };
    const before = try owner.beginList();
    try std.testing.expectError(error.ImageUnavailable, before.preserve());
    try before.abort();
    var cpu_bytes: [35 * 33 * 4]u8 = undefined;
    var actual_bytes: [cpu_bytes.len]u8 = undefined;
    const opts: render.Target.Options = .{ .width_px = 35, .height_px = 33, .stride_bytes = 140, .max_bytes = cpu_bytes.len };
    const cpu = try render.Target.init(&cpu_bytes, opts);
    const actual = try render.Target.init(&actual_bytes, opts);
    const canvas = try render.Canvas.root(cpu);
    const source = try render.PixelView.init(&.{ 255, 0, 0, 129, 0, 255, 0, 255, 0, 0, 255, 17, 251, 211, 47, 0 }, .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 8,
        .max_bytes = 16,
        .format = .rgba8,
    });
    const texture = try owner.allocateTexture(source.extent, source.format);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    const first_rect: render.Rect = .{ .x = 12, .y = 12, .width = 12, .height = 9 };
    try owner.draw(background, &.{.{ .fill = .{ .rect = first_rect, .color = ink } }});
    try cpu.clear(background);
    try canvas.fillRect(first_rect, ink);
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &cpu_bytes, &actual_bytes);
    const initial_info = owner.info();
    const empty = try owner.beginList();
    try empty.preserve();
    try empty.submit();
    try std.testing.expectError(error.GpuBusy, owner.beginList());
    try owner.wait();
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &cpu_bytes, &actual_bytes);
    const left: render.Sample = .{ .destination = .{ .x = 15.25, .y = 14.5, .width = 5, .height = 4 }, .filter = .linear, .opacity = 117, .rounded_clip = .{ .bounds = .{ .x = 15, .y = 14, .width = 5, .height = 5 }, .radius = 2 } };
    const edge: render.Sample = .{ .destination = .{ .x = 33, .y = 31, .width = 2, .height = 2 }, .filter = .nearest };
    const tiny: render.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 2 };
    const patch = try owner.beginList();
    try patch.preserve();
    try patch.fillLogical(geometry, render.FractionalRect.fromRect(tiny), ink);
    try patch.sample(texture, geometry, left, ink, false);
    try patch.sample(texture, geometry, edge, ink, false);
    try patch.submit();
    try owner.wait();
    try canvas.fillRect(tiny, ink);
    try canvas.drawImage(source, left);
    try canvas.drawImage(source, edge);
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &cpu_bytes, &actual_bytes);
    try std.testing.expectEqual(initial_info, owner.info());
    // Abort and load reset do not mutate the completed image.
    const aborted = try owner.beginList();
    try aborted.preserve();
    try aborted.fillLogical(geometry, render.FractionalRect.fromRect(extent.bounds()), background);
    try aborted.abort();
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &cpu_bytes, &actual_bytes);
    // Independent target cannot borrow another target's initialization.
    try owner.selectTarget(other);
    const uninitialized = try owner.beginList();
    try std.testing.expectError(error.ImageUnavailable, uninitialized.preserve());
    try uninitialized.clear(ink);
    try uninitialized.submit();
    try owner.wait();
    try owner.selectTarget(primary);
    try owner.readback(actual);
    try std.testing.expectEqualSlices(u8, &cpu_bytes, &actual_bytes);
    // Real replacement loses contents. Same-size resize retains them.
    try owner.resize(extent);
    const same = try owner.beginList();
    try same.preserve();
    try same.abort();
    try owner.resize(.{ .width = 34, .height = 32 });
    const replaced = try owner.beginList();
    try std.testing.expectError(error.ImageUnavailable, replaced.preserve());
    try replaced.abort();
}

test "preserve overflow refuses without replacing the completed image" {
    if (!compute) return error.SkipZigTest;
    const extent: render.Extent = .{ .width = 1024, .height = 1024 };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 257,
        .max_allocation_bytes = 32 * 1024 * 1024,
        .compute_tiles = true,
    });
    defer retire(owner);
    const ink: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    try owner.draw(ink, &.{});
    const list = try owner.beginList();
    try list.preserve();
    const geometry = try render.Geometry.root(extent, null);
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    for (0..257) |_| try list.fillLogical(geometry, render.FractionalRect.fromRect(extent.bounds()), red);
    try std.testing.expectError(error.CommandBudget, list.submit());
    try list.abort();
    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024 * 4);
    defer std.testing.allocator.free(bytes);
    const target = try render.Target.init(bytes, .{ .width_px = 1024, .height_px = 1024, .stride_bytes = 4096, .max_bytes = bytes.len });
    try owner.readback(target);
    for (0..1024 * 1024) |index| try std.testing.expectEqualSlices(u8, &.{ 93, 47, 19, 0 }, bytes[index * 4 ..][0..4]);
}

test "preservation is admitted for fill-only targets and refuses overlapping recordings" {
    const extent: render.Extent = .{ .width = 4, .height = 4 };
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 1,
        .max_allocation_bytes = 1024 * 1024,
        .compute_tiles = compute,
    });
    defer retire(owner);
    const ink: render.Rgb = .{ .red = 3, .green = 7, .blue = 13 };
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    try owner.draw(ink, &.{});
    const list = try owner.beginList();
    try list.preserve();
    const geometry = try render.Geometry.root(extent, null);
    try list.fillLogical(geometry, .{ .x = 1, .y = 1, .width = 2, .height = 2 }, red);
    try list.submit();
    try owner.wait();
    var bytes: [64]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 4, .height_px = 4, .stride_bytes = 16, .max_bytes = bytes.len });
    try owner.readback(target);
    for (0..4) |y| for (0..4) |x| {
        const expected: [4]u8 = if (x >= 1 and x < 3 and y >= 1 and y < 3) .{ 0, 0, 255, 0 } else .{ 13, 7, 3, 0 };
        try std.testing.expectEqualSlices(u8, &expected, bytes[(y * 4 + x) * 4 ..][0..4]);
    };
    if (compute) {
        const staged = try vulkan.Offscreen.init(std.testing.allocator, .{
            .extent = extent,
            .max_commands = 1,
            .max_textures = 1,
            .max_texture_bytes = 4,
            .overlap_upload_bytes = 4,
            .max_allocation_bytes = 1024 * 1024,
            .compute_tiles = true,
        });
        defer retire(staged);
        try staged.draw(ink, &.{});
        const overlap = try staged.beginOverlapList();
        try std.testing.expectError(error.BackendUnavailable, overlap.preserve());
        try overlap.abort();
    }
}

test "frame preserve resets recorded work and consumes exact asynchronous completion" {
    const frame_api = @import("frame");
    const extent: render.Extent = .{ .width = 5, .height = 3 };
    const owner = try frame_api.Renderer.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 2,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 2,
        .composite = true,
        .compute_tiles = compute,
        .cold_upload_bytes = 4,
        .max_allocation_bytes = 2 * 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const ink: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const first = try owner.begin(null);
    try std.testing.expectError(error.ImageUnavailable, first.preserve());
    try first.clear(ink);
    const init_submission = try first.submit();
    try std.testing.expectError(error.GpuBusy, owner.begin(null));
    try std.testing.expectError(error.StaleFrame, first.preserve());
    try init_submission.wait();

    const patch = try owner.begin(null);
    try patch.clear(black);
    const canvas = try patch.canvas();
    const source = try render.PixelView.init(&.{ 255, 0, 0, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    const texture = try owner.createTexture(source);
    // This list would exceed its coordinate budget; preserve drops the
    // recorded commands, but keeps the exact admitted cold texture bytes.
    try canvas.drawTexture(texture, .{ .destination = .{ .x = 0, .y = 0, .width = 5, .height = 3 }, .filter = .linear });
    try patch.preserve();
    try canvas.drawTexture(texture, .{ .destination = .{ .x = 4, .y = 2, .width = 1, .height = 1 }, .filter = .nearest });
    const submission = try patch.submit();
    var bytes: [5 * 3 * 4]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = 5, .height_px = 3, .stride_bytes = 20, .max_bytes = bytes.len });
    try std.testing.expectError(error.GpuBusy, owner.capture(target));
    try std.testing.expectError(error.StaleFrame, patch.preserve());
    try std.testing.expectError(error.StaleFrame, canvas.fill(black));
    try submission.wait();
    try std.testing.expectError(error.StaleFrame, submission.wait());
    try owner.capture(target);
    for (0..15) |index| {
        const expected: [4]u8 = if (index == 14) .{ 0, 0, 255, 0 } else .{ 93, 47, 19, 0 };
        try std.testing.expectEqualSlices(u8, &expected, bytes[index * 4 ..][0..4]);
    }
    const before = bytes;

    const refused = try owner.begin(null);
    try refused.preserve();
    const refused_canvas = try refused.canvas();
    try refused_canvas.drawTexture(texture, .{ .destination = .{ .x = 0, .y = 0, .width = 5, .height = 3 }, .filter = .linear });
    try std.testing.expectError(error.MappingBudget, refused.submit());
    try std.testing.expectError(error.BackendFailed, refused.preserve());
    try refused.abort();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &before, &bytes);

    const reset = try owner.begin(null);
    try reset.preserve();
    try (try reset.canvas()).fillRect(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, red);
    try reset.clear(ink);
    try reset.end();
    try owner.capture(target);
    for (0..15) |index| try std.testing.expectEqualSlices(u8, &.{ 93, 47, 19, 0 }, bytes[index * 4 ..][0..4]);

    try owner.resize(.{ .width = 4, .height = 3 });
    const replaced = try owner.begin(null);
    try std.testing.expectError(error.ImageUnavailable, replaced.preserve());
    try replaced.abort();
}
