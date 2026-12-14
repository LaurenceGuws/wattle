const std = @import("std");
const render = @import("root.zig");
const Target = render.Target;
const Canvas = render.Canvas;
const Rgb = render.Rgb;

const width = 8;
const height = 6;
const stride = 44;
const backing_bytes = stride * height + 7;
const background: Rgb = .{ .red = 0x11, .green = 0x22, .blue = 0x33 };
const ink: Rgb = .{ .red = 0xaa, .green = 0x55, .blue = 0x03 };
const nested: Rgb = .{ .red = 4, .green = 5, .blue = 6 };
const corner: Rgb = .{ .red = 0x72, .green = 0x34, .blue = 0x19 };

fn expectStage(pixels: *const [backing_bytes]u8, stage: u8) !void {
    const endian = @import("builtin").cpu.arch.endian();
    for (0..height) |y| {
        for (0..width) |x| {
            var expected: u32 = 0x00112233;
            if (stage >= 1 and x >= 2 and x < 4 and y >= 1 and y < 4) expected = 0x00aa5503;
            if (stage >= 2 and x >= 2 and x < 5 and y >= 2 and y < 4) expected = 0x00040506;
            if (stage >= 3 and x >= 6 and y >= 4) expected = 0x00723419;
            const actual = std.mem.readInt(u32, pixels[y * stride + x * 4 ..][0..4], endian);
            try std.testing.expectEqual(expected, actual);
        }
        for (pixels[y * stride + width * 4 ..][0 .. stride - width * 4]) |byte| {
            try std.testing.expectEqual(@as(u8, 0x5a), byte);
        }
    }
    for (pixels[stride * height ..]) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
}

test "opaque pixels reproduce independent SDL baseline and preserve padding" {
    var bytes: [backing_bytes]u8 = @splat(0x5a);
    const target = try Target.init(&bytes, .{
        .width_px = width,
        .height_px = height,
        .stride_bytes = stride,
        .max_bytes = stride * height,
    });
    try target.clear(background);
    try expectStage(&bytes, 0);

    const root = try Canvas.root(target);
    const parent = try root.child(.{ .x = 2, .y = 1, .width = 3, .height = 3 });
    try parent.fillRect(.{ .x = -4, .y = -1, .width = 6, .height = 5 }, ink);
    try expectStage(&bytes, 1);

    const child = try parent.child(.{ .x = -2, .y = 1, .width = 6, .height = 3 });
    try std.testing.expectEqual(@as(i32, 0), child.bounds.x);
    try std.testing.expectEqual(@as(i32, 2), child.bounds.y);
    try child.fill(nested);
    try expectStage(&bytes, 2);

    try child.fillRect(.{ .x = 4, .y = 3, .width = 0, .height = 2 }, ink);
    const outside = try parent.child(.{ .x = 10, .y = 0, .width = 1, .height = 1 });
    const back = try outside.child(.{ .x = -10, .y = 0, .width = 3, .height = 3 });
    try std.testing.expectEqual(@as(?render.Rect, null), back.clip);
    try back.fill(ink);
    try expectStage(&bytes, 2);

    try root.fillRect(.{ .x = 6, .y = 4, .width = 7, .height = 8 }, corner);
    try expectStage(&bytes, 3);
}

test "odd stride and unaligned borrow preserve all nonpixel bytes" {
    var bytes: [29]u8 = @splat(0x5a);
    const target = try Target.init(bytes[1..27], .{
        .width_px = 3,
        .height_px = 2,
        .stride_bytes = 13,
        .max_bytes = 26,
    });
    try target.clear(background);
    const root = try Canvas.root(target);
    try root.fillRect(.{ .x = 2, .y = 0, .width = 1, .height = 2 }, ink);
    const endian = @import("builtin").cpu.arch.endian();
    for (0..2) |y| {
        for (0..3) |x| {
            const offset = 1 + y * 13 + x * 4;
            const expected: u32 = if (x == 2) 0x00aa5503 else 0x00112233;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, bytes[offset..][0..4], endian));
        }
        try std.testing.expectEqual(@as(u8, 0x5a), bytes[1 + y * 13 + 12]);
    }
    try std.testing.expectEqual(@as(u8, 0x5a), bytes[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a }, bytes[27..]);
}

test "invalid targets and overflow reject before mutation" {
    var bytes: [32]u8 = @splat(0x5a);
    const cases = [_]struct { options: Target.Options, expected: render.Error }{
        .{ .options = .{ .width_px = 0, .height_px = 2, .stride_bytes = 8, .max_bytes = 32 }, .expected = error.InvalidExtent },
        .{ .options = .{ .width_px = 2, .height_px = 0, .stride_bytes = 8, .max_bytes = 32 }, .expected = error.InvalidExtent },
        .{ .options = .{ .width_px = std.math.maxInt(u32), .height_px = 1, .stride_bytes = 8, .max_bytes = 32 }, .expected = error.InvalidExtent },
        .{ .options = .{ .width_px = 2, .height_px = 2, .stride_bytes = 7, .max_bytes = 32 }, .expected = error.InvalidStride },
        .{ .options = .{ .width_px = 1, .height_px = 2, .stride_bytes = std.math.maxInt(usize), .max_bytes = 32 }, .expected = error.ArithmeticOverflow },
        .{ .options = .{ .width_px = 2, .height_px = 2, .stride_bytes = 8, .max_bytes = 15 }, .expected = error.TargetTooLarge },
        .{ .options = .{ .width_px = 2, .height_px = 5, .stride_bytes = 8, .max_bytes = 40 }, .expected = error.InvalidStorage },
    };
    for (cases) |case| try std.testing.expectError(case.expected, Target.init(&bytes, case.options));

    var target = try Target.init(&bytes, .{ .width_px = 2, .height_px = 2, .stride_bytes = 8, .max_bytes = 32 });
    const root = try Canvas.root(target);
    try std.testing.expectError(error.InvalidGeometry, root.fillRect(.{ .x = std.math.maxInt(i32), .y = 0, .width = 1, .height = 1 }, ink));
    try std.testing.expectError(error.InvalidGeometry, root.child(.{ .x = 0, .y = std.math.maxInt(i32), .width = 1, .height = 1 }));
    const child = try root.child(.{ .x = 1, .y = 1, .width = 1, .height = 1 });
    try std.testing.expectError(error.InvalidGeometry, child.fillRect(.{ .x = std.math.maxInt(i32), .y = 0, .width = 0, .height = 1 }, ink));
    var forged = root;
    forged.clip = .{ .x = -1, .y = 0, .width = 2, .height = 1 };
    try std.testing.expectError(error.InvalidGeometry, forged.fill(ink));
    target.stride_bytes = 1;
    try std.testing.expectError(error.InvalidStride, target.clear(ink));
    for (bytes) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
}

