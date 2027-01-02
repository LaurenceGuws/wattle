//! Actual Wattle UI and complete seeded Zoo scene through the D3D12 owner.
const std = @import("std");
const render = @import("wattle_render");
const gpu = @import("wattle_render_d3d12");
const ui = @import("wattle_ui");
const selection = @import("selection");
const scene = if (selection.full_scene) @import("scene.zig") else struct {};

const gpu_painter_type = ui.PainterFor(gpu.Renderer, gpu.Canvas);
const extent: render.Extent = .{ .width = 640, .height = 220 };
const stride = extent.width * 4 + 16;
const length = stride * extent.height;
const background: render.Rgb = .{ .red = 31, .green = 42, .blue = 59 };
const ink: render.Rgb = .{ .red = 226, .green = 235, .blue = 244 };
const accent: render.Rgb = .{ .red = 242, .green = 173, .blue = 69 };
const texture_limits: render.Limits = .{ .max_textures = 512, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 };
const timeout_ms = 5000;

// zig-audit: acknowledge anytype
// reason: The actual CPU and GPU text painters run the identical workload.
// zig-audit: acknowledge anytype
// reason: Both typed canvases expose the common drawing and clip contract.
fn paint(painter: anytype, canvas: anytype, label: []const u8) !void {
    try canvas.fillRect(.{ .x = 12, .y = 15, .width = 600, .height = 184 }, .{ .red = 51, .green = 64, .blue = 82 });
    const child = try canvas.child(.{ .x = 18, .y = 18, .width = 584, .height = 172 });
    try painter.draw(child, label, ink, 4.25, 6.75);
    try painter.drawPixelAligned(child, "Wattle — café Ω λ ffi ✓", accent, 5, 76);
}

fn target(bytes: []u8) !render.Target {
    return render.Target.init(bytes, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = stride, .max_bytes = bytes.len });
}

test "D3D12 real Wattle glyph cache matches CPU across independent recordings and retirement" {
    if (!selection.hardware_tests) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const renderer = try gpu.Renderer.init(allocator, .{ .adapter_index = 0, .limits = .{
        .max_targets = 2,
        .max_side = 1024,
        .max_target_bytes = 4 * 1024 * 1024,
        .max_total_target_bytes = 8 * 1024 * 1024,
        .max_readback_bytes = 4 * 1024 * 1024,
        .max_commands = 512,
        .max_coordinates = 65536,
        .max_tile_references = 100000,
        .max_frame_bytes = 2 * 1024 * 1024,
        .textures = texture_limits,
    } });
    defer renderer.deinit() catch |err| std.debug.panic("D3D12 renderer retirement: {t}", .{err});
    const painter = try gpu_painter_type.init(allocator, renderer, .{ .font_size = 22 });
    defer painter.deinit();
    const cpu = try render.Renderer.init(allocator, .{ .limits = texture_limits });
    defer cpu.deinit();
    const reference_painter = try ui.Painter.init(allocator, cpu, .{ .font_size = 22 });
    defer reference_painter.deinit();

    const first = try renderer.createTarget(extent);
    defer renderer.destroyTarget(first) catch |err| std.debug.panic("D3D12 target retirement: {t}", .{err});
    const second = try renderer.createTarget(extent);
    defer renderer.destroyTarget(second) catch |err| std.debug.panic("D3D12 target retirement: {t}", .{err});
    const expected = try allocator.alloc(u8, length * 2);
    defer allocator.free(expected);
    const actual = try allocator.alloc(u8, length);
    defer allocator.free(actual);
    @memset(expected, 0xcd);
    const labels = [_][]const u8{ "First: glyphs & text 123", "Second: QWERTY éü 908" };
    var receipts: [2]gpu.Submission = undefined;
    for ([_]gpu.TargetId{ first, second }, labels, 0..) |id, label, index| {
        const frame = try renderer.begin(id, null);
        try frame.clear(background);
        try paint(painter, try frame.canvas(), label);
        const reference = try cpu.begin(try target(expected[index * length ..][0..length]), null);
        try reference.clear(background);
        try paint(reference_painter, try reference.canvas(), label);
        try reference.end();
        if (index == 1) {
            // The actual UI cache revokes every glyph while its second frame
            // still owns recorded draws and the first submission is held.
            try std.testing.expect(renderer.usage().textures != 0);
            const usage = renderer.usage();
            std.debug.print("D3D12 glyphs={d} payload={d} arena={d} frame_uploads={d}\n", .{ usage.textures, usage.texture_bytes, renderer.textureBytes(), renderer.frameBytes() });
            painter.reset();
            try std.testing.expect(renderer.usage().textures != 0);
        }
        receipts[index] = try frame.submit();
    }
    try receipts[1].wait(timeout_ms);
    try receipts[0].wait(timeout_ms);
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    try std.testing.expectEqual(@as(u64, 0), renderer.textureBytes());
    for ([_]gpu.TargetId{ first, second }, 0..) |id, index| {
        @memset(actual, 0xcd);
        try renderer.capture(id, try target(actual), timeout_ms);
        try std.testing.expectEqualSlices(u8, expected[index * length ..][0..length], actual);
    }
    std.debug.print("D3D12 real glyph-cache proof: {d} exact pixels, independent submissions and revoked glyphs retired\n", .{extent.width * extent.height * 2});
}

