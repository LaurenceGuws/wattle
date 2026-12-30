//! Matched transport measurements against a verified current Snowman session.
const std = @import("std");
const cli = @import("cli");
const measure = @import("measurement");
const evidence = measure.evidence;
const private = @import("snowman_session");
const Work = @import("benchmark_work.zig").Work;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sampling = measure.sampling;
const Lane = enum { native, libwayland };
const Instrument = enum { perf, strace };
const G = cli.Grammar(enum { measure });
const grammar: G.Command = .{
    .name = "wattle-window-measure",
    .description = "Measure matched transport workloads on a private Snowman session",
    .action = .measure,
    .options = &.{
        .{ .name = "binary-dir", .kind = .text, .required = true, .description = "Directory with both matched workload executables" },
        .{ .name = "snowman", .kind = .text, .required = true, .description = "Explicit Snowman session CLI executable" },
        .{ .name = "render-node", .kind = .text, .required = true, .description = "Explicit private compositor render node" },
        .{ .name = "out", .kind = .text, .description = "Fresh evidence directory" },
        .{ .name = "repeats", .kind = .unsigned, .default_value = .{ .unsigned = 7 }, .description = "Paired timing repetitions (1..20)" },
        .{ .name = "scenario", .kind = .text, .choices = cli.enumChoices(Work), .max_occurrences = 5, .description = "Measure selected scenarios; default all" },
        .{ .name = "instrument", .kind = .text, .choices = cli.enumChoices(Instrument), .description = "Optional perf or strace wrapper" },
        .{ .name = "idle", .kind = .flag, .description = "Require zero CPU ticks during one second post-work idle" },
        .{ .name = "cpu", .kind = .unsigned, .default_value = .{ .unsigned = 5 }, .description = "Client logical CPU" },
        .{ .name = "controller-cpu", .kind = .unsigned, .default_value = .{ .unsigned = 4 }, .description = "Controller logical CPU" },
        .{ .name = "compositor-cpu", .kind = .unsigned, .default_value = .{ .unsigned = 3 }, .description = "Compositor logical CPU" },
    },
};
const Stage = struct { alloc: measure.Allocation, proc: ?sampling.Sample, descriptors: ?sampling.Descriptors = null };
const Discovery = struct { globals: u64, formats: u64, cpu_ns: u64, wall_ns: u64 };
const Timing = struct { rounds: u64, units: u64, cpu_ns: u64, wall_ns: u64, callbacks: u64, regions: u64, pools: u64, moves: u64, cpu_ns_per_unit: f64, wall_ns_per_unit: f64 };
const Leases = struct { prepared: u64, completed: u64, cancelled: u64, blocked: u64 };
const Idle = struct { cpu_ticks: u64, user_ticks: u64, system_ticks: u64 };
const Trial = struct { lane: Lane, work: Work, rep: usize, artifact: evidence.Hash, instrument: ?Instrument, cold: Stage, discovery: Discovery, ready: Stage, warm: Stage, timing: Timing, leases: Leases, post: Stage, idle: ?Idle, released: Stage };
const Affinity = struct { client: u32, controller: u32, compositor: u32 };
const Identity = struct {
    schema: []const u8 = "wattle.window-transport-bench/v3",
    result: []const u8 = "started",
    repeats: usize,
    instrument: ?Instrument,
    idle_sample: bool,
    workloads: []const Work,
    affinity: Affinity,
    binaries: std.json.ArrayHashMap(evidence.BinaryIdentity),
    snowman: []const u8,
    snowman_sha256: evidence.Hash,
    config_sha256: evidence.Hash,
    runtime_cleaned: bool = false,
    runs: usize = 0,
    failure: ?[]const u8 = null,
};
const Phase = std.json.ArrayHashMap(measure.Distribution);
const Memory = struct { cold: Phase, ready: Phase, warm: Phase, post: Phase, released: Phase };
const Summary = struct { cpu_ns_per_unit: measure.Distribution, wall_ns_per_unit: measure.Distribution, discovery_cpu_ns: measure.Distribution, memory: ?Memory };
const Pair = struct { native: Summary, libwayland: Summary, paired_c_over_native_cpu: measure.Distribution };
const names = std.enums.values(Work);

