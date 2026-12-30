const std = @import("std");
const image = @import("root.zig");
const png_valid = @embedFile("png-valid.bin");
const png_invalid = @embedFile("png-invalid.bin");

const limits: image.Limits = .{
    .max_encoded_bytes = 64 * 1024 * 1024,
    .max_side = 16384,
    .max_pixels = 67_108_864,
    .max_output_bytes = 256 * 1024 * 1024,
    .max_allocated_bytes = 512 * 1024 * 1024,
    .max_chunks = 32768,
};

const Case = struct {
    width: u32,
    height: u32,
    encoded: []const u8,
    expected: []const u8,

    fn next(remaining: *[]const u8) ?Case {
        const data = remaining.*;
        if (data.len == 0) return null;
        const width = std.mem.readInt(u32, data[0..4], .little);
        const height = std.mem.readInt(u32, data[4..8], .little);
        const encoded_len = std.mem.readInt(u32, data[8..12], .little);
        const expected_len = std.mem.readInt(u32, data[12..16], .little);
        const end = 16 + @as(usize, encoded_len);
        remaining.* = data[end + expected_len ..];
        return .{ .width = width, .height = height, .encoded = data[16..end], .expected = data[end..][0..expected_len] };
    }
};

test "PNG legal depth/color combinations all filters Adam7 split and empty IDAT exact pixels" {
    var remaining: []const u8 = png_valid;
    var count: usize = 0;
    while (Case.next(&remaining)) |entry| {
        var result = image.decode(std.testing.allocator, .png, entry.encoded, limits) catch |err| {
            std.debug.print("fixture {d} ({d}x{d}) failed: {t}\n", .{ count, entry.width, entry.height, err });
            return err;
        };
        defer result.deinit();
        try std.testing.expectEqual(entry.width, result.width);
        try std.testing.expectEqual(entry.height, result.height);
        try std.testing.expectEqualSlices(u8, entry.expected, result.pixels);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 264), count);
}

test "PNG malformed container envelope and pixels never transfer ownership" {
    var remaining: []const u8 = png_invalid;
    var count: usize = 0;
    while (remaining.len != 0) {
        const name_len = std.mem.readInt(u32, remaining[0..4], .little);
        const size = std.mem.readInt(u32, remaining[4..8], .little);
        const name = remaining[8..][0..name_len];
        const encoded = remaining[8 + @as(usize, name_len) ..][0..size];
        remaining = remaining[8 + @as(usize, name_len) + size ..];
        const result = image.decode(std.testing.allocator, .png, encoded, limits);
        if (result) |value| {
            var owned = value;
            owned.deinit();
            std.debug.print("unexpectedly accepted {s}\n", .{name});
            return error.InvalidImage;
        } else |err| {
            try std.testing.expect(err == error.InvalidImage or err == error.UnsupportedFormat);
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 24), count);
}

fn allocationProof(allocator: std.mem.Allocator, entry: Case) !void {
    var decoded = try image.decode(allocator, .png, entry.encoded, limits);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(u8, entry.expected, decoded.pixels);
}

test "all Zig allocation failure positions unwind the complete PNG corpus" {
    var remaining: []const u8 = png_valid;
    while (Case.next(&remaining)) |entry| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProof, .{entry});
    }
}

test "limits fail explicitly and truncated input is rejected before allocation" {
    var remaining: []const u8 = png_valid;
    const entry = Case.next(&remaining).?;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    for (0..entry.encoded.len) |length| {
        try std.testing.expectError(error.InvalidImage, image.decode(failing.allocator(), .png, entry.encoded[0..length], limits));
    }
    var small = limits;
    small.max_encoded_bytes = entry.encoded.len - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .png, entry.encoded, small));
    small = limits;
    small.max_side = entry.width - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .png, entry.encoded, small));
    small = limits;
    small.max_pixels = @as(u64, entry.width) * entry.height - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .png, entry.encoded, small));
    small = limits;
    small.max_output_bytes = entry.expected.len - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .png, entry.encoded, small));
    small = limits;
    small.max_chunks = 2;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .png, entry.encoded, small));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    small = limits;
    small.max_allocated_bytes = entry.expected.len;
    try std.testing.expectError(error.LimitExceeded, image.decode(std.testing.allocator, .png, entry.encoded, small));
    try std.testing.expectError(error.OutOfMemory, image.decode(failing.allocator(), .png, entry.encoded, limits));
    try allocationProof(std.testing.allocator, entry);
}

