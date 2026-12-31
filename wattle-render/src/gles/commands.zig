//! Bounded ordering of independent physical draw regions for texture barriers.
const std = @import("std");
const render = @import("wattle_render");

/// One admitted physical operation and source binding.
pub const Instance = extern struct {
    visible: [4]i32,
    crop: [4]i32,
    metadata: [4]u32,
    texture: u32,

    fn coverage(self: Instance) render.Rect {
        return .{
            .x = self.visible[0],
            .y = self.visible[1],
            .width = @intCast(self.visible[2]),
            .height = @intCast(self.visible[3]),
        };
    }
};

const tile_side = 8;
const tiles_per_command = 256;
const command_limit = 65536;

/// The original command index accompanies its layer and source through sorting.
/// The low 16 bits are a permutation index; only the upper 48 bits order draws.
pub const Order = packed struct(u64) {
    index: u16,
    texture: u32,
    layer: u16,
};

comptime {
    std.debug.assert(@sizeOf(Instance) == 52);
    std.debug.assert(@sizeOf(Order) == 8);
    std.debug.assert(command_limit == @as(u32, std.math.maxInt(u16)) + 1);
}

/// Fixed host storage shared by all frames using texture-barrier feedback.
pub const Schedule = struct {
    depths: []u32,
    orders: []Order,

    /// Reserve only the admitted tile grid and two bounded order arrays.
    pub fn init(allocator: std.mem.Allocator, extent: render.Extent, max_commands: u32) !Schedule {
        std.debug.assert(extent.width > 0 and extent.width <= 4096);
        std.debug.assert(extent.height > 0 and extent.height <= 4096);
        std.debug.assert(max_commands > 0 and max_commands <= command_limit);
        const depths = try allocator.alloc(u32, @as(usize, tiles(extent.width)) * tiles(extent.height));
        errdefer allocator.free(depths);
        const orders = try allocator.alloc(Order, @as(usize, max_commands) * 2);
        return .{ .depths = depths, .orders = orders };
    }

    /// Return both host allocations to their originating allocator.
    pub fn deinit(self: Schedule, allocator: std.mem.Allocator) void {
        allocator.free(self.orders);
        allocator.free(self.depths);
    }

    /// Reserved host storage, independent of the GL instance buffer.
    pub fn bytes(self: Schedule) usize {
        return self.depths.len * @sizeOf(u32) + self.orders.len * @sizeOf(Order);
    }

    /// All draws in one layer cover disjoint tiles. Any two intersecting
    /// rectangles hence retain their original relative order. Each layer may
    /// be grouped by texture and separated from the next by one barrier.
    pub fn arrange(self: *Schedule, instances: []Instance, extent: render.Extent) []const Order {
        std.debug.assert(instances.len > 0 and instances.len <= command_limit);
        std.debug.assert(instances.len <= self.orders.len / 2);
        const columns = tiles(extent.width);
        const rows = tiles(extent.height);
        std.debug.assert(@as(usize, columns) * rows <= self.depths.len);
        const depths = self.depths[0 .. @as(usize, columns) * rows];
        @memset(depths, 0);
        const orders = self.orders[0..instances.len];

        var highest: u32 = 0;
        var floor: u32 = 0;
        for (instances, orders, 0..) |instance, *order, index| {
            const rect = instance.coverage();
            std.debug.assert(rect.x >= 0 and rect.y >= 0);
            std.debug.assert(rect.width > 0 and rect.height > 0);
            const x: u32 = @intCast(rect.x);
            const y: u32 = @intCast(rect.y);
            std.debug.assert(x + rect.width <= extent.width);
            std.debug.assert(y + rect.height <= extent.height);
            const x0 = x / tile_side;
            const y0 = y / tile_side;
            const x1 = tiles(x + rect.width);
            const y1 = tiles(y + rect.height);

            var depth = floor;
            // A broad draw orders the entire target. This conservatively
            // bounds tile visits even for a frame of full-surface operations.
            if ((x1 - x0) * (y1 - y0) > tiles_per_command) {
                depth = highest + 1;
                floor = depth;
            } else {
                for (y0..y1) |row| {
                    for (depths[row * columns + x0 .. row * columns + x1]) |previous| {
                        depth = @max(depth, previous);
                    }
                }
                depth += 1;
                for (y0..y1) |row| {
                    @memset(depths[row * columns + x0 .. row * columns + x1], depth);
                }
            }
            highest = @max(highest, depth);
            std.debug.assert(depth > 0 and depth <= index + 1);
            order.* = .{ .index = @intCast(index), .texture = instance.texture, .layer = @intCast(depth - 1) };
        }

        sortOrders(orders, self.orders[instances.len..][0..instances.len]);
        reorder(instances, orders);
        return orders;
    }
};

