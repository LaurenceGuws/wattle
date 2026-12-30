//! Linux renderer measurement controller for the exact finite workload protocol.
const std = @import("std");
const cli = @import("cli");
const process = @import("process");
const measure = @import("measurement");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Selection = enum { all, synthetic, core, fractional, wallpaper, ui, @"opaque", linear, composite, rgba, mask, mixed, mapped, ordered, sampled };
const Scenario = struct { group: Selection, workload: measure.Workload };
const scenarios = [_]Scenario{
    .{ .group = .core, .workload = .{ .name = "solid", .command = "s", .rounds = 800, .extent = .{ 720, 520 } } },
    .{ .group = .core, .workload = .{ .name = "glyph", .command = "g", .rounds = 400, .extent = .{ 720, 520 } } },
    .{ .group = .core, .workload = .{ .name = "image", .command = "i", .rounds = 80, .extent = .{ 720, 520 } } },
    .{ .group = .fractional, .workload = .{ .name = "glyph_fractional", .command = "f", .rounds = 400, .extent = .{ 720, 520 } } },
    .{ .group = .wallpaper, .workload = .{ .name = "wallpaper_down", .command = "d", .rounds = 40, .extent = .{ 1920, 1080 }, .source = "inputs/wallpaper_down.xrgb" } },
    .{ .group = .wallpaper, .workload = .{ .name = "wallpaper_up", .command = "u", .rounds = 20, .extent = .{ 3840, 2160 }, .source = "inputs/wallpaper_up.xrgb" } },
    .{ .group = .ui, .workload = .{ .name = "ui_1x", .command = "t", .rounds = 200, .extent = .{ 720, 520 } } },
    .{ .group = .ui, .workload = .{ .name = "ui_1_25x", .command = "v", .rounds = 200, .extent = .{ 900, 650 } } },
    .{ .group = .@"opaque", .workload = .{ .name = "opaque_720", .command = "n", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .@"opaque", .workload = .{ .name = "upload_720", .command = "u", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .@"opaque", .workload = .{ .name = "opaque_4k", .command = "N", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .@"opaque", .workload = .{ .name = "upload_4k", .command = "U", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .linear, .workload = .{ .name = "linear_720", .command = "l", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .linear, .workload = .{ .name = "linear_upload_720", .command = "b", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .linear, .workload = .{ .name = "linear_4k", .command = "L", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .linear, .workload = .{ .name = "linear_upload_4k", .command = "B", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .rgba, .workload = .{ .name = "rgba_720", .command = "a", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .rgba, .workload = .{ .name = "rgba_upload_720", .command = "v", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .rgba, .workload = .{ .name = "rgba_4k", .command = "A", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .rgba, .workload = .{ .name = "rgba_upload_4k", .command = "V", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .mask, .workload = .{ .name = "mask_720", .command = "m", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .mask, .workload = .{ .name = "mask_4k", .command = "M", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .mixed, .workload = .{ .name = "mixed_720", .command = "t", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .mixed, .workload = .{ .name = "mixed_4k", .command = "T", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .mapped, .workload = .{ .name = "mapped_720", .command = "q", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .mapped, .workload = .{ .name = "mapped_4k", .command = "Q", .rounds = 30, .extent = .{ 3840, 2160 } } },
    .{ .group = .ordered, .workload = .{ .name = "ordered_720", .command = "o", .rounds = 100, .extent = .{ 720, 520 } } },
    .{ .group = .ordered, .workload = .{ .name = "ordered_4k", .command = "O", .rounds = 30, .extent = .{ 3840, 2160 } } },
};

fn selected(selection: Selection, group: Selection) bool {
    return switch (selection) {
        .all => group == .core or group == .fractional or group == .wallpaper,
        .synthetic => group == .core or group == .fractional,
        .sampled => group != .core and group != .fractional and group != .wallpaper and group != .ui,
        .composite => group == .rgba or group == .mask or group == .mixed or group == .mapped or group == .ordered,
        else => selection == group,
    };
}
const G = cli.Grammar(enum { measure });
const grammar: G.Command = .{
    .name = "wattle-measure",
    .description = "Measure finite renderer workloads and retain exact receipts",
    .action = .measure,
    .arguments = &.{.{ .name = "NATIVE", .description = "Native workload executable" }},
    .options = &.{
        .{ .name = "reference", .description = "Independent reference executable", .kind = .text },
        .{ .name = "require-reference-match", .description = "Require exact reference pixels", .kind = .flag },
        .{ .name = "baseline-native", .description = "Frozen Wattle executable", .kind = .text },
        .{ .name = "zig", .description = "Exact compiler executable", .kind = .text, .required = true },
        .{ .name = "optimize", .description = "Workload optimization", .kind = .text, .required = true },
        .{ .name = "target", .description = "Workload target", .kind = .text, .required = true },
        .{ .name = "cpu-query", .description = "Workload CPU query", .kind = .text, .required = true },
        .{ .name = "cpu-model", .description = "Workload CPU model", .kind = .text, .required = true },
        .{ .name = "fixture-dir", .description = "Frozen wallpaper directory", .kind = .text, .required = true },
        .{ .name = "out", .description = "Fresh evidence directory", .kind = .text },
        .{ .name = "repeats", .description = "Timing repetitions (1..20)", .kind = .unsigned, .default_value = .{ .unsigned = 5 } },
        .{ .name = "cpu", .description = "Workload logical CPU", .kind = .unsigned },
        .{ .name = "controller-cpu", .description = "Controller logical CPU", .kind = .unsigned },
        .{ .name = "workloads", .description = "Workload selection", .kind = .text, .choices = cli.enumChoices(Selection), .default_value = .{ .text = "synthetic" } },
    },
};

const Binary = struct { name: []const u8, path: []const u8 };
const BinaryIdentity = struct { sha256: measure.Hash, bytes: u64, source: []const u8 };
const CpuTopology = [2][]const u8;
const Wallpaper = struct { fixture: []const u8, sha256: []const u8, source_extent: measure.Extent, target_extent: measure.Extent, crop: [4]u32 };
const wallpapers = [_]Wallpaper{
    .{ .fixture = "lake-mountain.jpg", .sha256 = "851d845b2be14f006dae46799dd28be86c923f885292a5feb950c3f66b8bb1d8", .source_extent = .{ 3840, 2560 }, .target_extent = .{ 1920, 1080 }, .crop = .{ 0, 200, 3840, 2160 } },
    .{ .fixture = "suttle-sunset.png", .sha256 = "2f84f63c2ae04ec723d9b41943fe2f15aa93eab3d70bb080b3c2fc7fc9d61540", .source_extent = .{ 1920, 1280 }, .target_extent = .{ 3840, 2160 }, .crop = .{ 0, 100, 1920, 1080 } },
};
const WallpaperIdentity = struct {
    fixture: []const u8,
    sha256: []const u8,
    source_extent: measure.Extent,
    target_extent: measure.Extent,
    crop: [4]u32,
    decoded_sha256: measure.Hash,
    decoded_bytes: usize,
    byteorder: []const u8,
    decoder: []const u8,
    preparation_wall_ns: u64,
    command: []const []const u8,
    input: []const u8,
};
const Identity = struct {
    schema: []const u8 = "wattle.bench/v4",
    complete: bool = false,
    platform: []const u8,
    zig_version: []const u8,
    zig_sha256: measure.Hash,
    codegen: []const u8,
    linker: []const u8 = "zig",
    optimization: []const u8,
    target_query: []const u8,
    cpu_query: []const u8,
    cpu_model: []const u8,
    binaries: std.json.ArrayHashMap(BinaryIdentity) = .{},
    affinity_allowed: []const u32,
    benchmark_cpu: u32,
    controller_cpu: u32,
    cpu_core: ?CpuTopology,
    controller_core: ?CpuTopology,
    clock_ticks_per_second: u64,
    page_size_bytes: u64,
    repeats: u32,
    require_reference_match: bool,
    workloads: std.json.ArrayHashMap(u32) = .{},
    target_extents: std.json.ArrayHashMap(measure.Extent) = .{},
    wallpaper_inputs: std.json.ArrayHashMap(WallpaperIdentity) = .{},
    idle_seconds: u32 = 1,
    active_sample_interval_seconds: f64 = 0.05,
    host_cpu_pressure_before: ?[]const u8,
    completed_runs: ?usize = null,
};
const Result = struct {
    native: measure.Summary,
    baseline: ?measure.Summary = null,
    reference: ?measure.Summary = null,
    pixels: ?measure.Pixels = null,
    pixels_vs_baseline: ?measure.Pixels = null,

    /// Keep scenario objects limited to the lanes actually exercised.
    pub fn jsonStringify(self: Result, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("native");
        try writer.write(self.native);
        inline for (.{ "reference", "baseline", "pixels", "pixels_vs_baseline" }) |field| {
            if (@field(self, field)) |value| {
                try writer.objectField(field);
                try writer.write(value);
            }
        }
        try writer.endObject();
    }
};

fn command(init: std.process.Init, argv: []const []const u8) ![]const u8 {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, argv, "/", null, .fromSeconds(10), null, .{});
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return error.CommandFailed;
    return a.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n\t"));
}

fn cpuTopology(init: std.process.Init, cpu: u32) ?CpuTopology {
    const a = init.arena.allocator();
    var result: CpuTopology = undefined;
    for ([_][]const u8{ "physical_package_id", "core_id" }, 0..) |key, i| {
        var buffer: [160]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "/sys/devices/system/cpu/cpu{d}/topology/{s}", .{ cpu, key }) catch return null;
        const bytes = measure.sampling.readPath(init.io, a, path) catch return null;
        result[i] = std.mem.trim(u8, bytes, " \n\t");
    }
    return result;
}
fn sameTopology(first: ?CpuTopology, second: ?CpuTopology) bool {
    if (first == null or second == null) return false;
    return std.mem.eql(u8, first.?[0], second.?[0]) and std.mem.eql(u8, first.?[1], second.?[1]);
}

fn freshDirectory(init: std.process.Init, requested: ?[]const u8) ![]const u8 {
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    if (requested) |path| {
        if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(init.io, parent);
        try cwd.createDir(init.io, path, .fromMode(0o700));
        return cwd.realPathFileAlloc(init.io, path, a);
    }
    try cwd.createDirPath(init.io, "zig-out/bench/render");
    var random: [12]u8 = undefined;
    init.io.random(&random);
    const name = try std.fmt.allocPrint(a, "zig-out/bench/render/run-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try cwd.createDir(init.io, name, .fromMode(0o700));
    return cwd.realPathFileAlloc(init.io, name, a);
}

fn freeze(init: std.process.Init, output: Io.Dir, identity: *Identity, binary: *Binary, output_path: []const u8) !void {
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    const source = try cwd.realPathFileAlloc(init.io, binary.path, a);
    try cwd.access(init.io, source, .{ .execute = true });
    const meta = try cwd.statFile(init.io, source, .{});
    if (meta.kind != .file) return error.InvalidExecutable;
    const expected = try measure.digest(init.io, cwd, source);
    const dest = try std.fmt.allocPrint(a, "bin/{s}-bench", .{binary.name});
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
    if (!std.mem.eql(u8, &expected, &(try measure.digest(init.io, output, dest)))) return error.ExecutableChanged;
    try identity.binaries.map.put(a, binary.name, .{ .sha256 = expected, .bytes = copied, .source = source });
    binary.path = try std.fs.path.join(a, &.{ output_path, dest });
}

fn prepareWallpapers(init: std.process.Init, output: Io.Dir, stderr: Io.File, fixture_dir: []const u8, identity: *Identity) !void {
    const a = init.arena.allocator();
    const version = try command(init, &.{ "magick", "-version" });
    try output.createDir(init.io, "inputs", .fromMode(0o700));
    for (wallpapers, [_][]const u8{ "wallpaper_down", "wallpaper_up" }) |entry, name| {
        const fixture = try std.fs.path.join(a, &.{ fixture_dir, entry.fixture });
        if (!std.mem.eql(u8, entry.sha256, &(try measure.digest(init.io, Io.Dir.cwd(), fixture)))) return error.FixtureHash;
        const count = @as(usize, entry.source_extent[0]) * entry.source_extent[1];
        const args = [_][]const u8{ "magick", fixture, "-alpha", "off", "-colorspace", "sRGB", "-depth", "8", "RGB:-" };
        const start = measure.child.now(init.io);
        var pipe = try measure.child.Pipe.spawn(init.io, .{ .argv = &args, .stdin = .pipe, .stdout = .pipe, .stderr = .{ .file = stderr }, .pgid = 0 });
        defer pipe.deinit(init.io);
        const rgb = try std.heap.page_allocator.alloc(u8, count * 3);
        defer std.heap.page_allocator.free(rgb);
        try pipe.exact(init.io, rgb);
        try pipe.expectEof(init.io);
        try pipe.finish(init.io);
        const words = try std.heap.page_allocator.alloc(u32, count);
        defer std.heap.page_allocator.free(words);
        for (words, 0..) |*pixel, index| pixel.* = @as(u32, rgb[index * 3]) << 16 | @as(u32, rgb[index * 3 + 1]) << 8 | rgb[index * 3 + 2];
        const path = try std.fmt.allocPrint(a, "inputs/{s}.xrgb", .{name});
        const bytes = std.mem.sliceAsBytes(words);
        try output.writeFile(init.io, .{ .sub_path = path, .data = bytes });
        try identity.wallpaper_inputs.map.put(a, name, .{ .fixture = entry.fixture, .sha256 = entry.sha256, .source_extent = entry.source_extent, .target_extent = entry.target_extent, .crop = entry.crop, .decoded_sha256 = measure.hash(bytes), .decoded_bytes = bytes.len, .byteorder = @tagName(@import("builtin").cpu.arch.endian()), .decoder = version, .preparation_wall_ns = measure.child.now(init.io) - start, .command = try a.dupe([]const u8, &args), .input = path });
    }
}

fn run(init: std.process.Init, call: G.Invocation) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const repeats = call.option("repeats").?.unsigned;
    if (repeats == 0 or repeats > measure.max_repeats) return error.RepeatLimit;
    const selection = call.option("workloads").?.asEnum(Selection).?;
    if (call.option("require-reference-match") != null and call.option("reference") == null) return error.ReferenceRequired;
    const allowed = try measure.sampling.allowedCpus();
    const cpus = allowed.slice();
    const cpu = if (call.option("cpu")) |value| std.math.cast(u32, value.unsigned) orelse return error.InvalidCpu else cpus[cpus.len - 1];
    if (std.mem.indexOfScalar(u32, cpus, cpu) == null) return error.InvalidCpu;
    const benchmark_topology = cpuTopology(init, cpu);
    var controller = cpu;
    for (cpus) |candidate| {
        if (candidate == cpu) continue;
        if (controller == cpu) controller = candidate;
        if (!sameTopology(benchmark_topology, cpuTopology(init, candidate))) {
            controller = candidate;
            break;
        }
    }
    if (call.option("controller-cpu")) |value| controller = std.math.cast(u32, value.unsigned) orelse return error.InvalidCpu;
    if (std.mem.indexOfScalar(u32, cpus, controller) == null) return error.InvalidCpu;
    const output_path = try freshDirectory(init, if (call.option("out")) |value| value.text else null);
    std.debug.print("Evidence: {s}\n", .{output_path});
    var output = try Io.Dir.openDirAbsolute(io, output_path, .{});
    defer output.close(io);
    try output.createDir(io, "bin", .fromMode(0o700));
    const stderr = try output.createFile(io, "stderr.log", .{ .exclusive = true });
    defer stderr.close(io);
    try measure.sampling.pin(controller);
    const zig = try Io.Dir.cwd().realPathFileAlloc(io, call.option("zig").?.text, a);
    var identity: Identity = .{
        .platform = try command(init, &.{ "uname", "-a" }),
        .zig_version = try command(init, &.{ zig, "version" }),
        .zig_sha256 = try measure.digest(io, Io.Dir.cwd(), zig),
        .codegen = if (std.mem.eql(u8, call.option("optimize").?.text, "debug")) "zig" else "llvm",
        .optimization = call.option("optimize").?.text,
        .target_query = call.option("target").?.text,
        .cpu_query = call.option("cpu-query").?.text,
        .cpu_model = call.option("cpu-model").?.text,
        .affinity_allowed = cpus,
        .benchmark_cpu = cpu,
        .controller_cpu = controller,
        .cpu_core = benchmark_topology,
        .controller_core = cpuTopology(init, controller),
        .clock_ticks_per_second = try std.fmt.parseInt(u64, try command(init, &.{ "getconf", "CLK_TCK" }), 10),
        .page_size_bytes = try std.fmt.parseInt(u64, try command(init, &.{ "getconf", "PAGESIZE" }), 10),
        .repeats = @intCast(repeats),
        .require_reference_match = call.option("require-reference-match") != null,
        .host_cpu_pressure_before = measure.sampling.readPath(io, a, "/proc/pressure/cpu") catch null,
    };
    var binaries: [3]Binary = undefined;
    var count: usize = 1;
    binaries[0] = .{ .name = "native", .path = call.argument(0).?.text };
    for ([_][]const u8{ "reference", "baseline-native" }, [_][]const u8{ "reference", "baseline" }) |option, name| {
        if (call.option(option)) |value| {
            binaries[count] = .{ .name = name, .path = value.text };
            count += 1;
        }
    }
    for (binaries[0..count]) |*binary| try freeze(init, output, &identity, binary, output_path);
    var workloads: [scenarios.len]measure.Workload = undefined;
    var workload_count: usize = 0;
    for (scenarios) |scenario| {
        if (!selected(selection, scenario.group)) continue;
        workloads[workload_count] = scenario.workload;
        workload_count += 1;
        try identity.workloads.map.put(a, scenario.workload.name, scenario.workload.rounds);
        try identity.target_extents.map.put(a, scenario.workload.name, scenario.workload.extent);
    }
    try measure.dump(io, output, "identity.json", identity);
    if (selection == .all or selection == .wallpaper) try prepareWallpapers(init, output, stderr, call.option("fixture-dir").?.text, &identity);
    try measure.dump(io, output, "identity.json", identity);
    var trials: std.ArrayList(measure.Trial) = .empty;
    for (0..repeats) |rep| {
        for (workloads[0..workload_count]) |workload| {
            for (0..count) |index| {
                const lane = binaries[(rep + index) % count];
                const trial = try measure.run(io, a, output, stderr, lane.path, lane.name, workload, cpu, false, @intCast(rep), &.{}, null);
                try trials.append(a, trial);
                try measure.dump(io, output, "raw.json", trials.items);
                std.debug.print("{d} {s} {s} CPU {d:.6} ms/frame\n", .{ rep, workload.name, lane.name, trial.cpu_ns_per_frame / 1e6 });
            }
        }
    }
    for (workloads[0..workload_count]) |workload| {
        for (0..count) |index| {
            const lane = binaries[count - 1 - index];
            try trials.append(a, try measure.run(io, a, output, stderr, lane.path, lane.name, workload, cpu, true, null, &.{}, null));
            try measure.dump(io, output, "raw.json", trials.items);
        }
    }
    var summary: std.json.ArrayHashMap(Result) = .{};
    var match = true;
    for (workloads[0..workload_count]) |workload| {
        var row: Result = .{ .native = try measure.summarize(a, trials.items, "native", workload.name, repeats) };
        if (call.option("reference") != null) {
            row.reference = try measure.summarize(a, trials.items, "reference", workload.name, repeats);
            row.pixels = try measure.pixelDifference(io, output, workload, "native", "reference");
            if (identity.require_reference_match and !row.pixels.?.identical) match = false;
        }
        if (call.option("baseline-native") != null) {
            row.baseline = try measure.summarize(a, trials.items, "baseline", workload.name, repeats);
            row.pixels_vs_baseline = try measure.pixelDifference(io, output, workload, "native", "baseline");
            if (!row.pixels_vs_baseline.?.identical) match = false;
        }
        try summary.map.put(a, workload.name, row);
        std.debug.print("{s}: {d:.3} us CPU/frame\n", .{ workload.name, row.native.cpu_us.median });
    }
    try measure.dump(io, output, "summary.json", summary);
    if (!match) return error.PixelMismatch;
    identity.complete = true;
    identity.completed_runs = trials.items.len;
    try measure.dump(io, output, "identity.json", identity);
    std.debug.print("COMPLETE {d} runs: {s}\n", .{ trials.items.len, output_path });
}

/// Admit the bounded measurement command and execute its owned trials.
pub fn main(init: std.process.Init) !void {
    try measure.child.installSignals();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    switch (G.parse(&grammar, args[1..], &bindings, .{})) {
        .invoke => |call| try run(init, call),
        .help => |scope| {
            var buffer: [4096]u8 = undefined;
            var output = Io.File.stdout().writerStreaming(init.io, &buffer);
            try G.writeHelp(scope, &output.interface, .plain);
            try output.interface.flush();
        },
        else => return error.InvalidArguments,
    }
}

test {
    std.testing.refAllDecls(measure);
    std.testing.refAllDecls(measure.sampling);
}
