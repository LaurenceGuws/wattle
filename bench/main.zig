const std = @import("std");
const linux = std.os.linux;
const native = @import("bench_options").native;
const render = if (native) @import("wattle_render") else @import("wattle").sdl;
const width = 720;
const height = 520;
const glyph_count = 192;
const glyph_w = 12;
const glyph_h = 20;
const image_w = 256;
const image_h = 144;
const image_bytes = image_w * image_h * 4;
const target_bytes = width * height * 4;
const Texture = if (native) render.Texture else *render.SDL_Texture;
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
const Tracker = struct {
    live: usize = 0,
    peak: usize = 0,
    allocations: usize = 0,
    frees: usize = 0,
    fn allocator(self: *Tracker) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .free = free, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap } };
    }
    // zig-audit: acknowledge anyopaque
    // reason: Zig allocator callbacks recover the exact live Tracker context.
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        // zig-audit: acknowledge ptr_cast
        // reason: This allocator vtable is used only with its owning Tracker.
        // zig-audit: acknowledge align_cast
        // reason: The original Tracker pointer provides the required alignment.
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        const result = std.heap.smp_allocator.rawAlloc(n, alignment, ra) orelse return null;
        self.live += n;
        self.peak = @max(self.peak, self.live);
        self.allocations += 1;
        return result;
    }
    // zig-audit: acknowledge anyopaque
    // reason: Zig allocator callbacks recover the exact live Tracker context.
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        // zig-audit: acknowledge ptr_cast
        // reason: This allocator vtable is used only with its owning Tracker.
        // zig-audit: acknowledge align_cast
        // reason: The original Tracker pointer provides the required alignment.
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        self.live -= bytes.len;
        self.frees += 1;
        std.heap.smp_allocator.rawFree(bytes, alignment, ra);
    }
};
fn writeAll(bytes: []const u8) !void {
    var left = bytes;
    while (left.len > 0) {
        const n = linux.write(1, left.ptr, left.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return error.Write;
        left = left[n..];
    }
}
fn readAll(bytes: []u8) !void {
    var remaining = bytes;
    while (remaining.len > 0) {
        const n = linux.read(0, remaining.ptr, remaining.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return error.Read;
        remaining = remaining[n..];
    }
}
fn readByte() !u8 {
    var byte: [1]u8 = undefined;
    try readAll(&byte);
    return byte[0];
}
fn clock(id: linux.clockid_t) !u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(id, &ts)) != .SUCCESS) return error.Clock;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
fn stage(name: []const u8, tracker: *const Tracker, payload: usize) !void {
    var line: [512]u8 = undefined;
    const sdl_allocs: i32 = if (native) -1 else render.SDL_GetNumAllocations();
    try writeAll(try std.fmt.bufPrint(&line, "{s} {d} {d} {d} {d} {d} {d}\n", .{ name, tracker.live, tracker.peak, tracker.allocations, tracker.frees, payload, sdl_allocs }));
}
fn check(ok: bool) !void {
    if (!ok) return error.Sdl;
}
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
const Sdl = struct {
    renderer: *render.SDL_Renderer,
    surface: *render.SDL_Surface,
    textures: [glyph_count]Texture = undefined,
    count: usize = 0,
    stored: usize = 0,
    fn init(_: std.mem.Allocator, bytes: []u8, _: usize, scenario: Scenario) !Sdl {
        if (render.SDL_GetVersion() != 3004012) return error.Version;
        const surface = render.SDL_CreateSurfaceFrom(width, height, render.SDL_PIXELFORMAT_XRGB8888, bytes.ptr, width * 4) orelse return error.Surface;
        errdefer render.SDL_DestroySurface(surface);
        const renderer = render.SDL_CreateSoftwareRenderer(surface) orelse return error.Renderer;
        errdefer render.SDL_DestroyRenderer(renderer);
        if (scenario == .glyph_fractional) {
            try check(render.SDL_SetRenderLogicalPresentation(renderer, fractional_logical_width, fractional_logical_height, render.SDL_LOGICAL_PRESENTATION_LETTERBOX));
        }
        return .{ .renderer = renderer, .surface = surface };
    }
    fn upload(self: *Sdl, bytes: []u8, w: u32, h: u32, mask: bool) !void {
        var expanded: [15 * 25 * 4]u8 = undefined;
        const rgba = if (mask) blk: {
            for (bytes, 0..) |alpha, i| expanded[i * 4 ..][0..4].* = .{ 255, 255, 255, alpha };
            break :blk expanded[0 .. bytes.len * 4];
        } else bytes;
        const surface = render.SDL_CreateSurfaceFrom(@intCast(w), @intCast(h), render.SDL_PIXELFORMAT_RGBA32, rgba.ptr, @intCast(w * 4)) orelse return error.Source;
        defer render.SDL_DestroySurface(surface);
        const tex = render.SDL_CreateTextureFromSurface(self.renderer, surface) orelse return error.Texture;
        errdefer render.SDL_DestroyTexture(tex);
        try check(render.SDL_SetTextureBlendMode(tex, render.SDL_BLENDMODE_BLEND));
        try check(render.SDL_SetTextureScaleMode(tex, render.SDL_SCALEMODE_LINEAR));
        self.textures[self.count] = tex;
        self.count += 1;
        self.stored += rgba.len;
    }
    fn payload(self: *Sdl) usize {
        return self.stored;
    }
    fn draw(self: *Sdl, scenario: Scenario, iteration: usize) !void {
        try check(render.SDL_SetRenderDrawColor(self.renderer, 32, 64, 96, 255));
        try check(render.SDL_RenderClear(self.renderer));
        switch (scenario) {
            .solid => for (0..96) |i| {
                const r = solidRect(i);
                const c = tint(i, iteration);
                try check(render.SDL_SetRenderDrawColor(self.renderer, c[0], c[1], c[2], 255));
                const rect: render.SDL_FRect = .{ .x = @floatFromInt(r[0]), .y = @floatFromInt(r[1]), .w = @floatFromInt(r[2]), .h = @floatFromInt(r[3]) };
                try check(render.SDL_RenderFillRect(self.renderer, &rect));
            },
            .glyph, .glyph_fractional => for (0..480) |i| {
                const r = glyphDestination(scenario, i);
                const c = tint(i, iteration);
                const tex = self.textures[i % glyph_count];
                try check(render.SDL_SetTextureColorMod(tex, c[0], c[1], c[2]));
                const rect: render.SDL_FRect = .{ .x = r.x, .y = r.y, .w = r.width, .h = r.height };
                try check(render.SDL_RenderTexture(self.renderer, tex, null, &rect));
            },
            .image => {
                const rect: render.SDL_FRect = .{ .x = 0, .y = 50, .w = width, .h = 405 };
                try check(render.SDL_RenderTexture(self.renderer, self.textures[0], null, &rect));
            },
        }
        try check(render.SDL_FlushRenderer(self.renderer));
    }
    fn deinit(self: *Sdl) void {
        for (self.textures[0..self.count]) |tex| render.SDL_DestroyTexture(tex);
        render.SDL_DestroyRenderer(self.renderer);
        render.SDL_DestroySurface(self.surface);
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

        fn draw(self: Drawing, _: usize) !void {
            const config = self.config;
            if (native) {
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
            } else {
                // Match Wayspot's real Source.scale path: temporary surface
                // views of caller-owned XRGB storage, one scaled crop blit.
                const source = render.SDL_CreateSurfaceFrom(@intCast(config.source_width), @intCast(config.source_height), render.SDL_PIXELFORMAT_XRGB8888, self.source.ptr, @intCast(config.source_width * 4)) orelse return error.Surface;
                defer render.SDL_DestroySurface(source);
                const target = render.SDL_CreateSurfaceFrom(@intCast(config.target_width), @intCast(config.target_height), render.SDL_PIXELFORMAT_XRGB8888, self.target.ptr, @intCast(config.target_width * 4)) orelse return error.Surface;
                defer render.SDL_DestroySurface(target);
                const crop: render.SDL_Rect = .{ .x = 0, .y = @intCast(config.crop_y), .w = @intCast(config.source_width), .h = @intCast(config.crop_height) };
                const destination: render.SDL_Rect = .{ .x = 0, .y = 0, .w = @intCast(config.target_width), .h = @intCast(config.target_height) };
                try check(render.SDL_BlitSurfaceScaled(source, &crop, target, &destination, render.SDL_SCALEMODE_LINEAR));
            }
        }
    };

    fn exercise(self: Wallpaper, tracker: *Tracker, allocator: std.mem.Allocator) !void {
        if (!native) {
            if (render.SDL_GetVersion() != 3004012) return error.Version;
        }
        const source = try allocator.alloc(u8, @as(usize, self.source_width) * self.source_height * 4);
        defer allocator.free(source);
        try readAll(source);
        const target = try allocator.alloc(u8, @as(usize, self.target_width) * self.target_height * 4);
        defer allocator.free(target);
        @memset(target, 0);
        try measure(Drawing, tracker, 0, target, self.rounds, .{ .config = self, .source = source, .target = target });
    }
};

