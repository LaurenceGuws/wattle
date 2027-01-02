//! Shared D3D12 Zoo resources for owned and presented targets.
const std = @import("std");
const render = @import("wattle_render");
const gpu = @import("wattle_render_d3d12");
const ui = @import("wattle_ui");
const scene = @import("scene.zig");

const Painter = ui.PainterFor(gpu.Renderer, gpu.Canvas);

/// Bounded capacities for this actual Zoo workload.
pub fn options(max_targets: u32) gpu.Options {
    return .{ .adapter_index = 0, .limits = .{
        .max_targets = max_targets,
        .max_side = 4096,
        .max_target_bytes = 40 * 1024 * 1024,
        .max_total_target_bytes = @as(u64, max_targets) * 40 * 1024 * 1024,
        .max_readback_bytes = 40 * 1024 * 1024,
        .max_commands = scene.max_dose + 1024,
        .max_coordinates = 2 * 1024 * 1024,
        .max_tile_references = 1024 * 1024,
        .max_frame_bytes = 16 * 1024 * 1024,
        .textures = .{ .max_textures = ui.glyph_cache_capacity * 2 + 2, .max_texture_bytes = 1024 * 1024, .max_total_texture_bytes = 4 * 1024 * 1024 },
    } };
}

/// Retained sprite, stream and density-specific painter shared across
/// target replacement. The caller owns target admission and submission.
pub const Scene = struct {
    allocator: std.mem.Allocator,
    renderer: *gpu.Renderer,
    raster: []u8,
    sprite: render.Texture,
    streams: [2]render.Texture = undefined,
    stream_count: usize,
    painter: ?*Painter = null,
    scale: f32 = 0,

    /// Admit the actual decoded sprite and one reusable raster stream.
    pub fn init(allocator: std.mem.Allocator, renderer: *gpu.Renderer, stream_count: usize) !Scene {
        if (stream_count == 0 or stream_count > 2) return error.InvalidStreamCount;
        var decoded = try scene.decodeSprite(allocator);
        defer decoded.deinit();
        const sprite = try renderer.createTexture(try scene.view(decoded.pixels, .{ .width = decoded.width, .height = decoded.height }));
        errdefer renderer.destroyTexture(sprite) catch |err| std.debug.panic("sprite retirement: {t}", .{err});
        const raster = try allocator.alloc(u8, scene.video.width * scene.video.height * 4);
        errdefer allocator.free(raster);
        @memset(raster, 0);
        var result: Scene = .{ .allocator = allocator, .renderer = renderer, .raster = raster, .sprite = sprite, .stream_count = 0 };
        errdefer for (result.streams[0..result.stream_count]) |stream| {
            renderer.destroyTexture(stream) catch |err| std.debug.panic("stream retirement: {t}", .{err});
        };
        const source = try scene.view(raster, scene.video);
        for (result.streams[0..stream_count]) |*stream| {
            stream.* = try renderer.createTexture(source);
            result.stream_count += 1;
        }
        return result;
    }

    /// Retire the painter and both retained textures after submitted work.
    pub fn deinit(self: *Scene) void {
        if (self.painter) |painter| painter.deinit();
        for (self.streams[0..self.stream_count]) |stream| {
            self.renderer.destroyTexture(stream) catch |err| std.debug.panic("stream retirement: {t}", .{err});
        }
        self.renderer.destroyTexture(self.sprite) catch |err| std.debug.panic("sprite retirement: {t}", .{err});
        self.allocator.free(self.raster);
    }

    /// Update the exact stream and painter density before borrowing a frame.
    pub fn prepare(self: *Scene, viewport: render.Viewport, seed: u32, iteration: u32, stream: usize) !void {
        if (stream >= self.stream_count) return error.InvalidStream;
        const scale = @min(@as(f32, @floatFromInt(viewport.physical.width)) / scene.logical.width, @as(f32, @floatFromInt(viewport.physical.height)) / scene.logical.height);
        if (self.painter == null or self.scale != scale) {
            const painter = try Painter.init(self.allocator, self.renderer, .{ .font_size = 18, .scale = scale });
            if (self.painter) |old| old.deinit();
            self.painter = painter;
            self.scale = scale;
        }
        const source = try scene.generateRaster(self.raster, seed, iteration);
        try self.renderer.updateTexture(self.streams[stream], .{ .x = 0, .y = 0 }, source);
    }

    /// Record the shared full scene through the exact acquired canvas.
    pub fn draw(self: *Scene, frame: gpu.Frame, seed: u32, iteration: u32, dose: u32, stream: usize) !void {
        if (stream >= self.stream_count) return error.InvalidStream;
        try frame.clear(scene.background);
        try scene.paintContent(Painter, try frame.canvas(), self.painter.?, self.streams[stream], self.sprite, seed, iteration, dose);
    }
};
