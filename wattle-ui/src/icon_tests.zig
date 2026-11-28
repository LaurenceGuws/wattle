const std = @import("std");
const icons = @import("icons.zig");
const render = @import("wattle_render");
const Pack = icons.Catalog(&icons.all);
const Small = icons.Catalog(&.{ .lucide_search, .devicon_neovim_original });
const Empty = icons.Catalog(&.{});
const ink: render.Rgb = .{ .red = 219, .green = 111, .blue = 33 };
const background: render.Rgb = .{ .red = 27, .green = 45, .blue = 81 };

fn target(bytes: []u8, side: u32, stride: usize) !render.Target {
    return render.Target.init(bytes, .{ .width_px = side, .height_px = side, .stride_bytes = stride, .max_bytes = bytes.len });
}

fn owner(allocator: std.mem.Allocator, max_textures: u32, max_bytes: usize) !*render.Renderer {
    return render.Renderer.init(allocator, .{ .limits = .{ .max_textures = max_textures, .max_texture_bytes = max_bytes, .max_total_texture_bytes = max_bytes } });
}

fn draw(canvas: render.Canvas, source: render.PixelView, texture: ?render.Texture, options: render.Sample) !void {
    if (source.format == .alpha8) {
        if (texture) |handle| try canvas.drawTextureMask(handle, options, ink) else try canvas.drawMask(source, options, ink);
    } else {
        if (texture) |handle| try canvas.drawTexture(handle, options) else try canvas.drawImage(source, options);
    }
}

fn channel(source: u8, prior: u8, coverage: u32) u32 {
    return (@as(u32, source) * coverage + @as(u32, prior) * (65025 - coverage) + 32512) / 65025;
}

test "all selected assets have exact extents, valid coverage and explicit lookup" {
    for (icons.all) |name| {
        try std.testing.expectEqual(name, try Pack.lookup(@tagName(name)));
        for (icons.sizes) |size| {
            const source = try Pack.view(name, size);
            try std.testing.expectEqual(name.format(), source.format);
            const bpp = source.format.bytesPerPixel();
            try std.testing.expectEqual(@as(usize, size) * size * bpp, source.pixels.len);
            try std.testing.expectEqual(@as(u32, size), source.extent.width);
            try std.testing.expectEqual(@as(u32, size), source.extent.height);
            var transparent = false;
            var nonzero = false;
            var fractional = false;
            for (0..@as(usize, size) * size) |i| {
                const alpha = source.pixels[i * bpp + bpp - 1];
                transparent = transparent or alpha == 0;
                nonzero = nonzero or alpha != 0;
                fractional = fractional or (alpha != 0 and alpha != 255);
                if (bpp == 4 and alpha == 0) try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, source.pixels[i * 4 ..][0..3]);
            }
            try std.testing.expect(transparent and nonzero and fractional);
        }
    }
    try std.testing.expectEqual(icons.Name.lucide_search, try Small.lookup("lucide_search"));
    try std.testing.expectError(error.UnknownIcon, Small.lookup("unknown"));
    try std.testing.expectError(error.NotIncluded, Small.lookup("lucide_plus"));
    try std.testing.expectError(error.NotIncluded, Small.view(.lucide_plus, 24));
    try std.testing.expectError(error.UnsupportedSize, Small.view(.lucide_search, 17));
    try std.testing.expectError(error.NotIncluded, Empty.view(.lucide_search, 24));
}