test "PNG decoder allocation owner is independent across concurrent calls" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn run(result: *bool, entry: Case) void {
            for (0..40) |_| {
                allocationProof(std.heap.smp_allocator, entry) catch return;
            }
            result.* = true;
        }
    };
    var remaining: []const u8 = png_valid;
    const a = Case.next(&remaining).?;
    var b = a;
    while (Case.next(&remaining)) |entry| b = entry;
    var first = false;
    var second = false;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &first, a });
    Worker.run(&second, b);
    thread.join();
    try std.testing.expect(first);
    try std.testing.expect(second);
}

test "every admitted allocation budget boundary either refuses or returns exact pixels" {
    var remaining: []const u8 = png_valid;
    const entry = Case.next(&remaining).?;
    var budget = limits;
    var succeeded = false;
    // Sample below, between and above the decoder's distinct allocation
    // sizes; each rejection must unwind the complete allocation owner.
    for (0..256) |i| {
        budget.max_allocated_bytes = i * 32;
        if (image.decode(std.testing.allocator, .png, entry.encoded, budget)) |value| {
            var decoded = value;
            defer decoded.deinit();
            try std.testing.expectEqualSlices(u8, entry.expected, decoded.pixels);
            succeeded = true;
        } else |err| {
            try std.testing.expectEqual(error.LimitExceeded, err);
        }
    }
    try std.testing.expect(succeeded);
}

const JpegCase = struct {
    width: u32,
    height: u32,
    name: []const u8,
    encoded: []const u8,
    expected: []const u8,

    fn next(remaining: *[]const u8) ?JpegCase {
        const data = remaining.*;
        if (data.len == 0) return null;
        const width = std.mem.readInt(u32, data[0..4], .little);
        const height = std.mem.readInt(u32, data[4..8], .little);
        const n = std.mem.readInt(u32, data[8..12], .little);
        const m = std.mem.readInt(u32, data[12..16], .little);
        const name_len = std.mem.readInt(u32, data[16..20], .little);
        const start = 20 + @as(usize, name_len);
        const end = start + n;
        remaining.* = data[end + m ..];
        return .{ .width = width, .height = height, .name = data[20..start], .encoded = data[start..end], .expected = data[end..][0..m] };
    }
};

fn jpegAllocationProof(allocator: std.mem.Allocator, entry: JpegCase) !void {
    var decoded = try image.decode(allocator, .jpeg, entry.encoded, limits);
    defer decoded.deinit();
    try std.testing.expectEqual(entry.width, decoded.width);
    try std.testing.expectEqual(entry.height, decoded.height);
    try std.testing.expectEqual(image.PixelFormat.rgba8, decoded.format);
    try std.testing.expectEqualSlices(u8, entry.expected, decoded.pixels);
}

test "baseline progressive grayscale CMYK subsampling and restart JPEG match frozen original STB" {
    var remaining: []const u8 = @embedFile("jpeg-valid.bin");
    var count: usize = 0;
    while (JpegCase.next(&remaining)) |entry| {
        jpegAllocationProof(std.testing.allocator, entry) catch |err| {
            std.debug.print("JPEG fixture {s}: {t}\n", .{ entry.name, err });
            return err;
        };
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 20), count);
}

test "JPEG allocation failure positions unwind across corpus" {
    var remaining: []const u8 = @embedFile("jpeg-valid.bin");
    while (JpegCase.next(&remaining)) |entry| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, jpegAllocationProof, .{entry});
    }
}

test "in-place opaque conversion retains original image allocation and exact RGB matte" {
    var remaining: []const u8 = png_valid;
    while (Case.next(&remaining)) |entry| {
        var decoded = try image.decode(std.testing.allocator, .png, entry.encoded, limits);
        defer decoded.deinit();
        const original = decoded.pixels.ptr;
        try decoded.compositeXrgb(.{ .red = 13, .green = 71, .blue = 129 });
        try std.testing.expect(decoded.pixels.ptr == original);
        try std.testing.expectEqual(image.PixelFormat.xrgb8888, decoded.format);
        for (0..entry.expected.len / 4) |i| {
            const rgba = entry.expected[i * 4 ..][0..4];
            const a: u32 = rgba[3];
            const r = (@as(u32, rgba[0]) * a + 13 * (255 - a) + 127) / 255;
            const g = (@as(u32, rgba[1]) * a + 71 * (255 - a) + 127) / 255;
            const b = (@as(u32, rgba[2]) * a + 129 * (255 - a) + 127) / 255;
            try std.testing.expectEqual(r << 16 | g << 8 | b, std.mem.readInt(u32, decoded.pixels[i * 4 ..][0..4], @import("builtin").cpu.arch.endian()));
        }
        try std.testing.expectError(error.InvalidImage, decoded.compositeXrgb(.{ .red = 0, .green = 0, .blue = 0 }));
    }
}