test "D3D12 full seeded Zoo exact against CPU across target replacement and dose" {
    if (!selection.full_scene or !selection.hardware_tests) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const renderer = try gpu.Renderer.init(allocator, .{ .adapter_index = 0, .limits = .{
        .max_targets = 1,
        .max_side = 4096,
        .max_target_bytes = 40 * 1024 * 1024,
        .max_total_target_bytes = 40 * 1024 * 1024,
        .max_readback_bytes = 40 * 1024 * 1024,
        .max_commands = scene.max_dose + 1024,
        .max_coordinates = 2 * 1024 * 1024,
        .max_tile_references = 1024 * 1024,
        .max_frame_bytes = 16 * 1024 * 1024,
        .textures = .{ .max_textures = ui.glyph_cache_capacity * 2 + 2, .max_texture_bytes = 1024 * 1024, .max_total_texture_bytes = 4 * 1024 * 1024 },
    } });
    defer renderer.deinit() catch |err| std.debug.panic("D3D12 renderer retirement: {t}", .{err});
    var cpu = try scene.Scene.init(allocator, scene.logical, scene.max_dose);
    defer cpu.deinit();
    var decoded = try scene.decodeSprite(allocator);
    defer decoded.deinit();
    const sprite = try renderer.createTexture(try scene.view(decoded.pixels, .{ .width = decoded.width, .height = decoded.height }));
    defer renderer.destroyTexture(sprite) catch |err| std.debug.panic("sprite retirement: {t}", .{err});
    const raster = try allocator.alloc(u8, scene.video.width * scene.video.height * 4);
    defer allocator.free(raster);
    @memset(raster, 0);
    const video_texture = try renderer.createTexture(try scene.view(raster, scene.video));
    defer renderer.destroyTexture(video_texture) catch |err| std.debug.panic("stream retirement: {t}", .{err});

    const sizes = [_]render.Extent{ .{ .width = 360, .height = 260 }, .{ .width = 900, .height = 650 }, .{ .width = 3840, .height = 2160 }, .{ .width = 360, .height = 260 } };
    const doses = [_]u32{ 0, 64, 1024, scene.max_dose };
    var previous: ?gpu.TargetId = null;
    for (sizes, doses) |size, dose| {
        const id = try renderer.createTarget(size);
        defer renderer.destroyTarget(id) catch |err| std.debug.panic("target retirement: {t}", .{err});
        if (previous) |retired| try std.testing.expectError(error.StaleTexture, renderer.begin(retired, null));
        previous = id;
        const viewport = try render.Viewport.fitExtent(size, scene.logical);
        const scale = @min(@as(f32, @floatFromInt(viewport.physical.width)) / scene.logical.width, @as(f32, @floatFromInt(viewport.physical.height)) / scene.logical.height);
        const painter = try gpu_painter_type.init(allocator, renderer, .{ .font_size = 18, .scale = scale });
        defer painter.deinit();
        const pitch = @as(usize, size.width) * 4 + 12;
        const expected = try allocator.alloc(u8, pitch * size.height);
        defer allocator.free(expected);
        const actual = try allocator.alloc(u8, expected.len);
        defer allocator.free(actual);
        @memset(expected, 0xcd);
        @memset(actual, 0xcd);
        const config: render.Target.Options = .{ .width_px = size.width, .height_px = size.height, .stride_bytes = pitch, .max_bytes = expected.len };
        const reference = try render.Target.init(expected, config);
        const destination = try render.Target.init(actual, config);
        for (0..3) |iteration| {
            const seed = 19;
            const step: u32 = @intCast(iteration);
            const source = try scene.generateRaster(raster, seed, step);
            try renderer.updateTexture(video_texture, .{ .x = 0, .y = 0 }, source);
            const frame = try renderer.begin(id, viewport);
            var recording = true;
            errdefer if (recording) frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
            try frame.clear(scene.background);
            try scene.paintContent(gpu_painter_type, try frame.canvas(), painter, video_texture, sprite, seed, step, dose);
            const receipt = try frame.submit();
            recording = false;
            try receipt.wait(timeout_ms);
            try cpu.draw(reference, seed, step, dose);
            try renderer.capture(id, destination, timeout_ms);
            try std.testing.expectEqualSlices(u8, expected, actual);
        }
        std.debug.print("D3D12 Zoo {d}x{d} dose={d}: {d} exact pixels, target={d} texture_arena={d} upload={d}\n", .{
            size.width,             size.height,             dose,                  size.width * size.height * 3,
            renderer.targetBytes(), renderer.textureBytes(), renderer.frameBytes(),
        });
    }
    try std.testing.expectEqual(@as(u64, 0), renderer.targetBytes());
    try std.testing.expectEqual(@as(u64, 0), renderer.frameBytes());
    try std.testing.expectEqual(@as(u32, 2), renderer.usage().textures);
}