fn tiles(pixels: u32) u32 {
    return (pixels + tile_side - 1) / tile_side;
}

// Stable radix passes over the texture and layer only. Skip uniform bytes;
// the original index is carried intact for the final in-place permutation.
fn sortOrders(orders: []Order, scratch: []Order) void {
    std.debug.assert(orders.len > 0 and orders.len == scratch.len);
    var variation: u64 = 0;
    for (orders) |order| {
        variation |= @as(u64, @bitCast(order)) ^ @as(u64, @bitCast(orders[0]));
    }
    var input = orders;
    var output = scratch;
    for (2..8) |byte| {
        const shift: u6 = @intCast(byte * 8);
        if ((variation >> shift) & 255 == 0) continue;
        var counts: [256]u32 = @splat(0);
        for (input) |order| {
            const bits: u64 = @bitCast(order);
            counts[@as(u8, @truncate(bits >> shift))] += 1;
        }
        var offset: u32 = 0;
        for (&counts) |*count| {
            const next = offset + count.*;
            count.* = offset;
            offset = next;
        }
        std.debug.assert(offset == orders.len);
        for (input) |order| {
            const bits: u64 = @bitCast(order);
            const count = &counts[@as(u8, @truncate(bits >> shift))];
            output[count.*] = order;
            count.* += 1;
        }
        std.mem.swap([]Order, &input, &output);
    }
    if (input.ptr != orders.ptr) @memcpy(orders, input);
}

// Follow each permutation cycle once. Completed indices become identity
// entries, while the layer and texture remain available for submission.
fn reorder(instances: []Instance, orders: []Order) void {
    std.debug.assert(instances.len == orders.len);
    for (orders, 0..) |order, index| {
        if (order.index == index) continue;
        const saved = instances[index];
        var destination = index;
        for (0..instances.len) |_| {
            const source = orders[destination].index;
            std.debug.assert(source < instances.len and source != destination);
            orders[destination].index = @intCast(destination);
            if (source == index) {
                instances[destination] = saved;
                break;
            }
            instances[destination] = instances[source];
            destination = source;
        } else {
            // zig-audit: acknowledge panic
            // reason: A permutation cycle must return to its starting index within the admitted command count.
            @panic("invalid draw permutation");
        }
    }
}

fn fixture(rect: render.Rect, texture: u32, index: u32) Instance {
    return .{
        .visible = .{ rect.x, rect.y, @intCast(rect.width), @intCast(rect.height) },
        .crop = @splat(0),
        .metadata = .{ index, 8, 255, 0 },
        .texture = texture,
    };
}

