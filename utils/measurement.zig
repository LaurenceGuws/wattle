//! Shared renderer workload lifecycle, raw evidence and exact pixel comparison.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const receipts = @import("child_receipts.zig");
const proc = @import("debug").proc;
const hardware = @import("debug").hardware_counters;
const trace = @import("debug").trace;
const frame_timing = @import("frame_timing.zig");
const process = @import("process");
/// Owning child receipt transport.
pub const child = receipts;
/// Linux process accounting helpers.
pub const sampling = proc;

/// Shared generic evidence and executable snapshots.
pub const evidence = @import("debug").evidence;
/// Benchmark CPU placement.
pub const affinity = @import("affinity.zig");

/// Execute one finite local metadata command with bounded stdout and stderr.
pub fn command(init: std.process.Init, argv: []const []const u8) ![]const u8 {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, argv, "/", null, .fromSeconds(10), null, .{});
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return error.CommandFailed;
    return a.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n\t"));
}

/// Freeze the executable under the benchmark's lane-specific name.
pub fn freezeBinary(init: std.process.Init, output: Io.Dir, output_path: []const u8, original: []const u8, name: []const u8) !evidence.FrozenBinary {
    var dest: [128]u8 = undefined;
    return evidence.freezeBinary(init.io, init.arena.allocator(), output, output_path, original, try std.fmt.bufPrint(&dest, "bin/{s}-bench", .{name}));
}

/// Physical pixel width and height.
pub const Extent = [2]u32;
/// Maximum capture or prepared input extent.
pub const max_frame_bytes = 4096 * 4096 * 4;
/// Maximum timing repetitions per workload and lane.
pub const max_repeats = 20;

/// Requested allocation counters emitted by the workload.
pub const Allocation = struct {
    live_bytes: i64,
    peak_bytes: i64,
    allocations: i64,
    frees: i64,
    payload_bytes: i64,
    external_allocations: i64,
};
const Stage = struct { allocator: Allocation, memory: proc.Sample };
const Stages = struct { cold: Stage, ready: Stage, warm: Stage, post: Stage, released: Stage };
const Idle = struct { user_ticks: u64, system_ticks: u64, minor_faults: u64, major_faults: u64 };

/// One complete fresh-process timing or memory run.
pub const Trial = struct {
    backend: []const u8,
    scenario: []const u8,
    memory_run: bool,
    rounds: u32,
    cpu_ns: u64,
    wall_ns: u64,
    cpu_ns_per_frame: f64,
    wall_ns_per_frame: f64,
    stages: Stages,
    active_samples: []const proc.Sample,
    idle_delta: ?Idle,
    hardware_counters: ?hardware.Measurement = null,
    trace_file: ?[]const u8 = null,
    frame_sha256: evidence.Hash,
    rep: ?u32 = null,
};

/// Caller-owned scenario command, extent, rounds and optional input.
pub const Workload = struct {
    name: []const u8,
    command: []const u8,
    rounds: u32,
    extent: Extent,
    source: ?[]const u8 = null,
};

/// Read and validate one allocation checkpoint without sampling the process.
pub fn readAllocation(io: Io, pipe: *receipts.Pipe, name: []const u8) !Allocation {
    var buffer: [512]u8 = undefined;
    var fields = std.mem.tokenizeScalar(u8, try pipe.line(io, &buffer), ' ');
    if (!std.mem.eql(u8, fields.next() orelse return error.MissingStage, name)) return error.WrongStage;
    var allocation: Allocation = undefined;
    inline for (@typeInfo(Allocation).@"struct".field_names) |field| {
        @field(allocation, field) = try std.fmt.parseInt(i64, fields.next() orelse return error.InvalidStage, 10);
    }
    if (fields.next() != null or allocation.live_bytes < 0 or allocation.peak_bytes < allocation.live_bytes or allocation.allocations < 0 or allocation.frees < 0) return error.InvalidStage;
    return allocation;
}

