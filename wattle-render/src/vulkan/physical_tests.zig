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
        .rounded_geometry = true,
        .group_extent = if (compute) null else .{ .width = 12, .height = 12 },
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
    // Fractional physical draw bypasses the non-unit active viewport.
    // Its half-pixel coverage and original inverse mapping are checked
    // against the ordinary CPU root, not the mapped child.
    const fractional: render.FractionalRect = .{ .x = -0.75, .y = 9.5, .width = 7.25, .height = 4.75 };
    try preserved.drawPhysical(.{ .sample = .{
        .texture = image,
        .destination = .{ .physical_fractional = fractional },
        .filter = .linear,
        .opacity = 173,
    } });
    try root.drawImage(rgba, .{ .destination = fractional, .filter = .linear, .opacity = 173 });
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
    for ([_]render.FractionalRect{
        .{ .x = 50, .y = 50, .width = -0.5, .height = 2 },
        .{ .x = 50, .y = std.math.nan(f64), .width = 2, .height = 2 },
        .{ .x = 2147483647, .y = 50, .width = 0.5, .height = 2 },
        .{ .x = 50, .y = 50, .width = 8192.5, .height = 2 },
    }) |rect| {
        invalid.sample.destination = .{ .physical_fractional = rect };
        try std.testing.expectError(error.InvalidGeometry, rejected.drawPhysical(invalid));
    }
    try owner.destroyTexture(mask);
    try std.testing.expectError(error.StaleTexture, rejected.drawPhysical(sample));
    try rejected.drawPhysical(fill);
    try rejected.abort();
    try owner.capture(target);
    try std.testing.expectEqualSlices(u8, &expected, &actual);

    // Compare scissored physical coverage with the independent CPU curve.
    const white: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const solid = try owner.createTexture(try render.PixelView.init(&.{ 255, 255, 255, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    }));
    const scissor: render.Rect = .{ .x = 2, .y = 1, .width = 17, .height = 16 };
    try cpu.clear(black);
    try (try root.child(scissor)).roundedRect(.{ .x = -3, .y = 1, .width = 18, .height = 12 }, .{ .color = white, .radius = 5 });
    for ([_]render.Filter{ .nearest, .linear }) |filter| {
        const frame = try owner.begin(null);
        try frame.clear(black);
        const rounded: gpu.Frame.PhysicalCommand = .{ .sample = .{
            .texture = solid,
            .filter = filter,
            .clip = scissor,
            .destination = if (filter == .linear) .{ .physical_fractional = .{ .x = -0.25, .y = 0, .width = 20, .height = 17 } } else .{ .physical = extent.bounds() },
            .rounded_clip = .{ .bounds = .{ .x = -1, .y = 2, .width = 18, .height = 12 }, .radius = 5 },
        } };
        try frame.drawPhysical(rounded);
        try frame.end();
        try owner.capture(target);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
    }
    try owner.destroyTexture(solid);

    for ([_]render.CornerStyle{ .circular, .continuous }) |style| for ([_]u32{ 0, 4, 20 }) |radius| {
        // A narrower clip must preserve inverse mapping into a nonuniform
        // fractional sample. Radius zero has exactly rectangular coverage.
        const bounds: render.Rect = .{ .x = 5, .y = 3, .width = 9, .height = 10 };
        const frame = try owner.begin(null);
        try frame.clear(background);
        const clipped: gpu.Frame.PhysicalCommand = .{ .sample = .{
            .texture = image,
            .destination = .{ .physical_fractional = .{ .x = -0.25, .y = 0, .width = 20, .height = 17 } },
            .clip = scissor,
            .rounded_clip = .{ .bounds = bounds, .radius = radius, .corner_style = style },
            .filter = .linear,
            .opacity = 173,
        } };
        var malformed = clipped;
        malformed.sample.destination = .{ .physical = .{ .x = 50, .y = 50, .width = 2, .height = 2 } };
        malformed.sample.rounded_clip.?.bounds.x = std.math.maxInt(i32);
        try std.testing.expectError(error.InvalidGeometry, frame.drawPhysical(malformed));
        try frame.drawPhysical(clipped);
        try frame.end();
        try cpu.clear(background);
        try (try root.child(bounds)).drawImage(rgba, .{
            .destination = .{ .x = -5.25, .y = -3, .width = 20, .height = 17 },
            .filter = .linear,
            .opacity = 173,
            .rounded_clip = .{ .bounds = bounds, .radius = radius, .corner_style = style },
        });
        try owner.capture(target);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
    };

    try proveRoundedGroups(owner, image, rgba, cpu, target);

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

