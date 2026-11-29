//! Matched retained and full-update opaque sampled workloads. Only the
//! backend differs; final GPU capture is outside measured work.
const std = @import("std");
const render = @import("wattle_render");
const harness = @import("harness");
const use_gpu = @import("selection").gpu;
const vulkan = if (use_gpu) @import("vulkan") else struct {};
const texture_extent: render.Extent = .{ .width = 320, .height = 180 };
const Owner = if (use_gpu) *vulkan.Offscreen else *render.Renderer;
const ink: render.Rgb = .{ .red = 16, .green = 32, .blue = 64 };

const Drawing = struct {
    owner: Owner,
    texture: if (use_gpu) void else render.Texture,
    target: render.Target,
    source: []u32,
    update: bool,
    filter: render.Filter,

    /// Identical retained logical texture payload in both lanes.
    pub fn payload(_: Drawing) ?usize {
        return texture_extent.width * texture_extent.height * 4;
    }

    /// One complete synchronous frame, with optional full texture update.
    pub fn draw(self: Drawing, iteration: usize) !void {
        if (self.update) {
            generate(self.source, iteration);
            if (use_gpu) {
                try self.owner.updateTexture(.{ .x = 0, .y = 0 }, try sourceView(self.source));
            } else {
                try self.owner.updateTexture(self.texture, .{ .x = 0, .y = 0 }, try sourceView(self.source));
            }
        }
        const destination: render.Rect = .{ .x = 0, .y = 0, .width = self.target.width_px, .height = self.target.height_px };
        if (use_gpu) {
            try self.owner.drawSampled(ink, &.{}, &.{.{ .source = texture_extent.bounds(), .destination = destination, .filter = self.filter }});
        } else {
            const frame = try self.owner.begin(self.target, null);
            errdefer frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
            try frame.clear(ink);
            try (try frame.canvas()).drawTexture(self.texture, .{
                .destination = render.FractionalRect.fromRect(destination),
                .filter = self.filter,
            });
            try frame.end();
        }
    }

    /// Copy the final GPU image for the independent comparison.
    pub fn capture(self: Drawing) !void {
        if (use_gpu) try self.owner.readback(self.target);
    }
};

fn sourceView(words: []const u32) !render.PixelView {
    const bytes = std.mem.sliceAsBytes(words);
    return render.PixelView.init(bytes, .{
        .extent = texture_extent,
        .stride_bytes = texture_extent.width * 4,
        .max_bytes = bytes.len,
        .format = .xrgb8888,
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
        'n', 'u', 'l', 'b' => .{ .width = 720, .height = 520 },
        'N', 'U', 'L', 'B' => .{ .width = 3840, .height = 2160 },
        else => return error.Workload,
    };
    const rounds: usize = if (extent.width == 720) 100 else 30;
    const update = command == 'u' or command == 'U' or command == 'b' or command == 'B';
    const filter: render.Filter = if (command == 'l' or command == 'L' or command == 'b' or command == 'B') .linear else .nearest;
    {
        const allocator = tracker.allocator();
        const pixels = try allocator.alloc(u8, @as(usize, extent.width) * extent.height * 4);
        defer allocator.free(pixels);
        @memset(pixels, 0);
        const source = try allocator.alloc(u32, texture_extent.width * texture_extent.height);
        defer allocator.free(source);
        generate(source, 0);
        const target = try render.Target.init(pixels, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = @as(usize, extent.width) * 4, .max_bytes = pixels.len });
        const owner = if (use_gpu)
            try vulkan.Offscreen.init(allocator, .{
                .extent = extent,
                .texture_extent = texture_extent,
                .max_allocation_bytes = 128 * 1024 * 1024,
                .max_commands = 1,
            })
        else
            try render.Renderer.init(allocator, .{ .limits = .{
                .max_textures = 1,
                .max_texture_bytes = texture_extent.width * texture_extent.height * 4,
                .max_total_texture_bytes = texture_extent.width * texture_extent.height * 4,
            } });
        defer if (use_gpu) owner.deinit() catch |err| std.debug.panic("GPU retirement: {t}", .{err}) else owner.deinit();
        const texture = if (use_gpu) blk: {
            try owner.updateTexture(.{ .x = 0, .y = 0 }, try sourceView(source));
            const info = owner.info();
            std.debug.print("Vulkan allocations target={d} texture={d} transfer={d}\n", .{ info.image_bytes, info.texture_bytes, info.transfer_bytes });
            break :blk {};
        } else try owner.createTexture(try sourceView(source));
        try harness.measure(Drawing, &tracker, pixels, rounds, .{
            .owner = owner,
            .texture = texture,
            .target = target,
            .source = source,
            .update = update,
            .filter = filter,
        });
    }
    try harness.stage("released", &tracker, 0);
    if (try harness.readByte() != 'q') return error.Protocol;
}
