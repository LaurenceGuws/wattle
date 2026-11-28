const std = @import("std");
const image = @import("root.zig");
const valid = @embedFile("valid.bin");
const invalid = @embedFile("invalid.bin");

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
    var remaining: []const u8 = valid;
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
    var remaining: []const u8 = invalid;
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
    var remaining: []const u8 = valid;
    while (Case.next(&remaining)) |entry| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProof, .{entry});
    }
}

test "limits fail explicitly and truncated input is rejected before allocation" {
    var remaining: []const u8 = valid;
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
    var remaining: []const u8 = valid;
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
    var remaining: []const u8 = valid;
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
