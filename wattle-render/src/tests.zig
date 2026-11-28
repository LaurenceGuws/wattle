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
