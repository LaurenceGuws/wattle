//! Independent exhaustive subpixel oracle for admitted rounded geometry.
const std = @import("std");
const render = @import("root.zig");
const rounded = @import("rounded.zig");
const endian = @import("builtin").cpu.arch.endian();

fn pointInside(s: rounded.Shape, x: i32, y: i32, sx: u32, sy: u32) bool {
    const px = (@as(i64, x) - s.bounds.x) * 16 + @as(i64, sx);
    const py = (@as(i64, y) - s.bounds.y) * 16 + @as(i64, sy);
    const w = @as(i64, s.bounds.width) * 16;
    const h = @as(i64, s.bounds.height) * 16;
    if (px < 0 or py < 0 or px >= w or py >= h) return false;
    if (s.rx == 0 or s.ry == 0) return true;
    const rx = @as(i64, s.rx) * 16;
    const ry = @as(i64, s.ry) * 16;
    const dx = if (px < rx) rx - px else @max(0, px - (w - rx));
    const dy = if (py < ry) ry - py else @max(0, py - (h - ry));
    if (s.corner_style == .continuous) {
        const qx = @divFloor(@as(i128, dx) * 32768, rx);
        const qy = @divFloor(@as(i128, dy) * 32768, ry);
        return qx * qx * qx * qx + qy * qy * qy * qy <= @as(i128, 1) << 60;
    }
    return @as(i128, dx) * dx * ry * ry + @as(i128, dy) * dy * rx * rx <= @as(i128, rx) * rx * ry * ry;
}

fn oracle(s: rounded.Shape, x: i32, y: i32) u32 {
    var count: u32 = 0;
    const border = s.inset_x != 0 or s.inset_y != 0;
    const has_inner = border and s.bounds.width > s.inset_x * 2 and s.bounds.height > s.inset_y * 2;
    var inner = s;
    if (has_inner) {
        inner.bounds.x += @intCast(s.inset_x);
        inner.bounds.y += @intCast(s.inset_y);
        inner.bounds.width -= s.inset_x * 2;
        inner.bounds.height -= s.inset_y * 2;
        inner.rx = s.rx -| s.inset_x;
        inner.ry = s.ry -| s.inset_y;
    }
    for (0..8) |i| for (0..8) |j| {
        const sx: u32 = @intCast(2 * i + 1);
        const sy: u32 = @intCast(2 * j + 1);
        if (pointInside(s, x, y, sx, sy) and !(has_inner and pointInside(inner, x, y, sx, sy))) count += 1;
    };
    return count;
}