test "nested local fill preserves requested origin" {
    var bytes: [5 * 4 * 4]u8 = @splat(0);
    const target = try Target.init(&bytes, .{ .width_px = 5, .height_px = 4, .stride_bytes = 20, .max_bytes = bytes.len });
    const root = try Canvas.root(target);
    const parent = try root.child(.{ .x = 2, .y = 1, .width = 3, .height = 3 });
    const child = try parent.child(.{ .x = -2, .y = 0, .width = 5, .height = 3 });
    try child.fillRect(.{ .x = 1, .y = 1, .width = 2, .height = 1 }, nested);
    const endian = @import("builtin").cpu.arch.endian();
    for (0..4) |y| {
        for (0..5) |x| {
            const expected: u32 = if (x == 2 and y == 2) 0x00040506 else 0;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, bytes[(y * 5 + x) * 4 ..][0..4], endian));
        }
    }
}

// Independent inverse-centre oracle using exact quarter-logical units. It
// deliberately never calls the production forward edge mapping.
fn centreInside(physical: render.Rect, logical: render.Extent, x: u32, y: u32, rect_q: [4]u32) bool {
    if (x < physical.x or y < physical.y) return false;
    const local_x = x - @as(u32, @intCast(physical.x));
    const local_y = y - @as(u32, @intCast(physical.y));
    if (local_x >= physical.width or local_y >= physical.height) return false;
    const centre_x = (2 * @as(u64, local_x) + 1) * logical.width * 2;
    const centre_y = (2 * @as(u64, local_y) + 1) * logical.height * 2;
    return centre_x >= @as(u64, rect_q[0]) * physical.width and
        centre_x < @as(u64, rect_q[2]) * physical.width and
        centre_y >= @as(u64, rect_q[1]) * physical.height and
        centre_y < @as(u64, rect_q[3]) * physical.height;
}

test "shared logical edges and fractional fills match independent pixel centres at seven extents" {
    const logical: render.Extent = .{ .width = 20, .height = 12 };
    const cases = [_]struct { width_px: u32, height_px: u32, physical: render.Rect }{
        .{ .width_px = 20, .height_px = 12, .physical = .{ .x = 0, .y = 0, .width = 20, .height = 12 } },
        .{ .width_px = 25, .height_px = 15, .physical = .{ .x = 0, .y = 0, .width = 25, .height = 15 } },
        .{ .width_px = 30, .height_px = 18, .physical = .{ .x = 0, .y = 0, .width = 30, .height = 18 } },
        .{ .width_px = 32, .height_px = 19, .physical = .{ .x = 0, .y = 0, .width = 31, .height = 19 } },
        .{ .width_px = 35, .height_px = 21, .physical = .{ .x = 0, .y = 0, .width = 35, .height = 21 } },
        .{ .width_px = 40, .height_px = 24, .physical = .{ .x = 0, .y = 0, .width = 40, .height = 24 } },
        .{ .width_px = 32, .height_px = 26, .physical = .{ .x = 0, .y = 3, .width = 32, .height = 19 } },
    };
    const colors = [_]Rgb{
        .{ .red = 255, .green = 0, .blue = 0 },
        .{ .red = 0, .green = 255, .blue = 0 },
        .{ .red = 0, .green = 0, .blue = 255 },
        .{ .red = 255, .green = 0, .blue = 0 },
    };
    const color_words = [_]u32{ 0xff0000, 0x00ff00, 0x0000ff, 0xff0000 };
    const endian = @import("builtin").cpu.arch.endian();
    for (cases) |case| {
        var storage: [43 * 26 * 4 + 7]u8 = @splat(0x5a);
        const pitch = case.width_px * 4 + 3;
        const size = pitch * case.height_px;
        const target = try Target.init(&storage, .{
            .width_px = case.width_px,
            .height_px = case.height_px,
            .stride_bytes = pitch,
            .max_bytes = size,
        });
        const viewport = try render.Viewport.fit(target, logical);
        try std.testing.expectEqual(case.physical, viewport.physical);
        const root = try Canvas.rootMapped(target, viewport);
        try target.clear(background);
        for (colors, 0..) |color, i| {
            try root.fillRect(.{ .x = @intCast(i), .y = 0, .width = 1, .height = 2 }, color);
        }
        const parent = try root.child(.{ .x = 4, .y = 3, .width = 3, .height = 2 });
        const child = try parent.child(.{ .x = -2, .y = -1, .width = 6, .height = 5 });
        try std.testing.expectEqual(@as(i32, 2), child.bounds.x);
        try std.testing.expectEqual(@as(i32, 2), child.bounds.y);
        try child.fillFractionalRect(.{ .x = 0.5, .y = 0.25, .width = 6.75, .height = 4.5 }, colors[2]);
        try root.fillFractionalRect(.{ .x = 10.5, .y = 1.5, .width = 0.5, .height = 3.25 }, colors[1]);

        for (0..case.height_px) |y| {
            for (0..case.width_px) |x| {
                var expected: u32 = 0x00112233;
                const x_px: u32 = @intCast(x);
                const y_px: u32 = @intCast(y);
                for (color_words, 0..) |word, i| {
                    const left: u32 = @intCast(i * 4);
                    if (centreInside(case.physical, logical, x_px, y_px, .{ left, 0, left + 4, 8 })) expected = word;
                }
                if (centreInside(case.physical, logical, x_px, y_px, .{ 16, 12, 28, 20 })) expected = 0x000000ff;
                if (centreInside(case.physical, logical, x_px, y_px, .{ 42, 6, 44, 19 })) expected = 0x0000ff00;
                try std.testing.expectEqual(expected, std.mem.readInt(u32, storage[y * pitch + x * 4 ..][0..4], endian));
            }
            for (storage[y * pitch + case.width_px * 4 ..][0..3]) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
        }
        for (storage[size..]) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
    }
}