fn stage(init: std.process.Init, pipe: *measure.child.Pipe, name: []const u8, instrument: ?Instrument, census: bool) !Stage {
    const alloc = try measure.readAllocation(init.io, pipe, name);
    const a = init.arena.allocator();
    return .{ .alloc = alloc, .proc = if (instrument == null) try sampling.sample(init.io, a, pipe.child.pid) else null, .descriptors = if (instrument == null and census) try sampling.descriptorLinks(init.io, a, pipe.child.pid) else null };
}
fn receipt(comptime count: usize, io: Io, pipe: *measure.child.Pipe, name: []const u8) ![count]u64 {
    var buffer: [512]u8 = undefined;
    var fields = std.mem.tokenizeScalar(u8, try pipe.line(io, &buffer), ' ');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidReceipt, name)) return error.InvalidReceipt;
    var values: [count]u64 = undefined;
    for (&values) |*value| value.* = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidReceipt, 10);
    if (fields.next() != null) return error.InvalidReceipt;
    return values;
}
fn number(x: u64) f64 {
    return @floatFromInt(x);
}

fn execute(init: std.process.Init, output: Io.Dir, output_path: []const u8, session: *const private.Session, binary: evidence.FrozenBinary, lane: Lane, work: Work, rep: usize, cpu: u32, instrument: ?Instrument, idle_sample: bool, discovered: *?[2]u64) !Trial {
    const a = init.arena.allocator();
    const io = init.io;
    const label = try std.fmt.allocPrint(a, "{d}-{t}-{t}", .{ rep, work, lane });
    const stderr = try output.createFile(io, try std.fmt.allocPrint(a, "{s}.stderr", .{label}), .{ .exclusive = true });
    defer stderr.close(io);
    var argv: std.ArrayList([]const u8) = .empty;
    if (instrument) |mode| {
        const log_name = try std.fmt.allocPrint(a, "{s}/{s}.{t}", .{ output_path, label, mode });
        switch (mode) {
            .perf => try argv.appendSlice(a, &.{ "perf", "stat", "--no-big-num", "-x,", "-e", "instructions:u,cycles:u,task-clock,context-switches,page-faults", "-o", log_name, "--" }),
            .strace => try argv.appendSlice(a, &.{ "strace", "-c", "-f", "-e", "trace=sendmsg,recvmsg,poll,ppoll,read,write,fcntl,close,mmap,munmap,brk,mremap,dup,dup2,dup3,futex", "-o", log_name, "--" }),
        }
    }
    var cpu_buffer: [16]u8 = undefined;
    try argv.appendSlice(a, &.{ "taskset", "-c", try std.fmt.bufPrint(&cpu_buffer, "{d}", .{cpu}), binary.path, @tagName(work) });
    var pipe = try measure.child.Pipe.spawn(io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .pipe, .stderr = .{ .file = stderr }, .pgid = 0, .environ_map = &session.env });
    defer pipe.deinit(io);
    const cold = try stage(init, &pipe, "cold", instrument, true);
    try pipe.send(io, "s");
    const discovery = try receipt(4, io, &pipe, "discovery");
    if (discovery[0] == 0 or discovery[1] == 0) return error.DiscoveryMissing;
    const found = [2]u64{ discovery[0], discovery[1] };
    if (discovered.*) |previous| {
        if (!std.mem.eql(u64, &previous, &found)) return error.DiscoveryMismatch;
    } else discovered.* = found;
    const ready = try stage(init, &pipe, "ready", instrument, true);
    try pipe.send(io, "w");
    const warm = try stage(init, &pipe, "warm", instrument, false);
    try pipe.send(io, "r");
    const timing = try receipt(8, io, &pipe, "timing");
    const units = work.rounds() * work.units();
    if (timing[0] != work.rounds() or timing[1] != work.units() or timing[2] == 0 or timing[3] == 0 or
        timing[4] != (if (work == .batch) units else work.rounds()) or timing[5] != (if (work == .region) units else 0) or timing[6] != (if (work.fdWork()) units else 0) or timing[7] != (if (work == .fd_move) units else 0)) return error.WorkloadMismatch;
    const leases = try receipt(4, io, &pipe, "leases");
    if (leases[0] != try std.math.add(u64, leases[1], leases[2]) or (leases[0] > 0) != (lane == .libwayland)) return error.LeaseMismatch;
    const post = try stage(init, &pipe, "post", instrument, true);
    if (post.proc) |sample| {
        if (sample.threads != 1 or !sampling.sameDescriptors(ready.descriptors.?, post.descriptors.?)) return error.RetainedDescriptors;
    }
    const idle: ?Idle = if (idle_sample) blk: {
        const before = try sampling.stat(io, pipe.child.pid);
        try io.sleep(.fromSeconds(1), .awake);
        const after = try sampling.stat(io, pipe.child.pid);
        if (before.cpu_ticks != after.cpu_ticks) return error.IdleCpu;
        break :blk .{ .cpu_ticks = 0, .user_ticks = after.user_ticks - before.user_ticks, .system_ticks = after.system_ticks - before.system_ticks };
    } else null;
    try pipe.send(io, "d");
    const released = try stage(init, &pipe, "released", instrument, true);
    if (released.alloc.live_bytes != 0 or released.alloc.allocations != released.alloc.frees) return error.AllocationLeak;
    if (released.descriptors) |descriptors| if (!sampling.sameDescriptors(cold.descriptors.?, descriptors)) return error.DescriptorRetirement;
    try pipe.send(io, "q");
    try pipe.expectEof(io);
    try pipe.finish(io);
    try session.alive();
    return .{ .lane = lane, .work = work, .rep = rep, .artifact = binary.identity.sha256, .instrument = instrument, .cold = cold, .discovery = .{ .globals = discovery[0], .formats = discovery[1], .cpu_ns = discovery[2], .wall_ns = discovery[3] }, .ready = ready, .warm = warm, .timing = .{ .rounds = timing[0], .units = timing[1], .cpu_ns = timing[2], .wall_ns = timing[3], .callbacks = timing[4], .regions = timing[5], .pools = timing[6], .moves = timing[7], .cpu_ns_per_unit = number(timing[2]) / number(units), .wall_ns_per_unit = number(timing[3]) / number(units) }, .leases = .{ .prepared = leases[0], .completed = leases[1], .cancelled = leases[2], .blocked = leases[3] }, .post = post, .idle = idle, .released = released };
}
fn summarize(a: Allocator, trials: []const *const Trial, instrument: ?Instrument) !Summary {
    var cpu: [measure.max_repeats]f64 = undefined;
    var wall: [measure.max_repeats]f64 = undefined;
    var discovery: [measure.max_repeats]f64 = undefined;
    for (trials, 0..) |trial, i| {
        cpu[i] = trial.timing.cpu_ns_per_unit;
        wall[i] = trial.timing.wall_ns_per_unit;
        discovery[i] = number(trial.discovery.cpu_ns);
    }
    var memory: ?Memory = null;
    if (instrument == null) {
        var phases: Memory = undefined;
        inline for (@typeInfo(Memory).@"struct".field_names) |name| {
            var phase: Phase = .{};
            for (@field(trials[0].*, name).proc.?.smaps.map.keys()) |key| {
                var numbers: [measure.max_repeats]f64 = undefined;
                for (trials, 0..) |trial, i| numbers[i] = number(try sampling.get(@field(trial.*, name).proc.?.smaps, key));
                try phase.map.put(a, key, measure.distribution(numbers[0..trials.len]));
            }
            @field(phases, name) = phase;
        }
        memory = phases;
    }
    return .{ .cpu_ns_per_unit = measure.distribution(cpu[0..trials.len]), .wall_ns_per_unit = measure.distribution(wall[0..trials.len]), .discovery_cpu_ns = measure.distribution(discovery[0..trials.len]), .memory = memory };
}
fn cohort(init: std.process.Init, output: Io.Dir, output_path: []const u8, session: *private.Session, identity: *Identity, binaries: [2]evidence.FrozenBinary) !void {
    const a = init.arena.allocator();
    var trials: std.ArrayList(Trial) = .empty;
    var rng = std.Random.DefaultPrng.init(20261129);
    var discovery: ?[2]u64 = null;
    for (0..identity.repeats) |rep| {
        var order: [names.len]Work = undefined;
        @memcpy(order[0..identity.workloads.len], identity.workloads);
        rng.random().shuffle(Work, order[0..identity.workloads.len]);
        for (order[0..identity.workloads.len], 0..) |work, index| {
            for (0..2) |offset| {
                const lane_index = (rep + index + offset) % 2;
                const lane: Lane = @fromBackingInt(@intCast(lane_index));
                const trial = try execute(init, output, output_path, session, binaries[lane_index], lane, work, rep, identity.affinity.client, identity.instrument, identity.idle_sample, &discovery);
                try trials.append(a, trial);
                identity.runs += 1;
                try evidence.dump(init.io, output, "raw.json", trials.items);
                std.debug.print("{d} {t} {t} {d:.3} ns/unit\n", .{ rep, work, lane, trial.timing.cpu_ns_per_unit });
            }
        }
    }
    var summary: std.json.ArrayHashMap(Pair) = .{};
    for (identity.workloads) |work| {
        var paired: [2][measure.max_repeats]*const Trial = undefined;
        for (trials.items) |*trial| if (trial.work == work) {
            paired[@backingInt(trial.lane)][trial.rep] = trial;
        };
        var ratios: [measure.max_repeats]f64 = undefined;
        for (0..identity.repeats) |rep| ratios[rep] = paired[1][rep].timing.cpu_ns_per_unit / paired[0][rep].timing.cpu_ns_per_unit;
        try summary.map.put(a, @tagName(work), .{ .native = try summarize(a, paired[0][0..identity.repeats], identity.instrument), .libwayland = try summarize(a, paired[1][0..identity.repeats], identity.instrument), .paired_c_over_native_cpu = measure.distribution(ratios[0..identity.repeats]) });
    }
    try evidence.dump(init.io, output, "summary.json", summary);
}
fn executeSession(init: std.process.Init, output: Io.Dir, output_path: []const u8, session: *private.Session, identity: *Identity, binaries: [2]evidence.FrozenBinary) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(init.io, session.attachment_path, init.arena.allocator(), .limited(64 * 1024));
    try output.writeFile(init.io, .{ .sub_path = "attachment.json", .data = bytes });
    try cohort(init, output, output_path, session, identity, binaries);
    const log = try output.readFileAlloc(init.io, "compositor.log", init.arena.allocator(), .limited(4 * 1024 * 1024));
    if (std.mem.indexOf(u8, log, "error in client communication") != null) return error.CompositorProtocol;
}

