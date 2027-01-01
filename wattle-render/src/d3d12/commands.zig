//! Bounded ordered frame records and tile-reference preparation. Only CPU
//! geometry owns projection and Q16 source coordinates.
const std = @import("std");
const render = @import("wattle_render");
const driver = @import("device.zig");
const texture = @import("textures.zig");
const upload = @import("upload.zig");

/// A rejected record must leave all three inventories unchanged.
pub const Error = render.Error || upload.Error || std.mem.Allocator.Error || error{
    CommandBudget,
    MappingBudget,
    TileBudget,
    UnsupportedClip,
};

const tile_side = 32;
const Format = enum(u32) { fill, alpha8, rgba8, xrgb8888, argb8888_premultiplied };

/// Exact shader ABI, four-word groups followed by two sample parameters.
pub const Record = extern struct {
    rect: [4]u32,
    source: [4]u32 = @splat(0), // byte offset, packed stride, format, ink
    axes: [4]u32 = @splat(0), // x/y table offsets, crop width/height
    opacity: u32 = 255,
    linear: u32 = 0,
};

/// Shader root constants describing one immutable submitted upload.
pub const Binding = extern struct {
    clear: u32,
    tile_columns: u32,
    tiles_offset: u32,
    references_offset: u32,
    axes_offset: u32,
};

comptime {
    std.debug.assert(@sizeOf(Record) == 56);
    std.debug.assert(@offsetOf(Record, "source") == 16);
    std.debug.assert(@offsetOf(Record, "axes") == 32);
    std.debug.assert(@offsetOf(Record, "opacity") == 48);
    std.debug.assert(@sizeOf(Binding) == 20);
}

const Command = struct { record: Record, texture_id: ?render.Texture = null };
const Tile = struct { cursor: u32 = 0, count: u32 = 0 };

/// One recording's exact admitted inventory.
pub const Recording = struct {
    commands: usize = 0,
    coordinates: usize = 0,
    references: u32 = 0,
    samples: u32 = 0,
};

