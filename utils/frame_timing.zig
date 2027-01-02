//! Exact local trace receipt: one native-endian timestamp pair per draw call.
const std = @import("std");

/// Upper bound on one diagnostic workload's retained timing records.
pub const max_frames = 4096;

/// Both peers execute on the same host and exchange these fixed-width records.
pub const Timing = extern struct { start_ns: u64, end_ns: u64 };
comptime {
    std.debug.assert(@sizeOf(Timing) == 16);
}

/// Nearest-rank frame service times in nanoseconds.
pub const Latency = struct { min: u64, p50: u64, p95: u64, p99: u64, max: u64 };

/// Sort a nonempty bounded set in place and report exact nearest ranks.
pub fn summarize(samples: []u64) Latency {
    std.debug.assert(samples.len > 0 and samples.len <= max_frames);
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return .{
        .min = samples[0],
        .p50 = samples[(samples.len * 50 + 99) / 100 - 1],
        .p95 = samples[(samples.len * 95 + 99) / 100 - 1],
        .p99 = samples[(samples.len * 99 + 99) / 100 - 1],
        .max = samples[samples.len - 1],
    };
}

test "nearest-rank timing summary" {
    var values = [_]u64{ 5, 1, 4, 3, 2 };
    try std.testing.expectEqual(Latency{ .min = 1, .p50 = 3, .p95 = 5, .p99 = 5, .max = 5 }, summarize(&values));
}
