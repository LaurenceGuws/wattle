//! Shared renderer workload lifecycle, raw evidence and exact pixel comparison.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const process = @import("process");
const Sha256 = std.crypto.hash.sha2.Sha256;
const receipts = @import("child_receipts.zig");
const proc = @import("proc_sample.zig");
/// Owning child receipt transport.
pub const child = receipts;
/// Linux process accounting helpers.
pub const sampling = proc;

/// Hex-encoded SHA-256 digest.
pub const Hash = [64]u8;
/// Physical pixel width and height.
pub const Extent = [2]u32;
/// Maximum capture or prepared input extent.
pub const max_frame_bytes = 4096 * 4096 * 4;
/// Maximum timing repetitions per workload and lane.
pub const max_repeats = 20;

/// Digest a finite in-memory payload.
pub fn hash(bytes: []const u8) Hash {
    var hash_bytes: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &hash_bytes, .{});
    return std.fmt.bytesToHex(hash_bytes, .lower);
}

/// Stream a file into a SHA-256 digest.
pub fn digest(io: Io, dir: Io.Dir, path: []const u8) !Hash {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buffer: [65536]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var hasher = Sha256.init(.{});
    while (true) {
        const bytes = reader.interface.take(65536) catch |err| switch (err) {
            error.EndOfStream => {
                hasher.update(reader.interface.buffered());
                break;
            },
            else => return err,
        };
        hasher.update(bytes);
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

/// Atomically replace a typed JSON evidence file.
// zig-audit: acknowledge anytype
// reason: Evidence schemas are typed at each owning caller.
pub fn dump(io: Io, dir: Io.Dir, path: []const u8, value: anytype) !void {
    const a = std.heap.page_allocator;
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 });
    defer a.free(bytes);
    var name: [128]u8 = undefined;
    const temporary = try std.fmt.bufPrint(&name, "{s}.new", .{path});
    const file = try dir.createFile(io, temporary, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.writeStreamingAll(io, "\n");
    try dir.rename(temporary, dir, path, io);
}

/// Execute one finite local metadata command with bounded stdout and stderr.
pub fn command(init: std.process.Init, argv: []const []const u8) ![]const u8 {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, argv, "/", null, .fromSeconds(10), null, .{});
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return error.CommandFailed;
    return a.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n\t"));
}

/// Exact copied executable identity for comparison with the caller's source.
pub const BinaryIdentity = struct { sha256: Hash, bytes: u64, source: []const u8 };
/// Frozen executable path and immutable measured identity.
pub const FrozenBinary = struct { path: []const u8, identity: BinaryIdentity };

/// Create and resolve a new evidence directory owned by this invocation.
pub fn freshDirectory(init: std.process.Init, parent: []const u8, requested: ?[]const u8) ![]const u8 {
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    if (requested) |path| {
        if (std.fs.path.dirname(path)) |directory| try cwd.createDirPath(init.io, directory);
        try cwd.createDir(init.io, path, .fromMode(0o700));
        return cwd.realPathFileAlloc(init.io, path, a);
    }
    try cwd.createDirPath(init.io, parent);
    var random: [12]u8 = undefined;
    init.io.random(&random);
    const name = try std.fmt.allocPrint(a, "{s}/run-{s}", .{ parent, std.fmt.bytesToHex(random, .lower) });
    try cwd.createDir(init.io, name, .fromMode(0o700));
    return cwd.realPathFileAlloc(init.io, name, a);
}

/// Freeze one executable by content and retain the exact source identity.
pub fn freezeBinary(init: std.process.Init, output: Io.Dir, output_path: []const u8, original: []const u8, name: []const u8) !FrozenBinary {
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    const source = try cwd.realPathFileAlloc(init.io, original, a);
    try cwd.access(init.io, source, .{ .execute = true });
    const meta = try cwd.statFile(init.io, source, .{});
    if (meta.kind != .file) return error.InvalidExecutable;
    const expected = try digest(init.io, cwd, source);
    const dest = try std.fmt.allocPrint(a, "bin/{s}-bench", .{name});
    const in = try cwd.openFile(init.io, source, .{});
    defer in.close(init.io);
    const out = try output.createFile(init.io, dest, .{ .exclusive = true, .permissions = .fromMode(0o700) });
    defer out.close(init.io);
    var buffer: [65536]u8 = undefined;
    var copied: u64 = 0;
    while (copied < meta.size) {
        const count = try in.readStreaming(init.io, &.{buffer[0..@min(buffer.len, meta.size - copied)]});
        if (count == 0) return error.ExecutableChanged;
        try out.writeStreamingAll(init.io, buffer[0..count]);
        copied += count;
    }
    if (!std.mem.eql(u8, &expected, &(try digest(init.io, output, dest)))) return error.ExecutableChanged;
    return .{ .identity = .{ .sha256 = expected, .bytes = copied, .source = source }, .path = try std.fs.path.join(a, &.{ output_path, dest }) };
}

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
    frame_sha256: Hash,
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

