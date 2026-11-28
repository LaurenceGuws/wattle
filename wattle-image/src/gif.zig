//! GIF framing and logical-screen admission. Only the first image's
//! LZW stream is decoded; later image payloads are structurally skipped.
const std = @import("std");
const image = @import("root.zig");

const Reader = struct {
    rest: []const u8,
    blocks: usize = 0,
    maximum: usize,

    fn count(self: *Reader) image.Error!void {
        if (self.blocks == self.maximum) return error.LimitExceeded;
        self.blocks += 1;
    }

    fn take(self: *Reader, len: usize) image.Error![]const u8 {
        if (len > self.rest.len) return error.InvalidImage;
        const result = self.rest[0..len];
        self.rest = self.rest[len..];
        return result;
    }

    fn byte(self: *Reader) image.Error!u8 {
        return (try self.take(1))[0];
    }

    fn subblocks(self: *Reader) image.Error!bool {
        var nonempty = false;
        while (true) {
            try self.count();
            const len = try self.byte();
            if (len == 0) return nonempty;
            // zig-audit: acknowledge discard
            // reason: Validate and skip bounded compressed or extension bytes.
            _ = try self.take(len);
            nonempty = true;
        }
    }

    fn palette(self: *Reader, flags: u8) image.Error!u16 {
        if (flags & 0x80 == 0) return 0;
        const entries = @as(u16, 2) << @as(u3, @truncate(flags));
        // zig-audit: acknowledge discard
        // reason: Validate palette extent; STB owns sample reconstruction.
        _ = try self.take(@as(usize, entries) * 3);
        return entries;
    }
};

fn u16le(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

/// Bound the complete GIF block envelope before STB allocates the canvas.
/// This does not promise semantic validation of later animation payloads.
pub fn inspect(bytes: []const u8, limits: image.Limits) image.Error!image.Geometry {
    var reader: Reader = .{ .rest = bytes, .maximum = limits.max_chunks };
    const header = try reader.take(13);
    if (!std.mem.eql(u8, header[0..6], "GIF87a") and !std.mem.eql(u8, header[0..6], "GIF89a")) return error.InvalidImage;
    const geometry = try image.Geometry.init(u16le(header, 6), u16le(header, 8), limits);
    const global = try reader.palette(header[10]);
    if (global != 0 and header[11] >= global) return error.InvalidImage;
    var saw_image = false;
    var control_pending = false;
    var transparent: ?u8 = null;
    while (true) {
        try reader.count();
        switch (try reader.byte()) {
            0x3b => {
                if (!saw_image or control_pending or reader.rest.len != 0) return error.InvalidImage;
                return geometry;
            },
            0x21 => switch (try reader.byte()) {
                0xf9 => {
                    if (control_pending or try reader.byte() != 4) return error.InvalidImage;
                    const control = try reader.take(4);
                    if (control[0] & 0xe0 != 0 or (control[0] >> 2) & 7 > 3 or try reader.byte() != 0) return error.InvalidImage;
                    control_pending = true;
                    transparent = if (control[0] & 1 != 0) control[3] else null;
                },
                0xfe => {
                    // zig-audit: acknowledge discard
                    // reason: Comment payload is optional metadata.
                    _ = try reader.subblocks();
                },
                0xff => {
                    if (try reader.byte() != 11) return error.InvalidImage;
                    // zig-audit: acknowledge discard
                    // reason: Application identifier is metadata, not a pixel operation.
                    _ = try reader.take(11);
                    // zig-audit: acknowledge discard
                    // reason: Application payload is ignored, including loop count.
                    _ = try reader.subblocks();
                },
                else => return error.UnsupportedFormat,
            },
            0x2c => {
                const frame = try reader.take(9);
                const left = u16le(frame, 0);
                const top = u16le(frame, 2);
                const width = u16le(frame, 4);
                const height = u16le(frame, 6);
                if (width == 0 or height == 0 or @as(u32, left) + width > geometry.width or @as(u32, top) + height > geometry.height) return error.InvalidImage;
                if (frame[8] & 0x18 != 0) return error.InvalidImage;
                const local = try reader.palette(frame[8]);
                const active = if (local != 0) local else global;
                if (active == 0) return error.InvalidImage;
                if (transparent) |index| {
                    if (index >= active) return error.InvalidImage;
                }
                const minimum = try reader.byte();
                if (minimum < 2 or minimum > 8 or !try reader.subblocks()) return error.InvalidImage;
                saw_image = true;
                control_pending = false;
                transparent = null;
            },
            else => return error.InvalidImage,
        }
    }
}
