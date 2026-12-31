//! Native seeded Zoo dose-curve controller using the shared drawing lifecycle.
const std = @import("std");
const cli = @import("cli");
const measure = @import("measurement");
const evidence = measure.evidence;
const Io = std.Io;
const Lane = enum { native, baseline, reference, @"sdl-vulkan", @"sdl-software" };
const Resize = enum { none, density, letterbox };
const max_doses = 4097;
const default_doses = [_]u32{ 0, 16, 64, 256, 1024, 4096 };
const limits: cli.Limits = .{ .tokens = max_doses * 2 + 64 };
const G = cli.Grammar(enum { measure });
const grammar: G.Command = .{
    .name = "wattle-zoo-measure",
    .description = "Measure seeded headless Zoo dose curves",
    .action = .measure,
    .options = &.{
        .{ .name = "binary", .kind = .text, .required = true, .description = "Candidate workload executable" },
        .{ .name = "baseline", .kind = .text, .description = "Frozen prior Wattle executable, exact pixels" },
        .{ .name = "reference", .kind = .text, .description = "Matched Wattle executable, exact pixels" },
        .{ .name = "sdl-vulkan", .kind = .text, .description = "SDL Vulkan reference, RGB difference receipt" },
        .{ .name = "sdl-software", .kind = .text, .description = "SDL software reference, RGB difference receipt" },
        .{ .name = "resize", .kind = .flag, .description = "Alternate reduced/full extent and density" },
        .{ .name = "resize-letterbox", .kind = .flag, .description = "Alternate reduced/full letterbox" },
        .{ .name = "native-async", .kind = .flag, .description = "Explicit candidate async submission" },
        .{ .name = "baseline-async", .kind = .flag, .description = "Explicit baseline async submission" },
        .{ .name = "reference-async", .kind = .flag, .description = "Explicit reference async submission" },
        .{ .name = "out", .kind = .text, .description = "Fresh evidence directory" },
        .{ .name = "dose", .kind = .unsigned, .max_occurrences = max_doses, .description = "Sprite dose 0..4096; repeat for multiple doses" },
        .{ .name = "frames", .kind = .unsigned, .default_value = .{ .unsigned = 60 }, .description = "Measured frames 1..3600" },
        .{ .name = "width", .kind = .unsigned, .default_value = .{ .unsigned = 720 }, .description = "Width 96..4096" },
        .{ .name = "height", .kind = .unsigned, .default_value = .{ .unsigned = 520 }, .description = "Height 96..4096" },
        .{ .name = "seed", .kind = .unsigned, .default_value = .{ .unsigned = 7 }, .description = "Unsigned 32-bit seed" },
        .{ .name = "repeats", .kind = .unsigned, .default_value = .{ .unsigned = 3 }, .description = "Timing repetitions 1..20" },
        .{ .name = "cpu", .kind = .unsigned, .description = "Workload logical CPU" },
        .{ .name = "controller-cpu", .kind = .unsigned, .description = "Controller logical CPU" },
    },
};
const Library = struct { path: []const u8, sha256: evidence.Hash };
const Binary = struct { lane: Lane, frozen: evidence.FrozenBinary, asynchronous: bool };
const Identity = struct {
    schema: []const u8 = "wattle.zoo-bench/v1",
    complete: bool = false,
    binaries: std.json.ArrayHashMap(evidence.BinaryIdentity) = .{},
    sdl_libraries: std.json.ArrayHashMap(Library) = .{},
    sdl_pixel_policy: []const u8 = "SDL filter/blend; report RGB differences, preserve Wattle exact gates",
    seed: u32,
    frames: u32,
    extent: measure.Extent,
    doses: []const u32,
    repeats: u32,
    affinity_allowed: []const u32,
    benchmark_cpu: u32,
    controller_cpu: u32,
    platform: []const u8,
    mode: []const u8 = "headless",
    resize: Resize,
    native_async: bool,
    baseline_async: bool,
    reference_async: bool,
    warmup_frames: u32 = 10,
    idle_seconds: u32 = 1,
    clock_ticks_per_second: u64,
    active_sample_interval_seconds: f64 = 0.05,
    completed_runs: usize = 0,
    @"error": ?[]const u8 = null,
};
const Row = struct {
    trial: measure.Trial,
    dose: u32,
    stderr_range: [2]u64,
    /// Preserve the shared raw trial schema with Zoo-specific dose and log ranges.
    pub fn jsonStringify(self: Row, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(measure.Trial).@"struct".field_names) |field| {
            try writer.objectField(field);
            try writer.write(@field(self.trial, field));
        }
        try writer.objectField("dose");
        try writer.write(self.dose);
        try writer.objectField("stderr_range");
        try writer.write(self.stderr_range);
        try writer.endObject();
    }
};
const ScenarioResult = struct {
    lanes: std.json.ArrayHashMap(measure.Summary) = .{},
    differences: std.json.ArrayHashMap(measure.Pixels) = .{},
    /// Emit exactly the benchmark lanes and pixel comparisons that were exercised.
    pub fn jsonStringify(self: ScenarioResult, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        for (self.lanes.map.keys(), self.lanes.map.values()) |key, row| {
            try writer.objectField(key);
            try writer.write(row);
        }
        for (self.differences.map.keys(), self.differences.map.values()) |key, row| {
            try writer.objectField(key);
            try writer.write(row);
        }
        try writer.endObject();
    }
};
fn optionU32(call: G.Invocation, name: []const u8) !u32 {
    return std.math.cast(u32, (call.effectiveOption(name) orelse return error.InvalidArguments).unsigned) orelse error.ValueLimit;
}
fn isSdl(lane: Lane) bool {
    return lane == .@"sdl-vulkan" or lane == .@"sdl-software";
}
fn sdlLibrary(init: std.process.Init, binary: []const u8) !Library {
    const a = init.arena.allocator();
    const bytes = try measure.command(init, &.{ "ldd", binary });
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var path: ?[]const u8 = null;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = fields.next() orelse continue;
        if (!std.mem.startsWith(u8, name, "libSDL3.so")) continue;
        if (path != null or !std.mem.eql(u8, fields.next() orelse return error.SdlLibrary, "=>")) return error.SdlLibrary;
        path = try Io.Dir.cwd().realPathFileAlloc(init.io, fields.next() orelse return error.SdlLibrary, a);
    }
    const actual = path orelse return error.SdlLibrary;
    return .{ .path = actual, .sha256 = try evidence.digest(init.io, Io.Dir.cwd(), actual) };
}
fn execute(init: std.process.Init, output: Io.Dir, log: Io.File, identity: *const Identity, binary: Binary, workload: measure.Workload, dose: u32, memory: bool, rep: ?u32, env: *const std.process.Environ.Map) !Row {
    const a = init.arena.allocator();
    const io = init.io;
    var args: [13][]const u8 = undefined;
    var count: usize = 11;
    args[0..11].* = .{ "--measure", "--frames", try std.fmt.allocPrint(a, "{d}", .{identity.frames}), "--dose", try std.fmt.allocPrint(a, "{d}", .{dose}), "--width", try std.fmt.allocPrint(a, "{d}", .{identity.extent[0]}), "--height", try std.fmt.allocPrint(a, "{d}", .{identity.extent[1]}), "--seed", try std.fmt.allocPrint(a, "{d}", .{identity.seed}) };
    if (identity.resize != .none) {
        args[count] = if (identity.resize == .density) "--resize" else "--resize-letterbox";
        count += 1;
    }
    if (binary.asynchronous) {
        args[count] = "--async";
        count += 1;
    }
    const start = (try log.stat(io)).size;
    const result = try measure.run(io, a, output, log, binary.frozen.path, @tagName(binary.lane), workload, identity.benchmark_cpu, if (memory) .memory else .timing, rep, args[0..count], env);
    const end = (try log.stat(io)).size;
    if (isSdl(binary.lane)) {
        if (end < start or end - start > 1024 * 1024) return error.SdlLogExtent;
        const bytes = try std.heap.page_allocator.alloc(u8, @intCast(end - start));
        defer std.heap.page_allocator.free(bytes);
        if (try log.readPositionalAll(io, bytes, start) != bytes.len) return error.SdlLogExtent;
        const renderer = if (binary.lane == .@"sdl-vulkan") "renderer=gpu" else "renderer=software";
        if (std.mem.indexOf(u8, bytes, "SDL reference version=") == null or std.mem.indexOf(u8, bytes, renderer) == null) return error.SdlIdentity;
        if (binary.lane == .@"sdl-vulkan" and std.mem.indexOf(u8, bytes, "SDL reference driver=vulkan device=") == null) return error.SdlIdentity;
    }
    return .{ .trial = result, .dose = dose, .stderr_range = .{ start, end } };
}
fn cohort(init: std.process.Init, output: Io.Dir, log: Io.File, identity: *Identity, binaries: []const Binary, env: *const std.process.Environ.Map) !void {
    const io = init.io;
    const a = init.arena.allocator();
    var workloads: std.ArrayList(measure.Workload) = .empty;
    for (identity.doses) |dose| try workloads.append(a, .{ .name = try std.fmt.allocPrint(a, "dose-{d}", .{dose}), .command = "", .rounds = identity.frames, .extent = identity.extent });
    var rows: std.ArrayList(Row) = .empty;
    for (0..identity.repeats) |rep| {
        for (0..workloads.items.len) |index| {
            const dose_index = if (rep % 2 == 0) index else workloads.items.len - 1 - index;
            for (0..binaries.len) |lane_index| {
                const selected = if (binaries.len > 3) (rep + lane_index) % binaries.len else if (rep % 2 == 0) lane_index else binaries.len - 1 - lane_index;
                const row = try execute(init, output, log, identity, binaries[selected], workloads.items[dose_index], identity.doses[dose_index], false, @intCast(rep), env);
                try rows.append(a, row);
                identity.completed_runs = rows.items.len;
                try evidence.dump(io, output, "raw.json", rows.items);
            }
        }
    }
    for (workloads.items, identity.doses) |workload, dose| {
        for (0..binaries.len) |index| {
            try rows.append(a, try execute(init, output, log, identity, binaries[binaries.len - 1 - index], workload, dose, true, null, env));
            identity.completed_runs = rows.items.len;
            try evidence.dump(io, output, "raw.json", rows.items);
        }
    }
    const trials = try a.alloc(measure.Trial, rows.items.len);
    for (rows.items, trials) |row, *trial| trial.* = row.trial;
    var summary: std.json.ArrayHashMap(ScenarioResult) = .{};
    var matched = true;
    for (workloads.items) |workload| {
        var result: ScenarioResult = .{};
        for (binaries) |binary| {
            const lane = @tagName(binary.lane);
            const stats = try measure.summarize(a, trials, lane, workload.name, identity.repeats);
            try result.lanes.map.put(a, lane, stats);
            std.debug.print("{s} {s}: {d:.3} us CPU/frame\n", .{ workload.name, lane, stats.cpu_us.median });
            if (binary.lane == .native) continue;
            const pixels = try measure.pixelDifference(io, output, workload, "native", lane);
            const key = if (binary.lane == .reference) "pixels" else try std.fmt.allocPrint(a, "pixels_vs_{s}", .{lane});
            try result.differences.map.put(a, key, pixels);
            if (!isSdl(binary.lane) and !pixels.identical) matched = false;
        }
        try summary.map.put(a, workload.name, result);
    }
    try evidence.dump(io, output, "summary.json", summary);
    if (!matched) return error.PixelMismatch;
    for (binaries) |binary| {
        if (!isSdl(binary.lane)) continue;
        const expected = identity.sdl_libraries.map.get(@tagName(binary.lane)) orelse return error.SdlLibrary;
        const actual = try sdlLibrary(init, binary.frozen.path);
        if (!std.mem.eql(u8, actual.path, expected.path) or !std.mem.eql(u8, &actual.sha256, &expected.sha256)) return error.SdlLibraryChanged;
    }
}
fn run(init: std.process.Init, call: G.Invocation) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const frames = try optionU32(call, "frames");
    const repeats = try optionU32(call, "repeats");
    const extent: measure.Extent = .{ try optionU32(call, "width"), try optionU32(call, "height") };
    const seed = try optionU32(call, "seed");
    if (frames == 0 or frames > 3600 or repeats == 0 or repeats > measure.max_repeats or extent[0] < 96 or extent[0] > 4096 or extent[1] < 96 or extent[1] > 4096) return error.WorkloadLimit;
    const resize: Resize = if (call.option("resize") != null) .density else if (call.option("resize-letterbox") != null) .letterbox else .none;
    if (call.option("resize") != null and call.option("resize-letterbox") != null) return error.ResizeConflict;
    if (resize != .none and (frames % 2 != 0 or extent[0] < 192 or extent[1] < 192 or call.option("sdl-vulkan") != null or call.option("sdl-software") != null)) return error.ResizeLimit;
    if (call.option("baseline-async") != null and call.option("baseline") == null or call.option("reference-async") != null and call.option("reference") == null) return error.AsyncLaneMissing;
    var dose_storage: [max_doses]u32 = undefined;
    const dose_count = call.optionCount("dose");
    var seen: std.StaticBitSet(max_doses) = .empty;
    for (0..dose_count) |i| {
        const dose = call.optionAt("dose", i).?.unsigned;
        if (dose >= max_doses or seen.isSet(dose)) return error.DoseLimit;
        seen.set(dose);
        dose_storage[i] = @intCast(dose);
    }
    const doses = if (dose_count == 0) &default_doses else dose_storage[0..dose_count];
    const placement = try measure.affinity.chooseAffinity(init, if (call.option("cpu") != null) try optionU32(call, "cpu") else null, if (call.option("controller-cpu") != null) try optionU32(call, "controller-cpu") else null);
    try measure.affinity.pin(placement.controller);
    const output_path = try evidence.freshDirectory(init.io, init.arena.allocator(), "zig-out/bench/zoo", if (call.option("out")) |value| value.text else null);
    std.debug.print("Evidence: {s}\n", .{output_path});
    var output = try Io.Dir.openDirAbsolute(io, output_path, .{});
    defer output.close(io);
    try output.createDir(io, "bin", .fromMode(0o700));
    const log = try output.createFile(io, "stderr.log", .{ .read = true, .exclusive = true });
    defer log.close(io);
    var identity: Identity = .{ .seed = seed, .frames = frames, .extent = extent, .doses = doses, .repeats = repeats, .affinity_allowed = placement.allowed.slice(), .benchmark_cpu = placement.benchmark, .controller_cpu = placement.controller, .platform = try measure.command(init, &.{ "uname", "-a" }), .resize = resize, .native_async = call.option("native-async") != null, .baseline_async = call.option("baseline-async") != null, .reference_async = call.option("reference-async") != null, .clock_ticks_per_second = try std.fmt.parseInt(u64, try measure.command(init, &.{ "getconf", "CLK_TCK" }), 10) };
    var binaries: [5]Binary = undefined;
    var count: usize = 0;
    for (std.enums.values(Lane)) |lane| {
        const option = call.option(if (lane == .native) "binary" else @tagName(lane)) orelse continue;
        const frozen = try measure.freezeBinary(init, output, output_path, option.text, @tagName(lane));
        binaries[count] = .{ .lane = lane, .frozen = frozen, .asynchronous = switch (lane) {
            .native => identity.native_async,
            .baseline => identity.baseline_async,
            .reference => identity.reference_async,
            else => false,
        } };
        count += 1;
        try identity.binaries.map.put(a, @tagName(lane), frozen.identity);
        if (isSdl(lane)) try identity.sdl_libraries.map.put(a, @tagName(lane), try sdlLibrary(init, frozen.path));
    }
    var env = try init.environ_map.clone(a);
    defer env.deinit();
    for ([_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET" }) |key| {
        // zig-audit: acknowledge discard
        // reason: An inherited display endpoint may already be absent.
        _ = env.swapRemove(key);
    }
    try evidence.dump(io, output, "identity.json", identity);
    cohort(init, output, log, &identity, binaries[0..count], &env) catch |err| {
        identity.@"error" = @errorName(err);
        try evidence.dump(io, output, "identity.json", identity);
        return err;
    };
    identity.complete = true;
    try evidence.dump(io, output, "identity.json", identity);
}

/// Admit deterministic workloads and execute the explicitly selected headless lanes.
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

test "default dimensions and frames agree with the Zoo workload" {
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    const result = G.parse(&grammar, &.{ "--binary", "zoo" }, &bindings, .{});
    const call = switch (result) {
        .invoke => |invocation| invocation,
        else => return error.InvalidArguments,
    };
    try std.testing.expectEqual(@as(u32, 60), try optionU32(call, "frames"));
    try std.testing.expectEqual(@as(u32, 720), try optionU32(call, "width"));
    try std.testing.expectEqual(@as(u32, 520), try optionU32(call, "height"));
}
