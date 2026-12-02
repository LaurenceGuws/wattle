//! Direct physical frame admission: the existing executor and ownership rules.
const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");
const gpu = @import("frame");
const compute = @import("proof_selection").compute;

test "physical operations mix with logical views and preserve their exact clipped coverage" {
    const extent: render.Extent = .{ .width = 19, .height = 17 };
    const owner = try gpu.Renderer.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 4,
        .max_textures = 2,
        .max_texture_bytes = 24,
        .mapping_coordinates = 32,
        .composite = true,
        .compute_tiles = compute,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("proof retirement: {t}", .{err});
    const background: render.Rgb = .{ .red = 23, .green = 71, .blue = 103 };
    const ink: render.Rgb = .{ .red = 219, .green = 32, .blue = 117 };
    const alpha = try render.PixelView.init(&.{ 0, 17, 255, 193, 128, 49 }, .{
        .extent = .{ .width = 3, .height = 2 },
        .stride_bytes = 3,
        .max_bytes = 6,
        .format = .alpha8,
    });
    const rgba = try render.PixelView.init(&.{ 255, 0, 0, 127, 0, 255, 0, 255, 0, 0, 255, 31, 255, 255, 0, 0 }, .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 8,
        .max_bytes = 16,
        .format = .rgba8,
    });
    const mask = try owner.createTexture(alpha);
    const image = try owner.createTexture(rgba);
    var expected: [19 * 17 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const options: render.Target.Options = .{ .width_px = 19, .height_px = 17, .stride_bytes = 76, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, options);
    const target = try render.Target.init(&actual, options);
    const root = try render.Canvas.root(cpu);
    const viewport: render.Viewport = .{
        .logical = .{ .width = 4, .height = 4 },
        .physical = .{ .x = 5, .y = 4, .width = 8, .height = 8 },
    };
    const mapped = try render.Canvas.rootMapped(cpu, viewport);
    const first = try owner.begin(viewport);
    const fill: gpu.Frame.PhysicalCommand = .{ .fill = .{
        .rect = .{ .x = 0, .y = 0, .width = 19, .height = 3 },
        .color = ink,
    } };
    try std.testing.expectError(error.ImageUnavailable, first.drawPhysical(fill));
    try first.clear(background);
    try cpu.clear(background);
    try first.drawPhysical(fill);
    try root.fillRect(fill.fill.rect, ink);
    // Physical commands address the complete target, not the active viewport.
    const logical = try first.canvas();
    try logical.fillRect(.{ .x = 0, .y = 0, .width = 2, .height = 1 }, ink);
    try mapped.fillRect(.{ .x = 0, .y = 0, .width = 2, .height = 1 }, ink);
    const crop: render.Rect = .{ .x = 1, .y = 0, .width = 2, .height = 2 };
    const clip: render.Rect = .{ .x = 0, .y = 1, .width = 1, .height = 2 };
    const sample: gpu.Frame.PhysicalCommand = .{ .sample = .{
        .texture = mask,
        .source = crop,
        .destination = .{ .physical = .{ .x = -1, .y = 1, .width = 2, .height = 2 } },
        .clip = clip,
        .opacity = 173,
        .tint = ink,
    } };
    try first.drawPhysical(sample);
    try (try root.child(clip)).drawMask(alpha, .{
        .source = crop,
        .destination = .{ .x = -1, .y = 0, .width = 2, .height = 2 },
        .filter = .nearest,
        .opacity = 173,
    }, ink);
    const edge: gpu.Frame.PhysicalCommand = .{ .sample = .{
        .texture = image,
        .destination = .{ .physical = .{ .x = 17, .y = 15, .width = 2, .height = 2 } },
        .filter = .linear,
        .opacity = 201,
    } };
    try first.drawPhysical(edge);
    try root.drawImage(rgba, .{ .destination = .{ .x = 17, .y = 15, .width = 2, .height = 2 }, .filter = .linear, .opacity = 201 });
    try std.testing.expectError(error.CommandBudget, first.drawPhysical(fill));
    const submission = try first.submit();
    try std.testing.expectError(error.StaleFrame, first.drawPhysical(fill));
    try std.testing.expectError(error.GpuBusy, owner.capture(target));
    try submission.wait();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    const preserved = try owner.begin(viewport);
    try preserved.preserve();
    try preserved.drawPhysical(edge);
    try root.drawImage(rgba, .{ .destination = .{ .x = 17, .y = 15, .width = 2, .height = 2 }, .filter = .linear, .opacity = 201 });
    try preserved.end();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);

    // Invalid geometry and resources are rejected even outside the target.
    const rejected = try owner.begin(null);
    try rejected.preserve();
    var invalid = sample;
    invalid.sample.source = .{ .x = 2, .y = 0, .width = 2, .height = 2 };
    invalid.sample.destination = .{ .physical = .{ .x = 50, .y = 50, .width = 2, .height = 2 } };
    try std.testing.expectError(error.InvalidSourceRegion, rejected.drawPhysical(invalid));
    invalid = sample;
    invalid.sample.texture.owner_identity += 1;
    try std.testing.expectError(error.WrongOwner, rejected.drawPhysical(invalid));
    invalid = sample;
    const borrowed: vulkan.LogicalDestination = .{ .geometry = try render.Geometry.root(extent, null), .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 } };
    invalid.sample.destination = .{ .logical = &borrowed };
    try std.testing.expectError(error.InvalidGeometry, rejected.drawPhysical(invalid));
    try owner.destroyTexture(mask);
    try std.testing.expectError(error.StaleTexture, rejected.drawPhysical(sample));
    try rejected.drawPhysical(fill);
    try rejected.abort();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);

    // A replacement target cannot inherit completed-content readiness.
    // Retained textures keep their identity across the idle replacement.
    const size: render.Extent = .{ .width = 7, .height = 5 };
    try owner.resize(size);
    try std.testing.expectError(error.StaleFrame, rejected.drawPhysical(fill));
    const resized = try owner.begin(null);
    try std.testing.expectError(error.ImageUnavailable, resized.preserve());
    try resized.clear(background);
    const replacement: gpu.Frame.PhysicalCommand = .{ .sample = .{
        .texture = image,
        .destination = .{ .physical = .{ .x = 6, .y = 4, .width = 2, .height = 2 } },
        .filter = .nearest,
    } };
    try resized.drawPhysical(replacement);
    try std.testing.expectError(error.StaleTexture, resized.drawPhysical(sample));
    try resized.end();
    var resized_expected: [7 * 5 * 4]u8 = undefined;
    var resized_actual: [resized_expected.len]u8 = undefined;
    const resized_options: render.Target.Options = .{ .width_px = 7, .height_px = 5, .stride_bytes = 28, .max_bytes = resized_expected.len };
    const resized_cpu = try render.Target.init(&resized_expected, resized_options);
    const resized_target = try render.Target.init(&resized_actual, resized_options);
    try resized_cpu.clear(background);
    try (try render.Canvas.root(resized_cpu)).drawImage(rgba, .{
        .destination = .{ .x = 6, .y = 4, .width = 2, .height = 2 },
        .filter = .nearest,
    });
    try owner.capture(resized_target);
    try std.testing.expectEqualSlices(u8, &resized_expected, &resized_actual);
}
