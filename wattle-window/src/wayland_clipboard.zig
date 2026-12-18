//! Wire bindings for version 1 of ext-data-control. This layer owns the
//! signatures and typed requests, not selection policy or payload storage.
const std = @import("std");
const objects = @import("wayland_objects.zig");
const wire = @import("wayland_wire.zig");
const socket = @import("wayland_socket.zig");
const Connection = @import("wayland_connection.zig").Connection;
const Handle = objects.Handle;
const Table = objects.Table;
const Fd = std.os.linux.fd_t;

/// Seat events required for exact seat-name selection (name since version 2).
pub const seat: objects.Interface = .{ .name = "wl_seat", .events = &.{ .{ .payload_size = 4 }, .{ .since = 2 } } };
/// Read the name of this seat, or null for its capabilities event.
pub fn seatName(message: @FieldType(objects.Event, "message")) !?[]const u8 {
    if (message.interface != &seat) return error.InvalidObject;
    if (message.opcode == 0) return null;
    if (message.opcode != 1) return error.InvalidSeatEvent;
    var body: wire.Reader = .{ .bytes = message.payload };
    const name = (try body.string()) orelse return error.InvalidSeatEvent;
    if (name.len == 0 or !body.exhausted()) return error.InvalidSeatEvent;
    return name;
}

/// Registry name and event metadata for the clipboard manager.
pub const manager: objects.Interface = .{ .name = "ext_data_control_manager_v1", .events = &.{} };
/// Data offer metadata for compositor-created objects.
pub const offer: objects.Interface = .{ .name = "ext_data_control_offer_v1", .events = &.{.{}} };
/// Selection and offer events for a specific seat.
pub const device: objects.Interface = .{ .name = "ext_data_control_device_v1", .events = &.{
    .{ .payload_size = 4, .introduces = .{ .interface = &offer } },
    .{ .payload_size = 4 },
    .{ .payload_size = 0 },
    .{ .payload_size = 4 },
} };
/// Events delivered to the publisher; a send event carries one owned FD.
pub const source: objects.Interface = .{ .name = "ext_data_control_source_v1", .events = &.{ .{ .descriptors = 1 }, .{ .payload_size = 0 } } };

/// One encoded request in caller-owned storage. Any attached descriptor
/// remains caller-owned and open until the first successful kernel write.
pub const Request = struct {
    bytes: []const u8,
    descriptors: [1]Fd = undefined,
    descriptor_count: u1 = 0,
    retired: ?Handle = null,

    /// Borrow the encoded request and descriptors for nonblocking transmission.
    pub fn pending(self: *const Request) !socket.Send {
        return socket.Send.init(self.bytes, self.descriptors[0..self.descriptor_count]);
    }

    /// Queue a copy immediately, before other events can change its object.
    /// For a destructor, fence further requests once the send queue owns it.
    pub fn enqueue(self: *const Request, connection: *Connection) !void {
        if (self.retired) |handle| {
            const sender = try connection.objects.requestId(handle);
            var bytes = self.bytes;
            const frame = (try wire.Message.take(&bytes)) orelse return error.InvalidRequestFrame;
            if (frame.object != sender or bytes.len != 0) return error.InvalidRequestFrame;
        }
        try connection.queue(self.bytes, self.descriptors[0..self.descriptor_count]);
        if (self.retired) |handle| connection.objects.retire(handle) catch |err| {
            connection.failed = true;
            return err;
        };
    }

    /// Fence a destructor only after the entire request was accepted by the socket.
    pub fn sent(self: *const Request, table: *Table, write: socket.Send) !void {
        if (!write.complete() or write.bytes.ptr != self.bytes.ptr or write.bytes.len != self.bytes.len) return error.IncompleteRequest;
        if (self.retired) |handle| try table.retire(handle);
    }
};

/// A newly allocated object and the request that introduces it to the compositor.
pub const Creation = struct { handle: Handle, request: Request };

fn id(table: *const Table, handle: Handle, interface: *const objects.Interface) !u32 {
    if (try table.interfaceOf(handle) != interface) return error.InvalidObject;
    return handle.id;
}

fn create(table: *Table, parent: u32, opcode: u16, interface: *const objects.Interface, arg: ?u32, storage: []u8) !Creation {
    const size = wire.header_size + @sizeOf(u32) * (if (arg == null) @as(usize, 1) else 2);
    if (storage.len < size) return error.NoSpace;
    var builder = try wire.Builder.init(storage, parent, opcode);
    const child = try table.create(interface, 1);
    try builder.word(child.id);
    if (arg) |word| try builder.word(word);
    return .{ .handle = child, .request = .{ .bytes = builder.finish() } };
}

/// Create a clipboard device for the exact live seat.
pub fn getDevice(table: *Table, owner: Handle, chosen_seat: Handle, storage: []u8) !Creation {
    return create(table, try id(table, owner, &manager), 1, &device, try id(table, chosen_seat, &seat), storage);
}

