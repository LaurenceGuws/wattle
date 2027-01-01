//! Shared lazy upload arena for retained textures. No committed resource per
//! glyph. Exact live spans are owned by the existing generational registry.
const std = @import("std");
const render = @import("wattle_render");
const driver = @import("device.zig");
const upload = @import("upload.zig");

/// Texture limits, format and explicit busy-range admission.
pub const Error = render.Error || upload.Error || std.mem.Allocator.Error || error{ InvalidLimits, TextureBusy, TexturesLive };

/// One live texture has a tightly packed suballocation, not a separate heap.
pub const Texture = struct {
    generation: u64,
    extent: render.Extent,
    format: render.PixelFormat,
    offset: u64,
    bytes: u64,
    reserved: u64,
    last_use: u64 = 0,
    retired: bool = false,

    /// Exact tightly packed byte pitch.
    pub fn stride(self: Texture) u32 {
        return @intCast(@as(usize, self.extent.width) * self.format.bytesPerPixel());
    }
};

const Table = render.texture_registry.Table(Texture);
const Span = render.byte_spans.Span;
const heap_alignment = 65536;

/// One owner and bounded spatial inventory for all retained textures.
pub const Pool = struct {
    table: Table,
    spans: []Span,
    count: usize = 0,
    retired: usize = 0,
    limits: render.Limits,
    capacity: u64,
    buffer: ?upload.Upload = null,
    usage: render.Usage = .{ .textures = 0, .texture_bytes = 0 },

    /// Reserve metadata only. The allocation itself is lazy.
    pub fn init(allocator: std.mem.Allocator, limits: render.Limits) Error!Pool {
        if (limits.max_textures > 65535 or limits.max_total_texture_bytes > 256 * 1024 * 1024 or
            limits.max_texture_bytes > limits.max_total_texture_bytes) return error.InvalidLimits;
        if (limits.max_textures == 0 and (limits.max_texture_bytes != 0 or limits.max_total_texture_bytes != 0)) return error.InvalidLimits;
        if (limits.max_textures != 0 and (limits.max_texture_bytes == 0 or limits.max_total_texture_bytes < heap_alignment)) return error.InvalidLimits;
        const table = try Table.init(allocator, limits.max_textures);
        errdefer table.deinit(allocator);
        const spans = try allocator.alloc(Span, limits.max_textures);
        return .{
            .table = table,
            .spans = spans,
            .limits = limits,
            .capacity = std.mem.alignBackward(u64, limits.max_total_texture_bytes, heap_alignment),
        };
    }

    /// All textures must already be retired through their exact handles.
    pub fn deinit(self: Pool, allocator: std.mem.Allocator) void {
        std.debug.assert(self.count == 0 and self.retired == 0 and self.buffer == null and self.usage.textures == 0);
        self.table.deinit(allocator);
        allocator.free(self.spans);
    }

    /// Resolve a live retained texture.
    pub fn lookup(self: *Pool, handle: render.Texture) Error!*Texture {
        const texture = try self.table.lookup(handle);
        if (texture.retired) return error.StaleTexture;
        return texture;
    }

    /// Admit the packed payload, then publish its exact occurrence.
    pub fn create(self: *Pool, device: *driver.Device, source: render.PixelView) Error!render.Texture {
        try source.validate();
        if (source.extent.width > 8192 or source.extent.height > 8192) return error.InvalidExtent;
        if (device.lost()) return error.DeviceLost;
        const handle = try self.table.next();
        const stride = @as(u64, source.extent.width) * source.format.bytesPerPixel();
        const bytes = stride * source.extent.height;
        const reserved = std.mem.alignForward(u64, bytes, 4);
        if (bytes > self.limits.max_texture_bytes or bytes > self.limits.max_total_texture_bytes - self.usage.texture_bytes) return error.TextureBudget;
        const offset = render.byte_spans.reserve(self.spans, &self.count, self.capacity, reserved, 4) catch return error.TextureBudget;
        errdefer self.releaseSpan(offset, reserved);
        if (self.buffer == null) self.buffer = try upload.Upload.init(device, self.capacity, self.limits.max_total_texture_bytes);
        const texture: Texture = .{ .generation = handle.generation, .extent = source.extent, .format = source.format, .offset = offset, .bytes = bytes, .reserved = reserved };
        const storage = self.buffer.?.bytes[@intCast(offset)..][0..@intCast(reserved)];
        @memset(storage[@intCast(bytes)..], 0);
        writeRows(storage, texture.stride(), .{ .x = 0, .y = 0 }, source);
        self.table.insert(handle, texture);
        self.usage.textures += 1;
        self.usage.texture_bytes += @intCast(bytes);
        return handle;
    }

    /// Update only a completed texture's contained subregion.
    pub fn update(self: *Pool, device: *driver.Device, handle: render.Texture, origin: render.Offset, source: render.PixelView) Error!void {
        const texture = try self.lookup(handle);
        try source.validate();
        if (source.format != texture.format) return error.FormatMismatch;
        if (@as(u64, origin.x) + source.extent.width > texture.extent.width or @as(u64, origin.y) + source.extent.height > texture.extent.height) return error.InvalidSourceRegion;
        if (device.lost()) return error.DeviceLost;
        if (!device.completed(texture.last_use)) return error.TextureBusy;
        const storage = self.buffer.?.bytes[@intCast(texture.offset)..][0..@intCast(texture.reserved)];
        if (render.spansOverlap(storage, source.pixels[0 .. source.stride_bytes * source.extent.height])) return error.AliasedStorage;
        writeRows(storage, texture.stride(), origin, source);
    }

    /// Revoke the occurrence immediately. A recording may already refer to
    /// its span, so physical retirement is deferred until recording closes
    /// and the exact last GPU use completes.
    pub fn destroy(self: *Pool, device: *driver.Device, handle: render.Texture, recording: bool) Error!void {
        const texture = try self.lookup(handle);
        texture.retired = true;
        self.retired += 1;
        if (!recording) self.reap(device);
    }

    /// Retire only with no active recording. Observe one queue fence for
    /// the bounded inventory; later submissions cannot alter earlier completion.
    pub fn reap(self: *Pool, device: *driver.Device) void {
        if (self.retired == 0) return;
        const completed = device.completedValue();
        const lost = device.lost();
        for (self.table.slots, 0..) |slot, index| {
            const texture = slot orelse continue;
            if (!texture.retired or (!lost and (completed == std.math.maxInt(u64) or texture.last_use > completed))) continue;
            self.releaseSpan(texture.offset, texture.reserved);
            self.usage.textures -= 1;
            self.usage.texture_bytes -= @intCast(texture.bytes);
            self.retired -= 1;
            self.table.remove(.{ .owner_identity = self.table.identity, .slot = @intCast(index), .generation = texture.generation });
        }
        if (self.count == 0) {
            self.buffer.?.deinit();
            self.buffer = null;
        }
    }

    /// Record actual submitted GPU use of an admitted render command.
    pub fn used(self: *Pool, handle: render.Texture, serial: u64) void {
        // zig-audit: acknowledge catch_unreachable
        // reason: An active recording retains even revoked spans; this exact handle was admitted before revocation.
        const texture = self.table.lookup(handle) catch unreachable;
        std.debug.assert(serial >= texture.last_use);
        texture.last_use = serial;
    }

    fn releaseSpan(self: *Pool, offset: u64, bytes: u64) void {
        // zig-audit: acknowledge unreachable
        // reason: Every retained texture owns one exact reserved span.
        if (!render.byte_spans.release(self.spans, &self.count, offset, bytes)) unreachable;
    }
};

fn writeRows(storage: []u8, stride: u32, origin: render.Offset, source: render.PixelView) void {
    const pixel_bytes = source.format.bytesPerPixel();
    const row_bytes = @as(usize, source.extent.width) * pixel_bytes;
    const left = @as(usize, origin.x) * pixel_bytes;
    for (0..source.extent.height) |row| {
        const offset = (@as(usize, origin.y) + row) * stride + left;
        @memcpy(storage[offset..][0..row_bytes], source.pixels[row * source.stride_bytes ..][0..row_bytes]);
    }
}
