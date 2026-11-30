//! Seeded mixed image, streamed texture, glyph and sprite workload.
//! State and drawing order belong to the canary, not the rendering library.
const std = @import("std");
const render = @import("wattle_render");
const image = @import("wattle_image");
const ui = @import("wattle_ui");
const use_gpu = @import("selection").gpu;
const compute = @import("selection").compute;
const gpu = if (use_gpu) @import("wattle_render_vulkan_frame") else struct {};
const sdl_backend = @import("selection").sdl;
const use_sdl = sdl_backend != .none;
const offscreen = use_gpu or use_sdl;
const sdl = if (use_sdl) @import("sdl_reference") else struct {};
const Renderer = if (use_gpu) gpu.Renderer else if (use_sdl) sdl.Renderer else render.Renderer;
const Painter = if (use_gpu) ui.PainterFor(gpu.Renderer, gpu.Canvas) else if (use_sdl) ui.PainterFor(sdl.Renderer, sdl.Canvas) else ui.Painter;
/// GPU drawing uses its owned extent; CPU drawing borrows actual pixels.
pub const DrawTarget = if (offscreen) void else render.Target;

/// Fixed logical composition; resize changes only its viewport.
pub const logical: render.Extent = .{ .width = 720, .height = 520 };
/// Maximum admitted sprite work in one semantic frame.
pub const max_dose = 4096;
const video: render.Extent = .{ .width = 320, .height = 180 };
const sprite_ppm = "P6\n4 4\n255\n" ++
    "\xff\xb0\x20\x30\x60\x90\x30\x60\x90\xff\xb0\x20" ++
    "\x30\x60\x90\xff\xe0\x70\xff\xe0\x70\x30\x60\x90" ++
    "\x30\x60\x90\xff\xe0\x70\xff\xe0\x70\x30\x60\x90" ++
    "\xff\xb0\x20\x30\x60\x90\x30\x60\x90\xff\xb0\x20";

fn color(r: u8, g: u8, b: u8) render.Rgb {
    return .{ .red = r, .green = g, .blue = b };
}

fn view(bytes: []const u8, extent: render.Extent) render.Error!render.PixelView {
    return render.PixelView.init(bytes, .{ .extent = extent, .stride_bytes = @as(usize, extent.width) * 4, .max_bytes = bytes.len, .format = .rgba8 });
}

