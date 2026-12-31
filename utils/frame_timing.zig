//! Exact local trace receipt: one native-endian timestamp pair per draw call.
const std = @import("std");

/// Upper bound on one diagnostic workload's retained timing records.
pub const max_frames = 4096;

/// Both peers execute on the same host and exchange these fixed-width records.
pub const Timing = extern struct { start_ns: u64, end_ns: u64 };
comptime {
    std.debug.assert(@sizeOf(Timing) == 16);
}
