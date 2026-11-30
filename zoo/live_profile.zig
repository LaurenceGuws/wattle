//! Shared finite live measurement contract for CPU and Vulkan Zoo callers.
//! No compositor timestamps are inferred from frame callback arrival.
const std = @import("std");
const render = @import("wattle_render");
const harness = @import("harness");

/// Initial mapping, configure replacement, and font warmup are unmeasured.
pub const warmup_frames = 12;
/// Fixed-extent measured workload.
pub const measured_frames = 120;
/// One additional untimed frame provides the independent pixel oracle.
pub const total_frames = warmup_frames + measured_frames + 1;

const Sample = struct {
    draw_ns: u64,
    publish_ns: u64,
    callback_ns: u64,
};

/// Fixed-size samples, process CPU clock, and caller-observed wall time.
pub const Profile = struct {
    extent: render.Extent = .{ .width = 0, .height = 0 },
    samples: [measured_frames]Sample = undefined,
    count: usize = 0,
    wall_start: u64 = 0,
    cpu_start: u64 = 0,

    /// Start only after the controller has sampled warm residency.
    pub fn begin(self: *Profile, extent: render.Extent) !void {
        if (self.wall_start != 0) return error.ProfileStarted;
        try extent.validate();
        self.extent = extent;
        self.cpu_start = try harness.clock(.PROCESS_CPUTIME_ID);
        self.wall_start = try harness.clock(.MONOTONIC);
    }

    /// Record completed work, never a requested or predicted callback.
    pub fn append(self: *Profile, extent: render.Extent, draw_ns: u64, publish_ns: u64, callback_ns: u64) !void {
        if (self.wall_start == 0 or self.count == measured_frames or !std.meta.eql(self.extent, extent)) return error.ProfileExtentOrCount;
        self.samples[self.count] = .{ .draw_ns = draw_ns, .publish_ns = publish_ns, .callback_ns = callback_ns };
        self.count += 1;
    }

    /// Stop timing before printing any samples or performing readback.
    pub fn finish(self: *const Profile) !void {
        const wall = (try harness.clock(.MONOTONIC)) - self.wall_start;
        const cpu = (try harness.clock(.PROCESS_CPUTIME_ID)) - self.cpu_start;
        if (self.count != measured_frames) return error.ProfileCount;
        for (self.samples, 0..) |sample, i| {
            try harness.record("SAMPLE {{\"index\":{d},\"draw_ns\":{d},\"publish_ns\":{d},\"callback_ns\":{d}}}\n", .{ i, sample.draw_ns, sample.publish_ns, sample.callback_ns });
        }
        try harness.record("MEASURED {{\"frames\":{d},\"width\":{d},\"height\":{d},\"wall_ns\":{d},\"cpu_ns\":{d}}}\n", .{ self.count, self.extent.width, self.extent.height, wall, cpu });
    }
};