test "explicit mapped viewport and fractional half-open ties do not touch bars" {
    var storage: [7 * 5 * 4]u8 = @splat(0x5a);
    const target = try Target.init(&storage, .{ .width_px = 7, .height_px = 5, .stride_bytes = 28, .max_bytes = storage.len });
    const root = try Canvas.rootMapped(target, .{
        .logical = .{ .width = 4, .height = 3 },
        .physical = .{ .x = 1, .y = 1, .width = 4, .height = 3 },
    });
    try target.clear(background);
    try root.fillFractionalRect(.{ .x = 0.5, .y = 0.5, .width = 1, .height = 1 }, ink);
    try root.fillFractionalRect(.{ .x = 0.75, .y = 0, .width = 0.25, .height = 3 }, corner);
    try root.fillFractionalRect(.{ .x = 2, .y = 0, .width = 0, .height = 3 }, corner);
    const endian = @import("builtin").cpu.arch.endian();
    for (0..5) |y| {
        for (0..7) |x| {
            const expected: u32 = if (x == 1 and y == 1) 0x00aa5503 else 0x00112233;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, storage[(y * 7 + x) * 4 ..][0..4], endian));
        }
    }
    try root.fill(nested);
    for (0..5) |y| {
        for (0..7) |x| {
            const expected: u32 = if (x >= 1 and x < 5 and y >= 1 and y < 4) 0x00040506 else 0x00112233;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, storage[(y * 7 + x) * 4 ..][0..4], endian));
        }
    }
}

test "invalid viewport and fractional geometry reject even when clipped" {
    var storage: [32]u8 = @splat(0x5a);
    const target = try Target.init(&storage, .{ .width_px = 4, .height_px = 2, .stride_bytes = 16, .max_bytes = 32 });
    try std.testing.expectError(error.InvalidExtent, render.Viewport.fit(target, .{ .width = 0, .height = 1 }));
    try std.testing.expectError(error.InvalidExtent, render.Viewport.fit(target, .{ .width = 1, .height = 1000 }));
    try std.testing.expectError(error.InvalidGeometry, Canvas.rootMapped(target, .{ .logical = .{ .width = 1, .height = 1 }, .physical = .{ .x = -1, .y = 0, .width = 1, .height = 1 } }));
    try std.testing.expectError(error.InvalidGeometry, Canvas.rootMapped(target, .{ .logical = .{ .width = 1, .height = 1 }, .physical = .{ .x = 3, .y = 0, .width = 2, .height = 1 } }));
    const root = try Canvas.root(target);
    const outside = try root.child(.{ .x = 10, .y = 10, .width = 1, .height = 1 });
    const cases = [_]render.FractionalRect{
        .{ .x = std.math.nan(f64), .y = 0, .width = 1, .height = 1 },
        .{ .x = 0, .y = std.math.inf(f64), .width = 1, .height = 1 },
        .{ .x = 0, .y = 0, .width = -0.25, .height = 1 },
        .{ .x = 0, .y = 0, .width = 1, .height = std.math.inf(f64) },
        .{ .x = std.math.maxInt(i32), .y = 0, .width = 0.5, .height = 1 },
        .{ .x = @as(f64, std.math.minInt(i32)) - 0.5, .y = 0, .width = 1, .height = 1 },
        .{ .x = @as(f64, std.math.maxInt(i32)) - 1.5, .y = 0, .width = 0.5, .height = 1 },
    };
    for (cases) |rect| try std.testing.expectError(error.InvalidGeometry, outside.fillFractionalRect(rect, ink));
    var forged = root;
    forged.viewport.physical.width = 5;
    try std.testing.expectError(error.InvalidGeometry, forged.fill(ink));
    for (storage) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
}

test "adjacent representable fractional edges straddling a pixel centre" {
    var pixels: [12]u8 = @splat(0);
    const target = try Target.init(&pixels, .{ .width_px = 3, .height_px = 1, .stride_bytes = 12, .max_bytes = 12 });
    const root = try Canvas.rootMapped(target, .{ .logical = .{ .width = 2, .height = 1 }, .physical = .{ .x = 0, .y = 0, .width = 3, .height = 1 } });
    // Binary64 values immediately below/above the exact logical 1/3 centre.
    try root.fillFractionalRect(.{ .x = 0, .y = 0, .width = 0.3333333333333333, .height = 1 }, ink);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), &pixels);
    try root.fillFractionalRect(.{ .x = 0, .y = 0, .width = 0.33333333333333337, .height = 1 }, ink);
    const endian = @import("builtin").cpu.arch.endian();
    try std.testing.expectEqual(@as(u32, 0x00aa5503), std.mem.readInt(u32, pixels[0..4], endian));
    try std.testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), pixels[4..]);
}

test "alpha8 masks blend encoded tint exactly for every coverage and opacity endpoint" {
    var coverage: [259]u8 = @splat(0x5a);
    for (coverage[0..256], 0..) |*alpha, index| alpha.* = @intCast(index);
    const source = try render.PixelView.init(&coverage, .{
        .extent = .{ .width = 256, .height = 1 },
        .stride_bytes = coverage.len,
        .max_bytes = coverage.len,
        .format = .alpha8,
    });
    var storage: [256 * 4 + 3]u8 = @splat(0x5a);
    const target = try Target.init(&storage, .{ .width_px = 256, .height_px = 1, .stride_bytes = storage.len, .max_bytes = storage.len });
    const root = try Canvas.root(target);
    const tint: Rgb = .{ .red = 200, .green = 50, .blue = 100 };
    const endian = @import("builtin").cpu.arch.endian();
    for ([_]u8{ 0, 1, 128, 254, 255 }) |opacity| {
        for (0..256) |index| std.mem.writeInt(u32, storage[index * 4 ..][0..4], 0xa5204060, endian);
        try root.drawMask(source, .{
            .destination = .{ .x = 0, .y = 0, .width = 256, .height = 1 },
            .filter = .nearest,
            .opacity = opacity,
        }, tint);
        for (0..256) |index| {
            const alpha = @as(f64, @floatFromInt(index)) / 255.0 * (@as(f64, @floatFromInt(opacity)) / 255.0);
            const expected: u32 = if (alpha == 0)
                0xa5204060
            else
                (@as(u32, @intFromFloat(@round(32.0 * (1 - alpha) + 200.0 * alpha))) << 16) |
                    (@as(u32, @intFromFloat(@round(64.0 * (1 - alpha) + 50.0 * alpha))) << 8) |
                    @as(u32, @intFromFloat(@round(96.0 * (1 - alpha) + 100.0 * alpha)));
            try std.testing.expectEqual(expected, std.mem.readInt(u32, storage[index * 4 ..][0..4], endian));
        }
        try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a }, storage[256 * 4 ..]);
    }
    try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a }, coverage[256..]);
}