test "every asset and size has exact retained and independent clipped composite pixels" {
    const renderer = try owner(std.testing.allocator, 1, 64 * 64 * 4);
    defer renderer.deinit();
    const side = 70;
    const stride = side * 4 + 3;
    var actual: [side * stride]u8 = undefined;
    var expected: [side * stride]u8 = undefined;
    for (icons.all) |name| {
        for (icons.sizes) |size| {
            const source = try Pack.view(name, size);
            const texture = try Pack.prepare(renderer, name, size);
            // zig-audit: acknowledge catch_unreachable
            // reason: This test exclusively owns the admitted texture handle.
            defer renderer.destroyTexture(texture) catch unreachable;
            try std.testing.expectEqual(source.pixels.len, renderer.usage().texture_bytes);
            for ([_]u8{ 0, 127, 255 }) |opacity| {
                @memset(&actual, 0xa5);
                @memset(&expected, 0xa5);
                const dst = try target(&actual, side, stride);
                const oracle = try target(&expected, side, stride);
                const frame = try renderer.begin(dst, null);
                try frame.clear(background);
                try oracle.clear(background);
                const clipped = try (try frame.canvas()).child(.{ .x = 3, .y = 2, .width = size - 1, .height = size - 1 });
                const sample: render.Sample = .{
                    .destination = .{ .x = -1, .y = -1, .width = @floatFromInt(size), .height = @floatFromInt(size) },
                    .filter = .linear,
                    .opacity = opacity,
                };
                try draw(clipped, source, texture, sample);
                try frame.end();
                for (0..size - 1) |y| {
                    for (0..size - 1) |x| {
                        const i = (y + 1) * @as(usize, size) + x + 1;
                        const bpp = source.format.bytesPerPixel();
                        const a = source.pixels[i * bpp + bpp - 1];
                        const coverage = @as(u32, a) * opacity;
                        const rgb = if (bpp == 1) [3]u8{ ink.red, ink.green, ink.blue } else source.pixels[i * 4 ..][0..3].*;
                        const word = channel(rgb[0], background.red, coverage) << 16 |
                            channel(rgb[1], background.green, coverage) << 8 |
                            channel(rgb[2], background.blue, coverage);
                        std.mem.writeInt(u32, expected[(y + 2) * stride + (x + 3) * 4 ..][0..4], word, @import("builtin").cpu.arch.endian());
                    }
                }
                try std.testing.expectEqualSlices(u8, &expected, &actual);
                @memset(&expected, 0xa5);
                try oracle.clear(background);
                const borrowed = try (try render.Canvas.root(oracle)).child(.{ .x = 3, .y = 2, .width = size - 1, .height = size - 1 });
                try draw(borrowed, source, null, sample);
                try std.testing.expectEqualSlices(u8, &actual, &expected);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), renderer.usage().texture_bytes);
}

test "fractional density icon draw uses exact renderer geometry and borrowed reference" {
    const renderer = try owner(std.testing.allocator, 1, 64 * 64 * 4);
    defer renderer.deinit();
    for ([_]u32{ 120, 150, 180, 210, 240 }) |density| {
        const physical = 64 * density / 120;
        const size: u16 = @intCast(20 * density / 120);
        const n = @as(usize, physical) * physical * 4;
        const a = try std.testing.allocator.alloc(u8, n);
        defer std.testing.allocator.free(a);
        const b = try std.testing.allocator.alloc(u8, n);
        defer std.testing.allocator.free(b);
        const ta = try target(a, physical, physical * 4);
        const tb = try target(b, physical, physical * 4);
        const viewport = try render.Viewport.fit(ta, .{ .width = 64, .height = 64 });
        for ([_]icons.Name{ .lucide_search, .devicon_neovim_original }) |name| {
            const source = try Small.view(name, size);
            const texture = try Small.prepare(renderer, name, size);
            // zig-audit: acknowledge catch_unreachable
            // reason: This test exclusively owns the admitted texture handle.
            defer renderer.destroyTexture(texture) catch unreachable;
            const options: render.Sample = .{ .destination = .{ .x = 8.25, .y = 10.5, .width = 20, .height = 20 }, .filter = .linear, .opacity = 203 };
            const frame = try renderer.begin(ta, viewport);
            try frame.clear(background);
            try draw(try frame.canvas(), source, texture, options);
            try frame.end();
            try tb.clear(background);
            try draw(try render.Canvas.rootMapped(tb, viewport), source, null, options);
            try std.testing.expectEqualSlices(u8, a, b);
        }
    }
}

fn allocationProof(allocator: std.mem.Allocator) !void {
    const renderer = try owner(allocator, 1, 4096);
    defer renderer.deinit();
    const texture = try Small.prepare(renderer, .lucide_search, 24);
    try renderer.destroyTexture(texture);
}

test "prepare reuses renderer allocation failure and resource admission" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProof, .{});
    const renderer = try owner(std.testing.allocator, 1, 576);
    defer renderer.deinit();
    try std.testing.expectError(error.TextureBudget, Small.prepare(renderer, .devicon_neovim_original, 24));
    const texture = try Small.prepare(renderer, .lucide_search, 24);
    try std.testing.expectError(error.TextureLimit, Small.prepare(renderer, .lucide_search, 24));
    try renderer.destroyTexture(texture);
    try std.testing.expectEqual(@as(usize, 0), renderer.usage().texture_bytes);
}

test "prepared icon is ordinary renderer-scoped resource and draw does not allocate" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 3 });
    const renderer = try owner(failing.allocator(), 1, 576);
    defer renderer.deinit();
    const other = try owner(std.testing.allocator, 1, 576);
    defer other.deinit();
    const texture = try Small.prepare(renderer, .lucide_search, 24);
    var bytes: [24 * 24 * 4]u8 = undefined;
    const dst = try target(&bytes, 24, 96);
    const options: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 24, .height = 24 }, .filter = .linear };
    const foreign = try other.begin(dst, null);
    try foreign.clear(background);
    try std.testing.expectError(error.WrongOwner, (try foreign.canvas()).drawTextureMask(texture, options, ink));
    try foreign.end();
    const frame = try renderer.begin(dst, null);
    const canvas = try frame.canvas();
    try frame.clear(background);
    for (0..20) |_| try canvas.drawTextureMask(texture, options, ink);
    try std.testing.expectEqual(@as(usize, 3), failing.alloc_index);
    try renderer.destroyTexture(texture);
    try std.testing.expectError(error.StaleTexture, canvas.drawTextureMask(texture, options, ink));
    try frame.end();
    try std.testing.expectError(error.StaleFrame, canvas.drawTextureMask(texture, options, ink));
    try std.testing.expectError(error.FrameRequired, (try render.Canvas.root(dst)).drawTextureMask(texture, options, ink));
}

test "mask and original-colour texture drawing are deliberately separate" {
    const renderer = try owner(std.testing.allocator, 2, 24 * 24 * 5);
    defer renderer.deinit();
    const mask = try Small.prepare(renderer, .lucide_search, 24);
    const color = try Small.prepare(renderer, .devicon_neovim_original, 24);
    var bytes: [24 * 24 * 4]u8 = undefined;
    const dst = try target(&bytes, 24, 96);
    const frame = try renderer.begin(dst, null);
    try frame.clear(background);
    const canvas = try frame.canvas();
    const options: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 24, .height = 24 }, .filter = .linear };
    try std.testing.expectError(error.FormatMismatch, canvas.drawTextureMask(color, options, ink));
    try std.testing.expectError(error.FormatMismatch, canvas.drawTexture(mask, options));
    try std.testing.expectError(error.NotIncluded, Small.prepare(renderer, .lucide_x, 24));
    try std.testing.expectError(error.UnsupportedSize, Small.prepare(renderer, .lucide_search, 17));
    try renderer.destroyTexture(mask);
    try renderer.destroyTexture(color);
    try frame.end();
    try std.testing.expectEqual(@as(usize, 0), renderer.usage().texture_bytes);
}
