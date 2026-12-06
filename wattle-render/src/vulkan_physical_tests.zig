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

test "orthogonal raw crop orientations retain exact clipped sampling" {
    const extent: render.Extent = .{ .width = 19, .height = 13 };
    const source_extent: render.Extent = .{ .width = 7, .height = 5 };
    const crop: render.Rect = .{ .x = 2, .y = 1, .width = 4, .height = 3 };
    const background: render.Rgb = .{ .red = 17, .green = 53, .blue = 117 };
    const destination: render.Rect = .{ .x = -2, .y = 2, .width = 17, .height = 9 };
    const clip: render.Rect = .{ .x = 1, .y = 3, .width = 13, .height = 7 };
    var source_words: [7 * 5]u32 = undefined;
    for (&source_words, 0..) |*word, index| {
        const i: u32 = @intCast(index);
        word.* = ((i * 73 + 17) & 255) << 24 |
            ((i * 31 + 19) & 255) << 16 |
            ((i * 47 + 29) & 255) << 8 |
            ((i * 59 + 37) & 255);
    }
    const owner = try vulkan.Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_commands = 2,
        .max_textures = 1,
        .max_texture_bytes = source_words.len * 4,
        .mapping_coordinates = 64,
        .composite = true,
        .compute_tiles = compute,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("orientation proof retirement: {t}", .{err});
    const texture = try owner.allocateTexture(source_extent, .argb8888_premultiplied);
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, try render.PixelView.init(std.mem.sliceAsBytes(&source_words), .{
        .extent = source_extent,
        .stride_bytes = source_extent.width * 4,
        .max_bytes = source_words.len * 4,
        .format = .argb8888_premultiplied,
    }));
    // Independently written permutations of the twelve raw crop indices.
    // These are the destination's row-major texel order, not the shader
    // coordinate implementation or a second production sampler.
    const permutations = [8][12]usize{
        .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
        .{ 8, 4, 0, 9, 5, 1, 10, 6, 2, 11, 7, 3 },
        .{ 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 },
        .{ 3, 7, 11, 2, 6, 10, 1, 5, 9, 0, 4, 8 },
        .{ 3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8 },
        .{ 0, 4, 8, 1, 5, 9, 2, 6, 10, 3, 7, 11 },
        .{ 8, 9, 10, 11, 4, 5, 6, 7, 0, 1, 2, 3 },
        .{ 11, 7, 3, 10, 6, 2, 9, 5, 1, 8, 4, 0 },
    };
    var expected: [19 * 13 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    const opts: render.Target.Options = .{ .width_px = 19, .height_px = 13, .stride_bytes = 76, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, opts);
    const target = try render.Target.init(&actual, opts);
    for (permutations, 0..) |order, transform| {
        var rotated: [12]u32 = undefined;
        for (&rotated, order) |*pixel, index|
            pixel.* = source_words[(1 + index / 4) * 7 + 2 + index % 4];
        const rotated_extent: render.Extent = if (transform % 2 == 0)
            .{ .width = 4, .height = 3 }
        else
            .{ .width = 3, .height = 4 };
        const reference = try render.PixelView.init(std.mem.sliceAsBytes(&rotated), .{
            .extent = rotated_extent,
            .stride_bytes = rotated_extent.width * 4,
            .max_bytes = rotated.len * 4,
            .format = .argb8888_premultiplied,
        });
        for ([_]render.Filter{ .nearest, .linear }) |filter| {
            for ([_]u8{ 255, 113 }) |opacity| {
                for ([_]bool{ false, true }) |mapped| {
                    const logical: vulkan.LogicalDestination = .{
                        .geometry = try render.Geometry.root(extent, null),
                        .rect = .{
                            .x = @as(f64, @floatFromInt(destination.x)) + 0.25,
                            .y = @as(f64, @floatFromInt(destination.y)) - 0.125,
                            .width = @as(f64, @floatFromInt(destination.width)) + 0.5,
                            .height = @as(f64, @floatFromInt(destination.height)) + 0.25,
                        },
                    };
                    const rect = if (mapped) logical.rect else render.FractionalRect.fromRect(destination);
                    try cpu.clear(background);
                    const canvas = try (try render.Canvas.root(cpu)).child(clip);
                    try canvas.drawImage(reference, .{
                        .destination = .{
                            .x = rect.x - @as(f64, @floatFromInt(clip.x)),
                            .y = rect.y - @as(f64, @floatFromInt(clip.y)),
                            .width = rect.width,
                            .height = rect.height,
                        },
                        .filter = filter,
                        .opacity = opacity,
                    });
                    try owner.draw(background, &.{.{ .sample = .{
                        .texture = texture,
                        .source = crop,
                        .transform = @fromBackingInt(@intCast(transform)),
                        .destination = if (mapped) .{ .logical = &logical } else .{ .physical = destination },
                        .clip = clip,
                        .filter = filter,
                        .opacity = opacity,
                    } }});
                    try owner.readback(target);
                    errdefer std.debug.print("orientation={d} filter={t} opacity={d} mapped={} compute={}\n", .{ transform, filter, opacity, mapped, compute });
                    try std.testing.expectEqualSlices(u8, &expected, &actual);
                }
            }
        }
    }
    try owner.destroyTexture(texture);
}