test "straight RGBA filtering does not leak fully transparent colours" {
    const bytes = [_]u8{ 255, 0, 0, 0, 0, 0, 255, 255, 0x5a };
    const source = try render.PixelView.init(&bytes, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 9,
        .max_bytes = 9,
        .format = .rgba8,
    });
    var storage: [19]u8 = @splat(0x5a);
    const target = try Target.init(&storage, .{ .width_px = 4, .height_px = 1, .stride_bytes = 19, .max_bytes = 19 });
    const root = try Canvas.root(target);
    const endian = @import("builtin").cpu.arch.endian();
    const base: Rgb = .{ .red = 32, .green = 64, .blue = 96 };
    const cases = [_]struct { filter: render.Filter, words: [4]u32 }{
        .{ .filter = .nearest, .words = .{ 0x00204060, 0x00204060, 0x000000ff, 0x000000ff } },
        .{ .filter = .linear, .words = .{ 0x00204060, 0x00183088, 0x000810d7, 0x000000ff } },
    };
    for (cases) |case| {
        try target.clear(base);
        try root.drawImage(source, .{ .destination = .{ .x = 0, .y = 0, .width = 4, .height = 1 }, .filter = case.filter });
        for (case.words, 0..) |word, index| {
            try std.testing.expectEqual(word, std.mem.readInt(u32, storage[index * 4 ..][0..4], endian));
        }
        try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a }, storage[16..]);
    }
}

test "two-dimensional crop clamps filtering to its own texels" {
    var bytes: [51]u8 = @splat(255);
    // 4x3, 17-byte pitch; surrounding opaque white must not bleed in.
    bytes[17 + 4 ..][0..8].* = .{ 255, 0, 0, 0, 0, 255, 0, 255 };
    bytes[34 + 4 ..][0..8].* = .{ 0, 0, 255, 128, 255, 255, 255, 64 };
    const source = try render.PixelView.init(&bytes, .{
        .extent = .{ .width = 4, .height = 3 },
        .stride_bytes = 17,
        .max_bytes = 51,
        .format = .rgba8,
    });
    const crop: render.Rect = .{ .x = 1, .y = 1, .width = 2, .height = 2 };
    var storage: [4 * 4 * 4]u8 = @splat(0);
    const target = try Target.init(&storage, .{ .width_px = 4, .height_px = 4, .stride_bytes = 16, .max_bytes = storage.len });
    const root = try Canvas.root(target);
    const black: Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const endian = @import("builtin").cpu.arch.endian();
    try root.drawImage(source, .{
        .source = crop,
        .destination = .{ .x = 0, .y = 0, .width = 4, .height = 4 },
        .filter = .nearest,
    });
    const words = [2][2]u32{ .{ 0, 0x0000ff00 }, .{ 0x00000080, 0x00404040 } };
    for (0..4) |y| {
        for (0..4) |x| try std.testing.expectEqual(words[y / 2][x / 2], std.mem.readInt(u32, storage[(y * 4 + x) * 4 ..][0..4], endian));
    }
    try target.clear(black);
    try root.drawImage(source, .{
        .source = crop,
        .destination = .{ .x = 0, .y = 0, .width = 4, .height = 4 },
        .filter = .linear,
    });
    for ([_]usize{ 0, 3 }) |y| {
        for ([_]usize{ 0, 3 }) |x| try std.testing.expectEqual(words[y / 2][x / 2], std.mem.readInt(u32, storage[(y * 4 + x) * 4 ..][0..4], endian));
    }
    // The exact centre of the crop gives four equal premultiplied weights:
    // red=16, green=79.75, blue=48 over black.
    try target.clear(black);
    try root.drawImage(source, .{
        .source = crop,
        .destination = .{ .x = 1, .y = 2, .width = 1, .height = 1 },
        .filter = .linear,
    });
    for (0..16) |index| try std.testing.expectEqual(@as(u32, if (index == 9) 0x00105030 else 0), std.mem.readInt(u32, storage[index * 4 ..][0..4], endian));
}

test "fractional mapped image clipping retains original sample coordinates" {
    const bytes = [_]u8{
        255, 0,  0,   255, 0,  255, 0,   127, 0,   0,  255, 255, 0x5a,
        8,   90, 120, 255, 50, 100, 200, 0,   200, 40, 0,   128, 0x5a,
    };
    const source = try render.PixelView.init(&bytes, .{
        .extent = .{ .width = 3, .height = 2 },
        .stride_bytes = 13,
        .max_bytes = 26,
        .format = .rgba8,
    });
    const pitch = 47;
    var full: [8 * pitch]u8 = @splat(0x5a);
    var clipped: [8 * pitch]u8 = @splat(0x5a);
    const options: Target.Options = .{ .width_px = 11, .height_px = 8, .stride_bytes = pitch, .max_bytes = full.len };
    const viewport: render.Viewport = .{ .logical = .{ .width = 6, .height = 4 }, .physical = .{ .x = 1, .y = 1, .width = 9, .height = 6 } };
    const full_target = try Target.init(&full, options);
    const clipped_target = try Target.init(&clipped, options);
    const root = try Canvas.rootMapped(full_target, viewport);
    const parent = try (try Canvas.rootMapped(clipped_target, viewport)).child(.{ .x = 2, .y = 1, .width = 3, .height = 3 });
    const child = try parent.child(.{ .x = -1, .y = 0, .width = 4, .height = 3 });
    const endian = @import("builtin").cpu.arch.endian();
    for ([_]render.Filter{ .nearest, .linear }) |filter| {
        try full_target.clear(background);
        try clipped_target.clear(background);
        try root.drawImage(source, .{
            .destination = .{ .x = 0.25, .y = 0.5, .width = 5.5, .height = 3 },
            .filter = filter,
            .opacity = 173,
        });
        try child.drawImage(source, .{
            .destination = .{ .x = -0.75, .y = -0.5, .width = 5.5, .height = 3 },
            .filter = filter,
            .opacity = 173,
        });
        for (0..8) |y| {
            for (0..11) |x| {
                // Independent inverse-centre test for inherited [2,5)x[1,4).
                const inside = centreInside(viewport.physical, viewport.logical, @intCast(x), @intCast(y), .{ 8, 4, 20, 16 });
                const offset = y * pitch + x * 4;
                const expected = if (inside) std.mem.readInt(u32, full[offset..][0..4], endian) else 0x00112233;
                try std.testing.expectEqual(expected, std.mem.readInt(u32, clipped[offset..][0..4], endian));
            }
            try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a }, clipped[y * pitch + 44 ..][0..3]);
        }
    }
}

