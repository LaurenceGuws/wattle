//! Client-allocated Wayland object identities and event admission. A
//! retired client ID is reserved until wl_display.delete_id; its next
//! occurrence gets a different local handle even when the wire ID repeats.
const std = @import("std");
const wire = @import("wayland_wire.zig");
const testing = std.testing;

/// Metadata for one event opcode, in protocol XML order.
pub const EventSpec = struct {
    since: u32 = 1,
    descriptors: u8 = 0,
    payload_size: ?u16 = null,
    destructor: bool = false,
};

/// Immutable metadata that outlives every bound object.
pub const Interface = struct {
    name: []const u8,
    events: []const EventSpec,
};

/// A wire ID plus the incarnation selected by this connection.
pub const Handle = struct {
    id: u32,
    incarnation: u64,
};

/// Result of dispatch; only a live message is delivered to an application.
pub const Event = union(enum) {
    message: struct { object: Handle, interface: *const Interface, opcode: u16, payload: []const u8 },
    discarded,
    deleted: Handle,
};

const display_interface: Interface = .{ .name = "wl_display", .events = &.{ .{}, .{} } };

/// One connection's bounded table for client-created IDs. Server-created
/// objects and cross-connection identity are outside this table's API.
pub const Table = struct {
    const capacity = 128;
    const Entry = struct {
        interface: *const Interface,
        version: u32,
        incarnation: u64,
        retired: bool = false,
    };

    entries: [capacity]?Entry = blk: {
        var slots: [capacity]?Entry = @splat(null);
        slots[0] = .{ .interface = &display_interface, .version = 1, .incarnation = 1 };
        break :blk slots;
    },
    last_incarnation: u64 = 1,

    /// The connection's permanent first object.
    pub const display: Handle = .{ .id = 1, .incarnation = 1 };

    /// Allocate a fresh client ID occurrence before encoding its constructor.
    /// A failed constructor must not leave the connection in use with that ID.
    pub fn create(self: *Table, interface: *const Interface, version: u32) error{ InvalidVersion, ObjectLimit, IncarnationLimit }!Handle {
        if (version == 0) return error.InvalidVersion;
        for (self.entries[1..], 2..) |*slot, id| {
            if (slot.* != null) continue;
            if (self.last_incarnation == std.math.maxInt(u64)) return error.IncarnationLimit;
            self.last_incarnation += 1;
            slot.* = .{ .interface = interface, .version = version, .incarnation = self.last_incarnation };
            return .{ .id = @intCast(id), .incarnation = self.last_incarnation };
        }
        return error.ObjectLimit;
    }

    fn entry(self: *const Table, handle: Handle) ?Entry {
        if (handle.id == 0 or handle.id > capacity) return null;
        const slot = self.entries[handle.id - 1] orelse return null;
        return if (slot.incarnation == handle.incarnation) slot else null;
    }

    /// True for the exact occurrence, including one awaiting delete_id.
    pub fn tracked(self: *const Table, handle: Handle) bool {
        return self.entry(handle) != null;
    }

    /// Resolve a request only against the exact live occurrence.
    pub fn requestId(self: *const Table, handle: Handle) error{InvalidObject}!u32 {
        const slot = self.entry(handle) orelse return error.InvalidObject;
        if (slot.retired) return error.InvalidObject;
        return handle.id;
    }

    /// After sending a destructor, fence the object without freeing its ID.
    pub fn retire(self: *Table, handle: Handle) error{InvalidObject}!void {
        if (handle.id == display.id) return error.InvalidObject;
        const id = try self.requestId(handle);
        self.entries[id - 1].?.retired = true;
    }

    fn spec(self: *const Table, frame: wire.Message) error{ UnknownObject, UnknownEvent }!EventSpec {
        if (frame.object == 0 or frame.object > capacity) return error.UnknownObject;
        const slot = self.entries[frame.object - 1] orelse return error.UnknownObject;
        if (frame.opcode >= slot.interface.events.len) return error.UnknownEvent;
        const event = slot.interface.events[frame.opcode];
        if (event.since > slot.version) return error.UnknownEvent;
        return event;
    }

    /// Determine how many queued FDs belong to this byte frame before taking it.
    pub fn descriptorCount(self: *const Table, frame: wire.Message) error{ UnknownObject, UnknownEvent }!u8 {
        return (try self.spec(frame)).descriptors;
    }

    /// Route an already-framed event. The caller owns its received FDs; it
    /// must close them on error or discard, and stop on a protocol error.
    pub fn dispatch(self: *Table, frame: wire.Message, received_descriptors: usize) !Event {
        const event = try self.spec(frame);
        if (received_descriptors != event.descriptors) return error.InvalidDescriptorCount;
        if (event.payload_size) |size| if (frame.payload.len != size) return error.InvalidPayloadSize;
        if (frame.object == display.id) {
            if (frame.opcode == 0) return error.CompositorError;
            var payload: wire.Reader = .{ .bytes = frame.payload };
            const id = try payload.word();
            if (!payload.exhausted() or id < 2 or id > capacity) return error.InvalidDeleteId;
            const slot = self.entries[id - 1] orelse return error.InvalidDeleteId;
            if (!slot.retired) return error.InvalidDeleteId;
            self.entries[id - 1] = null;
            return .{ .deleted = .{ .id = id, .incarnation = slot.incarnation } };
        }
        const slot = &self.entries[frame.object - 1].?;
        if (slot.retired) return .discarded;
        const handle: Handle = .{ .id = frame.object, .incarnation = slot.incarnation };
        if (event.destructor) slot.retired = true;
        return .{ .message = .{ .object = handle, .interface = slot.interface, .opcode = frame.opcode, .payload = frame.payload } };
    }
};