fn proveRoundedGroups(owner: *gpu.Renderer, texture: render.Texture, rgba: render.PixelView, reference: render.Target, actual: render.Target) !void {
    const extent: render.Extent = .{ .width = reference.width_px, .height = reference.height_px };
    const background: render.Rgb = .{ .red = 23, .green = 71, .blue = 103 };
    const ink: render.Rgb = .{ .red = 219, .green = 32, .blue = 117 };
    const region: render.Rect = .{ .x = 2, .y = 2, .width = 8, .height = 6 };
    const clip: render.RoundedClip = .{ .bounds = .{ .x = -1, .y = 2, .width = 18, .height = 12 }, .radius = 5 };
    const fill: gpu.Frame.PhysicalCommand = .{ .fill = .{ .rect = extent.bounds(), .color = ink } };
    const sample: gpu.Frame.PhysicalCommand = .{ .sample = .{
        .texture = texture,
        .destination = .{ .physical_fractional = .{ .x = -0.25, .y = 0, .width = 20, .height = 17 } },
        .filter = .linear,
        .opacity = 173,
    } };
    const frame = try owner.begin(null);
    try frame.clear(background);
    if (compute) {
        try std.testing.expectError(error.BackendUnavailable, frame.drawRoundedGroup(region, clip, &.{ fill, sample }));
        try frame.abort();
        return;
    }
    var invalid = sample;
    invalid.sample.source = .{ .x = 2, .y = 0, .width = 2, .height = 2 };
    try std.testing.expectError(error.InvalidSourceRegion, frame.drawRoundedGroup(region, clip, &.{ fill, invalid }));
    try std.testing.expectError(error.GroupBudget, frame.drawRoundedGroup(extent.bounds(), .{ .bounds = extent.bounds(), .radius = 4 }, &.{fill}));
    try frame.drawRoundedGroup(region, clip, &.{ fill, sample });
    // A later draw still sees the rounded group in original painter order.
    const overlay: gpu.Frame.PhysicalCommand = .{ .fill = .{ .rect = .{ .x = 8, .y = 5, .width = 2, .height = 2 }, .color = background } };
    try frame.drawPhysical(overlay);
    try std.testing.expectError(error.CommandBudget, frame.drawRoundedGroup(region, clip, &.{fill}));
    const submission = try frame.submit();
    try std.testing.expectError(error.GpuBusy, owner.capture(actual));
    try submission.wait();

    var layer_bytes: [19 * 17 * 4]u8 = undefined;
    const layer_target = try render.Target.init(&layer_bytes, .{ .width_px = 19, .height_px = 17, .stride_bytes = 76, .max_bytes = layer_bytes.len });
    try layer_target.clear(ink);
    try (try render.Canvas.root(layer_target)).drawImage(rgba, .{ .destination = sample.sample.destination.physical_fractional, .filter = .linear, .opacity = 173 });
    const view = try render.PixelView.init(&layer_bytes, .{ .extent = extent, .stride_bytes = 76, .max_bytes = layer_bytes.len, .format = .xrgb8888 });
    const root = try render.Canvas.root(reference);
    try reference.clear(background);
    try root.drawImage(view, .{ .source = region, .destination = render.FractionalRect.fromRect(region), .filter = .nearest, .rounded_clip = clip });
    try root.fillRect(overlay.fill.rect, background);
    try owner.capture(actual);
    try std.testing.expectEqualSlices(u8, reference.pixels, actual.pixels);

    // Two half-alpha red layers over transparent black yield premultiplied
    // R=A=191. Apply the original edge coverage to that value only once.
    const red_layer: gpu.Frame.PhysicalCommand = .{ .sample = .{
        .texture = texture,
        .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
        .destination = .{ .physical = region },
    } };
    const transparent = try owner.begin(null);
    try transparent.clear(background);
    try transparent.drawRoundedGroup(region, clip, &.{ red_layer, red_layer });
    try transparent.end();
    const word: u32 = 0xbfbf0000;
    const premultiplied = try render.PixelView.init(std.mem.asBytes(&word), .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .argb8888_premultiplied });
    try reference.clear(background);
    try root.drawImage(premultiplied, .{ .destination = render.FractionalRect.fromRect(region), .filter = .nearest, .rounded_clip = clip });
    try owner.capture(actual);
    try std.testing.expectEqualSlices(u8, reference.pixels, actual.pixels);

    // The second group resides on a different atlas row. Neither group may
    // sample the other's texels, including through the final curve.
    const second: render.Rect = .{ .x = 12, .y = 10, .width = 5, .height = 5 };
    const second_clip: render.RoundedClip = .{ .bounds = .{ .x = 10, .y = 8, .width = 9, .height = 9 }, .radius = 4, .corner_style = .continuous };
    const second_fill: gpu.Frame.PhysicalCommand = .{ .fill = .{ .rect = second, .color = .{ .red = 5, .green = 233, .blue = 10 } } };
    const pair = try owner.begin(null);
    try pair.clear(background);
    try pair.drawRoundedGroup(region, clip, &.{fill});
    try std.testing.expectError(error.GroupBudget, pair.drawRoundedGroup(.{ .x = 10, .y = 9, .width = 7, .height = 7 }, .{ .bounds = extent.bounds(), .radius = 4 }, &.{second_fill}));
    try pair.drawRoundedGroup(second, second_clip, &.{second_fill});
    try pair.end();
    try reference.clear(background);
    for ([_]struct { area: render.Rect, curve: render.RoundedClip, color: render.Rgb }{
        .{ .area = region, .curve = clip, .color = ink },
        .{ .area = second, .curve = second_clip, .color = second_fill.fill.color },
    }) |item| {
        const pixel = item.color.word();
        const source = try render.PixelView.init(std.mem.asBytes(&pixel), .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .xrgb8888 });
        try root.drawImage(source, .{ .destination = render.FractionalRect.fromRect(item.area), .filter = .nearest, .rounded_clip = item.curve });
    }
    try owner.capture(actual);
    try std.testing.expectEqualSlices(u8, reference.pixels, actual.pixels);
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

