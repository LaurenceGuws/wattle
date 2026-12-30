//! Matched retained, full-update and coverage-mask workloads. Only the
//! backend differs; final GPU capture is outside measured work.
const std = @import("std");
const render = @import("wattle_render");
const harness = @import("harness");
const use_gpu = @import("selection").gpu;
const compute = @import("selection").compute;
const vulkan = if (use_gpu) @import("vulkan") else struct {};
const texture_extent: render.Extent = .{ .width = 320, .height = 180 };
const Owner = if (use_gpu) *vulkan.Offscreen else *render.Renderer;
const LogicalDestination = if (use_gpu) vulkan.LogicalDestination else struct {
    geometry: render.Geometry,
    rect: render.FractionalRect,
};
const Destination = if (use_gpu) vulkan.Destination else union(enum) {
    physical: render.Rect,
    logical: *const LogicalDestination,
};
const Sample = if (use_gpu) vulkan.Sample else struct {
    texture: render.Texture,
    source: render.Rect,
    destination: Destination,
    filter: render.Filter,
    opacity: u8,
    tint: render.Rgb,
};
const Fill = if (use_gpu) vulkan.Fill else struct {
    rect: render.FractionalRect,
    color: render.Rgb,
};
const Command = if (use_gpu) vulkan.Command else union(enum) {
    fill: Fill,
    sample: Sample,
};
const glyph_count = 192;
const mixed_count = glyph_count + 2;
const Resource = struct {
    handle: render.Texture,
    extent: render.Extent,
    format: render.PixelFormat,
};
const ink: render.Rgb = .{ .red = 16, .green = 32, .blue = 64 };