test "sample admission rejects malformed source and overlapping storage before mutation" {
    var storage: [40]u8 = @splat(0x5a);
    const target = try Target.init(storage[8..32], .{ .width_px = 2, .height_px = 2, .stride_bytes = 12, .max_bytes = 24 });
    const root = try Canvas.root(target);
    const outside = try root.child(.{ .x = 9, .y = 9, .width = 1, .height = 1 });
    const rgba = [_]u8{ 100, 50, 10, 255 };
    const source = try render.PixelView.init(&rgba, .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .rgba8 });
    const draw: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .filter = .linear };
    try std.testing.expectError(error.FormatMismatch, root.drawMask(source, draw, ink));
    var malformed = source;
    malformed.stride_bytes = 3;
    try std.testing.expectError(error.InvalidStride, outside.drawImage(malformed, draw));
    malformed = source;
    malformed.max_bytes = 3;
    try std.testing.expectError(error.SourceTooLarge, root.drawImage(malformed, draw));
    malformed = source;
    malformed.extent.height = 2;
    malformed.max_bytes = 8;
    try std.testing.expectError(error.InvalidStorage, root.drawImage(malformed, draw));
    malformed.stride_bytes = std.math.maxInt(usize);
    try std.testing.expectError(error.ArithmeticOverflow, root.drawImage(malformed, draw));
    var invalid = draw;
    invalid.source = .{ .x = 1, .y = 0, .width = 1, .height = 1 };
    try std.testing.expectError(error.InvalidSourceRegion, outside.drawImage(source, invalid));
    invalid.source = .{ .x = 0, .y = 0, .width = 0, .height = 1 };
    try std.testing.expectError(error.InvalidSourceRegion, root.drawImage(source, invalid));
    invalid = draw;
    invalid.destination.width = std.math.nan(f64);
    try std.testing.expectError(error.InvalidGeometry, outside.drawImage(source, invalid));
    // Includes a source whose bytes touch only padding of the target span.
    for ([_]usize{ 6, 8, 16, 28 }) |offset| {
        const alias = try render.PixelView.init(storage[offset..][0..4], .{
            .extent = .{ .width = 1, .height = 1 },
            .stride_bytes = 4,
            .max_bytes = 4,
            .format = .rgba8,
        });
        var invisible = draw;
        invisible.opacity = 0;
        try std.testing.expectError(error.AliasedStorage, outside.drawImage(alias, invisible));
        try std.testing.expectError(error.AliasedStorage, root.drawImage(alias, draw));
    }
    for (storage) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
    // A disjoint source adjacent to the end of the admitted span is valid.
    storage[32..36].* = rgba;
    const adjacent = try render.PixelView.init(storage[32..36], .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    });
    try root.drawImage(adjacent, draw);
    const endian = @import("builtin").cpu.arch.endian();
    for (0..2) |y| {
        for (0..2) |x| try std.testing.expectEqual(@as(u32, 0x0064320a), std.mem.readInt(u32, storage[8 + y * 12 + x * 4 ..][0..4], endian));
        try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a, 0x5a }, storage[16 + y * 12 ..][0..4]);
    }
    try std.testing.expectEqualSlices(u8, &rgba, storage[32..36]);
}

test "linear mask filtering preserves coverage and ordered composition" {
    const bytes = [_]u8{ 0, 255, 0x5a };
    const source = try render.PixelView.init(&bytes, .{
        .extent = .{ .width = 2, .height = 1 },
        .stride_bytes = 3,
        .max_bytes = 3,
        .format = .alpha8,
    });
    var storage: [21]u8 = @splat(0x5a);
    const target = try Target.init(&storage, .{ .width_px = 5, .height_px = 1, .stride_bytes = 21, .max_bytes = 21 });
    const root = try Canvas.root(target);
    const base: Rgb = .{ .red = 32, .green = 64, .blue = 96 };
    const tint: Rgb = .{ .red = 200, .green = 50, .blue = 100 };
    const options: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 5, .height = 1 }, .filter = .linear, .opacity = 128 };
    const endian = @import("builtin").cpu.arch.endian();
    try target.clear(base);
    // Texel-centre positions for 2 -> 5 give clamped weights
    // 0, 0.1, 0.5, 0.9, 1, rounded to Q16.
    const weights = [_]u32{ 0, 6554, 32768, 58982, 65536 };
    for (0..2) |pass| {
        const before = storage;
        try root.drawMask(source, options, tint);
        for (weights, 0..) |weight, index| {
            const previous = std.mem.readInt(u32, before[index * 4 ..][0..4], endian);
            const alpha = @as(f64, @floatFromInt(weight)) / 65536.0 * 128.0 / 255.0;
            const expected: u32 = if (weight == 0)
                previous
            else
                (@as(u32, @intFromFloat(@round(@as(f64, @floatFromInt((previous >> 16) & 255)) * (1 - alpha) + 200 * alpha))) << 16) |
                    (@as(u32, @intFromFloat(@round(@as(f64, @floatFromInt((previous >> 8) & 255)) * (1 - alpha) + 50 * alpha))) << 8) |
                    @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(previous & 255)) * (1 - alpha) + 100 * alpha)));
            try std.testing.expectEqual(expected, std.mem.readInt(u32, storage[index * 4 ..][0..4], endian));
        }
        try std.testing.expectEqual(@as(u8, 0x5a), storage[20]);
        // Both draws use the preceding destination, not the original clear.
        if (pass == 1) try std.testing.expect(!std.mem.eql(u8, &before, &storage));
    }
}