fn checkPaint(projection: rounded.Projection, opacity: u8) !void {
    const stride = 67 * 4 + 3;
    var actual: [stride * 49 + 9]u8 = @splat(0x5a);
    var expected = actual;
    const target = try render.Target.init(&actual, .{ .width_px = 67, .height_px = 49, .stride_bytes = stride, .max_bytes = stride * 49 });
    const ink: render.Rgb = .{ .red = 219, .green = 47, .blue = 113 };
    rounded.paint(target, projection, ink, opacity);
    const visible = projection.visible;
    for (0..visible.height) |row| for (0..visible.width) |col| {
        const x = visible.x + @as(i32, @intCast(col));
        const y = visible.y + @as(i32, @intCast(row));
        const n = oracle(projection.shape, x, y);
        try std.testing.expectEqual(n, projection.shape.coverage(x, y));
        const a = n * opacity;
        if (a == 0) continue;
        const offset = @as(usize, @intCast(y)) * stride + @as(usize, @intCast(x)) * 4;
        const pixel = expected[offset..][0..4];
        const d = 64 * 255;
        const red = (@as(u32, ink.red) * a + 90 * (d - a) + d / 2) / d;
        const green = (@as(u32, ink.green) * a + 90 * (d - a) + d / 2) / d;
        const blue = (@as(u32, ink.blue) * a + 90 * (d - a) + d / 2) / d;
        std.mem.writeInt(u32, pixel, red << 16 | green << 8 | blue, endian);
    };
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "rounded span paint matches exhaustive independent coverage and single blend" {
    const extent: render.Extent = .{ .width = 67, .height = 49 };
    const geometry = try render.Geometry.root(extent, null);
    var prng = std.Random.DefaultPrng.init(0x726f756e646564);
    const random = prng.random();
    for (0..180) |_| {
        const width: u32 = random.intRangeAtMost(u32, 1, 64);
        const height: u32 = random.intRangeAtMost(u32, 1, 48);
        const p: rounded.Shape = .{ .bounds = .{ .x = random.intRangeAtMost(i32, -20, 50), .y = random.intRangeAtMost(i32, -16, 36), .width = width, .height = height }, .rx = random.intRangeAtMost(u32, 0, width / 2), .ry = random.intRangeAtMost(u32, 0, height / 2), .inset_x = random.intRangeAtMost(u32, 0, width), .inset_y = random.intRangeAtMost(u32, 0, height) };
        if (p.bounds.intersect(extent.bounds())) |visible| {
            try checkPaint(.{ .shape = p, .visible = visible }, random.int(u8));
            var fill = p;
            fill.inset_x = 0;
            fill.inset_y = 0;
            try checkPaint(.{ .shape = fill, .visible = visible }, 255);
            var smooth = p;
            smooth.corner_style = .continuous;
            try checkPaint(.{ .shape = smooth, .visible = visible }, 197);
            fill.corner_style = .continuous;
            try checkPaint(.{ .shape = fill, .visible = visible }, 255);
        }
    }
    const cases = [_]render.RoundedPaint{
        .{ .radius = 0, .color = .{ .red = 1, .green = 2, .blue = 3 } },
        .{ .radius = 4, .opacity = 128, .color = .{ .red = 1, .green = 2, .blue = 3 } },
        .{ .radius = 30, .stroke = 2, .opacity = 173, .color = .{ .red = 1, .green = 2, .blue = 3 } },
    };
    for (cases) |style| {
        const p = (try geometry.roundedProjection(extent, .{ .x = -3.5, .y = 7.25, .width = 44.25, .height = 26.5 }, style)).?;
        try checkPaint(p, style.opacity);
    }
}

test "rounded projection preserves unclipped corners and signed half-open edges at fractional scale" {
    const extent: render.Extent = .{ .width = 67, .height = 49 };
    const viewport: render.Viewport = .{ .logical = .{ .width = 40, .height = 32 }, .physical = .{ .x = 5, .y = 4, .width = 50, .height = 40 } };
    const root = try render.Geometry.root(extent, viewport);
    const child = try root.child(extent, .{ .x = 2, .y = 3, .width = 18, .height = 16 });
    const style: render.RoundedPaint = .{ .radius = 4, .stroke = 1, .color = .{ .red = 23, .green = 94, .blue = 233 } };
    const local: render.FractionalRect = .{ .x = -5.5, .y = -4.25, .width = 22.75, .height = 18.5 };
    const p = (try child.roundedProjection(extent, local, style)).?;
    // Independent rational results for these non-tie represented edges.
    try std.testing.expectEqual(render.Rect{ .x = 1, .y = 2, .width = 28, .height = 24 }, p.shape.bounds);
    try std.testing.expectEqual(@as(u32, 5), p.shape.rx);
    try std.testing.expectEqual(@as(u32, 5), p.shape.ry);
    try std.testing.expectEqual(@as(u32, 1), p.shape.inset_x);
    try std.testing.expectEqual((try child.project(extent, local)).?, p.visible);
    try checkPaint(p, style.opacity);
    // Exact signed half ties: ceil(-.5 - .5) = -1, not zero.
    const identity = try render.Geometry.root(extent, null);
    const negative = (try identity.roundedProjection(extent, .{ .x = -0.5, .y = -1.5, .width = 9, .height = 9 }, style)).?;
    try std.testing.expectEqual(@as(i32, -1), negative.shape.bounds.x);
    try std.testing.expectEqual(@as(i32, -2), negative.shape.bounds.y);
    // Invalid invisible input must still be refused.
    var bad = style;
    bad.radius = std.math.nan(f64);
    try std.testing.expectError(error.InvalidGeometry, identity.roundedProjection(extent, .{ .x = -80, .y = -80, .width = 10, .height = 10 }, bad));
    bad = style;
    bad.stroke = 0;
    try std.testing.expectError(error.InvalidGeometry, identity.roundedProjection(extent, local, bad));
}

test "rounded sampled pixels match independent coverage and scalar sampling" {
    const extent: render.Extent = .{ .width = 23, .height = 19 };
    const viewport: render.Viewport = .{ .logical = .{ .width = 12, .height = 10 }, .physical = .{ .x = 1, .y = 2, .width = 18, .height = 15 } };
    const source = try render.PixelView.init(&.{ 255, 0, 13, 127, 0, 255, 42, 255, 113, 6, 255, 31, 255, 255, 0, 0 }, .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 8,
        .max_bytes = 16,
        .format = .rgba8,
    });
    const destination: render.FractionalRect = .{ .x = -1.25, .y = 0.5, .width = 13.5, .height = 9.5 };
    const projection = (try (try render.Geometry.root(extent, viewport)).samplingProjection(extent, destination)).?;
    const bounds: render.Rect = .{ .x = -1, .y = 3, .width = 18, .height = 13 };
    const stride = extent.width * 4 + 3;
    const target_options: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = stride, .max_bytes = stride * extent.height };
    inline for ([_]render.Filter{ .nearest, .linear }) |filter| {
        for ([_]render.CornerStyle{ .circular, .continuous }) |style| for ([_]u32{ 0, 3, 40 }) |radius| {
            for ([_]u8{ 1, 173, 255 }) |opacity| {
                var actual: [stride * extent.height + 5]u8 = @splat(0x5a);
                var expected = actual;
                const target = try render.Target.init(&actual, target_options);
                const reference = try render.Target.init(&expected, target_options);
                const canvas = try render.Canvas.rootMapped(target, viewport);
                const admitted_radius = @min(radius, bounds.width / 2, bounds.height / 2);
                const shape: rounded.Shape = .{ .bounds = bounds, .rx = admitted_radius, .ry = admitted_radius, .inset_x = 0, .inset_y = 0, .corner_style = style };
                try canvas.drawImage(source, .{ .destination = destination, .filter = filter, .opacity = opacity, .rounded_clip = .{ .bounds = bounds, .radius = radius, .corner_style = style } });
                const visible = projection.visible;
                for (0..visible.height) |row| for (0..visible.width) |column| {
                    const x = visible.x + @as(i32, @intCast(column));
                    const y = visible.y + @as(i32, @intCast(row));
                    const count = oracle(shape, x, y);
                    const spans = shape.rowBounds(y);
                    try std.testing.expectEqual(count != 0, x >= spans.first and x < spans.after);
                    try std.testing.expectEqual(count == 64, x >= spans.full_first and x < spans.full_after);
                    const amount: u8 = @intCast((@as(u32, opacity) * count + 32) / 64);
                    if (amount == 0) continue;
                    @import("sampling_reference.zig").paint(reference, viewport, source, source.extent.bounds(), projection.absolute, .{ .x = x, .y = y, .width = 1, .height = 1 }, amount, .{ .red = 255, .green = 255, .blue = 255 }, .rgba8, filter);
                };
                try std.testing.expectEqualSlices(u8, &expected, &actual);
            }
        };
    }
}