fn stage(io: Io, a: Allocator, pipe: *receipts.Pipe, name: []const u8) !Stage {
    return .{ .allocator = try readAllocation(io, pipe, name), .memory = try proc.sample(io, a, pipe.child.pid) };
}

/// One observation policy for a finite workload execution.
pub const RunKind = union(enum) { timing, memory, hardware, frame_trace: []const u8 };

const FrameEvent = enum { draw_frame };

fn writeTrace(io: Io, a: Allocator, output: Io.Dir, path: []const u8, pid: u32, wall_ns: u64, records: []const frame_timing.Timing) !void {
    if (records.len == 0 or records.len > frame_timing.max_frames) return error.FrameTraceLimit;
    const spans = try a.alloc(trace.Span(FrameEvent), records.len);
    defer a.free(spans);
    var previous_end: u64 = records[0].start_ns;
    for (records, spans, 0..) |record, *span, i| {
        if (record.start_ns < previous_end or record.end_ns < record.start_ns) return error.InvalidFrameTrace;
        span.* = .{ .tag = .draw_frame, .sequence = @intCast(i), .start_ns = record.start_ns, .end_ns = record.end_ns };
        previous_end = record.end_ns;
    }
    if (previous_end - records[0].start_ns > wall_ns) return error.InvalidFrameTrace;
    try trace.writeFile(FrameEvent, io, output, path, pid, pid, spans);
}