test "nearest source positions agree with independent rational oracle across small scales" {
    const endian = @import("builtin").cpu.arch.endian();
    var bytes: [16 * 4]u8 = undefined;
    for (0..16) |index| bytes[index * 4 ..][0..4].* = .{ @intCast(index + 1), 0, 0, 255 };
    for (1..17) |source_width| {
        const source = try render.PixelView.init(bytes[0 .. source_width * 4], .{
            .extent = .{ .width = @intCast(source_width), .height = 1 },
            .stride_bytes = source_width * 4,
            .max_bytes = source_width * 4,
            .format = .rgba8,
        });
        for (1..33) |width_px| {
            var storage: [32 * 4]u8 = @splat(0);
            const target = try Target.init(&storage, .{ .width_px = @intCast(width_px), .height_px = 1, .stride_bytes = width_px * 4, .max_bytes = width_px * 4 });
            const root = try Canvas.root(target);
            try root.drawImage(source, .{
                .destination = .{ .x = 0, .y = 0, .width = @floatFromInt(width_px), .height = 1 },
                .filter = .nearest,
            });
            for (0..width_px) |x| {
                const sample = (2 * x + 1) * source_width / (2 * width_px);
                const expected = @as(u32, @intCast(sample + 1)) << 16;
                try std.testing.expectEqual(expected, std.mem.readInt(u32, storage[x * 4 ..][0..4], endian));
            }
            for (storage[width_px * 4 ..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
        }
    }
}

test "mapped nearest positions follow independent Q16 rational oracle" {
    const endian = @import("builtin").cpu.arch.endian();
    var bytes: [8 * 4]u8 = undefined;
    for (0..8) |index| bytes[index * 4 ..][0..4].* = .{ @intCast(index + 1), 0, 0, 255 };
    for (1..7) |logical_width| {
        for (1..14) |physical_width| {
            for ([_]i32{ -2, -1, 0, 1, 2 }) |left_quarters| {
                for ([_]i32{ 1, 2, 3, 4, 5, 6, 8, 9, 10, 12 }) |span_quarters| {
                    for (1..9) |source_width| {
                        var storage: [13 * 4]u8 = @splat(0);
                        const target = try Target.init(&storage, .{
                            .width_px = @intCast(physical_width),
                            .height_px = 1,
                            .stride_bytes = physical_width * 4,
                            .max_bytes = physical_width * 4,
                        });
                        const root = try Canvas.rootMapped(target, .{
                            .logical = .{ .width = @intCast(logical_width), .height = 1 },
                            .physical = .{ .x = 0, .y = 0, .width = @intCast(physical_width), .height = 1 },
                        });
                        const source = try render.PixelView.init(bytes[0 .. source_width * 4], .{
                            .extent = .{ .width = @intCast(source_width), .height = 1 },
                            .stride_bytes = source_width * 4,
                            .max_bytes = source_width * 4,
                            .format = .rgba8,
                        });
                        try root.drawImage(source, .{
                            .destination = .{ .x = @as(f64, @floatFromInt(left_quarters)) / 4, .y = 0, .width = @as(f64, @floatFromInt(span_quarters)) / 4, .height = 1 },
                            .filter = .nearest,
                        });
                        for (0..physical_width) |x| {
                            // In quarter-logical units, the exact centre is
                            // 2*(2*x+1)*logical_width / physical_width.
                            const delta: i64 = @as(i64, @intCast(2 * (2 * x + 1) * logical_width)) -
                                @as(i64, left_quarters) * @as(i64, @intCast(physical_width));
                            const span: i64 = @as(i64, span_quarters) * @as(i64, @intCast(physical_width));
                            const expected: u32 = if (delta < 0 or delta >= span) 0 else blk: {
                                const coordinate = @divFloor(2 * delta * @as(i64, @intCast(source_width)) * 65536 + span, 2 * span);
                                const sample = @min(source_width - 1, @as(usize, @intCast(@divFloor(coordinate, 65536))));
                                break :blk @as(u32, @intCast(sample + 1)) << 16;
                            };
                            try std.testing.expectEqual(expected, std.mem.readInt(u32, storage[x * 4 ..][0..4], endian));
                        }
                    }
                }
            }
        }
    }
}

test "opaque XRGB ignores unused bytes and matches independent bilinear colour expectations" {
    const endian = @import("builtin").cpu.arch.endian();
    var input: [19]u8 = @splat(0x5a);
    const words = [_]u32{ 0xff102030, 0x00405060, 0x7f708090, 0x01a0b0c0 };
    for (words, 0..) |word, index| {
        const offset = index / 2 * 9 + index % 2 * 4;
        std.mem.writeInt(u32, input[offset..][0..4], word, endian);
    }
    const source = try render.PixelView.init(input[0..18], .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 9,
        .max_bytes = 18,
        .format = .xrgb8888,
    });
    var output: [9]u8 = @splat(0x5a);
    const target = try Target.init(&output, .{ .width_px = 1, .height_px = 1, .stride_bytes = 7, .max_bytes = 7 });
    const canvas = try Canvas.root(target);
    const rect: render.FractionalRect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try canvas.drawImage(source, .{ .destination = rect, .filter = .linear });
    // Average four independent RGB texels, round only at output.
    try std.testing.expectEqual(@as(u32, 0x00586878), std.mem.readInt(u32, output[0..4], endian));
    try std.testing.expectEqualSlices(u8, &(@as([5]u8, @splat(0x5a))), output[4..]);
    try canvas.drawImage(source, .{ .destination = rect, .filter = .nearest });
    try std.testing.expectEqual(@as(u32, 0x00a0b0c0), std.mem.readInt(u32, output[0..4], endian));
    const before = output;
    try canvas.drawImage(source, .{ .destination = rect, .filter = .linear, .opacity = 0 });
    try std.testing.expectEqualSlices(u8, &before, &output);
    try std.testing.expectError(error.FormatMismatch, canvas.drawMask(source, .{ .destination = rect, .filter = .nearest }, ink));
    try std.testing.expectEqualSlices(u8, &before, &output);
    try std.testing.expectError(error.InvalidSourceRegion, canvas.drawImage(source, .{ .source = .{ .x = 1, .y = 1, .width = 2, .height = 1 }, .destination = rect, .filter = .linear }));
    var invalid = source;
    invalid.stride_bytes = 7;
    try std.testing.expectError(error.InvalidStride, canvas.drawImage(invalid, .{ .destination = rect, .filter = .linear }));
    const aliased = try render.PixelView.init(output[0..7], .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 7, .max_bytes = 7, .format = .xrgb8888 });
    try std.testing.expectError(error.AliasedStorage, canvas.drawImage(aliased, .{ .destination = rect, .filter = .linear, .opacity = 0 }));
    try std.testing.expectEqualSlices(u8, &before, &output);
}