/// CPU scratch is shared by the one recording. Each target owns the
/// immutable uploaded command bytes until its own fence.
pub const Scratch = struct {
    records: []Command,
    coordinates: []u32,
    tiles: []Tile = &.{},
    max_references: u32,

    /// Reserve explicit record and coordinate metadata. Tile scratch grows
    /// only to the extent of actual targets.
    pub fn init(allocator: std.mem.Allocator, commands: u32, coordinates: u32, references: u32) std.mem.Allocator.Error!Scratch {
        const records = try allocator.alloc(Command, commands);
        errdefer allocator.free(records);
        return .{
            .records = records,
            .coordinates = try allocator.alloc(u32, coordinates),
            .max_references = references,
        };
    }

    /// Retire CPU preparation storage.
    pub fn deinit(self: Scratch, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        allocator.free(self.coordinates);
        allocator.free(self.tiles);
    }

    fn check(self: *const Scratch, recording: Recording, rect: render.Rect, coordinates: usize) Error!u32 {
        if (recording.commands == self.records.len) return error.CommandBudget;
        if (coordinates > self.coordinates.len - recording.coordinates) return error.MappingBudget;
        const range = TileRange.fromRect(rect);
        const references = (range.right - range.left) * (range.bottom - range.top);
        if (references > self.max_references - recording.references) return error.TileBudget;
        return references;
    }

    /// Append a projected, nonempty opaque rectangle.
    pub fn fill(self: *Scratch, recording: *Recording, visible: render.Rect, color: render.Rgb) Error!void {
        const references = try self.check(recording.*, visible, 0);
        self.records[recording.commands] = .{ .record = .{ .rect = rectangle(visible), .source = .{ 0, 0, @backingInt(Format.fill), color.word() } } };
        recording.commands += 1;
        recording.references += references;
    }

    /// Append a checked sample using the original translated destination and
    /// exact CPU Q16 inverse mapping, including clipped/fractional draws.
    pub fn sample(self: *Scratch, recording: *Recording, handle: render.Texture, source: *const texture.Texture, crop: render.Rect, projection: render.SamplingProjection, options: render.Sample, tint: render.Rgb) Error!void {
        if (options.rounded_clip != null) return error.UnsupportedClip;
        if (options.opacity == 0) return;
        const visible = projection.visible;
        const count = @as(usize, visible.width) + visible.height;
        const references = try self.check(recording.*, visible, count);
        const mapping = render.sampling_mapping.Mapping.init(projection.viewport, projection.absolute, crop);
        const x = recording.coordinates;
        const y = x + visible.width;
        mapping.horizontal.writeCoordinates(@intCast(visible.x - projection.viewport.physical.x), self.coordinates[x..y]);
        mapping.vertical.writeCoordinates(@intCast(visible.y - projection.viewport.physical.y), self.coordinates[y..][0..visible.height]);
        const offset = source.offset + @as(u64, @intCast(crop.y)) * source.stride() + @as(u64, @intCast(crop.x)) * source.format.bytesPerPixel();
        const format: Format = switch (source.format) {
            .alpha8 => .alpha8,
            .rgba8 => .rgba8,
            .xrgb8888 => .xrgb8888,
            .argb8888_premultiplied => .argb8888_premultiplied,
        };
        self.records[recording.commands] = .{
            .texture_id = handle,
            .record = .{
                .rect = rectangle(visible),
                .source = .{ @intCast(offset), source.stride(), @backingInt(format), tint.word() },
                .axes = .{ @intCast(x), @intCast(y), crop.width, crop.height },
                .opacity = options.opacity,
                .linear = @intFromBool(options.filter == .linear),
            },
        };
        recording.commands += 1;
        recording.coordinates += count;
        recording.references += references;
        recording.samples += 1;
    }

    /// Mark exact retained resources once execution has consumed the recording.
    pub fn markUsed(self: *Scratch, recording: Recording, pool: *texture.Pool, serial: u64) void {
        for (self.records[0..recording.commands]) |command| {
            if (command.texture_id) |handle| pool.used(handle, serial);
        }
    }

    /// Prepare one immutable frame payload. All allocation admission occurs
    /// before writing. The target is idle; a failed grow leaves no GPU borrow.
    pub fn prepare(self: *Scratch, allocator: std.mem.Allocator, device: *driver.Device, buffer: *?upload.Upload, extent: render.Extent, recording: Recording, clear: render.Rgb, limit: u64) Error!Binding {
        std.debug.assert(recording.commands != 0);
        const columns = tileCount(extent.width);
        const count = @as(usize, columns) * tileCount(extent.height);
        const axes_offset = recording.commands * @sizeOf(Record);
        const tiles_offset = axes_offset + recording.coordinates * @sizeOf(u32);
        const references_offset = tiles_offset + count * 8;
        const bytes = references_offset + @as(usize, recording.references) * 4;
        if (bytes > limit or bytes > std.math.maxInt(u32)) return error.UploadBudget;
        if (count > self.tiles.len) self.tiles = try allocator.realloc(self.tiles, count);
        if (buffer.* == null or buffer.*.?.bytes.len < bytes) {
            if (buffer.*) |old| old.deinit();
            buffer.* = null;
            const capacity = std.mem.alignForward(u64, bytes, 65536);
            buffer.* = try upload.Upload.init(device, capacity, limit);
        }
        const storage = buffer.*.?.bytes[0..bytes];
        const tiles = self.tiles[0..count];
        @memset(tiles, .{});
        for (self.records[0..recording.commands]) |command| {
            const range = TileRange.fromWords(command.record.rect);
            for (range.top..range.bottom) |row| {
                for (range.left..range.right) |column| tiles[row * columns + column].count += 1;
            }
        }
        var prefix: u32 = 0;
        for (tiles, 0..) |*tile, index| {
            const offset = tiles_offset + index * 8;
            std.mem.writeInt(u32, storage[offset..][0..4], prefix, .little);
            std.mem.writeInt(u32, storage[offset + 4 ..][0..4], tile.count, .little);
            tile.cursor = prefix;
            prefix += tile.count;
        }
        std.debug.assert(prefix == recording.references);
        for (self.records[0..recording.commands], 0..) |command, index| {
            @memcpy(storage[index * @sizeOf(Record) ..][0..@sizeOf(Record)], std.mem.asBytes(&command.record));
            const range = TileRange.fromWords(command.record.rect);
            for (range.top..range.bottom) |row| {
                for (range.left..range.right) |column| {
                    const tile = &tiles[row * columns + column];
                    const offset = references_offset + @as(usize, tile.cursor) * 4;
                    std.mem.writeInt(u32, storage[offset..][0..4], @intCast(index), .little);
                    tile.cursor += 1;
                }
            }
        }
        @memcpy(storage[axes_offset..tiles_offset], std.mem.sliceAsBytes(self.coordinates[0..recording.coordinates]));
        return .{
            .clear = clear.word(),
            .tile_columns = columns,
            .tiles_offset = @intCast(tiles_offset),
            .references_offset = @intCast(references_offset),
            .axes_offset = @intCast(axes_offset),
        };
    }
};

fn rectangle(rect: render.Rect) [4]u32 {
    std.debug.assert(rect.x >= 0 and rect.y >= 0 and rect.width > 0 and rect.height > 0);
    return .{ @intCast(rect.x), @intCast(rect.y), rect.width, rect.height };
}

fn tileCount(pixels: u32) u32 {
    return (pixels + tile_side - 1) / tile_side;
}

const TileRange = struct {
    left: u32,
    top: u32,
    right: u32,
    bottom: u32,

    fn fromRect(rect: render.Rect) TileRange {
        return fromWords(rectangle(rect));
    }

    fn fromWords(rect: [4]u32) TileRange {
        return .{
            .left = rect[0] / tile_side,
            .top = rect[1] / tile_side,
            .right = tileCount(rect[0] + rect[2]),
            .bottom = tileCount(rect[1] + rect[3]),
        };
    }
};