test "JPEG rejects structural errors and incomplete entropy before ownership transfer" {
    var remaining: []const u8 = @embedFile("jpeg-invalid.bin");
    var count: usize = 0;
    while (remaining.len != 0) {
        const name_len = std.mem.readInt(u32, remaining[0..4], .little);
        const size = std.mem.readInt(u32, remaining[4..8], .little);
        const name = remaining[8..][0..name_len];
        const bytes = remaining[8 + @as(usize, name_len) ..][0..size];
        remaining = remaining[8 + @as(usize, name_len) + size ..];
        if (image.decode(std.testing.allocator, .jpeg, bytes, limits)) |value| {
            var decoded = value;
            decoded.deinit();
            std.debug.print("unexpected JPEG acceptance: {s}\n", .{name});
            return error.InvalidImage;
        } else |err| {
            if (err != error.InvalidImage and err != error.UnsupportedFormat) {
                std.debug.print("unexpected JPEG error {s}: {t}\n", .{ name, err });
                return err;
            }
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 26), count);
}

test "JPEG strict framing and caller limits reject before codec allocations" {
    var remaining: []const u8 = @embedFile("jpeg-valid.bin");
    const entry = JpegCase.next(&remaining).?;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    for (0..entry.encoded.len) |n| {
        try std.testing.expectError(error.InvalidImage, image.decode(failing.allocator(), .jpeg, entry.encoded[0..n], limits));
    }
    var small = limits;
    small.max_side = entry.width - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .jpeg, entry.encoded, small));
    small = limits;
    small.max_pixels = @as(u64, entry.width) * entry.height - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .jpeg, entry.encoded, small));
    small = limits;
    small.max_output_bytes = entry.expected.len - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .jpeg, entry.encoded, small));
    small = limits;
    small.max_chunks = 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .jpeg, entry.encoded, small));
    try std.testing.expectError(error.InvalidImage, image.decode(failing.allocator(), .png, entry.encoded, limits));
    var png_bytes: []const u8 = png_valid;
    try std.testing.expectError(error.InvalidImage, image.decode(failing.allocator(), .jpeg, Case.next(&png_bytes).?.encoded, limits));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expectError(error.OutOfMemory, image.decode(failing.allocator(), .jpeg, entry.encoded, limits));
    small = limits;
    small.max_allocated_bytes = entry.expected.len;
    try std.testing.expectError(error.LimitExceeded, image.decode(std.testing.allocator, .jpeg, entry.encoded, small));
}

test "opaque JPEG in-place normalization matches original wallpaper RGB" {
    var remaining: []const u8 = @embedFile("jpeg-valid.bin");
    while (JpegCase.next(&remaining)) |entry| {
        var decoded = try image.decode(std.testing.allocator, .jpeg, entry.encoded, limits);
        defer decoded.deinit();
        const original = decoded.pixels.ptr;
        try decoded.compositeXrgb(.{ .red = 0, .green = 0, .blue = 0 });
        try std.testing.expect(decoded.pixels.ptr == original);
        for (0..entry.expected.len / 4) |i| {
            const src = entry.expected[i * 4 ..][0..4];
            const expected = @as(u32, src[0]) << 16 | @as(u32, src[1]) << 8 | src[2];
            try std.testing.expectEqual(expected, std.mem.readInt(u32, decoded.pixels[i * 4 ..][0..4], @import("builtin").cpu.arch.endian()));
        }
    }
}

fn rasterAllocationProof(allocator: std.mem.Allocator, format: image.Format, entry: Case) !void {
    var result = try image.decode(allocator, format, entry.encoded, limits);
    defer result.deinit();
    try std.testing.expectEqual(entry.width, result.width);
    try std.testing.expectEqual(entry.height, result.height);
    try std.testing.expectEqualSlices(u8, entry.expected, result.pixels);
}

fn rasterCorpus(format: image.Format, bytes: []const u8, expected_count: usize) !void {
    var remaining = bytes;
    var count: usize = 0;
    while (Case.next(&remaining)) |entry| {
        rasterAllocationProof(std.testing.allocator, format, entry) catch |err| {
            std.debug.print("{t} fixture {d}: {t}\n", .{ format, count, err });
            return err;
        };
        try std.testing.checkAllAllocationFailures(std.testing.allocator, rasterAllocationProof, .{ format, entry });
        count += 1;
    }
    try std.testing.expectEqual(expected_count, count);
}

