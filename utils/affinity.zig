//! Benchmark CPU placement policy.
const std = @import("std");
const linux = std.os.linux;
const readPath = @import("debug").proc.readPath;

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
