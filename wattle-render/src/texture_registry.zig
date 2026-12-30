//! Shared retained-resource identities; storage retirement belongs to the backend.
const std = @import("std");
const render = @import("root.zig");

/// A non-owning handle to one exact allocation in a renderer occurrence.
pub const Texture = struct {
    owner_identity: u64,
    slot: u32,
    generation: u64,
};

// One occurrence namespace across CPU and GPU, never an address identity.
var next_owner_identity: std.atomic.Value(u64) = .init(1);

fn allocateIdentity() render.Error!u64 {
    var identity = next_owner_identity.load(.monotonic);
    for (0..64) |_| {
        if (identity == std.math.maxInt(u64)) return error.IdentityExhausted;
        identity = next_owner_identity.cmpxchgStrong(identity, identity + 1, .monotonic, .monotonic) orelse return identity;
    }
    return error.IdentityBusy;
}

/// Backend-internal registry. A Resource has a generation field and owns
/// its backend-specific payload. Callers serialize admission and retirement.
pub fn Table(comptime Resource: type) type {
    return struct {
        identity: u64,
        slots: []?Resource,
        next_generation: u64 = 1,
        // Every slot before this index is occupied. A failed admission
        // never advances the search; retirement can lower the bound.
        search_start: usize = 0,

        const Self = @This();

        /// Allocate exactly the admitted slot metadata.
        pub fn init(allocator: std.mem.Allocator, count: u32) (render.Error || std.mem.Allocator.Error)!Self {
            const identity = try allocateIdentity();
            const slots = try allocator.alloc(?Resource, count);
            @memset(slots, null);
            return .{ .identity = identity, .slots = slots };
        }

        /// Release metadata after the owning backend retires all payloads.
        pub fn deinit(self: Self, allocator: std.mem.Allocator) void {
            allocator.free(self.slots);
        }

        /// Resolve only an exact live allocation of this owner.
        pub fn lookup(self: Self, texture: Texture) render.Error!*Resource {
            if (texture.owner_identity != self.identity) return error.WrongOwner;
            if (texture.slot >= self.slots.len) return error.StaleTexture;
            if (self.slots[texture.slot]) |*resource| {
                if (resource.generation == texture.generation) return resource;
            }
            return error.StaleTexture;
        }

        /// Select a vacant slot and generation, without changing the registry.
        pub fn next(self: Self) render.Error!Texture {
            std.debug.assert(self.search_start <= self.slots.len);
            for (self.slots[self.search_start..], self.search_start..) |slot, index| {
                if (slot == null) {
                    if (self.next_generation == std.math.maxInt(u64)) return error.IdentityExhausted;
                    return .{ .owner_identity = self.identity, .slot = @intCast(index), .generation = self.next_generation };
                }
            }
            return error.TextureLimit;
        }

        /// Publish an allocation only after all fallible admission succeeds.
        pub fn insert(self: *Self, texture: Texture, resource: Resource) void {
            std.debug.assert(texture.owner_identity == self.identity);
            std.debug.assert(texture.slot < self.slots.len);
            std.debug.assert(texture.slot >= self.search_start);
            std.debug.assert(self.slots[texture.slot] == null);
            std.debug.assert(texture.generation == self.next_generation);
            std.debug.assert(resource.generation == texture.generation);
            std.debug.assert(self.next_generation != std.math.maxInt(u64));
            for (self.slots[self.search_start..texture.slot]) |slot| std.debug.assert(slot != null);
            self.slots[texture.slot] = resource;
            self.search_start = @as(usize, texture.slot) + 1;
            self.next_generation += 1;
        }

        /// Revoke a validated live slot after its backend retires the payload.
        pub fn remove(self: *Self, texture: Texture) void {
            std.debug.assert(texture.owner_identity == self.identity);
            std.debug.assert(texture.slot < self.slots.len);
            std.debug.assert(self.slots[texture.slot] != null);
            std.debug.assert(self.slots[texture.slot].?.generation == texture.generation);
            self.slots[texture.slot] = null;
            self.search_start = @min(self.search_start, texture.slot);
        }
    };
}

test "vacancy search preserves exact lowest-slot admission across retirement and refusal" {
    const Resource = struct { generation: u64 };
    var empty = try Table(Resource).init(std.testing.allocator, 0);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectError(error.TextureLimit, empty.next());
    var table = try Table(Resource).init(std.testing.allocator, 17);
    defer table.deinit(std.testing.allocator);
    var live: [17]?Texture = @splat(null);
    var random = std.Random.DefaultPrng.init(0x9f6137dd);
    const rng = random.random();
    var retirements: u32 = 0;
    var full_refusals: u32 = 0;
    for (0..4096) |_| {
        const index = rng.uintLessThan(usize, live.len);
        if (rng.boolean() and live[index] != null) {
            const retired = live[index].?;
            table.remove(retired);
            live[index] = null;
            retirements += 1;
            try std.testing.expectError(error.StaleTexture, table.lookup(retired));
        } else {
            const first = for (live, 0..) |slot, candidate| {
                if (slot == null) break candidate;
            } else null;
            if (first) |candidate| {
                const handle = try table.next();
                try std.testing.expectEqual(candidate, handle.slot);
                try std.testing.expectEqualDeep(handle, try table.next());
                table.insert(handle, .{ .generation = handle.generation });
                live[candidate] = handle;
            } else {
                try std.testing.expectError(error.TextureLimit, table.next());
                full_refusals += 1;
            }
        }
    }
    try std.testing.expect(retirements > 0);
    try std.testing.expect(full_refusals > 0);
}