test "disjoint draws group by texture and broad draws order every tile" {
    const t = std.testing;
    const extent: render.Extent = .{ .width = 264, .height = 128 };
    const original = [_]Instance{
        fixture(.{ .x = 0, .y = 0, .width = 8, .height = 8 }, 5, 0),
        fixture(.{ .x = 16, .y = 0, .width = 8, .height = 8 }, 2, 1),
        fixture(.{ .x = 1, .y = 1, .width = 2, .height = 2 }, 1, 2),
        fixture(.{ .x = 32, .y = 0, .width = 8, .height = 8 }, 5, 3),
        fixture(.{ .x = 0, .y = 0, .width = 264, .height = 128 }, 0, 4),
        fixture(.{ .x = 16, .y = 0, .width = 8, .height = 8 }, 2, 5),
        fixture(.{ .x = 0, .y = 0, .width = 8, .height = 8 }, 1, 6),
    };
    var instances = original;
    var schedule = try Schedule.init(t.allocator, extent, instances.len);
    defer schedule.deinit(t.allocator);
    const orders = schedule.arrange(&instances, extent);
    const expected = [_]usize{ 1, 0, 3, 2, 4, 6, 5 };
    const layers = [_]u16{ 0, 0, 0, 1, 2, 3, 3 };
    for (expected, layers, instances, orders, 0..) |index, layer, instance, order, at| {
        try t.expectEqualDeep(original[index], instance);
        try t.expectEqual(layer, order.layer);
        try t.expectEqual(instance.texture, order.texture);
        try t.expectEqual(at, order.index);
    }
}

test "deterministic intersections preserve every original painter dependency" {
    const t = std.testing;
    const extent: render.Extent = .{ .width = 137, .height = 113 };
    var rng = std.Random.DefaultPrng.init(0x916c31);
    const random = rng.random();
    var original: [256]Instance = undefined;
    for (&original, 0..) |*instance, index| {
        const x = random.intRangeLessThan(u32, 0, extent.width);
        const y = random.intRangeLessThan(u32, 0, extent.height);
        instance.* = fixture(.{
            .x = @intCast(x),
            .y = @intCast(y),
            .width = random.intRangeAtMost(u32, 1, extent.width - x),
            .height = random.intRangeAtMost(u32, 1, extent.height - y),
        }, random.int(u32), @intCast(index));
    }
    var instances = original;
    var schedule = try Schedule.init(t.allocator, extent, instances.len);
    defer schedule.deinit(t.allocator);
    const orders = schedule.arrange(&instances, extent);
    var positions: [original.len]?usize = @splat(null);
    for (instances, orders, 0..) |instance, order, index| {
        const id = instance.metadata[0];
        try t.expect(positions[id] == null);
        positions[id] = index;
        try t.expectEqualDeep(original[id], instance);
        try t.expectEqual(instance.texture, order.texture);
        if (index > 0) {
            const prior = orders[index - 1];
            try t.expect(prior.layer <= order.layer);
            if (prior.layer == order.layer) try t.expect(prior.texture <= order.texture);
        }
    }
    for (original, 0..) |earlier, index| {
        for (original[index + 1 ..], index + 1..) |later, next| {
            if (earlier.coverage().intersect(later.coverage()) == null) continue;
            try t.expect(positions[index].? < positions[next].?);
            try t.expect(orders[positions[index].?].layer < orders[positions[next].?].layer);
        }
    }
    // Reuse the same storage at a different extent after a completed frame.
    const small: render.Extent = .{ .width = 1, .height = 1 };
    instances[0] = fixture(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, 3, 0);
    try t.expectEqual(@as(u16, 0), schedule.arrange(instances[0..1], small)[0].layer);
}

test "maximum overlapping command count fits the last layer and index" {
    const t = std.testing;
    const extent: render.Extent = .{ .width = 1, .height = 1 };
    var schedule = try Schedule.init(t.allocator, extent, command_limit);
    defer schedule.deinit(t.allocator);
    const instances = try t.allocator.alloc(Instance, command_limit);
    defer t.allocator.free(instances);
    for (instances, 0..) |*instance, index| {
        instance.* = fixture(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, 7, @intCast(index));
    }
    const orders = schedule.arrange(instances, extent);
    for (instances, orders, 0..) |instance, order, index| {
        try t.expectEqual(index, instance.metadata[0]);
        try t.expectEqual(index, order.layer);
        try t.expectEqual(index, order.index);
    }
}

test "schedule allocation failure unwinds its bounded host storage" {
    const t = std.testing;
    const extent: render.Extent = .{ .width = 1920, .height = 1080 };
    for (0..2) |index| {
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        try t.expectError(error.OutOfMemory, Schedule.init(failing.allocator(), extent, 65536));
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