/// Own the actual Wattle retained textures and density-specific text painter.
/// The streamed raster is generated deterministically, not codec output.
pub const Scene = struct {
    allocator: std.mem.Allocator,
    renderer: *Renderer,
    raster: []u8,
    video_texture: render.Texture,
    sprite: render.Texture,
    painter: ?*Painter = null,
    scale: f32 = 0,
    asynchronous: bool = false,
    pending: if (use_gpu) ?gpu.Submission else void = if (use_gpu) null else {},

    /// Decode a tiny independent sprite and allocate one reusable raster.
    pub fn init(allocator: std.mem.Allocator, extent: render.Extent, dose: u32) !Scene {
        try extent.validate();
        if (dose > max_dose) return error.DoseLimit;
        if (offscreen and (extent.width > 4096 or extent.height > 4096)) return error.InvalidExtent;
        const scale_bound = @min((extent.width + logical.width - 1) / logical.width, (extent.height + logical.height - 1) / logical.height);
        const renderer = if (use_gpu) try Renderer.init(allocator, .{
            .extent = extent,
            .max_textures = ui.glyph_cache_capacity * 2 + 2,
            .max_texture_bytes = 1024 * 1024,
            .reserve_transfer_bytes = @as(usize, extent.width) * extent.height * 4,
            .max_allocation_bytes = 192 * 1024 * 1024,
            .max_commands = dose + 1024,
            .mapping_coordinates = 65536 + dose * 72 * scale_bound,
            .composite = true,
            // Bounded glyph burst for this fixed-label canary, not an
            // application-wide text or font limit.
            .cold_upload_bytes = 128 * 1024,
            .texture_pool_bytes = 1024 * 1024,
            .compute_tiles = compute,
            .reserve_tile_extent = if (compute) extent else null,
            .overlap_upload_bytes = if (compute) @as(usize, video.width) * video.height * 4 else 0,
        }) else if (use_sdl) try Renderer.init(allocator, extent, .{
            .max_textures = ui.glyph_cache_capacity + 2,
            .max_texture_bytes = 4 * 1024 * 1024,
            .max_total_texture_bytes = 16 * 1024 * 1024,
        }, if (sdl_backend == .vulkan) .vulkan else .software) else try Renderer.init(allocator, .{
            .limits = .{
                .max_textures = ui.glyph_cache_capacity + 2,
                .max_texture_bytes = 1024 * 1024,
                .max_total_texture_bytes = 16 * 1024 * 1024,
            },
        });
        errdefer if (use_gpu) renderer.deinit() catch |err| std.debug.panic("GPU constructor retirement: {t}", .{err}) else renderer.deinit();
        var sprite = try image.decode(allocator, .pnm, sprite_ppm, .{
            .max_encoded_bytes = sprite_ppm.len,
            .max_side = 4,
            .max_pixels = 16,
            .max_output_bytes = 64,
            .max_allocated_bytes = 64 * 1024,
            .max_chunks = 16,
        });
        defer sprite.deinit();
        const sprite_texture = try renderer.createTexture(try view(sprite.pixels, .{ .width = sprite.width, .height = sprite.height }));
        const raster = try allocator.alloc(u8, @as(usize, video.width) * video.height * 4);
        errdefer allocator.free(raster);
        @memset(raster, 0);
        const video_texture = if (use_sdl) try renderer.createStreamingTexture(try view(raster, video)) else try renderer.createTexture(try view(raster, video));
        return .{ .allocator = allocator, .renderer = renderer, .raster = raster, .video_texture = video_texture, .sprite = sprite_texture };
    }

    /// Release the painter before its renderer and free the producer storage.
    pub fn deinit(self: *Scene) void {
        if (self.painter) |painter| painter.deinit();
        if (use_gpu) self.renderer.deinit() catch |err| std.debug.panic("GPU retirement: {t}", .{err}) else self.renderer.deinit();
        self.allocator.free(self.raster);
        self.* = undefined;
    }

    /// Draw one deterministic semantic frame. Async mode submits the
    /// frame; the caller explicitly drains the final completion.
    pub fn draw(self: *Scene, target: DrawTarget, seed: u32, iteration: u32, dose: u32) !void {
        if (dose > max_dose) return error.DoseLimit;
        const viewport = if (offscreen) try render.Viewport.fitExtent(self.renderer.extent(), logical) else try render.Viewport.fit(target, logical);
        const scale = @min(@as(f32, @floatFromInt(viewport.physical.width)) / logical.width, @as(f32, @floatFromInt(viewport.physical.height)) / logical.height);
        if (self.painter == null or self.scale != scale) {
            const painter = try Painter.init(self.allocator, self.renderer, .{ .font_size = 18, .scale = scale });
            if (self.painter) |old| old.deinit();
            self.painter = painter;
            self.scale = scale;
        }
        const t = seed +% iteration;
        for (0..video.height) |y| {
            for (0..video.width) |x| {
                const sx: u32 = @intCast(x);
                const sy: u32 = @intCast(y);
                const pixel = self.raster[(y * video.width + x) * 4 ..][0..4];
                pixel.* = .{
                    @truncate(sx +% (t *% 3)),
                    @truncate(sy * 2 +% t),
                    @truncate(((sx +% t) / 16 ^ (sy / 16)) *% 31),
                    255,
                };
            }
        }
        const overlap = compute and self.asynchronous;
        if (!overlap) {
            try self.finish();
            try self.renderer.updateTexture(self.video_texture, .{ .x = 0, .y = 0 }, try view(self.raster, video));
        }
        const frame = if (use_gpu)
            (if (overlap) try self.renderer.beginOverlap(viewport) else try self.renderer.begin(viewport))
        else if (offscreen) try self.renderer.begin(viewport) else try self.renderer.begin(target, viewport);
        errdefer frame.abort() catch |err| std.debug.panic("zoo frame retirement: {t}", .{err});
        try frame.clear(color(16, 21, 28));
        if (overlap) try frame.stageTexture(self.video_texture, try view(self.raster, video));
        const root = try frame.canvas();
        const header = try root.child(.{ .x = 8, .y = 8, .width = 704, .height = 30 });
        try header.fill(color(40, 51, 65));
        const painter = self.painter.?;
        try painter.draw(header, "Wattle Zoo | 2D raster stream", color(230, 236, 242), 8, 2);
        const stage = try root.child(.{ .x = 8, .y = 46, .width = 704, .height = 396 });
        try stage.drawTexture(self.video_texture, .{
            .destination = .{ .x = 0, .y = 0, .width = 704, .height = 396 },
            .filter = .linear,
        });
        for (0..dose) |index| {
            const i: u32 = @intCast(index);
            const x = (seed +% i *% 73 +% iteration *% (1 + i % 7)) % 736;
            const y = ((seed >> 8) +% i *% 41 +% iteration *% (1 + i % 5)) % 428;
            try stage.drawTexture(self.sprite, .{
                .destination = .{
                    .x = @as(f64, @floatFromInt(x)) - 16 + @as(f64, @floatFromInt(i % 4)) * 0.25,
                    .y = @as(f64, @floatFromInt(y)) - 16,
                    .width = 12 + @as(f64, @floatFromInt(i % 29)),
                    .height = 12 + @as(f64, @floatFromInt(i % 17)),
                },
                .filter = if (i % 2 == 0) .nearest else .linear,
                .opacity = @intCast(96 + i % 160),
            });
        }
        var label: [128]u8 = undefined;
        const status = try std.fmt.bufPrint(&label, "frame {d} | seed {d} | sprites {d}", .{ iteration, seed, dose });
        try painter.draw(root, status, color(210, 230, 215), 8, 452);
        const field: ui.TextField = .{ .bounds = .{ .x = 8, .y = 476, .width = 704, .height = 36 } };
        try field.drawWith(Painter, root, painter, .{ .committed = "lambda λ", .display = "ignored", .preedit = "é", .cursor = .{ 8, 1 } });
        if (overlap) {
            try frame.prepare();
            try self.finish();
            self.pending = try frame.submit();
        } else if (use_gpu and self.asynchronous) {
            self.pending = try frame.submit();
        } else try frame.end();
    }

    /// Drain the last submitted semantic frame before idle or capture.
    pub fn finish(self: *Scene) !void {
        if (use_gpu) {
            if (self.pending) |submission| {
                try submission.wait();
                self.pending = null;
            }
        }
    }

    /// Capture the completed GPU image explicitly outside measured work.
    pub fn capture(self: *Scene, target: render.Target) !void {
        if (offscreen) try self.renderer.capture(target);
    }
};

