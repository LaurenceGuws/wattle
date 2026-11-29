const std = @import("std");
const harness = @import("harness");
const Tracker = harness.Tracker;
const render = @import("wattle_render");
const width = 720;
const height = 520;
const glyph_count = 192;
const glyph_w = 12;
const glyph_h = 20;
const image_w = 256;
const image_h = 144;
const image_bytes = image_w * image_h * 4;
const target_bytes = width * height * 4;
const Texture = render.Texture;
const Scenario = enum {
    solid,
    glyph,
    image,
    glyph_fractional,

    fn glyphs(self: Scenario) bool {
        return self == .glyph or self == .glyph_fractional;
    }
    fn glyphWidth(self: Scenario) u32 {
        return if (self == .glyph_fractional) 15 else glyph_w;
    }
    fn glyphHeight(self: Scenario) u32 {
        return if (self == .glyph_fractional) 25 else glyph_h;
    }
};
const fractional_logical_width = 576;
const fractional_logical_height = 416;
const fractional_scale: f32 = 1.25;
const Cpu = struct {
    renderer: *render.Renderer,
    target: render.Target,
    textures: [glyph_count]Texture = undefined,
    count: usize = 0,
    fn init(a: std.mem.Allocator, bytes: []u8, count: usize, _: Scenario) !Cpu {
        const target = try render.Target.init(bytes, .{ .width_px = width, .height_px = height, .stride_bytes = width * 4, .max_bytes = bytes.len });
        const renderer = try render.Renderer.init(a, .{ .backend = .cpu, .limits = .{ .max_textures = @intCast(count), .max_texture_bytes = image_bytes, .max_total_texture_bytes = 2 * 1024 * 1024 } });
        return .{ .renderer = renderer, .target = target };
    }
    fn upload(self: *Cpu, bytes: []u8, w: u32, h: u32, mask: bool) !void {
        self.textures[self.count] = try self.renderer.createTexture(try render.PixelView.init(bytes, .{
            .extent = .{ .width = w, .height = h },
            .stride_bytes = @as(usize, w) * (if (mask) @as(usize, 1) else 4),
            .max_bytes = bytes.len,
            .format = if (mask) .alpha8 else .rgba8,
        }));
        self.count += 1;
    }
    fn payload(self: *Cpu) usize {
        return self.renderer.usage().texture_bytes;
    }
    fn draw(self: *Cpu, scenario: Scenario, iteration: usize) !void {
        const viewport: ?render.Viewport = if (scenario == .glyph_fractional)
            .{
                .logical = .{ .width = fractional_logical_width, .height = fractional_logical_height },
                .physical = .{ .x = 0, .y = 0, .width = width, .height = height },
            }
        else
            null;
        const frame = try self.renderer.begin(self.target, viewport);
        errdefer frame.abort() catch |err| std.log.err("frame abort failed: {t}", .{err});
        try frame.clear(.{ .red = 32, .green = 64, .blue = 96 });
        const canvas = try frame.canvas();
        switch (scenario) {
            .solid => for (0..96) |i| {
                const r = solidRect(i);
                const c = tint(i, iteration);
                try canvas.fillRect(.{ .x = @intCast(r[0]), .y = @intCast(r[1]), .width = r[2], .height = r[3] }, .{ .red = c[0], .green = c[1], .blue = c[2] });
            },
            .glyph, .glyph_fractional => for (0..480) |i| {
                const r = glyphDestination(scenario, i);
                const c = tint(i, iteration);
                try canvas.drawTextureMask(self.textures[i % glyph_count], .{ .destination = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height }, .filter = .linear }, .{ .red = c[0], .green = c[1], .blue = c[2] });
            },
            .image => try canvas.drawTexture(self.textures[0], .{ .destination = .{ .x = 0, .y = 50, .width = width, .height = 405 }, .filter = .linear }),
        }
        try frame.end();
    }
    fn deinit(self: *Cpu) void {
        self.renderer.deinit();
    }
};
fn solidRect(i: usize) [4]u32 {
    return .{ @intCast((i * 73) % 660), @intCast((i * 41) % 480), 60, 40 };
}
const GlyphDestination = struct { x: f32, y: f32, width: f32, height: f32 };
fn glyphDestination(scenario: Scenario, index: usize) GlyphDestination {
    const x: f32 = @floatFromInt((index % 40) * 18);
    const y: f32 = @floatFromInt((index / 40) * 40);
    if (scenario == .glyph_fractional) {
        // Raster at physical density, then place through logical coordinates,
        // including quarter-pixel pen offsets as in shaped text.
        return .{
            .x = (x + @as(f32, @floatFromInt(index % 4)) * 0.25) / fractional_scale,
            .y = (y + @as(f32, @floatFromInt(index % 3)) * 0.25) / fractional_scale,
            .width = 15 / fractional_scale,
            .height = 25 / fractional_scale,
        };
    }
    return .{ .x = x, .y = y, .width = glyph_w, .height = glyph_h };
}
fn tint(i: usize, iteration: usize) [3]u8 {
    return .{ @truncate(i * 37 + iteration), @truncate(i * 71 + 32), @truncate(i * 11 + 96) };
}

