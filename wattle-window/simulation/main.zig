//! Package-owned finite diagnostic application. Never a production resident.
const std = @import("std");
const opts = @import("selection");

const requirePrivate = @import("private.zig").requirePrivate;

fn run(comptime cpu: type, comptime input_enabled: bool, comptime input_api: type, init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len == 0) return error.ScenarioRequired;
    const scenario = args[0];
    if (std.mem.eql(u8, scenario, "immutable")) return @import("immutable.zig").Scenario(cpu).run(init, args[1..]);
    if (std.mem.eql(u8, scenario, "topology")) return @import("topology.zig").Scenario(cpu).run(init, args[1..]);
    if (comptime input_enabled) {
        if (std.mem.eql(u8, scenario, "popup")) return @import("popup.zig").Scenario(input_api).run(init, args[1..]);
        if (std.mem.eql(u8, scenario, "activation")) return @import("activation.zig").Scenario(input_api).run(init, args[1..]);
        if (std.mem.eql(u8, scenario, "ime")) return @import("ime.zig").Scenario(input_api).run(init, args[1..]);
        if (std.mem.eql(u8, scenario, "input")) return @import("input.zig").Scenario(input_api).run(init, args[1..]);
        if (std.mem.eql(u8, scenario, "cursor")) return @import("cursor.zig").Scenario(input_api).run(init, args[1..]);
    }
    return error.ScenarioUnavailable;
}

/// Select the finite scenario and backend before any socket acquisition.
pub fn main(init: std.process.Init) !void {
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    if (comptime opts.zig and opts.libwayland) {
        if (args.len == 0) return error.BackendRequired;
        if (std.mem.eql(u8, args[0], "mixed")) {
            if (args.len != 1) return error.InvalidArgument;
            try requirePrivate(init.environ_map);
            return @import("mixed.zig").run(init);
        }
        if (std.mem.eql(u8, args[0], "native")) {
            try requirePrivate(init.environ_map);
            return run(@import("zig-cpu"), opts.input, if (opts.input) @import("zig-input") else void, init, args[1..]);
        }
        if (std.mem.eql(u8, args[0], "libwayland")) {
            try requirePrivate(init.environ_map);
            return run(@import("lib-cpu"), opts.input, if (opts.input) @import("lib-input") else void, init, args[1..]);
        }
        return error.InvalidBackend;
    }
    try requirePrivate(init.environ_map);
    if (comptime opts.zig) return run(@import("zig-cpu"), opts.input, if (opts.input) @import("zig-input") else void, init, args);
    return run(@import("lib-cpu"), opts.input, if (opts.input) @import("lib-input") else void, init, args);
}