test "BMP indexed direct colour top-down CORE INFO V3 V4 V5 and bitfields exact pixels" {
    try rasterCorpus(.bmp, @embedFile("bmp-valid.bin"), 146);
}

test "TGA raw and RLE, palette origins, alpha and four orientations exact pixels" {
    try rasterCorpus(.tga, @embedFile("tga-valid.bin"), 165);
}

fn rasterNegative(format: image.Format, bytes: []const u8, expected_count: usize) !void {
    var remaining = bytes;
    var count: usize = 0;
    while (remaining.len != 0) {
        const name_len = std.mem.readInt(u32, remaining[0..4], .little);
        const size = std.mem.readInt(u32, remaining[4..8], .little);
        const name = remaining[8..][0..name_len];
        const encoded = remaining[8 + @as(usize, name_len) ..][0..size];
        remaining = remaining[8 + @as(usize, name_len) + size ..];
        if (image.decode(std.testing.allocator, format, encoded, limits)) |value| {
            var result = value;
            result.deinit();
            std.debug.print("unexpected {t} acceptance: {s}\n", .{ format, name });
            return error.InvalidImage;
        } else |err| try std.testing.expect(err == error.InvalidImage or err == error.UnsupportedFormat);
        count += 1;
    }
    try std.testing.expectEqual(expected_count, count);
}

test "BMP rejects malformed geometry palette masks and framing" {
    try rasterNegative(.bmp, @embedFile("bmp-invalid.bin"), 26);
}

test "TGA rejects malformed framing, palette indices, packets and unsupported attributes" {
    try rasterNegative(.tga, @embedFile("tga-invalid.bin"), 26);
}

fn rasterLimits(format: image.Format, bytes: []const u8) !void {
    var remaining = bytes;
    const entry = Case.next(&remaining).?;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    for (0..entry.encoded.len) |length| {
        try std.testing.expectError(error.InvalidImage, image.decode(failing.allocator(), format, entry.encoded[0..length], limits));
    }
    var small = limits;
    small.max_encoded_bytes = entry.encoded.len - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), format, entry.encoded, small));
    small = limits;
    small.max_side = entry.width - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), format, entry.encoded, small));
    small = limits;
    small.max_pixels = @as(u64, entry.width) * entry.height - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), format, entry.encoded, small));
    small = limits;
    small.max_output_bytes = entry.expected.len - 1;
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), format, entry.encoded, small));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expectError(error.OutOfMemory, image.decode(failing.allocator(), format, entry.encoded, limits));
    small = limits;
    small.max_allocated_bytes = entry.expected.len;
    try std.testing.expectError(error.LimitExceeded, image.decode(std.testing.allocator, format, entry.encoded, small));
}

test "BMP truncation and shared limits refuse without allocation" {
    try rasterLimits(.bmp, @embedFile("bmp-valid.bin"));
}

test "TGA truncation and shared limits refuse without allocation" {
    try rasterLimits(.tga, @embedFile("tga-valid.bin"));
    var remaining: []const u8 = @embedFile("tga-valid.bin");
    while (Case.next(&remaining)) |entry| {
        if (entry.encoded[2] >= 9) {
            var small = limits;
            small.max_chunks = 0;
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
            try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .tga, entry.encoded, small));
            try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
            return;
        }
    }
    return error.InvalidImage;
}

fn rasterMutation(format: image.Format, corpus: []const u8, count: usize, seed: u64) !void {
    var remaining = corpus;
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    var decoded_count: usize = 0;
    var refused_count: usize = 0;
    while (Case.next(&remaining)) |entry| {
        const bytes = try std.testing.allocator.dupe(u8, entry.encoded);
        defer std.testing.allocator.free(bytes);
        for (0..128) |iteration| {
            @memcpy(bytes, entry.encoded);
            const offset = if (iteration % 2 == 0) random.uintLessThan(usize, @min(bytes.len, 138)) else random.uintLessThan(usize, bytes.len);
            bytes[offset] ^= @as(u8, 1) << random.int(u3);
            var constrained = limits;
            constrained.max_allocated_bytes = 64 * 1024;
            if (image.decode(std.testing.allocator, format, bytes, constrained)) |value| {
                var result = value;
                defer result.deinit();
                try std.testing.expectEqual(@as(usize, result.width) * result.height * 4, result.pixels.len);
                decoded_count += 1;
            } else |err| {
                try std.testing.expect(err == error.InvalidImage or err == error.UnsupportedFormat or err == error.LimitExceeded);
                refused_count += 1;
            }
        }
    }
    try std.testing.expect(decoded_count > 0 and refused_count > 0);
    try std.testing.expectEqual(count * 128, decoded_count + refused_count);
}