/// Drive one workload through every protocol checkpoint.
pub fn run(io: Io, a: Allocator, output: Io.Dir, stderr: Io.File, binary: []const u8, backend: []const u8, workload: Workload, cpu: u32, kind: RunKind, rep: ?u32, args: []const []const u8, env: ?*const std.process.Environ.Map) !Trial {
    const memory = kind == .memory;
    const trace_path = if (kind == .frame_trace) kind.frame_trace else null;
    if (trace_path != null and (workload.rounds == 0 or workload.rounds > frame_timing.max_frames)) return error.FrameTraceLimit;
    var cpu_buffer: [16]u8 = undefined;
    const cpu_arg = try std.fmt.bufPrint(&cpu_buffer, "{d}", .{cpu});
    var argv: [64][]const u8 = undefined;
    if (args.len > argv.len - 4) return error.ArgumentLimit;
    @memcpy(argv[0..4], &[_][]const u8{ "taskset", "-c", cpu_arg, binary });
    @memcpy(argv[4..][0..args.len], args);
    var pipe = try receipts.Pipe.spawn(io, .{ .argv = argv[0 .. 4 + args.len], .stdin = .pipe, .stdout = .pipe, .stderr = .{ .file = stderr }, .pgid = 0, .environ_map = env });
    defer pipe.deinit(io);
    const cold = try stage(io, a, &pipe, "cold");
    try pipe.send(io, workload.command);
    if (workload.source) |source| {
        const bytes = try output.readFileAlloc(io, source, std.heap.page_allocator, .limited(max_frame_bytes + 1));
        defer std.heap.page_allocator.free(bytes);
        try pipe.send(io, bytes);
    }
    const ready = try stage(io, a, &pipe, "ready");
    try pipe.send(io, "w");
    const warm = try stage(io, a, &pipe, "warm");
    const idle: ?Idle = if (memory) blk: {
        const before = try proc.stat(io, pipe.child.pid);
        try io.sleep(.fromSeconds(1), .awake);
        const after = try proc.stat(io, pipe.child.pid);
        break :blk .{
            .user_ticks = after.user_ticks - before.user_ticks,
            .system_ticks = after.system_ticks - before.system_ticks,
            .minor_faults = after.minor_faults - before.minor_faults,
            .major_faults = after.major_faults - before.major_faults,
        };
    } else null;
    var counters = if (kind == .hardware) try hardware.Counters.begin(pipe.child.pid) else null;
    defer if (counters) |*value| value.deinit();
    try pipe.send(io, if (trace_path != null) "t" else "r");
    var active: std.ArrayList(proc.Sample) = .empty;
    if (memory) {
        const until = receipts.deadline(io, 60);
        while (!try pipe.readable(io, @min(until, receipts.now(io) + 50 * std.time.ns_per_ms))) {
            if (receipts.now(io) >= until or active.items.len >= 1200) return error.ActiveSampleDeadline;
            try active.append(a, try proc.sample(io, a, pipe.child.pid));
        }
    }
    var buffer: [512]u8 = undefined;
    const receipt = try pipe.line(io, &buffer);
    const hardware_result = if (counters) |*value| try value.finish() else null;
    var timing = std.mem.tokenizeScalar(u8, receipt, ' ');
    if (!std.mem.eql(u8, timing.next() orelse return error.InvalidTiming, "timing")) return error.InvalidTiming;
    const rounds = try std.fmt.parseInt(u32, timing.next() orelse return error.InvalidTiming, 10);
    const cpu_ns = try std.fmt.parseInt(u64, timing.next() orelse return error.InvalidTiming, 10);
    const wall_ns = try std.fmt.parseInt(u64, timing.next() orelse return error.InvalidTiming, 10);
    if (rounds == 0 or rounds != workload.rounds or cpu_ns == 0 or wall_ns == 0 or timing.next() != null) return error.InvalidTiming;
    const post = try stage(io, a, &pipe, "post");
    try pipe.send(io, "p");
    const pixels = try std.math.mul(usize, workload.extent[0], workload.extent[1]);
    const size = try std.math.mul(usize, pixels, 4);
    if (size == 0 or size > max_frame_bytes) return error.CaptureExtent;
    const frame = try std.heap.page_allocator.alloc(u8, size);
    defer std.heap.page_allocator.free(frame);
    try pipe.exact(io, frame);
    const trace_records = if (trace_path != null) try a.alloc(frame_timing.Timing, rounds) else null;
    defer if (trace_records) |records| a.free(records);
    if (trace_records) |records| try pipe.exact(io, std.mem.sliceAsBytes(records));
    const trace_pid = pipe.child.pid;
    try pipe.send(io, "d");
    const released = try stage(io, a, &pipe, "released");
    try pipe.send(io, "q");
    try pipe.finish(io);
    if (released.allocator.live_bytes != 0 or released.allocator.allocations != released.allocator.frees) return error.AllocationLeak;
    if (trace_records) |records| try writeTrace(io, a, output, trace_path.?, @intCast(trace_pid), wall_ns, records);
    if (memory) {
        var name: [128]u8 = undefined;
        try output.writeFile(io, .{ .sub_path = try captureName(&name, backend, workload.name), .data = frame });
    }
    return .{
        .backend = backend,
        .scenario = workload.name,
        .memory_run = memory,
        .rounds = rounds,
        .cpu_ns = cpu_ns,
        .wall_ns = wall_ns,
        .cpu_ns_per_frame = @as(f64, @floatFromInt(cpu_ns)) / @as(f64, @floatFromInt(rounds)),
        .wall_ns_per_frame = @as(f64, @floatFromInt(wall_ns)) / @as(f64, @floatFromInt(rounds)),
        .stages = .{ .cold = cold, .ready = ready, .warm = warm, .post = post, .released = released },
        .active_samples = active.items,
        .idle_delta = idle,
        .hardware_counters = hardware_result,
        .trace_file = trace_path,
        .frame_sha256 = evidence.hash(frame),
        .rep = rep,
    };
}

fn captureName(buffer: []u8, backend: []const u8, scenario: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}-{s}.xrgb", .{ backend, scenario });
}

/// Exact XRGB difference statistics.
pub const Pixels = @import("debug").pixels.Pixels;

