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