test "fractional raw source windows preserve exact oriented Q16 sampling" {
    const extent: render.Extent = .{ .width = 19, .height = 13 };
    const source_extent: render.Extent = .{ .width = 7, .height = 5 };
    const region: render.FractionalRect = .{ .x = 2.125, .y = 1.625, .width = 3.5, .height = 2.125 };
    const background: render.Rgb = .{ .red = 17, .green = 53, .blue = 117 };
    const destination: render.Rect = .{ .x = -2, .y = 2, .width = 17, .height = 9 };
    const clip: render.Rect = .{ .x = 1, .y = 3, .width = 13, .height = 7 };
    var words: [35]u32 = undefined;
    for (&words, 0..) |*word, index| {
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
        .max_texture_bytes = words.len * 4,
        .mapping_coordinates = 64,
        .composite = true,
        .compute_tiles = compute,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("fractional source proof retirement: {t}", .{err});
    const texture = try owner.allocateTexture(source_extent, .argb8888_premultiplied);
    const source = try render.PixelView.init(std.mem.sliceAsBytes(&words), .{
        .extent = source_extent,
        .stride_bytes = source_extent.width * 4,
        .max_bytes = words.len * 4,
        .format = .argb8888_premultiplied,
    });
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    var actual: [19 * 13 * 4]u8 = undefined;
    const target = try render.Target.init(&actual, .{ .width_px = 19, .height_px = 13, .stride_bytes = 76, .max_bytes = actual.len });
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
    // Independent exact Q16 intervals for the oriented 4x3 envelope.
    // Raw left=1/8, top=5/8, right margin=3/8, bottom=1/4.
    const offsets = [8][2]u64{
        .{ 8192, 40960 },  .{ 16384, 8192 }, .{ 24576, 16384 }, .{ 40960, 24576 },
        .{ 24576, 40960 }, .{ 40960, 8192 }, .{ 8192, 16384 },  .{ 16384, 24576 },
    };
    for (permutations, offsets, 0..) |order, offset, orientation| {
        const dims: [2]u64 = if (orientation % 2 == 0) .{ 4, 3 } else .{ 3, 4 };
        const span: [2]u64 = if (orientation % 2 == 0) .{ 229376, 139264 } else .{ 139264, 229376 };
        for ([_]render.Filter{ .nearest, .linear }) |filter| {
            for ([_]u8{ 255, 113 }) |opacity| {
                for (0..3) |destination_kind| {
                    const mapped = destination_kind != 0;
                    const logical: vulkan.LogicalDestination = .{
                        .geometry = try render.Geometry.root(extent, null),
                        .rect = .{ .x = -1.75, .y = 1.875, .width = 17.5, .height = 9.25 },
                    };
                    try owner.draw(background, &.{.{ .sample = .{
                        .texture = texture,
                        .fractional_source = region,
                        .transform = @fromBackingInt(@intCast(orientation)),
                        .destination = switch (destination_kind) {
                            0 => .{ .physical = destination },
                            1 => .{ .logical = &logical },
                            2 => .{ .physical_fractional = logical.rect },
                            else => return error.InvalidTestDestination,
                        },
                        .clip = clip,
                        .filter = filter,
                        .opacity = opacity,
                    } }});
                    try owner.readback(target);
                    // Independent rational pixel-centre oracle. Both
                    // destinations have exact 24.8 edges; the entire
                    // clipped rectangle lies within either destination.
                    const dest_origin: [2]i64 = if (mapped) .{ -448, 480 } else .{ -512, 512 };
                    const dest_span: [2]u64 = if (mapped) .{ 4480, 2368 } else .{ 4352, 2304 };
                    for (0..extent.height) |y| {
                        for (0..extent.width) |x| {
                            const ix: i64 = @intCast(x);
                            const iy: i64 = @intCast(y);
                            var expected: [4]u8 = .{ background.blue, background.green, background.red, 0 };
                            if (ix >= clip.x and ix < @as(i64, clip.x) + clip.width and
                                iy >= clip.y and iy < @as(i64, clip.y) + clip.height)
                            {
                                const centres = [2]i64{ ix * 256 + 128, iy * 256 + 128 };
                                var low: [2]u64 = undefined;
                                var high: [2]u64 = undefined;
                                var fractions: [2]u64 = undefined;
                                for (0..2) |axis| {
                                    const numerator: u64 = @intCast(centres[axis] - dest_origin[axis]);
                                    const edge = offset[axis] + (numerator * span[axis] + dest_span[axis] / 2) / dest_span[axis];
                                    if (filter == .nearest) {
                                        low[axis] = @min(edge / 65536, dims[axis] - 1);
                                        high[axis] = low[axis];
                                        fractions[axis] = 0;
                                    } else {
                                        const q = @min(edge -| 32768, (dims[axis] - 1) * 65536);
                                        low[axis] = q / 65536;
                                        high[axis] = @min(low[axis] + 1, dims[axis] - 1);
                                        fractions[axis] = q % 65536;
                                    }
                                }
                                var weighted: [4]u64 = @splat(0);
                                for (0..2) |row| for (0..2) |col| {
                                    const sx = if (col == 0) low[0] else high[0];
                                    const sy = if (row == 0) low[1] else high[1];
                                    const wx = if (col == 0) 65536 - fractions[0] else fractions[0];
                                    const wy = if (row == 0) 65536 - fractions[1] else fractions[1];
                                    const weight = wx * wy * opacity;
                                    const index = order[sy * dims[0] + sx];
                                    const pixel = words[(1 + index / 4) * 7 + 2 + index % 4];
                                    const alpha: u64 = pixel >> 24;
                                    for ([_]u5{ 0, 8, 16 }, 0..) |shift, channel|
                                        weighted[channel] += @min(@as(u64, (pixel >> shift) & 255), alpha) * 255 * weight;
                                    weighted[3] += alpha * weight;
                                };
                                const denominator: u64 = 65025 * (@as(u64, 1) << 32);
                                for (0..3) |channel| expected[channel] = @intCast((weighted[channel] + expected[channel] * (denominator - weighted[3]) + denominator / 2) / denominator);
                            }
                            errdefer std.debug.print("fractional crop orientation={d} filter={t} opacity={d} destination={d} compute={} pixel=({d},{d})\n", .{ orientation, filter, opacity, destination_kind, compute, x, y });
                            try std.testing.expectEqualSlices(u8, &expected, actual[(y * extent.width + x) * 4 ..][0..4]);
                        }
                    }
                }
            }
        }
    }

    const recording = try owner.beginList();
    try recording.clear(background);
    var sample: vulkan.Command = .{ .sample = .{
        .texture = texture,
        .destination = .{ .physical = .{ .x = 40, .y = 40, .width = 2, .height = 2 } },
        .fractional_source = region,
    } };
    sample.sample.source = source_extent.bounds();
    try std.testing.expectError(error.InvalidSourceRegion, recording.drawPhysical(sample));
    sample.sample.source = null;
    for ([_]render.FractionalRect{
        .{ .x = -0.25, .y = 0, .width = 1, .height = 1 },
        .{ .x = 6.75, .y = 4, .width = 0.5, .height = 1 },
        .{ .x = 0, .y = 0, .width = 0, .height = 1 },
        .{ .x = std.math.nan(f64), .y = 0, .width = 1, .height = 1 },
        .{ .x = 0.1, .y = 0, .width = 1, .height = 1 },
    }) |invalid| {
        sample.sample.fractional_source = invalid;
        try std.testing.expectError(error.InvalidSourceRegion, recording.drawPhysical(sample));
    }
    try recording.abort();

    // An interval lying entirely inside the last source texel must
    // never read beyond that texel, even under linear filtering.
    const tiny: render.FractionalRect = .{ .x = 6.75, .y = 4.75, .width = 0.25, .height = 0.25 };
    const rect: render.Rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 };
    try owner.draw(background, &.{.{ .sample = .{
        .texture = texture,
        .fractional_source = tiny,
        .transform = .anti_transpose,
        .destination = .{ .physical = rect },
        .filter = .linear,
    } }});
    try owner.readback(target);
    var expected_bytes: [actual.len]u8 = undefined;
    const expected = try render.Target.init(&expected_bytes, .{ .width_px = 19, .height_px = 13, .stride_bytes = 76, .max_bytes = actual.len });
    try expected.clear(background);
    try (try render.Canvas.root(expected)).drawImage(source, .{
        .source = .{ .x = 6, .y = 4, .width = 1, .height = 1 },
        .destination = render.FractionalRect.fromRect(rect),
        .filter = .linear,
    });
    try std.testing.expectEqualSlices(u8, &expected_bytes, &actual);
    try owner.destroyTexture(texture);
}