/// Create a source for publishing a selection.
pub fn createSource(table: *Table, owner: Handle, storage: []u8) !Creation {
    return create(table, try id(table, owner, &manager), 0, &source, null, storage);
}

/// Advertise one MIME type on a source before setting a selection.
pub fn advertise(table: *const Table, object: Handle, mime: []const u8, storage: []u8) !Request {
    var builder = try wire.Builder.init(storage, try id(table, object, &source), 0);
    try builder.string(mime);
    return .{ .bytes = builder.finish() };
}

/// Request one offered MIME type, writing the transfer to a caller-owned FD.
pub fn receive(table: *const Table, object: Handle, mime: []const u8, fd: Fd, storage: []u8) !Request {
    if (fd < 0) return error.InvalidDescriptor;
    var builder = try wire.Builder.init(storage, try id(table, object, &offer), 0);
    try builder.string(mime);
    return .{ .bytes = builder.finish(), .descriptors = .{fd}, .descriptor_count = 1 };
}

/// Choose which seat selection to publish or clear.
pub const Selection = enum { clipboard, primary };

/// Publish a source, or clear the selection by supplying null.
pub fn setSelection(table: *const Table, object: Handle, selection: Selection, publisher: ?Handle, storage: []u8) !Request {
    var builder = try wire.Builder.init(storage, try id(table, object, &device), switch (selection) {
        .clipboard => 0,
        .primary => 2,
    });
    try builder.word(if (publisher) |handle| try id(table, handle, &source) else 0);
    return .{ .bytes = builder.finish() };
}

/// Encode the destructor for a clipboard object. Report the completed send
/// through Request.sent before dispatching further events on this connection.
pub fn destroy(table: *const Table, handle: Handle, storage: []u8) !Request {
    const interface = try table.interfaceOf(handle);
    const opcode: u16 = if (interface == &manager) 2 else if (interface == &device or interface == &source or interface == &offer) 1 else return error.InvalidObject;
    var builder = try wire.Builder.init(storage, handle.id, opcode);
    return .{ .bytes = builder.finish(), .retired = handle };
}

/// Borrowed clipboard events. Only send uses an FD, supplied separately by
/// the caller from the socket's descriptor batch.
pub const Event = union(enum) {
    new_offer: Handle,
    selection: ?Handle,
    primary_selection: ?Handle,
    finished,
    mime: []const u8,
    send: []const u8,
    cancelled,
};

/// Decode an admitted clipboard event after object and FD arity validation.
pub fn decode(table: *const Table, message: @FieldType(objects.Event, "message")) !Event {
    var body: wire.Reader = .{ .bytes = message.payload };
    const result: Event = blk: {
        if (message.interface == &device) {
            switch (message.opcode) {
                0 => {
                    const object = message.introduced orelse return error.InvalidClipboardEvent;
                    if (try body.word() != object.id) return error.InvalidClipboardEvent;
                    break :blk .{ .new_offer = object };
                },
                1, 3 => {
                    const value = try body.word();
                    const object = if (value == 0) null else try table.resolve(value, &offer);
                    break :blk if (message.opcode == 1) .{ .selection = object } else .{ .primary_selection = object };
                },
                2 => break :blk .finished,
                else => return error.InvalidClipboardEvent,
            }
        }
        if (message.interface == &offer and message.opcode == 0)
            break :blk .{ .mime = (try body.string()) orelse return error.InvalidClipboardEvent };
        if (message.interface == &source) {
            switch (message.opcode) {
                0 => break :blk .{ .send = (try body.string()) orelse return error.InvalidClipboardEvent },
                1 => break :blk .cancelled,
                else => return error.InvalidClipboardEvent,
            }
        }
        return error.NotClipboardEvent;
    };
    if (!body.exhausted()) return error.InvalidClipboardEvent;
    return result;
}

test "clipboard constructors refuse bad handles and insufficient space before allocating" {
    var table: Table = .{};
    const actual_manager = try table.create(&manager, 1);
    const actual_seat = try table.create(&seat, 1);
    var storage: [16]u8 = undefined;
    try std.testing.expectError(error.InvalidObject, getDevice(&table, actual_seat, actual_manager, &storage));
    try std.testing.expectError(error.NoSpace, getDevice(&table, actual_manager, actual_seat, storage[0..15]));
    const created = try getDevice(&table, actual_manager, actual_seat, &storage);
    try std.testing.expectEqual(actual_seat.id + 1, created.handle.id);
    var stream = created.request.bytes;
    const message = (try wire.Message.take(&stream)).?;
    try std.testing.expectEqual(actual_manager.id, message.object);
    try std.testing.expectEqual(@as(u16, 1), message.opcode);
    var body: wire.Reader = .{ .bytes = message.payload };
    try std.testing.expectEqual(created.handle.id, try body.word());
    try std.testing.expectEqual(actual_seat.id, try body.word());
    try std.testing.expect(body.exhausted());
}
