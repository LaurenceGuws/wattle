//! Matched retained, full-update and coverage-mask workloads. Only the
//! backend differs; final GPU capture is outside measured work.
const std = @import("std");
const render = @import("wattle_render");
const harness = @import("harness");
const use_gpu = @import("selection").gpu;
const vulkan = if (use_gpu) @import("vulkan") else struct {};
const texture_extent: render.Extent = .{ .width = 320, .height = 180 };
const Owner = if (use_gpu) *vulkan.Offscreen else *render.Renderer;
const Sample = if (use_gpu) vulkan.Sample else struct {
    source: render.Rect,
    destination: render.Rect,
    filter: render.Filter,
    opacity: u8,
    tint: render.Rgb,
};
const max_samples = 1024;
const ink: render.Rgb = .{ .red = 16, .green = 32, .blue = 64 };

const Drawing = struct {
    owner: Owner,
    texture: if (use_gpu) void else render.Texture,
    target: render.Target,
    source: []u32,
    update: bool,
    filter: render.Filter,
    format: render.PixelFormat,
    dose: u32,

    /// Identical retained logical texture payload in both lanes.
    pub fn payload(self: Drawing) ?usize {
        return texture_extent.width * texture_extent.height * self.format.bytesPerPixel();
    }

    /// One complete synchronous frame, with optional full texture update.
    pub fn draw(self: Drawing, iteration: usize) !void {
        if (self.update) {
            generate(self.source, iteration);
            if (use_gpu) {
                try self.owner.updateTexture(.{ .x = 0, .y = 0 }, try sourceView(self.source, self.format));
            } else {
                try self.owner.updateTexture(self.texture, .{ .x = 0, .y = 0 }, try sourceView(self.source, self.format));
            }
        }
        const extent: render.Extent = .{ .width = self.target.width_px, .height = self.target.height_px };
        // Both lanes construct exactly the same finite scene. Mask cells
        // are 16x24, placed on an 18x26 grid, with every fourth draw
        // shifted onto the preceding cell to exercise overlapping writes.
        var samples: [max_samples]Sample = undefined;
        for (samples[0..self.dose], 0..) |*sample, index| {
            if (self.format != .alpha8) {
                sample.* = .{
                    .source = texture_extent.bounds(),
                    .destination = extent.bounds(),
                    .filter = self.filter,
                    .opacity = if (self.format == .rgba8) 211 else 255,
                    .tint = ink,
                };
            } else {
                const columns = @max(1, extent.width / 18);
                const rows = @max(1, extent.height / 26);
                const cell: u32 = @intCast((index - @intFromBool(index % 4 == 3) + iteration) % (@as(usize, columns) * rows));
                sample.* = .{
                    .source = .{
                        .x = @intCast(index * 13 % (texture_extent.width - 8)),
                        .y = @intCast(index * 17 % (texture_extent.height - 12)),
                        .width = 8,
                        .height = 12,
                    },
                    .destination = .{ .x = @intCast(cell % columns * 18), .y = @intCast(cell / columns * 26), .width = 16, .height = 24 },
                    .filter = self.filter,
                    .opacity = @intCast(96 + index % 160),
                    .tint = .{ .red = @truncate(index * 73), .green = @truncate(index * 41 + 93), .blue = @truncate(index * 11 + 157) },
                };
            }
        }
        if (use_gpu) {
            try self.owner.drawSampled(ink, &.{}, samples[0..self.dose]);
        } else {
            const frame = try self.owner.begin(self.target, null);
            errdefer frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
            try frame.clear(ink);
            const canvas = try frame.canvas();
            for (samples[0..self.dose]) |sample| {
                const options: render.Sample = .{
                    .source = sample.source,
                    .destination = render.FractionalRect.fromRect(sample.destination),
                    .filter = sample.filter,
                    .opacity = sample.opacity,
                };
                if (self.format == .alpha8) try canvas.drawTextureMask(self.texture, options, sample.tint) else try canvas.drawTexture(self.texture, options);
            }
            try frame.end();
        }
    }

    /// Copy the final GPU image for the independent comparison.
    pub fn capture(self: Drawing) !void {
        if (use_gpu) try self.owner.readback(self.target);
    }
};