test "opaque XRGB matches fully opaque RGBA across mapped crops, opacity and padding" {
    const endian = @import("builtin").cpu.arch.endian();
    const source_width = 17;
    const source_height = 11;
    const source_stride = source_width * 4 + 3;
    var xrgb: [source_stride * source_height]u8 = @splat(0x5a);
    var rgba: [source_stride * source_height]u8 = @splat(0x5a);
    for (0..source_height) |y| {
        for (0..source_width) |x| {
            const offset = y * source_stride + x * 4;
            const color: [4]u8 = .{ @truncate(x * 31 + y * 11), @truncate(y * 73 + x * 17), @truncate(x * 53 + y * 23), 255 };
            rgba[offset..][0..4].* = color;
            const word: u32 = @as(u32, @as(u8, @truncate(x * 13 + y * 29))) << 24 |
                @as(u32, color[0]) << 16 | @as(u32, color[1]) << 8 | color[2];
            std.mem.writeInt(u32, xrgb[offset..][0..4], word, endian);
        }
    }
    var source_options: render.PixelView.Options = .{
        .extent = .{ .width = source_width, .height = source_height },
        .stride_bytes = source_stride,
        .max_bytes = xrgb.len,
        .format = .xrgb8888,
    };
    const opaque_source = try render.PixelView.init(&xrgb, source_options);
    source_options.format = .rgba8;
    const straight = try render.PixelView.init(&rgba, source_options);
    const pitch = 269 * 4 + 1;
    var actual: [pitch * 31 + 7]u8 = undefined;
    var expected: [actual.len]u8 = undefined;
    const options: Target.Options = .{ .width_px = 269, .height_px = 31, .stride_bytes = pitch, .max_bytes = pitch * 31 };
    const mapping: render.Viewport = .{ .logical = .{ .width = 177, .height = 20 }, .physical = .{ .x = 1, .y = 1, .width = 267, .height = 29 } };
    const cases = [_]render.FractionalRect{
        .{ .x = -1.25, .y = -0.5, .width = 178.5, .height = 20.25 },
        .{ .x = 1, .y = 1, .width = 13, .height = 9 },
        .{ .x = 3.25, .y = 2.5, .width = 4.5, .height = 3.25 },
    };
    for (cases) |destination| {
        for ([_]render.Filter{ .nearest, .linear }) |filter| {
            for ([_]u8{ 0, 1, 17, 127, 128, 254, 255 }) |opacity| {
                for (&expected, 0..) |*byte, index| byte.* = @truncate(index * 29 + 71);
                actual = expected;
                const a = try (try Canvas.rootMapped(try Target.init(&actual, options), mapping)).child(.{ .x = 1, .y = 1, .width = 175, .height = 18 });
                const b = try (try Canvas.rootMapped(try Target.init(&expected, options), mapping)).child(.{ .x = 1, .y = 1, .width = 175, .height = 18 });
                const sample: render.Sample = .{ .source = .{ .x = 2, .y = 1, .width = 13, .height = 9 }, .destination = destination, .filter = filter, .opacity = opacity };
                try a.drawImage(opaque_source, sample);
                try b.drawImage(straight, sample);
                try std.testing.expectEqualSlices(u8, &expected, &actual);
            }
        }
    }
}

test "retained opaque texture uses the same ownership and admission rules" {
    const endian = @import("builtin").cpu.arch.endian();
    var bytes = std.mem.toBytes(@as(u32, 0xaf102030));
    const source = try render.PixelView.init(&bytes, .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .xrgb8888 });
    const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = .{ .max_textures = 1, .max_texture_bytes = 4, .max_total_texture_bytes = 4 } });
    defer renderer.deinit();
    const texture = try renderer.createTexture(source);
    @memset(&bytes, 0);
    var output: [4]u8 = @splat(0x5a);
    const target = try Target.init(&output, .{ .width_px = 1, .height_px = 1, .stride_bytes = 4, .max_bytes = 4 });
    const frame = try renderer.begin(target, null);
    const canvas = try frame.canvas();
    const sample: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .filter = .linear };
    try canvas.drawTexture(texture, sample);
    try std.testing.expectEqual(@as(u32, 0x00102030), std.mem.readInt(u32, &output, endian));
    bytes = std.mem.toBytes(@as(u32, 0x00506070));
    try renderer.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    try canvas.drawTexture(texture, sample);
    try std.testing.expectEqual(@as(u32, 0x00506070), std.mem.readInt(u32, &output, endian));
    try renderer.destroyTexture(texture);
    try std.testing.expectError(error.StaleTexture, canvas.drawTexture(texture, sample));
    try frame.end();
}

test "storage-independent geometry projects exact coverage and rejects forged regions" {
    const extent: render.Extent = .{ .width = 32, .height = 26 };
    const root = try render.Geometry.root(extent, .{
        .logical = .{ .width = 20, .height = 12 },
        .physical = .{ .x = 0, .y = 3, .width = 32, .height = 19 },
    });
    const parent = try root.child(extent, .{ .x = 4, .y = 3, .width = 3, .height = 2 });
    const child = try parent.child(extent, .{ .x = -2, .y = -1, .width = 6, .height = 5 });
    const local: render.FractionalRect = .{ .x = 0.5, .y = 0.25, .width = 6.75, .height = 4.5 };
    try std.testing.expectEqual(@as(?render.Rect, .{ .x = 6, .y = 8, .width = 5, .height = 3 }), try child.project(extent, local));
    const outside = try root.child(extent, .{ .x = 50, .y = 50, .width = 2, .height = 2 });
    const back = try outside.child(extent, .{ .x = -50, .y = -50, .width = 6, .height = 5 });
    try std.testing.expectEqual(@as(?render.Rect, null), try back.project(extent, local));
    var invalid = local;
    invalid.width = std.math.nan(f64);
    try std.testing.expectError(error.InvalidGeometry, back.project(extent, invalid));
    var forged = child;
    forged.clip = .{ .x = -1, .y = 0, .width = 1, .height = 1 };
    try std.testing.expectError(error.InvalidGeometry, forged.project(extent, local));
    try std.testing.expectError(error.InvalidGeometry, forged.child(extent, .{ .x = 0, .y = 0, .width = 1, .height = 1 }));
    try std.testing.expectError(error.InvalidGeometry, child.project(.{ .width = 31, .height = 26 }, local));
    try std.testing.expectError(error.InvalidExtent, render.Geometry.root(.{ .width = 0, .height = 1 }, null));
}