test "BMP bounded header and payload mutation sweep" {
    try rasterMutation(.bmp, @embedFile("bmp-valid.bin"), 146, 0x424d504641);
}

test "TGA bounded header and payload mutation sweep" {
    try rasterMutation(.tga, @embedFile("tga-valid.bin"), 165, 0x5447414641);
}

test "binary PGM and PPM exact Maxval normalization and big-endian samples" {
    try rasterCorpus(.pnm, @embedFile("pnm-valid.bin"), 140);
}

test "PNM rejects malformed header, sample range, unsupported kinds and extra images" {
    try rasterNegative(.pnm, @embedFile("pnm-invalid.bin"), 26);
}

test "PNM truncation and shared limits refuse without allocation" {
    try rasterLimits(.pnm, @embedFile("pnm-valid.bin"));
}

test "PNM bounded header and payload mutation sweep" {
    try rasterMutation(.pnm, @embedFile("pnm-valid.bin"), 140, 0x504e4d4641);
}

test "GIF first frame exact palette, transparency, interlace, offsets and bounded full dictionary" {
    try rasterCorpus(.gif, @embedFile("gif-valid.bin"), 139);
}

test "GIF refuses malformed framing, palette and first-frame LZW" {
    try rasterNegative(.gif, @embedFile("gif-invalid.bin"), 34);
}

test "GIF truncation and shared limits refuse before allocation" {
    try rasterLimits(.gif, @embedFile("gif-valid.bin"));
    var remaining: []const u8 = @embedFile("gif-valid.bin");
    const entry = Case.next(&remaining).?;
    var small = limits;
    small.max_chunks = 0;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.LimitExceeded, image.decode(failing.allocator(), .gif, entry.encoded, small));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "GIF bounded header and payload mutation sweep" {
    try rasterMutation(.gif, @embedFile("gif-valid.bin"), 139, 0x4749464641);
}

test "GIF first-frame-only path allocates the canvas exactly once" {
    var remaining: []const u8 = @embedFile("gif-valid.bin");
    while (Case.next(&remaining)) |entry| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
        var result = try image.decode(failing.allocator(), .gif, entry.encoded, limits);
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), failing.alloc_index);
        try std.testing.expectEqualSlices(u8, entry.expected, result.pixels);
    }
}

test "opaque group conversion and every mixed-alpha lane preserve the scalar matte oracle" {
    const allocator = std.testing.allocator;
    const matte: image.Matte = .{ .red = 13, .green = 71, .blue = 129 };
    const endian = @import("builtin").cpu.arch.endian();
    for (1..25) |count| {
        const storage = try allocator.alignedAlloc(u8, .fromByteUnits(16), count * 4);
        var decoded: image.Image = .{
            .width = @intCast(count),
            .height = 1,
            .pixels = storage,
            .allocator = allocator,
            .storage = storage,
        };
        defer decoded.deinit();
        var expected: [24 * 4]u8 = undefined;
        // One non-opaque sample at each possible position, including
        // each vector boundary and tail. The final case is fully opaque.
        for (0..count + 1) |mixed| {
            for (0..256) |alpha| {
                decoded.format = .rgba8;
                for (0..count) |i| {
                    const sample = [4]u8{ @truncate(i * 31 + 17), @truncate(i * 73 + 29), @truncate(i * 113 + 43), if (i == mixed) @intCast(alpha) else 255 };
                    storage[i * 4 ..][0..4].* = sample;
                    const a: u32 = sample[3];
                    const r = (@as(u32, sample[0]) * a + @as(u32, matte.red) * (255 - a) + 127) / 255;
                    const g = (@as(u32, sample[1]) * a + @as(u32, matte.green) * (255 - a) + 127) / 255;
                    const b = (@as(u32, sample[2]) * a + @as(u32, matte.blue) * (255 - a) + 127) / 255;
                    std.mem.writeInt(u32, expected[i * 4 ..][0..4], r << 16 | g << 8 | b, endian);
                }
                try decoded.compositeXrgb(matte);
                try std.testing.expectEqual(image.PixelFormat.xrgb8888, decoded.format);
                try std.testing.expect(decoded.pixels.ptr == storage.ptr);
                try std.testing.expectEqualSlices(u8, expected[0 .. count * 4], decoded.pixels);
            }
        }
    }
}