fn sourceView(words: []const u32, format: render.PixelFormat) !render.PixelView {
    const bytes = std.mem.sliceAsBytes(words);
    return render.PixelView.init(bytes, .{
        .extent = texture_extent,
        .stride_bytes = texture_extent.width * format.bytesPerPixel(),
        .max_bytes = bytes.len,
        .format = format,
    });
}

fn generate(words: []u32, iteration: usize) void {
    for (words, 0..) |*word, index| {
        const value: u32 = @truncate(index *% 374761393 +% iteration *% 668265263);
        word.* = value;
    }
}

/// Run one finite, measured workload.
pub fn main() !void {
    var tracker: harness.Tracker = .{ .backing = std.heap.smp_allocator };
    try harness.stage("cold", &tracker, 0);
    const command = try harness.readByte();
    const extent: render.Extent = switch (command) {
        'n', 'u', 'l', 'b', 'a', 'v', 'm' => .{ .width = 720, .height = 520 },
        'N', 'U', 'L', 'B', 'A', 'V', 'M' => .{ .width = 3840, .height = 2160 },
        else => return error.Workload,
    };
    const rounds: usize = if (extent.width == 720) 100 else 30;
    const update = command == 'u' or command == 'U' or command == 'b' or command == 'B' or command == 'v' or command == 'V';
    const format: render.PixelFormat = switch (command) {
        'a', 'A', 'v', 'V' => .rgba8,
        'm', 'M' => .alpha8,
        else => .xrgb8888,
    };
    const dose: u32 = if (format == .alpha8) (if (extent.width == 720) @as(u32, 64) else 1024) else 1;
    const filter: render.Filter = if (format != .xrgb8888 or command == 'l' or command == 'L' or command == 'b' or command == 'B') .linear else .nearest;
    {
        const allocator = tracker.allocator();
        const pixels = try allocator.alloc(u8, @as(usize, extent.width) * extent.height * 4);
        defer allocator.free(pixels);
        @memset(pixels, 0);
        const source = try allocator.alloc(u32, texture_extent.width * texture_extent.height * format.bytesPerPixel() / 4);
        defer allocator.free(source);
        generate(source, 0);
        const target = try render.Target.init(pixels, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = @as(usize, extent.width) * 4, .max_bytes = pixels.len });
        const owner = if (use_gpu)
            try vulkan.Offscreen.init(allocator, .{
                .extent = extent,
                .texture_extent = texture_extent,
                .texture_format = format,
                .composite = format != .xrgb8888,
                .max_allocation_bytes = 128 * 1024 * 1024,
                .max_commands = dose,
            })
        else
            try render.Renderer.init(allocator, .{ .limits = .{
                .max_textures = 1,
                .max_texture_bytes = texture_extent.width * texture_extent.height * format.bytesPerPixel(),
                .max_total_texture_bytes = texture_extent.width * texture_extent.height * format.bytesPerPixel(),
            } });
        defer if (use_gpu) owner.deinit() catch |err| std.debug.panic("GPU retirement: {t}", .{err}) else owner.deinit();
        const texture = if (use_gpu) blk: {
            try owner.updateTexture(.{ .x = 0, .y = 0 }, try sourceView(source, format));
            const info = owner.info();
            std.debug.print("Vulkan allocations target={d} texture={d} transfer={d}\n", .{ info.image_bytes, info.texture_bytes, info.transfer_bytes });
            break :blk {};
        } else try owner.createTexture(try sourceView(source, format));
        try harness.measure(Drawing, &tracker, pixels, rounds, .{
            .owner = owner,
            .texture = texture,
            .target = target,
            .source = source,
            .update = update,
            .filter = filter,
            .format = format,
            .dose = dose,
        });
    }
    try harness.stage("released", &tracker, 0);
    if (try harness.readByte() != 'q') return error.Protocol;
}
