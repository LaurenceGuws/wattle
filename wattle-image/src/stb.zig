//! Private synchronous C allocation boundary. STB's allocation callbacks
//! lack a context parameter, so a thread-local borrow exists only during
//! the call. Separate threads have separate contexts; reentry is refused.
const std = @import("std");
const image = @import("root.zig");
const integrity = @import("checksum.zig");

/// Sufficient alignment for the selected C decoder's scalar/SIMD allocations.
pub const alignment = 16;

const Allocation = struct {
    previous: ?*Allocation,
    next: ?*Allocation,
    size: usize,
};
const prefix = std.mem.alignForward(usize, @sizeOf(Allocation), alignment);

const Context = struct {
    allocator: std.mem.Allocator,
    max_bytes: usize,
    inflated_bytes: usize,
    head: ?*Allocation = null,
    live_bytes: usize = 0,
    failure: ?image.Error = null,

    fn refuse(self: *Context, reason: image.Error) ?[*]u8 {
        if (self.failure == null) self.failure = reason;
        return null;
    }

    fn allocate(self: *Context, size: usize) ?[*]u8 {
        const total = std.math.add(usize, @max(size, 1), prefix) catch return self.refuse(error.LimitExceeded);
        if (total > self.max_bytes - self.live_bytes) return self.refuse(error.LimitExceeded);
        const storage = self.allocator.alignedAlloc(u8, .fromByteUnits(alignment), total) catch return self.refuse(error.OutOfMemory);
        // zig-audit: acknowledge ptr_cast
        // reason: The first aligned prefix bytes store this allocation's metadata.
        const node: *Allocation = @ptrCast(storage.ptr);
        node.* = .{ .previous = null, .next = self.head, .size = total };
        if (self.head) |head| head.previous = node;
        self.head = node;
        self.live_bytes += total;
        return storage[prefix..].ptr;
    }

    fn detach(self: *Context, node: *Allocation) []align(alignment) u8 {
        if (node.previous) |previous| previous.next = node.next else self.head = node.next;
        if (node.next) |next| next.previous = node.previous;
        std.debug.assert(node.size <= self.live_bytes);
        self.live_bytes -= node.size;
        // zig-audit: acknowledge ptr_cast
        // reason: Recover the exact original allocation backing this private metadata.
        // zig-audit: acknowledge align_cast
        // reason: Every allocation starts at the declared alignment.
        const base: [*]align(alignment) u8 = @ptrCast(@alignCast(node));
        return base[0..node.size];
    }

    fn release(self: *Context, pointer: [*]u8) void {
        self.allocator.free(self.detach(metadata(pointer)));
    }

    fn cleanup(self: *Context) void {
        // Defensive cleanup of the complete owned call on error; leaked
        // vendor allocations are also flagged as DecoderContract by decode.
        while (self.head) |head| self.allocator.free(self.detach(head));
        std.debug.assert(self.live_bytes == 0);
    }
};

fn metadata(pointer: [*]u8) *Allocation {
    // zig-audit: acknowledge ptr_cast
    // reason: STB only returns pointers from these exact allocation callbacks.
    // zig-audit: acknowledge align_cast
    // reason: The hidden prefix is at the original aligned allocation base.
    return @ptrCast(@alignCast(pointer - prefix));
}

threadlocal var active: ?*Context = null;

// These symbols are private implementation ABI, not the public Zig module.
export fn wattle_image_alloc(size: usize) ?[*]u8 {
    const context = active orelse return null;
    return context.allocate(size);
}

export fn wattle_image_free(pointer: ?[*]u8) void {
    const ptr = pointer orelse return;
    active.?.release(ptr);
}

export fn wattle_image_realloc(pointer: ?[*]u8, size: usize) ?[*]u8 {
    const context = active orelse return null;
    const ptr = pointer orelse return context.allocate(size);
    if (size == 0) {
        context.release(ptr);
        return null;
    }
    const old_size = metadata(ptr).size - prefix;
    const next = context.allocate(size) orelse return null;
    const count = @min(old_size, size);
    @memcpy(next[0..count], ptr[0..count]);
    context.release(ptr);
    return next;
}

export fn wattle_image_inflated_size() usize {
    return if (active) |context| context.inflated_bytes else 0;
}

export fn wattle_image_adler32(bytes: [*]const u8, size: usize) u32 {
    return integrity.adler32(bytes[0..size]);
}

extern fn wattle_image_stb_decode(bytes: [*]const u8, size: usize, width: u32, height: u32, format: u8) ?[*]u8;

/// The successful output's original allocation is detached from the
/// temporary owner, not copied. All other allocations must be retired.
pub fn decode(allocator: std.mem.Allocator, format: image.Format, encoded: []const u8, limits: image.Limits, geometry: image.Geometry) image.Error!image.Image {
    if (active != null) return error.DecoderBusy;
    var context: Context = .{
        .allocator = allocator,
        .max_bytes = limits.max_allocated_bytes,
        .inflated_bytes = geometry.inflated_bytes,
    };
    active = &context;
    defer {
        active = null;
        context.cleanup();
    }
    const pointer = wattle_image_stb_decode(encoded.ptr, encoded.len, geometry.width, geometry.height, @backingInt(format)) orelse {
        if (context.head != null) return error.DecoderContract;
        return context.failure orelse error.InvalidImage;
    };
    const node = metadata(pointer);
    if (context.failure != null or node.size - prefix != geometry.output_bytes or node.previous != null or node.next != null or context.head != node) return error.DecoderContract;
    const storage = context.detach(node);
    return .{
        .width = geometry.width,
        .height = geometry.height,
        .pixels = storage[prefix..],
        .allocator = allocator,
        .storage = storage,
    };
}