test "destructor event fences an occurrence until delete and stale handles cannot request" {
    const callback: Interface = .{ .name = "wl_callback", .events = &.{.{ .destructor = true, .payload_size = 4 }} };
    var table: Table = .{};
    const first = try table.create(&callback, 1);
    const word = [_]u32{first.id};
    const delete: wire.Message = .{ .object = Table.display.id, .opcode = 1, .payload = std.mem.asBytes(&word) };
    try testing.expectError(error.InvalidDeleteId, table.dispatch(delete, 0));
    try testing.expectError(error.InvalidPayloadSize, table.dispatch(.{ .object = first.id, .opcode = 0, .payload = &.{} }, 0));
    try testing.expectEqual(first.id, try table.requestId(first));
    const done: wire.Message = .{ .object = first.id, .opcode = 0, .payload = std.mem.asBytes(&word) };
    try testing.expectEqual(first, (try table.dispatch(done, 0)).message.object);
    try testing.expectError(error.InvalidObject, table.requestId(first));
    const sibling = try table.create(&callback, 1);
    try testing.expect(sibling.id != first.id);
    try testing.expectEqual(.discarded, try table.dispatch(done, 0));
    try testing.expectEqual(first, (try table.dispatch(delete, 0)).deleted);
    const reused = try table.create(&callback, 1);
    try testing.expectEqual(first.id, reused.id);
    try testing.expect(first.incarnation != reused.incarnation);
    try testing.expectError(error.InvalidObject, table.requestId(first));
    try testing.expectError(error.InvalidDeleteId, table.dispatch(delete, 0));
    try testing.expectEqual(reused.id, try table.requestId(reused));
}

test "event version and FD arity come from the object's admitted interface" {
    const iface: Interface = .{ .name = "example", .events = &.{ .{ .descriptors = 1 }, .{ .since = 2 } } };
    var table: Table = .{};
    const handle = try table.create(&iface, 1);
    const no_bytes: []const u8 = &.{};
    const frame: wire.Message = .{ .object = handle.id, .opcode = 0, .payload = no_bytes };
    try testing.expectEqual(@as(u8, 1), try table.descriptorCount(frame));
    try testing.expectError(error.InvalidDescriptorCount, table.dispatch(frame, 0));
    try testing.expectEqual(handle, (try table.dispatch(frame, 1)).message.object);
    try testing.expectError(error.UnknownEvent, table.descriptorCount(.{ .object = handle.id, .opcode = 1, .payload = no_bytes }));
    try table.retire(handle);
    try testing.expectEqual(@as(u8, 1), try table.descriptorCount(frame));
    try testing.expectEqual(.discarded, try table.dispatch(frame, 1));
    try testing.expectError(error.InvalidObject, table.retire(Table.display));
}