test "mask runs match ordered draws and roll back invalid crops, geometry and command overflow" {
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const red: render.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: render.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const owner = try gpu.Renderer.init(std.testing.allocator, .{
        .extent = .{ .width = 8, .height = 4 },
        .max_commands = 2,
        .max_textures = 2,
        .max_texture_bytes = 4,
        .mapping_coordinates = 10,
        .composite = true,
        .compute_tiles = compute,
        .max_allocation_bytes = 4 * 1024 * 1024,
    });
    defer owner.deinit() catch |err| std.debug.panic("mask retirement {t}", .{err});
    const alpha = try owner.createTexture(try render.PixelView.init(&.{ 32, 64, 144, 255 }, .{
        .extent = .{ .width = 4, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .alpha8,
    }));
    const color = try owner.createTexture(try render.PixelView.init(&.{ 32, 64, 144, 255 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    }));
    const a: gpu.Canvas.Mask = .{ .source = .{ .x = 1, .y = 0, .width = 3, .height = 1 }, .x = -1, .y = 0, .tint = red };
    const b: gpu.Canvas.Mask = .{ .source = .{ .x = 0, .y = 0, .width = 2, .height = 1 }, .x = 1, .y = 0, .opacity = 183, .tint = green };
    var wrong = b;
    wrong.x = 40;
    wrong.source.x = 3;
    var hidden = a;
    hidden.x = 50;
    var transparent = b;
    transparent.opacity = 0;
    var overflow = a;
    overflow.x = std.math.maxInt(i32);
    // Unit, integral, fractional up/down and asymmetric projection.
    for ([_][3]u32{ .{ 6, 6, 2 }, .{ 6, 3, 2 }, .{ 5, 4, 3 }, .{ 6, 4, 3 }, .{ 7, 4, 3 }, .{ 5, 6, 2 } }) |size| {
        const vp: render.Viewport = .{ .logical = .{ .width = size[1], .height = 2 }, .physical = .{ .x = 1, .y = 1, .width = size[0], .height = size[2] } };
        var captures: [2][128]u8 = undefined;
        for (&captures, 0..) |*pixels, index| {
            const frame = try owner.begin(vp);
            try frame.clear(black);
            const canvas = try (try frame.canvas()).child(.{ .x = 0, .y = 0, .width = 3, .height = 1 });
            if (index == 0) {
                for ([_]gpu.Canvas.Mask{ a, b }) |m| try canvas.drawTextureMask(alpha, .{
                    .destination = .{
                        .x = @floatFromInt(m.x),
                        .y = @floatFromInt(m.y),
                        .width = @floatFromInt(m.source.width),
                        .height = 1,
                    },
                    .source = m.source,
                    .filter = .nearest,
                    .opacity = m.opacity,
                }, m.tint);
            } else {
                try std.testing.expectError(error.FormatMismatch, canvas.drawTextureMasks(color, &.{a}));
                try std.testing.expectError(error.InvalidSourceRegion, canvas.drawTextureMasks(alpha, &.{ a, wrong }));
                try std.testing.expectError(error.InvalidGeometry, canvas.drawTextureMasks(alpha, &.{ a, overflow }));
                try std.testing.expectError(error.CommandBudget, canvas.drawTextureMasks(alpha, &.{ a, b, a }));
                var forged = canvas;
                forged.clip.?.x = -1;
                try std.testing.expectError(error.InvalidGeometry, forged.drawTextureMasks(alpha, &.{a}));
                try canvas.drawTextureMasks(alpha, &.{});
                try canvas.drawTextureMasks(alpha, &.{ a, hidden, transparent, b });
            }
            try frame.end();
            try std.testing.expectError(error.StaleFrame, canvas.drawTextureMasks(alpha, &.{a}));
            try owner.capture(try render.Target.init(pixels, .{ .width_px = 8, .height_px = 4, .stride_bytes = 32, .max_bytes = 128 }));
        }
        try std.testing.expectEqualSlices(u8, &captures[0], &captures[1]);
        try std.testing.expect(!std.mem.eql(u8, captures[1][0..4], captures[1][36..40]));
    }
    const last = try owner.begin(null);
    try last.clear(black);
    const canvas = try last.canvas();
    try canvas.drawTextureMasks(alpha, &.{a});
    try owner.destroyTexture(alpha);
    try std.testing.expectError(error.StaleTexture, canvas.drawTextureMasks(alpha, &.{a}));
    try last.end();
    try owner.destroyTexture(color);
}