/// Drive one workload through every protocol checkpoint.
pub fn run(io: Io, a: Allocator, output: Io.Dir, stderr: Io.File, binary: []const u8, backend: []const u8, workload: Workload, cpu: u32, memory: bool, rep: ?u32, args: []const []const u8, env: ?*const std.process.Environ.Map) !Trial {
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
    try pipe.send(io, "r");
    var active: std.ArrayList(proc.Sample) = .empty;
    if (memory) {
        const until = receipts.deadline(io, 60);
        while (!try pipe.readable(io, @min(until, receipts.now(io) + 50 * std.time.ns_per_ms))) {
            if (receipts.now(io) >= until or active.items.len >= 1200) return error.ActiveSampleDeadline;
            try active.append(a, try proc.sample(io, a, pipe.child.pid));
        }
    }
    var buffer: [512]u8 = undefined;
    var timing = std.mem.tokenizeScalar(u8, try pipe.line(io, &buffer), ' ');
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
    try pipe.send(io, "d");
    const released = try stage(io, a, &pipe, "released");
    try pipe.send(io, "q");
    try pipe.finish(io);
    if (released.allocator.live_bytes != 0 or released.allocator.allocations != released.allocator.frees) return error.AllocationLeak;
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
        .frame_sha256 = hash(frame),
        .rep = rep,
    };
}

fn captureName(buffer: []u8, backend: []const u8, scenario: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}-{s}.xrgb", .{ backend, scenario });
}

/// Exact XRGB equality and independent channel-difference statistics.
pub const Pixels = struct {
    identical: bool,
    rgb_different: usize,
    pixels: usize,
    max_channel_difference: u8,
    mean_channel_difference: f64,
    unused_byte_only_difference: usize,
};

fn compare(first: []const u8, second: []const u8) !Pixels {
    if (first.len == 0 or first.len != second.len or first.len % 4 != 0) return error.CaptureExtent;
    const pixels = first.len / 4;
    var result: Pixels = .{ .identical = true, .rgb_different = 0, .pixels = pixels, .max_channel_difference = 0, .mean_channel_difference = 0, .unused_byte_only_difference = 0 };
    var total: u64 = 0;
    for (0..pixels) |index| {
        const a = std.mem.readInt(u32, first[index * 4 ..][0..4], @import("builtin").cpu.arch.endian());
        const b = std.mem.readInt(u32, second[index * 4 ..][0..4], @import("builtin").cpu.arch.endian());
        if (a == b) continue;
        result.identical = false;
        var delta: u16 = 0;
        inline for (.{ 0, 8, 16 }) |shift| {
            const av: u8 = @truncate(a >> shift);
            const bv: u8 = @truncate(b >> shift);
            const distance = @max(av, bv) - @min(av, bv);
            delta += distance;
            result.max_channel_difference = @max(result.max_channel_difference, distance);
        }
        total += delta;
        if (delta == 0) result.unused_byte_only_difference += 1 else result.rgb_different += 1;
    }
    result.mean_channel_difference = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(pixels * 3));
    return result;
}

/// Compare two committed captures using the declared extent.
pub fn pixelDifference(io: Io, output: Io.Dir, workload: Workload, first: []const u8, second: []const u8) !Pixels {
    var name: [128]u8 = undefined;
    const a = std.heap.page_allocator;
    const left = try output.readFileAlloc(io, try captureName(&name, first, workload.name), a, .limited(max_frame_bytes + 1));
    defer a.free(left);
    const right = try output.readFileAlloc(io, try captureName(&name, second, workload.name), a, .limited(max_frame_bytes + 1));
    defer a.free(right);
    if (left.len != @as(usize, workload.extent[0]) * workload.extent[1] * 4) return error.CaptureExtent;
    return compare(left, right);
}

/// Min, median and max of observed finite samples.
pub const Distribution = struct { median: f64, min: f64, max: f64 };
/// Sort and summarize a nonempty caller-owned measurement slice.
pub fn distribution(values: []f64) Distribution {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    const middle = values.len / 2;
    return .{ .median = if (values.len % 2 == 0) (values[middle - 1] + values[middle]) / 2 else values[middle], .min = values[0], .max = values[values.len - 1] };
}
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
    frame_sha256: Hash,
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

test "pixel differences distinguish RGB and padding" {
    const a = [_]u32{ 0x00112233, 0x00112233 };
    const b = [_]u32{ 0xff112233, 0x00112532 };
    const result = try compare(std.mem.asBytes(&a), std.mem.asBytes(&b));
    try std.testing.expectEqual(@as(usize, 1), result.rgb_different);
    try std.testing.expectEqual(@as(usize, 1), result.unused_byte_only_difference);
    try std.testing.expectEqual(@as(u8, 3), result.max_channel_difference);
}

test "even repetitions report the actual median" {
    var values = [_]f64{ 9, 1, 3, 5 };
    try std.testing.expectEqual(Distribution{ .median = 4, .min = 1, .max = 9 }, distribution(&values));
}