test "physical sample clips admit the original shape before visibility" {
    const extent: render.Extent = .{ .width = 7, .height = 5 };
    const bounds: render.Rect = .{ .x = -4090, .y = -4090, .width = 8192, .height = 8192 };
    const maximum = (try (render.RoundedClip{ .bounds = bounds, .radius = 2048 }).project(extent)).?;
    try std.testing.expectEqual(bounds, maximum.shape.bounds);
    try std.testing.expectEqual(extent.bounds(), maximum.visible);
    try std.testing.expectEqual(@as(u32, 2048), maximum.shape.rx);
    const invisible: render.RoundedClip = .{ .bounds = .{ .x = 50, .y = 50, .width = 4098, .height = 4098 }, .radius = 2048 };
    try std.testing.expectEqual(@as(?rounded.Projection, null), try invisible.project(extent));
    var invalid = invisible;
    invalid.radius += 1;
    try std.testing.expectError(error.InvalidGeometry, invalid.project(extent));
    invalid = invisible;
    invalid.bounds.width = 8193;
    try std.testing.expectError(error.InvalidGeometry, invalid.project(extent));
    invalid = invisible;
    invalid.radius = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidGeometry, invalid.project(extent));
}

test "rounded zero radius opaque fill is exact existing rectangular coverage" {
    var actual: [67 * 49 * 4]u8 = @splat(0x5a);
    var expected = actual;
    const opt: render.Target.Options = .{ .width_px = 67, .height_px = 49, .stride_bytes = 268, .max_bytes = actual.len };
    const viewport: render.Viewport = .{ .logical = .{ .width = 40, .height = 32 }, .physical = .{ .x = 5, .y = 4, .width = 50, .height = 40 } };
    const a = try render.Canvas.rootMapped(try render.Target.init(&actual, opt), viewport);
    const e = try render.Canvas.rootMapped(try render.Target.init(&expected, opt), viewport);
    const bounds: render.Rect = .{ .x = 3, .y = 4, .width = 21, .height = 19 };
    const rect: render.FractionalRect = .{ .x = -1.25, .y = -3.125, .width = 18.25, .height = 13.5 };
    const ink: render.Rgb = .{ .red = 7, .green = 13, .blue = 29 };
    try (try a.child(bounds)).roundedRect(rect, .{ .radius = 0, .color = ink });
    try (try e.child(bounds)).fillFractionalRect(rect, ink);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "maximum radius exact coverage across the clipped diagonal and explicit limits" {
    const extent: render.Extent = .{ .width = 67, .height = 49 };
    const geometry = try render.Geometry.root(extent, null);
    const ink: render.Rgb = .{ .red = 219, .green = 47, .blue = 113 };
    const large: render.FractionalRect = .{ .x = -600, .y = -600, .width = 4096, .height = 4096 };
    const style: render.RoundedPaint = .{ .radius = 2048, .stroke = 1, .color = ink, .opacity = 177 };
    const p = (try geometry.roundedProjection(extent, large, style)).?;
    try std.testing.expectEqual(@as(u32, 2048), p.shape.rx);
    try checkPaint(p, style.opacity);
    var smooth = style;
    smooth.corner_style = .continuous;
    const outer: render.FractionalRect = .{ .x = -325, .y = -325, .width = 4096, .height = 4096 };
    try checkPaint((try geometry.roundedProjection(extent, outer, smooth)).?, smooth.opacity);
    const oversized: render.FractionalRect = .{ .x = -600, .y = -600, .width = 5000, .height = 5000 };
    try std.testing.expectError(error.InvalidGeometry, geometry.roundedProjection(extent, oversized, .{ .radius = 2500, .color = ink }));
    try std.testing.expectError(error.InvalidGeometry, geometry.roundedProjection(extent, .{ .x = -1, .y = -1, .width = 8193, .height = 20 }, .{ .radius = 4, .color = ink }));
}

test "continuous corners change corner coverage without changing straight edges" {
    const bounds: render.Rect = .{ .x = 0, .y = 0, .width = 80, .height = 80 };
    const circular: rounded.Shape = .{ .bounds = bounds, .rx = 20, .ry = 20, .inset_x = 0, .inset_y = 0 };
    var continuous = circular;
    continuous.corner_style = .continuous;
    try std.testing.expectEqual(circular.coverage(30, 0), continuous.coverage(30, 0));
    try std.testing.expect(continuous.coverage(4, 4) > circular.coverage(4, 4));
    try std.testing.expectEqual(@as(u32, 0), continuous.coverage(0, 0));
    try std.testing.expectEqual(continuous.coverage(4, 4), continuous.coverage(75, 75));
}

test "finished rounded frames contain exact premultiplied alpha without touching stride padding" {
    const width = 77;
    const height = 41;
    const stride = width * 4 + 8;
    var bytes: [stride * height]u8 = undefined;
    const target = try render.Target.init(&bytes, .{ .width_px = width, .height_px = height, .stride_bytes = stride, .max_bytes = bytes.len });
    const extent: render.Extent = .{ .width = width, .height = height };
    const viewport: render.Viewport = .{ .logical = .{ .width = 51, .height = 27 }, .physical = extent.bounds() };
    const ink: render.Rgb = .{ .red = 193, .green = 99, .blue = 233 };
    for ([_]render.CornerStyle{ .circular, .continuous }) |style| {
        @memset(&bytes, 0xa5);
        try target.clear(ink);
        try target.finishRounded(viewport, 14, style);
        const shape: rounded.Shape = .{ .bounds = extent.bounds(), .rx = 21, .ry = 20, .inset_x = 0, .inset_y = 0, .corner_style = style };
        for (0..height) |y| {
            const row = bytes[y * stride ..][0..stride];
            for (0..width) |x| {
                const alpha = (oracle(shape, @intCast(x), @intCast(y)) * 255 + 32) / 64;
                const red = (ink.red * alpha + 127) / 255;
                const green = (ink.green * alpha + 127) / 255;
                const blue = (ink.blue * alpha + 127) / 255;
                try std.testing.expectEqual(alpha << 24 | red << 16 | green << 8 | blue, std.mem.readInt(u32, row[4 * x ..][0..4], endian));
            }
            for (row[width * 4 ..]) |value| try std.testing.expectEqual(@as(u8, 0xa5), value);
        }
    }
}

test "the finished border and alpha share the same subpixel coverage" {
    const body: render.Rgb = .{ .red = 21, .green = 27, .blue = 41 };
    const ink: render.Rgb = .{ .red = 131, .green = 93, .blue = 183 };
    for ([_]u32{ 1, 2 }) |border| {
        const extent: render.Extent = if (border == 1) .{ .width = 54, .height = 32 } else .{ .width = 81, .height = 48 };
        const stride = extent.width * 4 + 8;
        var bytes: [48 * (81 * 4 + 8)]u8 = @splat(0xa5);
        const target = try render.Target.init(&bytes, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = stride, .max_bytes = bytes.len });
        const viewport: render.Viewport = .{ .logical = .{ .width = 54, .height = 32 }, .physical = extent.bounds() };
        for ([_]render.CornerStyle{ .circular, .continuous }) |style| {
            try target.clear(body);
            try target.finishRoundedBorder(viewport, 14, style, 1, ink);
            const radius: u32 = if (border == 1) 14 else 21;
            const shape: rounded.Shape = .{ .bounds = extent.bounds(), .rx = radius, .ry = radius, .inset_x = 0, .inset_y = 0, .corner_style = style };
            var stroke = shape;
            stroke.inset_x = border;
            stroke.inset_y = border;
            for (0..extent.height) |y| {
                const row = bytes[y * stride ..][0..stride];
                for (0..extent.width) |x| {
                    const outer = oracle(shape, @intCast(x), @intCast(y));
                    const rim = oracle(stroke, @intCast(x), @intCast(y));
                    const content = outer - rim;
                    const a = (255 * outer + 32) / 64;
                    const r = (body.red * content + ink.red * rim + 32) / 64;
                    const g = (body.green * content + ink.green * rim + 32) / 64;
                    const b = (body.blue * content + ink.blue * rim + 32) / 64;
                    try std.testing.expectEqual(a << 24 | r << 16 | g << 8 | b, std.mem.readInt(u32, row[4 * x ..][0..4], endian));
                }
                for (row[extent.width * 4 ..]) |value| try std.testing.expectEqual(@as(u8, 0xa5), value);
            }
        }
        try std.testing.expectError(error.InvalidGeometry, target.finishRoundedBorder(viewport, 14, .continuous, 0, ink));
    }
}

