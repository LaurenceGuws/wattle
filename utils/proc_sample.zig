//! Bounded observations of one owned Linux child at workload boundaries.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

/// Numeric kernel fields with explicit KiB suffixes.
pub const Counters = std.json.ArrayHashMap(u64);

/// A direct child stat observation.
pub const Stat = struct {
    minor_faults: u64,
    major_faults: u64,
    user_ticks: u64,
    system_ticks: u64,
    threads: u64,
    vsize_bytes: u64,
    rss_pages: u64,
    cpu_ticks: u64,
};

/// Full process memory, CPU, descriptor and I/O observation.
pub const Sample = struct {
    minor_faults: u64,
    major_faults: u64,
    user_ticks: u64,
    system_ticks: u64,
    threads: u64,
    vsize_bytes: u64,
    rss_pages: u64,
    cpu_ticks: u64,
    main_task_runtime_ns: ?u64,
    status: Counters,
    smaps: Counters,
    statm_pages: [7]u64,
    fd_count: u32,
    io: Counters,
};

fn read(io: Io, a: Allocator, pid: i32, name: []const u8) ![]u8 {
    var path: [128]u8 = undefined;
    return readPath(io, a, try std.fmt.bufPrint(&path, "/proc/{d}/{s}", .{ pid, name }));
}

/// Read a bounded streaming pseudo-file into owned memory.
pub fn readPath(io: Io, a: Allocator, path: []const u8) ![]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(a, .limited(128 * 1024));
}

fn parseStat(bytes: []const u8) !Stat {
    const end = std.mem.lastIndexOfScalar(u8, bytes, ')') orelse return error.InvalidStat;
    var fields = std.mem.tokenizeAny(u8, bytes[end + 1 ..], " \n");
    var numbers: [22][]const u8 = undefined;
    for (&numbers) |*field| field.* = fields.next() orelse return error.InvalidStat;
    const user = try std.fmt.parseInt(u64, numbers[11], 10);
    const system = try std.fmt.parseInt(u64, numbers[12], 10);
    return .{
        .minor_faults = try std.fmt.parseInt(u64, numbers[7], 10),
        .major_faults = try std.fmt.parseInt(u64, numbers[9], 10),
        .user_ticks = user,
        .system_ticks = system,
        .threads = try std.fmt.parseInt(u64, numbers[17], 10),
        .vsize_bytes = try std.fmt.parseInt(u64, numbers[20], 10),
        .rss_pages = try std.fmt.parseInt(u64, numbers[21], 10),
        .cpu_ticks = try std.math.add(u64, user, system),
    };
}

/// Sample direct child CPU and fault counters.
pub fn stat(io: Io, pid: i32) !Stat {
    const a = std.heap.page_allocator;
    const bytes = try read(io, a, pid, "stat");
    defer a.free(bytes);
    return parseStat(bytes);
}

fn numeric(a: Allocator, bytes: []const u8) !Counters {
    var result: Counters = .{};
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        var values = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        const value = values.next() orelse continue;
        const number = std.fmt.parseInt(u64, value, 10) catch continue;
        const unit = values.next();
        if (unit) |word| {
            if (!std.mem.eql(u8, word, "kB") or values.next() != null) continue;
        }
        const key = if (unit != null) try std.fmt.allocPrint(a, "{s}_kib", .{line[0..colon]}) else try a.dupe(u8, line[0..colon]);
        try result.map.put(a, key, number);
    }
    return result;
}

fn counters(io: Io, a: Allocator, pid: i32, name: []const u8) !Counters {
    const bytes = try read(io, a, pid, name);
    defer a.free(bytes);
    return numeric(a, bytes);
}

/// Capture all process accounting fields at one lifecycle boundary.
pub fn sample(io: Io, a: Allocator, pid: i32) !Sample {
    const counts = try stat(io, pid);
    const sched = read(io, a, pid, "schedstat") catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (sched) |bytes| a.free(bytes);
    const runtime = if (sched) |bytes| blk: {
        var fields = std.mem.tokenizeScalar(u8, bytes, ' ');
        break :blk try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidSchedstat, 10);
    } else null;
    const statm = try read(io, a, pid, "statm");
    defer a.free(statm);
    var pages: [7]u64 = undefined;
    var fields = std.mem.tokenizeAny(u8, statm, " \n");
    for (&pages) |*page| page.* = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStatm, 10);
    var path: [128]u8 = undefined;
    var dir = try Io.Dir.cwd().openDir(io, try std.fmt.bufPrint(&path, "/proc/{d}/fd", .{pid}), .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var fd_count: u32 = 0;
    while (try iterator.next(io) != null) fd_count += 1;
    return .{
        .minor_faults = counts.minor_faults,
        .major_faults = counts.major_faults,
        .user_ticks = counts.user_ticks,
        .system_ticks = counts.system_ticks,
        .threads = counts.threads,
        .vsize_bytes = counts.vsize_bytes,
        .rss_pages = counts.rss_pages,
        .cpu_ticks = counts.cpu_ticks,
        .main_task_runtime_ns = runtime,
        .status = try counters(io, a, pid, "status"),
        .smaps = try counters(io, a, pid, "smaps_rollup"),
        .statm_pages = pages,
        .fd_count = fd_count,
        .io = try counters(io, a, pid, "io"),
    };
}