const Wallpaper = struct {
    source_width: u32,
    source_height: u32,
    target_width: u32,
    target_height: u32,
    crop_y: u32,
    crop_height: u32,
    rounds: usize,

    const down: Wallpaper = .{
        .source_width = 3840,
        .source_height = 2560,
        .target_width = 1920,
        .target_height = 1080,
        .crop_y = 200,
        .crop_height = 2160,
        .rounds = 40,
    };
    const up: Wallpaper = .{
        .source_width = 1920,
        .source_height = 1280,
        .target_width = 3840,
        .target_height = 2160,
        .crop_y = 100,
        .crop_height = 1080,
        .rounds = 20,
    };

    const Drawing = struct {
        config: Wallpaper,
        source: []u8,
        target: []u8,

        /// Borrowed wallpaper has no retained texture payload.
        pub fn payload(_: Drawing) ?usize {
            return 0;
        }

        /// Execute the product-equivalent scale operation.
        pub fn draw(self: Drawing, _: usize) !void {
            const config = self.config;
            const source = try render.PixelView.init(self.source, .{
                .extent = .{ .width = config.source_width, .height = config.source_height },
                .stride_bytes = @as(usize, config.source_width) * 4,
                .max_bytes = self.source.len,
                .format = .xrgb8888,
            });
            const target = try render.Target.init(self.target, .{
                .width_px = config.target_width,
                .height_px = config.target_height,
                .stride_bytes = @as(usize, config.target_width) * 4,
                .max_bytes = self.target.len,
            });
            const canvas = try render.Canvas.root(target);
            try canvas.drawImage(source, .{
                .source = .{ .x = 0, .y = @intCast(config.crop_y), .width = config.source_width, .height = config.crop_height },
                .destination = .{ .x = 0, .y = 0, .width = @floatFromInt(config.target_width), .height = @floatFromInt(config.target_height) },
                .filter = .linear,
            });
        }
    };

    fn exercise(self: Wallpaper, tracker: *Tracker, allocator: std.mem.Allocator) !void {
        const source = try allocator.alloc(u8, @as(usize, self.source_width) * self.source_height * 4);
        defer allocator.free(source);
        try harness.readAll(source);
        const target = try allocator.alloc(u8, @as(usize, self.target_width) * self.target_height * 4);
        defer allocator.free(target);
        @memset(target, 0);
        try harness.measure(Drawing, tracker, target, self.rounds, .{ .config = self, .source = source, .target = target });
    }
};

const SyntheticDrawing = struct {
    backend: *Cpu,
    scenario: Scenario,

    /// Retained payload for this synthetic scene.
    pub fn payload(self: SyntheticDrawing) ?usize {
        return self.backend.payload();
    }

    /// Draw a synthetic frame.
    pub fn draw(self: SyntheticDrawing, iteration: usize) !void {
        try self.backend.draw(self.scenario, iteration);
    }
};

/// Execute one finite workload, synchronized with the external Linux sampler.
pub fn main() !void {
    var tracker: Tracker = .{ .backing = std.heap.smp_allocator };
    const allocator = tracker.allocator();
    try harness.stage("cold", &tracker, 0);
    switch (try harness.readByte()) {
        's' => try exercise(&tracker, allocator, .solid),
        'g' => try exercise(&tracker, allocator, .glyph),
        'i' => try exercise(&tracker, allocator, .image),
        'f' => try exercise(&tracker, allocator, .glyph_fractional),
        'd' => try Wallpaper.down.exercise(&tracker, allocator),
        'u' => try Wallpaper.up.exercise(&tracker, allocator),
        else => return error.Scenario,
    }
    try harness.stage("released", &tracker, 0);
    if (try harness.readByte() != 'q') return error.Protocol;
}

fn exercise(tracker: *Tracker, allocator: std.mem.Allocator, scenario: Scenario) !void {
    const rounds: usize = switch (scenario) {
        .solid => 800,
        .glyph, .glyph_fractional => 400,
        .image => 80,
    };
    const count: usize = switch (scenario) {
        .solid => 0,
        .glyph, .glyph_fractional => glyph_count,
        .image => 1,
    };
    const bytes = try allocator.alloc(u8, target_bytes);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    var backend = try Cpu.init(allocator, bytes, count, scenario);
    defer backend.deinit();
    if (scenario.glyphs()) {
        var glyph: [15 * 25]u8 = undefined;
        const glyph_width = scenario.glyphWidth();
        const glyph_height = scenario.glyphHeight();
        const pixels = glyph[0 .. glyph_width * glyph_height];
        for (0..glyph_count) |i| {
            for (pixels, 0..) |*value, j| value.* = if ((j + i) % 7 == 0) 0 else if ((j + i) % 5 == 0) 255 else @truncate(j * 13 + i * 29);
            try backend.upload(pixels, glyph_width, glyph_height, true);
        }
    } else if (scenario == .image) {
        const image = try allocator.alloc(u8, image_bytes);
        defer allocator.free(image);
        for (0..image_w * image_h) |i| image[i * 4 ..][0..4].* = .{ @truncate(i * 7), @truncate(i / 13), @truncate(i * 3), @truncate(i * 19) };
        try backend.upload(image, image_w, image_h, false);
    }
    try harness.measure(SyntheticDrawing, tracker, bytes, rounds, .{ .backend = &backend, .scenario = scenario });
}