/// Compare two committed captures using the declared extent.
pub fn pixelDifference(io: Io, output: Io.Dir, workload: Workload, first: []const u8, second: []const u8) !Pixels {
    var name: [128]u8 = undefined;
    const a = std.heap.page_allocator;
    const left = try output.readFileAlloc(io, try captureName(&name, first, workload.name), a, .limited(max_frame_bytes + 1));
    defer a.free(left);
    const right = try output.readFileAlloc(io, try captureName(&name, second, workload.name), a, .limited(max_frame_bytes + 1));
    defer a.free(right);
    if (left.len != @as(usize, workload.extent[0]) * workload.extent[1] * 4) return error.CaptureExtent;
    return @import("debug").pixels.compare(left, right);
}

/// Min, median and max of finite observations.
pub const Distribution = @import("debug").statistics.Distribution;
/// Sort and summarize a nonempty measurement slice.
pub const distribution = @import("debug").statistics.distribution;
fn number(value: u64) f64 {
    return @floatFromInt(value);
}

const Medians = std.json.ArrayHashMap(f64);
fn medians(a: Allocator, samples: []const proc.Counters) !Medians {
    var result: Medians = .{};
    for (samples[0].map.keys()) |key| {
        var values: [max_repeats]f64 = undefined;
        var count: usize = 0;
        for (samples) |sample| {
            const value = sample.map.get(key) orelse break;
            values[count] = number(value);
            count += 1;
        }
        if (count == samples.len) try result.map.put(a, key, distribution(values[0..count]).median);
    }
    return result;
}
const Phase = struct { smaps_kib_medians: Medians, status_medians: Medians, uss_kib_median: f64, shared_kib_median: f64, allocator_medians: Medians };
const Phases = struct { cold: Phase, ready: Phase, warm: Phase, post: Phase, released: Phase };
fn phase(a: Allocator, stages: []const Stage) !Phase {
    var smaps: [max_repeats]proc.Counters = undefined;
    var status: [max_repeats]proc.Counters = undefined;
    var uss: [max_repeats]f64 = undefined;
    var shared: [max_repeats]f64 = undefined;
    for (stages, 0..) |stage_row, i| {
        smaps[i] = stage_row.memory.smaps;
        status[i] = stage_row.memory.status;
        uss[i] = number(try proc.get(smaps[i], "Private_Clean_kib")) + number(try proc.get(smaps[i], "Private_Dirty_kib"));
        shared[i] = number(try proc.get(smaps[i], "Shared_Clean_kib")) + number(try proc.get(smaps[i], "Shared_Dirty_kib"));
    }
    var allocation: Medians = .{};
    inline for (@typeInfo(Allocation).@"struct".field_names) |field| {
        var values: [max_repeats]f64 = undefined;
        for (stages, 0..) |row, i| values[i] = @floatFromInt(@field(row.allocator, field));
        try allocation.map.put(a, field, distribution(values[0..stages.len]).median);
    }
    return .{ .smaps_kib_medians = try medians(a, smaps[0..stages.len]), .status_medians = try medians(a, status[0..stages.len]), .uss_kib_median = distribution(uss[0..stages.len]).median, .shared_kib_median = distribution(shared[0..stages.len]).median, .allocator_medians = allocation };
}
fn peak(stages: Stages) !u64 {
    var result: u64 = 0;
    inline for (@typeInfo(Stages).@"struct".field_names) |field| result = @max(result, try proc.get(@field(stages, field).memory.status, "VmHWM_kib"));
    return result;
}
/// Timing distribution, lifecycle memory and final capture identity.
pub const Summary = struct {
    cpu_us: Distribution,
    wall_us: Distribution,
    phases: Phases,
    observed_rss_hwm_kib_median: f64,
    memory_run_observed_rss_hwm_kib: u64,
    active_sample_count: usize,
    active_pss_kib_max: ?u64,
    idle_delta: ?Idle,
    frame_sha256: evidence.Hash,
    main_task_boundary_us: ?Distribution,
};
/// Require a complete stable cohort and summarize its measured values.
pub fn summarize(a: Allocator, trials: []const Trial, backend: []const u8, scenario: []const u8, repeats: usize) !Summary {
    if (repeats == 0 or repeats > max_repeats) return error.RepeatLimit;
    var timings: [max_repeats]*const Trial = undefined;
    var count: usize = 0;
    var memory: ?*const Trial = null;
    for (trials) |*trial| {
        if (!std.mem.eql(u8, trial.backend, backend) or !std.mem.eql(u8, trial.scenario, scenario)) continue;
        if (trial.memory_run) {
            if (memory != null) return error.DuplicateTrial;
            memory = trial;
        } else {
            if (count == repeats) return error.DuplicateTrial;
            timings[count] = trial;
            count += 1;
        }
    }
    const measured = memory orelse return error.MissingTrial;
    if (count != repeats) return error.MissingTrial;
    var cpu: [max_repeats]f64 = undefined;
    var wall: [max_repeats]f64 = undefined;
    var rss: [max_repeats]f64 = undefined;
    var scheduler: [max_repeats]f64 = undefined;
    var sched_count: usize = 0;
    for (timings[0..count], 0..) |trial, i| {
        if (!std.mem.eql(u8, &trial.frame_sha256, &measured.frame_sha256)) return error.UnstablePixels;
        cpu[i] = trial.cpu_ns_per_frame / 1000;
        wall[i] = trial.wall_ns_per_frame / 1000;
        rss[i] = number(try peak(trial.stages));
        if (trial.stages.warm.memory.main_task_runtime_ns) |before| {
            if (trial.stages.post.memory.main_task_runtime_ns) |after| {
                if (after >= before) {
                    scheduler[sched_count] = number(after - before) / number(trial.rounds) / 1000;
                    sched_count += 1;
                }
            }
        }
    }
    var phases: Phases = undefined;
    inline for (@typeInfo(Phases).@"struct".field_names) |field| {
        var stages: [max_repeats]Stage = undefined;
        for (timings[0..count], 0..) |trial, i| stages[i] = @field(trial.stages, field);
        @field(phases, field) = try phase(a, stages[0..count]);
    }
    var memory_peak = try peak(measured.stages);
    var active_pss: ?u64 = null;
    for (measured.active_samples) |sample| {
        memory_peak = @max(memory_peak, try proc.get(sample.status, "VmHWM_kib"));
        active_pss = @max(active_pss orelse 0, try proc.get(sample.smaps, "Pss_kib"));
    }
    return .{ .cpu_us = distribution(cpu[0..count]), .wall_us = distribution(wall[0..count]), .phases = phases, .observed_rss_hwm_kib_median = distribution(rss[0..count]).median, .memory_run_observed_rss_hwm_kib = memory_peak, .active_sample_count = measured.active_samples.len, .active_pss_kib_max = active_pss, .idle_delta = measured.idle_delta, .frame_sha256 = measured.frame_sha256, .main_task_boundary_us = if (sched_count == count) distribution(scheduler[0..count]) else null };
}

test {
    std.testing.refAllDecls(proc);
}

test "frame trace rejects incomplete ordering and spans outside the measured interval" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const records = [_]frame_timing.Timing{
        .{ .start_ns = 1000, .end_ns = 1100 },
        .{ .start_ns = 1200, .end_ns = 1400 },
    };
    try writeTrace(io, a, temp.dir, "valid.json", 12, 400, &records);
    try std.testing.expectError(error.InvalidFrameTrace, writeTrace(io, a, temp.dir, "short.json", 12, 399, &records));
    var bad = records;
    bad[1].start_ns = 1050;
    try std.testing.expectError(error.InvalidFrameTrace, writeTrace(io, a, temp.dir, "overlap.json", 12, 400, &bad));
}