test "seeded scene is repeatable, dose sensitive, and invalid dose preserves pixels" {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 360, .height = 260 };
    const len = extent.width * extent.height * 4;
    const first = try allocator.alloc(u8, len);
    defer allocator.free(first);
    const second = try allocator.alloc(u8, len);
    defer allocator.free(second);
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = len };
    const a = try render.Target.init(first, opts);
    const b = try render.Target.init(second, opts);
    var scene = try Scene.init(allocator, extent, max_dose);
    defer scene.deinit();
    try scene.draw(if (offscreen) {} else a, 19, 3, 16);
    try scene.capture(a);
    try scene.draw(if (offscreen) {} else b, 19, 3, 16);
    try scene.capture(b);
    try std.testing.expectEqualSlices(u8, first, second);
    try scene.draw(if (offscreen) {} else b, 19, 3, 17);
    try scene.capture(b);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try scene.draw(if (offscreen) {} else b, 19, 3, 16);
    try scene.capture(b);
    try std.testing.expectError(error.DoseLimit, scene.draw(if (offscreen) {} else b, 19, 3, max_dose + 1));
    try std.testing.expectEqualSlices(u8, first, second);
    try scene.draw(if (offscreen) {} else a, std.math.maxInt(u32), 3600, 0);
    try scene.capture(a);
    try scene.draw(if (offscreen) {} else b, std.math.maxInt(u32), 3600, 0);
    try scene.capture(b);
    try std.testing.expectEqualSlices(u8, first, second);
}

test "async Zoo completes the same frame sequence as synchronous Zoo" {
    if (!use_gpu) return;
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 360, .height = 260 };
    const len = extent.width * extent.height * 4;
    const a = try allocator.alloc(u8, len);
    defer allocator.free(a);
    const b = try allocator.alloc(u8, len);
    defer allocator.free(b);
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = len };
    const first = try render.Target.init(a, opts);
    const second = try render.Target.init(b, opts);
    var scene = try Scene.init(allocator, extent, 64);
    defer scene.deinit();
    for (0..12) |iteration| try scene.draw({}, 19, @intCast(iteration), 64);
    try scene.capture(first);
    scene.asynchronous = true;
    for (0..12) |iteration| try scene.draw({}, 19, @intCast(iteration), 64);
    try std.testing.expectError(error.GpuBusy, scene.capture(second));
    try scene.finish();
    try scene.capture(second);
    try std.testing.expectEqualSlices(u8, a, b);
}

