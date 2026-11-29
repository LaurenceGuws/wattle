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
            for (self.slots, 0..) |slot, index| {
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
            std.debug.assert(texture.slot < self.slots.len and self.slots[texture.slot] == null);
            std.debug.assert(texture.generation == self.next_generation and resource.generation == texture.generation);
            self.slots[texture.slot] = resource;
            self.next_generation += 1;
        }
    };
}