/// Require the named numeric kernel counter.
pub fn get(values: Counters, key: []const u8) !u64 {
    return values.map.get(key) orelse error.MissingCounter;
}

/// Restrict this controller to one admitted logical CPU.
pub fn pin(cpu: u32) !void {
    var set: linux.cpu_set_t = @splat(0);
    const word = @bitSizeOf(usize);
    if (cpu >= set.len * word) return error.InvalidCpu;
    set[cpu / word] = @as(usize, 1) << @intCast(cpu % word);
    try linux.sched_setaffinity(0, &set);
}

/// Bounded logical CPU identities from the current affinity mask.
pub const AllowedCpus = struct {
    values: [@sizeOf(linux.cpu_set_t) * 8]u32 = undefined,
    len: usize = 0,

    /// Borrow the populated CPU identities.
    pub fn slice(self: *const AllowedCpus) []const u32 {
        return self.values[0..self.len];
    }
};

/// Read the current Linux CPU affinity mask.
pub fn allowedCpus() !AllowedCpus {
    var set: linux.cpu_set_t = undefined;
    if (linux.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &set)) != .SUCCESS) return error.Affinity;
    var result: AllowedCpus = .{};
    for (0..@sizeOf(linux.cpu_set_t) * 8) |cpu| {
        if (set[cpu / @bitSizeOf(usize)] & (@as(usize, 1) << @intCast(cpu % @bitSizeOf(usize))) != 0) {
            result.values[result.len] = @intCast(cpu);
            result.len += 1;
        }
    }
    if (result.len == 0) return error.Affinity;
    return result;
}

test "stat names may contain closing parentheses" {
    const counts = try parseStat("123 (name ) weird) S 1 1 1 0 0 0 7 0 9 0 11 12 0 0 0 0 17 0 0 20 21");
    try std.testing.expectEqual(@as(u64, 23), counts.cpu_ticks);
    try std.testing.expectEqual(@as(u64, 21), counts.rss_pages);
}

/// Exact descriptor-number to kernel target mapping for a live direct child.
pub const Descriptors = std.json.ArrayHashMap([]const u8);

/// Snapshot borrowed kernel descriptor links into the caller's evidence arena.
pub fn descriptorLinks(io: Io, a: Allocator, pid: i32) !Descriptors {
    var path: [96]u8 = undefined;
    var directory = try Io.Dir.cwd().openDir(io, try std.fmt.bufPrint(&path, "/proc/{d}/fd", .{pid}), .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    var result: Descriptors = .{};
    while (try iterator.next(io)) |entry| {
        if (result.map.count() >= 4096) return error.DescriptorLimit;
        var target: [4096]u8 = undefined;
        const len = try directory.readLink(io, entry.name, &target);
        if (len == target.len) return error.DescriptorTargetLimit;
        try result.map.put(a, try a.dupe(u8, entry.name), try a.dupe(u8, target[0..len]));
    }
    return result;
}

/// Check a complete descriptor census for equality, independent of directory order.
pub fn sameDescriptors(first: Descriptors, second: Descriptors) bool {
    if (first.map.count() != second.map.count()) return false;
    for (first.map.keys(), first.map.values()) |key, value| {
        if (!std.mem.eql(u8, value, second.map.get(key) orelse return false)) return false;
    }
    return true;
}

/// Linux physical package and core IDs for affinity calibration.
pub const CpuTopology = [2][]const u8;
fn cpuTopology(init: std.process.Init, cpu: u32) ?CpuTopology {
    const a = init.arena.allocator();
    var result: CpuTopology = undefined;
    for ([_][]const u8{ "physical_package_id", "core_id" }, 0..) |key, i| {
        var buffer: [160]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "/sys/devices/system/cpu/cpu{d}/topology/{s}", .{ cpu, key }) catch return null;
        const bytes = readPath(init.io, a, path) catch return null;
        result[i] = std.mem.trim(u8, bytes, " \n\t");
    }
    return result;
}
fn sameTopology(first: ?CpuTopology, second: ?CpuTopology) bool {
    if (first == null or second == null) return false;
    return std.mem.eql(u8, first.?[0], second.?[0]) and std.mem.eql(u8, first.?[1], second.?[1]);
}

/// CPU placement retains the original allowed mask and topology observations.
pub const Affinity = struct { allowed: AllowedCpus, benchmark: u32, controller: u32, benchmark_topology: ?CpuTopology, controller_topology: ?CpuTopology };

/// Pick separate physical cores where possible, respecting explicit CPU selections.
pub fn chooseAffinity(init: std.process.Init, requested: ?u32, requested_controller: ?u32) !Affinity {
    const allowed = try allowedCpus();
    const cpus = allowed.slice();
    const cpu = requested orelse cpus[cpus.len - 1];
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
    if (requested_controller) |selected| controller = selected;
    if (std.mem.indexOfScalar(u32, cpus, controller) == null) return error.InvalidCpu;
    return .{ .allowed = allowed, .benchmark = cpu, .controller = controller, .benchmark_topology = benchmark_topology, .controller_topology = cpuTopology(init, controller) };
}