test "packed Q16 coordinate tables preserve the frozen scalar expression" {
    const seed: u64 = 0x7131362d7061636b;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var storage: [261]u32 = undefined;
    var centres: [257]f64 = undefined;
    var reused: [257]u32 = undefined;
    for (0..2048) |case| {
        const axis: render.sampling_mapping.Axis = .{
            .logical_extent = @floatFromInt(random.intRangeAtMost(u32, 1, 65535)),
            .physical_extent = @floatFromInt(random.intRangeAtMost(u32, 1, 8192)),
            .destination_origin = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -1000, 65535))) / 7,
            .destination_span = @as(f64, @floatFromInt(random.intRangeAtMost(u32, 1, 65535))) / 13,
            .source_extent = random.intRangeAtMost(u32, 1, 65535),
        };
        const count = random.intRangeAtMost(usize, 0, 257);
        const start = random.intRangeAtMost(u32, 0, 8192);
        @memset(&storage, 0x5a5a5a5a);
        const output = storage[1..][0..count];
        axis.writeCoordinates(start, output);
        axis.writeCentres(start, centres[0..count]);
        axis.writeCoordinatesFromCentres(centres[0..count], reused[0..count]);
        try std.testing.expectEqualSlices(u32, output, reused[0..count]);
        for (output, 0..) |actual, i| {
            const pixel: u32 = start + @as(u32, @intCast(i));
            // Frozen pre-packed binary64 scalar contract, deliberately
            // independent of both production coordinate entrypoints.
            const centre = (@as(f64, @floatFromInt(pixel)) + 0.5) *
                axis.logical_extent / axis.physical_extent;
            const unit = @min(1.0, @max(0.0, (centre - axis.destination_origin) / axis.destination_span));
            const expected: u64 = @intFromFloat(@floor(unit * @as(f64, @floatFromInt(@as(u64, axis.source_extent) * 65536)) + 0.5));
            errdefer std.debug.print("packed coordinate replay seed={x} case={d} pixel={d}\n", .{ seed, case, pixel });
            try std.testing.expectEqual(expected, @as(u64, actual));
            try std.testing.expectEqual(expected, axis.coordinate(pixel));
        }
        try std.testing.expectEqual(@as(u32, 0x5a5a5a5a), storage[0]);
        for (storage[count + 1 ..]) |untouched| try std.testing.expectEqual(@as(u32, 0x5a5a5a5a), untouched);
    }
    // Exact half-Q16 ties and adjacent binary64 positions around the tie.
    const midpoint: f64 = 0.5 + 1.0 / 65536.0;
    const bits: u64 = @bitCast(midpoint);
    for ([_]u64{ bits - 1, bits, bits + 1 }) |origin_bits| {
        const axis: render.sampling_mapping.Axis = .{
            .logical_extent = 1,
            .physical_extent = 1,
            .destination_origin = -@as(f64, @bitCast(origin_bits)),
            .destination_span = 4,
            .source_extent = 2,
        };
        var output: [9]u32 = undefined;
        axis.writeCoordinates(0, &output);
        for (output, 0..) |actual, i| {
            const pixel: u32 = @intCast(i);
            const centre = @as(f64, @floatFromInt(pixel)) + 0.5;
            const unit = @min(1.0, @max(0.0, (centre - axis.destination_origin) / axis.destination_span));
            const expected: u32 = @intFromFloat(@floor(unit * 131072.0 + 0.5));
            try std.testing.expectEqual(expected, actual);
        }
    }
}

test "unit sampling preserves uncut mapping and falls back for unrepresentable physical edges" {
    const extent: render.Extent = .{ .width = 12, .height = 14 };
    const root = try render.Geometry.root(extent, .{
        .logical = .{ .width = 8, .height = 8 },
        .physical = .{ .x = 2, .y = 3, .width = 8, .height = 8 },
    });
    const child = try root.child(extent, .{ .x = 1, .y = 2, .width = 4, .height = 4 });
    const draw: render.FractionalRect = .{ .x = -4, .y = -1, .width = 7, .height = 8 };
    const projected = (try child.samplingProjection(extent, draw)).?;
    try std.testing.expectEqual(render.Rect{ .x = -1, .y = 4, .width = 7, .height = 8 }, projected.integral.?);
    try std.testing.expectEqual(render.Rect{ .x = 3, .y = 5, .width = 3, .height = 4 }, projected.visible);
    try std.testing.expectEqual((try child.project(extent, draw)).?, projected.visible);

    var wide = draw;
    wide.width = std.math.maxInt(i32);
    wide.x = -1;
    const oversized = (try child.samplingProjection(extent, wide)).?;
    try std.testing.expect(oversized.integral == null);
    try std.testing.expectEqual((try child.project(extent, wide)).?, oversized.visible);

    var fractional = draw;
    fractional.x += 0.5;
    const exact = (try child.samplingProjection(extent, fractional)).?;
    try std.testing.expect(exact.integral == null);
    try std.testing.expectEqual((try child.project(extent, fractional)).?, exact.visible);
    const scaled = try render.Geometry.root(extent, .{ .logical = root.viewport.logical, .physical = extent.bounds() });
    try std.testing.expect((try scaled.samplingProjection(extent, draw)).?.integral == null);

    const outside = try root.child(extent, .{ .x = 20, .y = 0, .width = 2, .height = 2 });
    fractional.width = std.math.nan(f64);
    try std.testing.expectError(error.InvalidGeometry, outside.samplingProjection(extent, fractional));
}