fn run(init: std.process.Init, call: G.Invocation) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const repeats = call.effectiveOption("repeats").?.unsigned;
    if (repeats == 0 or repeats > measure.max_repeats) return error.RepeatLimit;
    var scenarios: [names.len]Work = undefined;
    const count = call.optionCount("scenario");
    if (count == 0) @memcpy(&scenarios, names) else for (0..count) |i| {
        const work = call.optionAt("scenario", i).?.asEnum(Work).?;
        if (std.mem.indexOfScalar(Work, scenarios[0..i], work) != null) return error.DuplicateScenario;
        scenarios[i] = work;
    }
    const instrument = if (call.option("instrument")) |option| option.asEnum(Instrument).? else null;
    const idle = call.option("idle") != null;
    if (instrument != null and idle) return error.InstrumentIdleConflict;
    const affinity: Affinity = .{ .client = std.math.cast(u32, call.effectiveOption("cpu").?.unsigned) orelse return error.InvalidCpu, .controller = std.math.cast(u32, call.effectiveOption("controller-cpu").?.unsigned) orelse return error.InvalidCpu, .compositor = std.math.cast(u32, call.effectiveOption("compositor-cpu").?.unsigned) orelse return error.InvalidCpu };
    const allowed = try sampling.allowedCpus();
    for ([_]u32{ affinity.client, affinity.controller, affinity.compositor }) |cpu| if (std.mem.indexOfScalar(u32, allowed.slice(), cpu) == null) return error.InvalidCpu;
    const output_path = try evidence.freshDirectory(init, "zig-out/bench/window", if (call.option("out")) |option| option.text else null);
    std.debug.print("Evidence: {s}\n", .{output_path});
    var output = try Io.Dir.openDirAbsolute(io, output_path, .{});
    defer output.close(io);
    try output.createDir(io, "bin", .fromMode(0o700));
    const bin_dir = call.option("binary-dir").?.text;
    var binaries: [2]evidence.FrozenBinary = undefined;
    var identities: std.json.ArrayHashMap(evidence.BinaryIdentity) = .{};
    for (std.enums.values(Lane), 0..) |lane, i| {
        const source = try std.fmt.allocPrint(a, "{s}/wattle-window-bench-{t}", .{ bin_dir, lane });
        binaries[i] = try evidence.freezeBinary(init, output, output_path, source, @tagName(lane));
        try identities.map.put(a, @tagName(lane), binaries[i].identity);
    }
    const snowy = try Io.Dir.cwd().realPathFileAlloc(io, call.option("snowman").?.text, a);
    const render_node = call.option("render-node").?.text;
    const config = .{ .schema = "snowman-config/v3", .backend = .{ .driver = "headless", .input = "none", .headless_outputs = @as(u8, 2) }, .renderer = .{ .render_node = render_node }, .session = .{ .publish_environment = false }, .outputs = .{
        .{ .name = "HEADLESS-2", .mode = .{ .width = @as(u32, 1280), .height = @as(u32, 720), .refresh_mhz = @as(u32, 60000) }, .scale = .{ .numerator = @as(u32, 1), .denominator = @as(u32, 1) }, .at = .{ .x = @as(i32, 0), .y = @as(i32, 0) } },
        .{ .name = "HEADLESS-1", .mode = .{ .width = @as(u32, 1536), .height = @as(u32, 960), .refresh_mhz = @as(u32, 60000) }, .scale = .{ .numerator = @as(u32, 3), .denominator = @as(u32, 2) }, .at = .{ .x = @as(i32, 1280), .y = @as(i32, 0) } },
    } };
    try evidence.dump(io, output, "snowman.json", config);
    var identity: Identity = .{ .repeats = repeats, .instrument = instrument, .idle_sample = idle, .workloads = scenarios[0..if (count == 0) names.len else count], .affinity = affinity, .binaries = identities, .snowman = snowy, .snowman_sha256 = try evidence.digest(io, Io.Dir.cwd(), snowy), .config_sha256 = try evidence.digest(io, output, "snowman.json") };
    try evidence.dump(io, output, "identity.json", identity);
    errdefer {
        identity.result = "failed";
        evidence.dump(io, output, "identity.json", identity) catch |write_err| std.log.err("receipt: {t}", .{write_err});
    }
    try sampling.pin(affinity.controller);
    const log = try output.createFile(io, "compositor.log", .{ .exclusive = true });
    defer log.close(io);
    var session = try private.Session.open(init, snowy, try std.fs.path.join(a, &.{ output_path, "snowman.json" }), log, affinity.compositor);
    const result = executeSession(init, output, output_path, &session, &identity, binaries);
    session.close(io) catch |err| {
        identity.failure = @errorName(err);
        return err;
    };
    identity.runtime_cleaned = true;
    result catch |err| {
        identity.failure = @errorName(err);
        return err;
    };
    identity.result = "pass";
    try evidence.dump(io, output, "identity.json", identity);
}

/// Admit finite scenarios and execute the private paired transport benchmark.
pub fn main(init: std.process.Init) !void {
    try measure.child.installSignals();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    switch (G.parse(&grammar, args[1..], &bindings, .{})) {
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

test "transport measurement has explicit default affinity and repetitions" {
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    const result = G.parse(&grammar, &.{ "--binary-dir", "bin", "--snowman", "snowman", "--render-node", "/dev/dri/renderD128" }, &bindings, .{});
    const call = switch (result) {
        .invoke => |invocation| invocation,
        else => return error.InvalidArguments,
    };
    try std.testing.expectEqual(@as(u64, 5), call.effectiveOption("cpu").?.unsigned);
    try std.testing.expectEqual(@as(u64, 7), call.effectiveOption("repeats").?.unsigned);
}