const SyntheticDrawing = struct {
    backend: *(if (native) Cpu else Sdl),
    scenario: Scenario,

    fn draw(self: SyntheticDrawing, iteration: usize) !void {
        try self.backend.draw(self.scenario, iteration);
    }
};

/// Execute one finite workload, synchronized with the external Linux sampler.
pub fn main() !void {
    var tracker: Tracker = .{};
    const allocator = tracker.allocator();
    try stage("cold", &tracker, 0);
    switch (try readByte()) {
        's' => try exercise(&tracker, allocator, .solid),
        'g' => try exercise(&tracker, allocator, .glyph),
        'i' => try exercise(&tracker, allocator, .image),
        'f' => try exercise(&tracker, allocator, .glyph_fractional),
        'd' => try Wallpaper.down.exercise(&tracker, allocator),
        'u' => try Wallpaper.up.exercise(&tracker, allocator),
        else => return error.Scenario,
    }
    try stage("released", &tracker, 0);
    if (try readByte() != 'q') return error.Protocol;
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
    var backend = try (if (native) Cpu else Sdl).init(allocator, bytes, count, scenario);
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
    try measure(SyntheticDrawing, tracker, backend.payload(), bytes, rounds, .{ .backend = &backend, .scenario = scenario });
}

fn measure(comptime Drawing: type, tracker: *Tracker, payload: usize, bytes: []const u8, rounds: usize, drawing: Drawing) !void {
    try stage("ready", tracker, payload);
    if (try readByte() != 'w') return error.Protocol;
    for (0..10) |i| try drawing.draw(i);
    try stage("warm", tracker, payload);
    if (try readByte() != 'r') return error.Protocol;
    const wall = try clock(.MONOTONIC);
    const cpu = try clock(.PROCESS_CPUTIME_ID);
    for (0..rounds) |i| try drawing.draw(i);
    const cpu_ns = try clock(.PROCESS_CPUTIME_ID) - cpu;
    const wall_ns = try clock(.MONOTONIC) - wall;
    var line: [256]u8 = undefined;
    try writeAll(try std.fmt.bufPrint(&line, "timing {d} {d} {d}\n", .{ rounds, cpu_ns, wall_ns }));
    try stage("post", tracker, payload);
    if (try readByte() != 'p') return error.Protocol;
    try writeAll(bytes);
    if (try readByte() != 'd') return error.Protocol;
}
