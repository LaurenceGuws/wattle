//! Matched CPU and GPU callback-paced Zoo measurement on current private Snowman.
const std = @import("std");
const cli = @import("cli");
const process = @import("process");
const measure = @import("measurement");
const private = @import("snowman_session");
const ppm = @import("debug").pixels;
const profile = @import("live_profile.zig");
const evidence = measure.evidence;
const Io = std.Io;
const Lane = enum { cpu, raster, compute };
const lane_names = [_][]const u8{ "wattle-zoo-live-libwayland", "wattle-zoo-wsi-raster", "wattle-zoo-wsi-compute" };
const default_doses = [_]u32{ 128, 1024, 4096 };
const extent: measure.Extent = .{ 1280, 720 };
const warm_frames = profile.warmup_frames;
const measured_frames = profile.measured_frames;
const total_frames = profile.total_frames;
const max_doses = 4097;
const limits: cli.Limits = .{ .tokens = max_doses * 2 + 64 };
const G = cli.Grammar(enum { measure });
const grammar: G.Command = .{
    .name = "wattle-zoo-live-measure",
    .description = "Private callback-paced CPU, raster and compute Zoo measurements",
    .action = .measure,
    .options = &.{
        .{ .name = "binary-dir", .kind = .text, .required = true, .description = "Directory with all three live Zoo executables" },
        .{ .name = "snowman", .kind = .text, .required = true, .description = "Explicit Snowman CLI executable" },
        .{ .name = "render-node", .kind = .text, .required = true, .description = "Explicit private compositor render node" },
        .{ .name = "out", .kind = .text, .required = true, .description = "Fresh evidence directory" },
        .{ .name = "dose", .kind = .unsigned, .max_occurrences = max_doses, .description = "Repeat to select sprite doses (0..4096)" },
        .{ .name = "repeats", .kind = .unsigned, .default_value = .{ .unsigned = 3 }, .description = "Timing repetitions (1..20)" },
        .{ .name = "client-cpu", .kind = .unsigned, .default_value = .{ .unsigned = 11 }, .description = "Client logical CPU" },
        .{ .name = "controller-cpu", .kind = .unsigned, .default_value = .{ .unsigned = 0 }, .description = "Controller logical CPU" },
        .{ .name = "server-cpu", .kind = .unsigned, .default_value = .{ .unsigned = 3 }, .description = "Compositor logical CPU" },
    },
};
const Cpus = struct { client: u32, controller: u32, server: u32 };
const Warm = struct { width: u32, height: u32, frames: u32, mapped_bytes: u64, explicit_bytes: u64, logical_bytes: u64, reservation_bytes: u64 };
const Sample = struct { index: u32, draw_ns: u64, publish_ns: u64, callback_ns: u64 };
const Measured = struct { width: u32, height: u32, frames: u32, cpu_ns: u64, wall_ns: u64 };
const Capture = struct { frame: u32, width: u32, height: u32, callbacks: u32, mapped_bytes: u64, sha256: []const u8, generation: ?u64 = null, images: ?u32 = null, format: ?i64 = null, image_index: ?u32 = null, configures: ?u64 = null, logical_bytes: ?u64 = null, reservation_bytes: ?u64 = null };
const Abandon = struct { frames: u32, presents: u32 };
const Retirement = struct { frames: u32, presents: u32, prepared: u64, completed: u64, cancelled: u64 };
const Reference = struct { sha256: []const u8, frames: u32, width: u32, height: u32 };
const CaptureProof = struct { client: Capture, cpu: Reference, compositor_sha256: evidence.Hash };
const Trial = struct {
    result: []const u8 = "started",
    lane: Lane,
    dose: u32,
    binary: evidence.Hash,
    runtime_cleaned: bool = false,
    failure: ?[]const u8 = null,
    before: ?std.json.Value = null,
    after: ?std.json.Value = null,
    warm: ?Warm = null,
    measured: ?Measured = null,
    warm_client: ?measure.sampling.Sample = null,
    warm_compositor: ?measure.sampling.Sample = null,
    post_client: ?measure.sampling.Sample = null,
    post_compositor: ?measure.sampling.Sample = null,
    samples: ?[measured_frames]Sample = null,
    idle_ticks: ?u64 = null,
    capture: ?CaptureProof = null,
    abandon: ?Abandon = null,
    retire: ?Retirement = null,
};
const Identity = struct {
    schema: []const u8 = "wattle.zoo-live-bench/v2",
    complete: bool = false,
    binaries: std.json.ArrayHashMap(evidence.BinaryIdentity),
    snowman: []const u8,
    snowman_sha256: evidence.Hash,
    render_node: []const u8,
    doses: []const u32,
    repeats: u32,
    extent: measure.Extent,
    warmup: u32 = warm_frames,
    frames: u32 = measured_frames,
    cpus: Cpus,
    clock_ticks_per_second: u64,
    failure: ?[]const u8 = null,
};
fn record(init: std.process.Init, pipe: *measure.child.Pipe, log: Io.File, comptime T: type, name: []const u8) !T {
    var buffer: [1024]u8 = undefined;
    const line = try pipe.line(init.io, &buffer);
    try log.writeStreamingAll(init.io, line);
    try log.writeStreamingAll(init.io, "\n");
    if (!std.mem.startsWith(u8, line, name) or line.len <= name.len or line[name.len] != ' ') return error.ProfileReceipt;
    const parsed = try std.json.parseFromSlice(T, init.arena.allocator(), line[name.len + 1 ..], .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    return parsed.value;
}
fn geometry(width: u32, height: u32) !void {
    if (width != extent[0] or height != extent[1]) return error.ProfileExtent;
}
fn capture(init: std.process.Init, session: *private.Session, dir: Io.Dir, path: []const u8, expected: []const u8) !evidence.Hash {
    const io = init.io;
    const destination = try std.fs.path.join(init.arena.allocator(), &.{ path, "last.ppm" });
    const until = measure.child.deadline(io, 8);
    while (measure.child.now(io) < until) {
        try measure.child.checkInterrupted();
        dir.deleteFile(io, "last.ppm") catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        try session.captureMonitor(init, "HEADLESS-1", destination);
        const raw = try dir.readFileAlloc(io, "last.ppm", std.heap.page_allocator, .limited(measure.max_frame_bytes + 1));
        defer std.heap.page_allocator.free(raw);
        const observed = try ppm.capture(raw);
        try geometry(observed.width, observed.height);
        if (std.mem.eql(u8, &observed.xrgb_sha256, expected)) return observed.xrgb_sha256;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.CompositorPixels;
}
fn execute(init: std.process.Init, session: *private.Session, dir: Io.Dir, path: []const u8, binaries: [3]evidence.FrozenBinary, receipt: *Trial, identity: *const Identity) !void {
    const a = init.arena.allocator();
    const io = init.io;
    receipt.before = try session.call(init, std.json.Value, &.{ "desktop", "status" });
    const err = try dir.createFile(io, "client.stderr", .{});
    defer err.close(io);
    const log = try dir.createFile(io, "client.stdout", .{});
    defer log.close(io);
    var cpu_buffer: [16]u8 = undefined;
    var dose_buffer: [16]u8 = undefined;
    const cpu = try std.fmt.bufPrint(&cpu_buffer, "{d}", .{identity.cpus.client});
    const dose = try std.fmt.bufPrint(&dose_buffer, "{d}", .{receipt.dose});
    const total = std.fmt.comptimePrint("{d}", .{total_frames});
    const binary = binaries[@backingInt(receipt.lane)];
    const cpu_args = [_][]const u8{ "taskset", "-c", cpu, binary.path, "--live", "--hold", "--profile", "--frames", total, "--dose", dose, "--seed", "7", "--width", "640", "--height", "480" };
    const gpu_args = [_][]const u8{ "taskset", "-c", cpu, binary.path, "--profile", dose };
    var child = try measure.child.Pipe.spawn(io, .{ .argv = if (receipt.lane == .cpu) &cpu_args else &gpu_args, .stdin = .pipe, .stdout = .pipe, .stderr = .{ .file = err }, .environ_map = &session.env, .pgid = 0 });
    defer child.deinit(io);
    const warm = try record(init, &child, log, Warm, "WARM");
    try geometry(warm.width, warm.height);
    if (warm.frames != warm_frames) return error.ProfileCount;
    receipt.warm = warm;
    receipt.warm_client = try measure.sampling.sample(io, a, child.child.pid);
    receipt.warm_compositor = try measure.sampling.sample(io, a, session.compositor_pid);
    try child.send(io, "n");
    var samples: [measured_frames]Sample = undefined;
    var sum: u64 = 0;
    for (&samples, 0..) |*sample, index| {
        sample.* = try record(init, &child, log, Sample, "SAMPLE");
        if (sample.index != index) return error.ProfileSample;
        sum = try std.math.add(u64, sum, try std.math.add(u64, try std.math.add(u64, sample.draw_ns, sample.publish_ns), sample.callback_ns));
    }
    const measured = try record(init, &child, log, Measured, "MEASURED");
    try geometry(measured.width, measured.height);
    if (measured.frames != measured_frames or measured.wall_ns < sum) return error.ProfileTiming;
    receipt.measured = measured;
    receipt.samples = samples;
    receipt.post_client = try measure.sampling.sample(io, a, child.child.pid);
    receipt.post_compositor = try measure.sampling.sample(io, a, session.compositor_pid);
    try io.sleep(.fromSeconds(1), .awake);
    receipt.idle_ticks = (try measure.sampling.stat(io, child.child.pid)).cpu_ticks - receipt.post_client.?.cpu_ticks;
    try child.send(io, "n");
    const sentinel = try record(init, &child, log, Capture, if (receipt.lane == .cpu) "CAPTURE" else "WSI");
    try geometry(sentinel.width, sentinel.height);
    if (sentinel.frame != total_frames or sentinel.callbacks != total_frames) return error.SentinelCount;
    var env = try session.env.clone(a);
    defer env.deinit();
    for ([_][]const u8{ "WAYLAND_DISPLAY", "WATTLE_SIM_RUNTIME" }) |key| {
        // zig-audit: acknowledge discard
        // reason: The CPU reference receives no display authority.
        _ = env.swapRemove(key);
    }
    var oracle = try process.runBounded(a, io, &.{ binaries[0].path, "--frames", total, "--seed", "7", "--dose", dose, "--width", "1280", "--height", "720" }, "/", null, .fromSeconds(20), &env, .{});
    defer oracle.deinit(a);
    if (oracle.term == null or !oracle.term.?.success() or oracle.timed_out or oracle.truncated) return error.CpuReference;
    try dir.writeFile(io, .{ .sub_path = "cpu-reference.stderr", .data = oracle.stderr });
    const reference = (try std.json.parseFromSlice(Reference, a, oracle.stderr, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })).value;
    if (reference.frames != total_frames or reference.width != extent[0] or reference.height != extent[1] or !std.mem.eql(u8, reference.sha256, sentinel.sha256)) return error.CpuReference;
    receipt.capture = .{ .client = sentinel, .cpu = reference, .compositor_sha256 = try capture(init, session, dir, path, sentinel.sha256) };
    try child.send(io, "n");
    if (receipt.lane != .cpu) {
        receipt.abandon = try record(init, &child, log, Abandon, "ABANDON");
        const retirement = try record(init, &child, log, Retirement, "PASS");
        if (retirement.frames != total_frames or retirement.presents != total_frames or retirement.prepared != try std.math.add(u64, retirement.completed, retirement.cancelled)) return error.PresentationRetirement;
        receipt.retire = retirement;
    }
    try child.expectEof(io);
    try child.finish(io);
    if ((try err.stat(io)).size != 0) return error.UnexpectedStderr;
    const until = measure.child.deadline(io, 10);
    while (true) {
        const windows = try session.call(init, []const std.json.Value, &.{ "window", "list", "--mapped" });
        if (windows.len == 0) break;
        if (measure.child.now(io) >= until) return error.WindowRetirement;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try session.alive();
    receipt.after = try session.call(init, std.json.Value, &.{ "desktop", "status" });
}
fn trial(init: std.process.Init, path: []const u8, identity: *const Identity, binaries: [3]evidence.FrozenBinary, lane: Lane, dose: u32) !Trial {
    const io = init.io;
    const a = init.arena.allocator();
    try Io.Dir.cwd().createDir(io, path, .fromMode(0o700));
    var dir = try Io.Dir.openDirAbsolute(io, path, .{});
    defer dir.close(io);
    var result: Trial = .{ .lane = lane, .dose = dose, .binary = binaries[@backingInt(lane)].identity.sha256 };
    errdefer {
        result.result = "failed";
        evidence.dump(io, dir, "receipt.json", result) catch |err| std.log.err("trial receipt: {t}", .{err});
    }
    const config = try private.headlessConfig(identity.render_node, 1, &.{});
    try evidence.dump(io, dir, "snowman.json", config);
    const log = try dir.createFile(io, "compositor.log", .{});
    defer log.close(io);
    var session = try private.Session.open(init, identity.snowman, try std.fs.path.join(a, &.{ path, "snowman.json" }), log, identity.cpus.server);
    const run_result = execute(init, &session, dir, path, binaries, &result, identity);
    session.close(io) catch |err| {
        result.failure = @errorName(err);
        return err;
    };
    result.runtime_cleaned = true;
    run_result catch |err| {
        result.failure = @errorName(err);
        return err;
    };
    result.result = "pass";
    try evidence.dump(io, dir, "receipt.json", result);
    return result;
}
const Summary = struct { cpu_ms_per_frame: f64, wall_ms_per_frame: f64, post_pss_mib: f64, draw_ns_median_ms: f64, publish_ns_median_ms: f64, callback_ns_median_ms: f64 };
fn number(value: u64) f64 {
    return @floatFromInt(value);
}
fn summarize(rows: []const Trial, lane: Lane, dose: u32, repeats: u32) !Summary {
    var cpu: [measure.max_repeats]f64 = undefined;
    var wall: [measure.max_repeats]f64 = undefined;
    var pss: [measure.max_repeats]f64 = undefined;
    var draw: [measure.max_repeats]f64 = undefined;
    var publish: [measure.max_repeats]f64 = undefined;
    var callback: [measure.max_repeats]f64 = undefined;
    var count: usize = 0;
    for (rows) |row| {
        if (row.dose != dose or row.lane != lane) continue;
        if (count == repeats) return error.DuplicateTrial;
        cpu[count] = number(row.measured.?.cpu_ns) / measured_frames / 1e6;
        wall[count] = number(row.measured.?.wall_ns) / measured_frames / 1e6;
        pss[count] = number(try measure.sampling.get(row.post_client.?.smaps, "Pss_kib")) / 1024;
        var draws: [measured_frames]f64 = undefined;
        var publishes: [measured_frames]f64 = undefined;
        var callbacks: [measured_frames]f64 = undefined;
        for (row.samples.?, 0..) |sample, index| {
            draws[index] = number(sample.draw_ns) / 1e6;
            publishes[index] = number(sample.publish_ns) / 1e6;
            callbacks[index] = number(sample.callback_ns) / 1e6;
        }
        draw[count] = measure.distribution(&draws).median;
        publish[count] = measure.distribution(&publishes).median;
        callback[count] = measure.distribution(&callbacks).median;
        count += 1;
    }
    if (count != repeats) return error.MissingTrial;
    return .{ .cpu_ms_per_frame = measure.distribution(cpu[0..count]).median, .wall_ms_per_frame = measure.distribution(wall[0..count]).median, .post_pss_mib = measure.distribution(pss[0..count]).median, .draw_ns_median_ms = measure.distribution(draw[0..count]).median, .publish_ns_median_ms = measure.distribution(publish[0..count]).median, .callback_ns_median_ms = measure.distribution(callback[0..count]).median };
}
fn numberOption(call: G.Invocation, name: []const u8) !u32 {
    return std.math.cast(u32, call.effectiveOption(name).?.unsigned) orelse error.InvalidValue;
}
fn cohort(init: std.process.Init, dir: Io.Dir, path: []const u8, identity: *Identity, binaries: [3]evidence.FrozenBinary) !void {
    const a = init.arena.allocator();
    var rows: std.ArrayList(Trial) = .empty;
    for (0..identity.repeats) |rep| {
        for (0..identity.doses.len) |index| {
            const dose = identity.doses[(rep + index) % identity.doses.len];
            for (0..3) |lane_index| {
                const lane: Lane = @fromBackingInt(@intCast((rep + lane_index) % 3));
                const run_path = try std.fmt.allocPrint(a, "{s}/r{d}-{d}-{t}", .{ path, rep + 1, dose, lane });
                try rows.append(a, try trial(init, run_path, identity, binaries, lane, dose));
                try evidence.dump(init.io, dir, "raw.json", rows.items);
                std.debug.print("{d} {d} {t} PASS\n", .{ rep + 1, dose, lane });
            }
        }
    }
    var summary: std.json.ArrayHashMap(struct { cpu: Summary, raster: Summary, compute: Summary }) = .{};
    for (identity.doses) |dose| {
        var digest: ?[]const u8 = null;
        for (rows.items) |row| {
            if (row.dose != dose) continue;
            if (digest) |expected| {
                if (!std.mem.eql(u8, expected, row.capture.?.client.sha256)) return error.CrossLanePixels;
            } else digest = row.capture.?.client.sha256;
        }
        try summary.map.put(a, try std.fmt.allocPrint(a, "{d}", .{dose}), .{ .cpu = try summarize(rows.items, .cpu, dose, identity.repeats), .raster = try summarize(rows.items, .raster, dose, identity.repeats), .compute = try summarize(rows.items, .compute, dose, identity.repeats) });
    }
    try evidence.dump(init.io, dir, "summary.json", summary);
}
fn run(init: std.process.Init, call: G.Invocation) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const repeats = try numberOption(call, "repeats");
    if (repeats == 0 or repeats > measure.max_repeats) return error.RepeatLimit;
    var dose_storage: [max_doses]u32 = undefined;
    var seen: std.StaticBitSet(max_doses) = .empty;
    const dose_count = call.optionCount("dose");
    for (0..dose_count) |i| {
        const dose = call.optionAt("dose", i).?.unsigned;
        if (dose >= max_doses or seen.isSet(dose)) return error.DoseLimit;
        seen.set(dose);
        dose_storage[i] = @intCast(dose);
    }
    const doses = if (dose_count == 0) &default_doses else dose_storage[0..dose_count];
    const cpus: Cpus = .{ .client = try numberOption(call, "client-cpu"), .controller = try numberOption(call, "controller-cpu"), .server = try numberOption(call, "server-cpu") };
    if (cpus.client == cpus.controller or cpus.client == cpus.server or cpus.controller == cpus.server) return error.CpuConflict;
    const allowed = try measure.affinity.allowedCpus();
    for ([_]u32{ cpus.client, cpus.controller, cpus.server }) |cpu| if (std.mem.indexOfScalar(u32, allowed.slice(), cpu) == null) return error.InvalidCpu;
    try measure.affinity.pin(cpus.controller);
    const path = try evidence.freshDirectory(init.io, init.arena.allocator(), "zig-out/bench/zoo-live", call.option("out").?.text);
    var dir = try Io.Dir.openDirAbsolute(io, path, .{});
    defer dir.close(io);
    try dir.createDir(io, "bin", .fromMode(0o700));
    var binaries: [3]evidence.FrozenBinary = undefined;
    var identities: std.json.ArrayHashMap(evidence.BinaryIdentity) = .{};
    for (std.enums.values(Lane), 0..) |lane, index| {
        const original = try std.fs.path.join(a, &.{ call.option("binary-dir").?.text, lane_names[index] });
        binaries[index] = try measure.freezeBinary(init, dir, path, original, @tagName(lane));
        try identities.map.put(a, @tagName(lane), binaries[index].identity);
    }
    const snowman = try Io.Dir.cwd().realPathFileAlloc(io, call.option("snowman").?.text, a);
    var identity: Identity = .{ .binaries = identities, .snowman = snowman, .snowman_sha256 = try evidence.digest(io, Io.Dir.cwd(), snowman), .render_node = try Io.Dir.cwd().realPathFileAlloc(io, call.option("render-node").?.text, a), .doses = doses, .repeats = repeats, .extent = extent, .cpus = cpus, .clock_ticks_per_second = try std.fmt.parseInt(u64, try measure.command(init, &.{ "getconf", "CLK_TCK" }), 10) };
    try evidence.dump(io, dir, "identity.json", identity);
    cohort(init, dir, path, &identity, binaries) catch |err| {
        identity.failure = @errorName(err);
        try evidence.dump(io, dir, "identity.json", identity);
        return err;
    };
    identity.complete = true;
    try evidence.dump(io, dir, "identity.json", identity);
}

/// Admit and run a finite isolated live cohort.
pub fn main(init: std.process.Init) !void {
    try measure.child.installSignals();
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const bindings = try a.alloc(cli.Binding, limits.tokens);
    switch (G.parse(&grammar, args[1..], bindings, limits)) {
        .invoke => |call| try run(init, call),
        .help => |scope| {
            var buffer: [4096]u8 = undefined;
            var writer = Io.File.stdout().writerStreaming(init.io, &buffer);
            try G.writeHelp(scope, &writer.interface, .plain);
            try writer.interface.flush();
        },
        else => return error.InvalidArguments,
    }
}
