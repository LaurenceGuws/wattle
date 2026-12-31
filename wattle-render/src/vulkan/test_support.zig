const std = @import("std");
const render = @import("wattle_render");
const vulkan = @import("vulkan");

/// Shared exact fixtures run on either explicitly selected executor.
pub fn init(allocator: std.mem.Allocator, options: vulkan.Options) vulkan.Error!*vulkan.Offscreen {
    var selected = options;
    selected.compute_tiles = @import("proof_selection").compute;
    return vulkan.Offscreen.init(allocator, selected);
}

/// Check every host allocation for the selected executor and options.
pub fn checkInitRollback(options: vulkan.Options) !void {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initAndRetire, .{options});
}

fn initAndRetire(allocator: std.mem.Allocator, options: vulkan.Options) !void {
    retire(try init(allocator, options));
}

/// Fail a proof rather than conceal a live GPU owner.
pub fn retire(owner: *vulkan.Offscreen) void {
    owner.deinit() catch |err| {
        // zig-audit: acknowledge panic
        // reason: Fail the test rather than hide an unretired GPU owner.
        @panic(@errorName(err));
    };
}

/// Present historical test fixtures through the single ordered executor.
pub fn drawSamples(owner: *vulkan.Offscreen, background: render.Rgb, fills: []const vulkan.Fill, samples: []const vulkan.Sample) vulkan.Error!void {
    const commands = try std.testing.allocator.alloc(vulkan.Command, fills.len + samples.len);
    defer std.testing.allocator.free(commands);
    for (fills, commands[0..fills.len]) |fill, *command| command.* = .{ .fill = fill };
    for (samples, commands[fills.len..]) |sample, *command| command.* = .{ .sample = sample };
    try owner.draw(background, commands);
}

/// Present historical solid fixtures without retaining a second executor.
pub fn drawFills(owner: *vulkan.Offscreen, background: render.Rgb, fills: []const vulkan.Fill) vulkan.Error!void {
    try drawSamples(owner, background, fills, &.{});
}