const Drawing = struct {
    owner: Owner,
    resources: []const Resource,
    target: render.Target,
    source: []u32,
    update: bool,
    filter: render.Filter,
    format: render.PixelFormat,
    dose: u32,
    viewport: ?render.Viewport,
    destinations: []LogicalDestination,
    commands: []Command,
    ordered: bool,

    /// Identical retained logical texture payload in both lanes.
    pub fn payload(self: Drawing) ?usize {
        var bytes: usize = 0;
        for (self.resources) |resource| {
            bytes += @as(usize, resource.extent.width) * resource.extent.height * resource.format.bytesPerPixel();
        }
        return bytes;
    }

    /// One complete synchronous frame, with optional full texture update.
    pub fn draw(self: Drawing, iteration: usize) !void {
        if (self.update) {
            generate(self.source, iteration);
            try self.owner.updateTexture(self.resources[0].handle, .{ .x = 0, .y = 0 }, try sourceView(self.source, self.format));
        }
        const extent: render.Extent = .{ .width = self.target.width_px, .height = self.target.height_px };
        // Both lanes construct exactly the same finite scene. Mask cells
        // are 16x24, placed on an 18x26 grid, with every fourth draw
        // shifted onto the preceding cell to exercise overlapping writes.
        const geometry: ?render.Geometry = if (self.viewport) |viewport| try render.Geometry.root(extent, viewport) else null;
        var used: usize = 0;
        for (0..self.dose) |index| {
            var sample: Sample = undefined;
            if (self.format != .alpha8 and (self.resources.len == 1 or index == 0)) {
                sample = .{
                    .texture = self.resources[0].handle,
                    .source = texture_extent.bounds(),
                    .destination = .{ .physical = extent.bounds() },
                    .filter = self.filter,
                    .opacity = if (self.format == .rgba8) 211 else 255,
                    .tint = ink,
                };
            } else {
                const columns = @max(1, extent.width / 18);
                const rows = @max(1, extent.height / 26);
                const cell: u32 = @intCast((index - @intFromBool(index % 4 == 3) + iteration) % (@as(usize, columns) * rows));
                const resource = if (self.resources.len == 1) self.resources[0] else self.resources[if (index % 9 == 0) 1 else 2 + (index + iteration) % glyph_count];
                const crop: render.Rect = if (self.resources.len == 1) .{
                    .x = @intCast(index * 13 % (texture_extent.width - 8)),
                    .y = @intCast(index * 17 % (texture_extent.height - 12)),
                    .width = 8,
                    .height = 12,
                } else resource.extent.bounds();
                sample = .{
                    .texture = resource.handle,
                    .source = crop,
                    .destination = .{ .physical = .{ .x = @intCast(cell % columns * 18), .y = @intCast(cell / columns * 26), .width = 16, .height = 24 } },
                    .filter = self.filter,
                    .opacity = @intCast(96 + index % 160),
                    .tint = .{ .red = @truncate(index * 73), .green = @truncate(index * 41 + 93), .blue = @truncate(index * 11 + 157) },
                };
            }
            if (geometry) |logical_geometry| {
                const physical = render.FractionalRect.fromRect(sample.destination.physical);
                const destination = &self.destinations[index];
                destination.* = .{
                    .geometry = logical_geometry,
                    .rect = if (index == 0) render.FractionalRect.fromRect(logical_geometry.viewport.logical.bounds()) else .{
                        .x = physical.x * 0.8 + 0.125,
                        .y = physical.y * 0.8 - 0.125,
                        .width = physical.width * 0.8,
                        .height = physical.height * 0.8,
                    },
                };
                sample.destination = .{ .logical = destination };
                if (self.ordered and index % 8 == 3) {
                    // Every eighth overlay first paints a partial opaque
                    // backing. This overlaps the preceding and following
                    // sampled draw, so it cannot be hoisted or reordered.
                    var fill_rect = destination.rect;
                    fill_rect.width *= 0.75;
                    fill_rect.height *= 0.75;
                    const color: render.Rgb = .{ .red = @truncate(index * 17), .green = 47, .blue = 79 };
                    const fill: Fill = if (use_gpu) .{
                        .rect = (try logical_geometry.project(extent, fill_rect)) orelse .{ .x = 0, .y = 0, .width = 0, .height = 0 },
                        .color = color,
                    } else .{ .rect = fill_rect, .color = color };
                    self.commands[used] = .{ .fill = fill };
                    used += 1;
                }
            }
            self.commands[used] = .{ .sample = sample };
            used += 1;
        }
        std.debug.assert(used == self.commands.len);
        if (use_gpu) {
            try self.owner.draw(ink, self.commands);
        } else {
            const frame = try self.owner.begin(self.target, self.viewport);
            errdefer frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
            try frame.clear(ink);
            const canvas = try frame.canvas();
            for (self.commands) |command| {
                if (command == .fill) {
                    try canvas.fillFractionalRect(command.fill.rect, command.fill.color);
                    continue;
                }
                const sample = command.sample;
                const options: render.Sample = .{
                    .source = sample.source,
                    .destination = switch (sample.destination) {
                        .physical => |physical| render.FractionalRect.fromRect(physical),
                        .logical => |logical| logical.rect,
                    },
                    .filter = sample.filter,
                    .opacity = sample.opacity,
                };
                // This diagnostic constructs its resources in slot order.
                const resource = self.resources[sample.texture.slot];
                std.debug.assert(std.meta.eql(resource.handle, sample.texture));
                if (resource.format == .alpha8) try canvas.drawTextureMask(sample.texture, options, sample.tint) else try canvas.drawTexture(sample.texture, options);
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
        'n', 'u', 'l', 'b', 'a', 'v', 'm', 't', 'q', 'o' => .{ .width = 720, .height = 520 },
        'N', 'U', 'L', 'B', 'A', 'V', 'M', 'T', 'Q', 'O' => .{ .width = 3840, .height = 2160 },
        else => return error.Workload,
    };
    const ordered = command == 'o' or command == 'O';
    const mapped = ordered or command == 'q' or command == 'Q';
    const mixed = mapped or command == 't' or command == 'T';
    const rounds: usize = if (extent.width == 720) 100 else 30;
    const update = mixed or command == 'u' or command == 'U' or command == 'b' or command == 'B' or command == 'v' or command == 'V';
    const format: render.PixelFormat = switch (command) {
        'a', 'A', 'v', 'V', 't', 'T', 'q', 'Q', 'o', 'O' => .rgba8,
        'm', 'M' => .alpha8,
        else => .xrgb8888,
    };
    const dose: u32 = if (format == .alpha8 or mixed)
        (if (extent.width == 720) @as(u32, 64) else 1024) + @intFromBool(mixed)
    else
        1;
    const command_count = dose + if (ordered) dose / 8 else 0;
    const resource_count: u32 = if (mixed) mixed_count else 1;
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
                .max_textures = resource_count,
                .max_texture_bytes = texture_extent.width * texture_extent.height * format.bytesPerPixel(),
                .composite = format != .xrgb8888,
                .compute_tiles = compute,
                .max_allocation_bytes = 128 * 1024 * 1024,
                .max_commands = command_count,
                .mapping_coordinates = if (mapped) 128 * 1024 else 0,
            })
        else
            try render.Renderer.init(allocator, .{ .limits = .{
                .max_textures = resource_count,
                .max_texture_bytes = texture_extent.width * texture_extent.height * format.bytesPerPixel(),
                .max_total_texture_bytes = texture_extent.width * texture_extent.height * format.bytesPerPixel() + (if (mixed) @as(usize, 32 * 32 * 4 + glyph_count * 8 * 12) else 0),
            } });
        defer if (use_gpu) owner.deinit() catch |err| std.debug.panic("GPU retirement: {t}", .{err}) else owner.deinit();
        var resources: [mixed_count]Resource = undefined;
        for (resources[0..resource_count], 0..) |*resource, index| {
            const resource_extent: render.Extent = if (index == 0) texture_extent else if (index == 1)
                .{ .width = 32, .height = 32 }
            else
                .{ .width = 8, .height = 12 };
            const resource_format: render.PixelFormat = if (index == 0) format else if (index == 1) .xrgb8888 else .alpha8;
            var scratch: [32 * 32 * 4]u8 = undefined;
            const view = if (index == 0) try sourceView(source, format) else blk: {
                const row_bytes = @as(usize, resource_extent.width) * resource_format.bytesPerPixel();
                const len = row_bytes * resource_extent.height;
                for (scratch[0..len], 0..) |*byte, offset| byte.* = @truncate(offset *% 71 +% index *% 53);
                break :blk try render.PixelView.init(scratch[0..len], .{
                    .extent = resource_extent,
                    .stride_bytes = row_bytes,
                    .max_bytes = len,
                    .format = resource_format,
                });
            };
            const handle = if (use_gpu) blk: {
                const texture = try owner.allocateTexture(resource_extent, resource_format);
                try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, view);
                break :blk texture;
            } else try owner.createTexture(view);
            std.debug.assert(handle.slot == index);
            resource.* = .{ .handle = handle, .extent = resource_extent, .format = resource_format };
        }
        if (use_gpu) {
            const info = owner.info();
            std.debug.print("Vulkan allocations target={d} texture={d} transfer={d} textures={d} payload={d}\n", .{
                info.image_bytes, info.texture_bytes, info.transfer_bytes, info.texture_count, info.texture_payload_bytes,
            });
        }
        const commands = try allocator.alloc(Command, command_count);
        defer allocator.free(commands);
        const destinations = try allocator.alloc(LogicalDestination, if (mapped) dose else 0);
        defer allocator.free(destinations);
        const viewport: ?render.Viewport = if (mapped) .{
            .logical = .{ .width = extent.width * 4 / 5, .height = extent.height * 4 / 5 },
            .physical = .{ .x = 3, .y = 5, .width = extent.width - 7, .height = extent.height - 9 },
        } else null;
        try harness.measure(Drawing, &tracker, pixels, rounds, .{
            .owner = owner,
            .resources = resources[0..resource_count],
            .target = target,
            .source = source,
            .update = update,
            .filter = filter,
            .format = format,
            .dose = dose,
            .viewport = viewport,
            .destinations = destinations,
            .commands = commands,
            .ordered = ordered,
        });
    }
    try harness.stage("released", &tracker, 0);
    if (try harness.readByte() != 'q') return error.Protocol;
}
