//! Wayland object identities and event admission. A
//! retired client ID is reserved until wl_display.delete_id; its next
//! occurrence gets a different local handle even when the wire ID repeats.
//! Server-allocated IDs occupy a separate namespace and retire behind a sync.
const std = @import("std");
const wire = @import("wayland_wire.zig");
const testing = std.testing;

/// Metadata for one event opcode, in protocol XML order.
pub const EventSpec = struct {
    since: u32 = 1,
    descriptors: u8 = 0,
    payload_size: ?u16 = null,
    destructor: bool = false,
    introduces: ?NewObject = null,
};

/// A server new_id at a fixed byte offset in a known event signature.
pub const NewObject = struct {
    interface: *const Interface,
    version: u32 = 1,
    offset: u16 = 0,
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
    message: struct { object: Handle, interface: *const Interface, opcode: u16, payload: []const u8, introduced: ?Handle },
    discarded,
    /// An independent child announced by an event queued before its parent retired.
    orphan: struct { object: Handle, interface: *const Interface },
    deleted: Handle,
};

const display_interface: Interface = .{ .name = "wl_display", .events = &.{ .{}, .{} } };

const sync_interface: Interface = .{ .name = "wl_callback", .events = &.{.{ .destructor = true, .payload_size = 4 }} };

/// First ID reserved by the Wayland protocol for server-created objects.
pub const server_id_base = 0xff00_0000;