test "persistent Zoo resize preserves decoded resources across density changes" {
    if (!use_gpu) return;
    const allocator = std.testing.allocator;
    const large: render.Extent = .{ .width = 900, .height = 650 };
    const small: render.Extent = .{ .width = 360, .height = 260 };
    const pixels = try allocator.alloc(u8, large.width * large.height * 4);
    defer allocator.free(pixels);
    var scene = try Scene.init(allocator, large, 64);
    defer scene.deinit();
    scene.asynchronous = true;
    const sprite = scene.sprite;
    const video_texture = scene.video_texture;
    var hashes: [2][32]u8 = undefined;
    var first_usage: [2]render.Usage = undefined;
    // More target replacements than the observed instance-recreation
    // failure threshold, while preserving the same retained owner.
    for (0..40) |iteration| {
        const lane = iteration % 2;
        const size = if (lane == 0) small else large;
        try scene.renderer.resize(size);
        try scene.draw({}, 7, 9, 64);
        try scene.finish();
        try std.testing.expectEqual(sprite, scene.sprite);
        try std.testing.expectEqual(video_texture, scene.video_texture);
        const target = try render.Target.init(pixels, .{
            .width_px = size.width,
            .height_px = size.height,
            .stride_bytes = size.width * 4,
            .max_bytes = pixels.len,
        });
        try scene.capture(target);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pixels[0 .. size.width * size.height * 4], &hash, .{});
        if (iteration < 2) {
            hashes[lane] = hash;
            first_usage[lane] = scene.renderer.usage();
        } else {
            try std.testing.expectEqual(hashes[lane], hash);
            try std.testing.expectEqual(first_usage[lane], scene.renderer.usage());
        }
    }
}

test "real painter retains cold glyphs after an abandoned GPU frame" {
    if (!use_gpu) return;
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 320, .height = 120 };
    var scene = try Scene.init(allocator, extent, 0);
    defer scene.deinit();
    const painter = try Painter.init(allocator, scene.renderer, .{ .font_size = 18, .scale = 1.5 });
    defer painter.deinit();
    const ink = color(231, 219, 197);
    const background = color(11, 23, 47);
    const label = "Aborted glyphs: lambda λ é";
    const abandoned = try scene.renderer.begin(null);
    try abandoned.clear(background);
    try painter.draw(try abandoned.canvas(), label, ink, 4.25, 7.5);
    const cold_usage = scene.renderer.usage();
    try std.testing.expect(cold_usage.textures > 2);
    try abandoned.abort();
    const next = try scene.renderer.begin(null);
    try next.clear(background);
    try painter.draw(try next.canvas(), label, ink, 4.25, 7.5);
    try std.testing.expectEqual(cold_usage, scene.renderer.usage());
    try next.end();

    const cpu_owner = try render.Renderer.init(allocator, .{
        .limits = .{ .max_textures = ui.glyph_cache_capacity, .max_texture_bytes = 1024 * 1024, .max_total_texture_bytes = 16 * 1024 * 1024 },
    });
    defer cpu_owner.deinit();
    const cpu_painter = try ui.Painter.init(allocator, cpu_owner, .{ .font_size = 18, .scale = 1.5 });
    defer cpu_painter.deinit();
    const pitch = extent.width * 4 + 7;
    const cpu = try allocator.alloc(u8, pitch * extent.height + 3);
    defer allocator.free(cpu);
    const actual = try allocator.alloc(u8, cpu.len);
    defer allocator.free(actual);
    @memset(cpu, 0x53);
    @memset(actual, 0x53);
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = pitch, .max_bytes = cpu.len };
    const expected = try render.Target.init(cpu, opts);
    const target = try render.Target.init(actual, opts);
    const frame = try cpu_owner.begin(expected, null);
    try frame.clear(background);
    try cpu_painter.draw(try frame.canvas(), label, ink, 4.25, 7.5);
    try frame.end();
    try scene.capture(target);
    try std.testing.expectEqualSlices(u8, cpu, actual);
}