test "rounded finish preserves pixels outside an offset physical viewport" {
    const full: render.Extent = .{ .width = 82, .height = 54 };
    const body: render.Extent = .{ .width = 77, .height = 46 };
    const area: render.Rect = .{ .x = 3, .y = 5, .width = 77, .height = 46 };
    const logical: render.Extent = .{ .width = 51, .height = 31 };
    const stride = full.width * 4 + 12;
    var bytes: [stride * full.height]u8 = undefined;
    var standalone: [body.width * body.height * 4]u8 = undefined;
    const region = try render.Target.init(&bytes, .{ .width_px = full.width, .height_px = full.height, .stride_bytes = stride, .max_bytes = bytes.len });
    const exact = try render.Target.init(&standalone, .{ .width_px = body.width, .height_px = body.height, .stride_bytes = body.width * 4, .max_bytes = standalone.len });
    const clear: render.Rgb = .{ .red = 165, .green = 165, .blue = 165 };
    const ink: render.Rgb = .{ .red = 38, .green = 58, .blue = 83 };
    for ([_]?render.Target.FrameBorder{ null, .{ .width = 1, .color = ink } }) |border| {
        @memset(&bytes, 0xa5);
        @memset(&standalone, 0xa5);
        try exact.clear(clear);
        const bounds = render.FractionalRect.fromRect(area);
        const canvas = try render.Canvas.rootMapped(region, .{ .logical = full, .physical = full.bounds() });
        try canvas.fillFractionalRect(bounds, clear);
        try region.finishRoundedRegion(.{ .logical = logical, .physical = area }, 14, .continuous, border);
        const exact_view = render.Viewport{ .logical = logical, .physical = body.bounds() };
        if (border) |rim| try exact.finishRoundedBorder(exact_view, 14, .continuous, rim.width, rim.color) else try exact.finishRounded(exact_view, 14, .continuous);
        for (0..full.height) |y| {
            const row = bytes[y * stride ..][0..stride];
            if (y < 5 or y >= 51) {
                for (row) |b| try std.testing.expectEqual(@as(u8, 0xa5), b);
            } else {
                try std.testing.expectEqualSlices(u8, standalone[(y - 5) * body.width * 4 ..][0 .. body.width * 4], row[12..320]);
                for (row[0..12]) |b| try std.testing.expectEqual(@as(u8, 0xa5), b);
                for (row[320..]) |b| try std.testing.expectEqual(@as(u8, 0xa5), b);
            }
        }
    }
}