/// One connection's bounded client and server object table. Handles are
/// only valid on their originating connection.
pub const Table = struct {
    const capacity = 128;
    const server_capacity = 128;
    const Entry = struct {
        interface: *const Interface,
        version: u32,
        incarnation: u64,
        retired_at: ?u64 = null,
        fence: ?u64 = null,
    };

    const ServerEntry = struct { id: u32, entry: Entry };

    entries: [capacity]?Entry = blk: {
        var slots: [capacity]?Entry = @splat(null);
        slots[0] = .{ .interface = &display_interface, .version = 1, .incarnation = 1 };
        break :blk slots;
    },
    server_entries: [server_capacity]?ServerEntry = @splat(null),
    last_incarnation: u64 = 1,
    server_retirement: u64 = 0,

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

    /// Create the callback for the next wl_display.sync request. Send that
    /// request after all destructors already recorded in the table.
    pub fn createSync(self: *Table) !Handle {
        const handle = try self.create(&sync_interface, 1);
        self.entries[handle.id - 1].?.fence = self.server_retirement;
        return handle;
    }

    fn byId(self: *const Table, id: u32) ?Entry {
        if (id == 0) return null;
        if (id <= capacity) return self.entries[id - 1];
        if (id < server_id_base) return null;
        for (self.server_entries) |server_slot| {
            if (server_slot) |value| if (value.id == id) return value.entry;
        }
        return null;
    }

    fn entry(self: *const Table, handle: Handle) ?Entry {
        const slot = self.byId(handle.id) orelse return null;
        return if (slot.incarnation == handle.incarnation) slot else null;
    }

    fn mutable(self: *Table, id: u32) *Entry {
        if (id <= capacity) return &self.entries[id - 1].?;
        for (&self.server_entries) |*slot| {
            if (slot.*) |*value| if (value.id == id) return &value.entry;
        }
        std.debug.panic("admitted Wayland object {d} disappeared", .{id});
    }

    fn introduce(self: *Table, id: u32, new: NewObject) !Handle {
        if (id < server_id_base or new.version == 0) return error.InvalidServerId;
        var empty: ?*?ServerEntry = null;
        for (&self.server_entries) |*slot| {
            if (slot.*) |value| {
                if (value.id != id) continue;
                if (value.entry.retired_at == null) return error.DuplicateServerId;
                empty = slot;
                break;
            } else if (empty == null) {
                empty = slot;
            }
        }
        const slot = empty orelse return error.ServerObjectLimit;
        if (self.last_incarnation == std.math.maxInt(u64)) return error.IncarnationLimit;
        self.last_incarnation += 1;
        slot.* = .{ .id = id, .entry = .{ .interface = new.interface, .version = new.version, .incarnation = self.last_incarnation } };
        return .{ .id = id, .incarnation = self.last_incarnation };
    }

    /// True for the exact occurrence, including one awaiting retirement.
    pub fn tracked(self: *const Table, handle: Handle) bool {
        return self.entry(handle) != null;
    }

    /// Resolve a non-null object argument using its expected interface.
    pub fn resolve(self: *const Table, id: u32, interface: *const Interface) error{InvalidObject}!Handle {
        const slot = self.byId(id) orelse return error.InvalidObject;
        if (slot.retired_at != null or slot.interface != interface) return error.InvalidObject;
        return .{ .id = id, .incarnation = slot.incarnation };
    }

    /// Resolve a request only against the exact live occurrence.
    pub fn requestId(self: *const Table, handle: Handle) error{InvalidObject}!u32 {
        const slot = self.entry(handle) orelse return error.InvalidObject;
        if (slot.retired_at != null) return error.InvalidObject;
        return handle.id;
    }

    /// Resolve the protocol interface of an exact live occurrence for a typed request.
    pub fn interfaceOf(self: *const Table, handle: Handle) error{InvalidObject}!*const Interface {
        const slot = self.entry(handle) orelse return error.InvalidObject;
        if (slot.retired_at != null) return error.InvalidObject;
        return slot.interface;
    }

    /// After sending a destructor, fence the object without freeing its ID.
    pub fn retire(self: *Table, handle: Handle) error{ InvalidObject, IncarnationLimit }!void {
        if (handle.id == display.id) return error.InvalidObject;
        const id = try self.requestId(handle);
        if (id < server_id_base) {
            self.mutable(id).retired_at = 0;
        } else {
            if (self.server_retirement == std.math.maxInt(u64)) return error.IncarnationLimit;
            self.server_retirement += 1;
            self.mutable(id).retired_at = self.server_retirement;
        }
    }

    fn collect(self: *Table, through: u64) void {
        for (&self.server_entries) |*slot| {
            if (slot.*) |value| {
                if (value.entry.retired_at) |epoch| {
                    if (epoch <= through) slot.* = null;
                }
            }
        }
    }

    fn spec(slot: Entry, opcode: u16) error{UnknownEvent}!EventSpec {
        if (opcode >= slot.interface.events.len) return error.UnknownEvent;
        const event = slot.interface.events[opcode];
        if (event.since > slot.version) return error.UnknownEvent;
        return event;
    }

    /// Determine how many queued FDs belong to this byte frame before taking it.
    pub fn descriptorCount(self: *const Table, frame: wire.Message) error{ UnknownObject, UnknownEvent }!u8 {
        return (try spec(self.byId(frame.object) orelse return error.UnknownObject, frame.opcode)).descriptors;
    }

    /// Route an already-framed event. The caller owns its received FDs; it
    /// must close them on error or discard, and stop on a protocol error.
    pub fn dispatch(self: *Table, frame: wire.Message, received_descriptors: usize) !Event {
        const slot = self.byId(frame.object) orelse return error.UnknownObject;
        const event = try spec(slot, frame.opcode);
        if (received_descriptors != event.descriptors) return error.InvalidDescriptorCount;
        if (event.payload_size) |size| if (frame.payload.len != size) return error.InvalidPayloadSize;
        if (frame.object == display.id) {
            if (frame.opcode == 0) return error.CompositorError;
            var payload: wire.Reader = .{ .bytes = frame.payload };
            const id = try payload.word();
            if (!payload.exhausted() or id < 2 or id > capacity) return error.InvalidDeleteId;
            const deleted = self.entries[id - 1] orelse return error.InvalidDeleteId;
            if (deleted.retired_at == null) return error.InvalidDeleteId;
            self.entries[id - 1] = null;
            return .{ .deleted = .{ .id = id, .incarnation = deleted.incarnation } };
        }

        const child = if (event.introduces) |new| blk: {
            if (new.offset % 4 != 0 or new.offset > frame.payload.len) return error.InvalidNewId;
            var payload: wire.Reader = .{ .bytes = frame.payload[new.offset..] };
            break :blk try self.introduce(try payload.word(), new);
        } else null;
        if (slot.retired_at != null) {
            if (child) |handle| {
                const new = self.byId(handle.id) orelse return error.UnknownObject;
                return .{ .orphan = .{ .object = handle, .interface = new.interface } };
            }
            return .discarded;
        }

        const handle: Handle = .{ .id = frame.object, .incarnation = slot.incarnation };
        if (event.destructor) {
            try self.retire(handle);
            if (slot.fence) |fence| self.collect(fence);
        }
        return .{ .message = .{ .object = handle, .interface = slot.interface, .opcode = frame.opcode, .payload = frame.payload, .introduced = child } };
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

test "server new_id is typed, reusable only after retirement, and never deleted by display" {
    const offer: Interface = .{ .name = "offer", .events = &.{.{}} };
    const device: Interface = .{ .name = "device", .events = &.{.{ .payload_size = 4, .introduces = .{ .interface = &offer } }} };
    var table: Table = .{};
    const parent = try table.create(&device, 1);
    const words = [_]u32{server_id_base + 17};
    const offer_event: wire.Message = .{ .object = parent.id, .opcode = 0, .payload = std.mem.asBytes(&words) };
    const first = (try table.dispatch(offer_event, 0)).message.introduced.?;
    try testing.expectEqual(first, try table.resolve(words[0], &offer));
    try testing.expectError(error.InvalidObject, table.resolve(words[0], &device));
    try testing.expectError(error.DuplicateServerId, table.dispatch(offer_event, 0));
    try testing.expectError(error.InvalidDeleteId, table.dispatch(.{ .object = 1, .opcode = 1, .payload = std.mem.asBytes(&words) }, 0));
    try table.retire(first);
    try testing.expectError(error.InvalidObject, table.requestId(first));
    try testing.expectEqual(.discarded, try table.dispatch(.{ .object = first.id, .opcode = 0, .payload = &.{} }, 0));
    const reused = (try table.dispatch(offer_event, 0)).message.introduced.?;
    try testing.expectEqual(first.id, reused.id);
    try testing.expect(first.incarnation != reused.incarnation);
    try testing.expectError(error.InvalidObject, table.requestId(first));
}

test "late child survives a retired parent and sync clears only prior server tombstones" {
    const offer: Interface = .{ .name = "offer", .events = &.{.{}} };
    const device: Interface = .{ .name = "device", .events = &.{.{ .payload_size = 4, .introduces = .{ .interface = &offer } }} };
    var table: Table = .{};
    const parent = try table.create(&device, 1);
    try table.retire(parent);
    var words = [_]u32{server_id_base + 19};
    const announcement: wire.Message = .{ .object = parent.id, .opcode = 0, .payload = std.mem.asBytes(&words) };
    const early = (try table.dispatch(announcement, 0)).orphan.object;
    try table.retire(early);
    const sync = try table.createSync();
    words[0] += 1;
    const later = (try table.dispatch(announcement, 0)).orphan.object;
    try table.retire(later);
    try testing.expect(table.tracked(early) and table.tracked(later));
    const callback_data = [_]u32{23};
    const done: wire.Message = .{ .object = sync.id, .opcode = 0, .payload = std.mem.asBytes(&callback_data) };
    try testing.expectEqual(sync, (try table.dispatch(done, 0)).message.object);
    try testing.expect(!table.tracked(early) and table.tracked(later));
}
