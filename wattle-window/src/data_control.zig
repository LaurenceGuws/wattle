//! One named seat's clipboard control connection. The caller drives polling,
//! policy, storage and transfer payloads; Wattle owns protocol objects and FDs.
const std = @import("std");
const linux = std.os.linux;
const Connection = @import("wayland_connection.zig").Connection;
const objects = @import("wayland_objects.zig");
const wire = @import("wayland_wire.zig");
const clipboard = @import("wayland_clipboard.zig");
const Handle = objects.Handle;
const display = objects.Table.display;
const registry_type: objects.Interface = .{ .name = "wl_registry", .events = &.{ .{}, .{ .payload_size = 4 } } };
const Self = @This();

const Kind = enum { offer, source, fence };
fn Token(comptime kind: Kind) type {
    return struct {
        raw: Handle,
        const role = kind;

        /// Compare the exact lifetime, not just the reused object number.
        pub fn eql(left: @This(), right: @This()) bool {
            return same(left.raw, right.raw);
        }
    };
}

/// One offered selection lifetime, valid until discarded.
pub const Offer = Token(.offer);
/// One publication lifetime, valid until cancelled and retired.
pub const Source = Token(.source);
/// One ordered compositor round trip.
pub const Fence = Token(.fence);

/// Names borrow the connection's input until its next read. A send event
/// transfers its descriptor to the caller, which must close it on all paths.
pub const Event = union(enum) {
    progress,
    offer: Offer,
    mime: struct { offer: Offer, name: []const u8 },
    selection: ?Offer,
    primary: ?Offer,
    send: struct { source: Source, mime: []const u8, fd: i32 },
    cancelled: Source,
    fenced: Fence,
};

conn: Connection,
seat_name: []const u8,
manager: ?Handle = null,
manager_global: ?u32 = null,
seats: [16]?struct { global: u32, object: Handle } = @splat(null),
selected: ?Handle = null,
device: ?Handle = null,
registry: ?Handle = null,
discovery_fence: ?Handle = null,
discovered: bool = false,
reap_fence: ?Handle = null,
reap_needed: bool = false,

fn same(left: Handle, right: Handle) bool {
    return left.id == right.id and left.incarnation == right.incarnation;
}

fn matches(optional: ?Handle, object: Handle) bool {
    return if (optional) |handle| same(handle, object) else false;
}

/// Open a dedicated connection, never consuming the window's inherited socket.
/// The exact selected seat name must remain alive for this owner.
pub fn open(io: std.Io, env: *const std.process.Environ.Map, seat_name: []const u8) !Self {
    var self: Self = .{ .conn = try connect(io, env), .seat_name = seat_name };
    errdefer self.deinit();
    const registry = try self.conn.objects.create(&registry_type, 1);
    self.registry = registry;
    try requestWords(&self.conn, display, 1, &.{registry.id});
    self.discovery_fence = try enqueueSync(&self.conn);
    return self;
}

/// Retire the connection and every unsent or unread descriptor it owns.
pub fn deinit(self: *Self) void {
    self.conn.deinit();
}

/// Borrow the descriptor for the caller's readiness loop.
pub fn fd(self: *const Self) i32 {
    return self.conn.fd();
}

/// Ask for writable readiness only with queued requests.
pub fn wantsWrite(self: *const Self) bool {
    return self.conn.wantsWrite();
}

/// Try to read the ready transport, preserving its terminal-close error.
pub fn read(self: *Self) !void {
    if (try self.conn.read() == .closed) return error.ClipboardDisconnected;
}

/// Flush queued requests. One round trip collects deleted offer IDs per batch.
pub fn flush(self: *Self) !usize {
    if (self.reap_needed and self.reap_fence == null) {
        self.reap_fence = try enqueueSync(&self.conn);
        self.reap_needed = false;
    }
    return self.conn.flush();
}

/// Queue a round trip after all prior requests.
pub fn fence(self: *Self) !Fence {
    return .{ .raw = try enqueueSync(&self.conn) };
}

/// Allocate a source for the selected seat.
pub fn createSource(self: *Self) !Source {
    var bytes: [64]u8 = undefined;
    const created = try clipboard.createSource(&self.conn.objects, self.manager orelse return error.ClipboardControlUnavailable, &bytes);
    try created.request.enqueue(&self.conn);
    return .{ .raw = created.handle };
}

/// Advertise a borrowed MIME name before setting the selection.
pub fn advertise(self: *Self, source: Source, mime: []const u8) !void {
    var bytes: [256]u8 = undefined;
    try (try clipboard.advertise(&self.conn.objects, source.raw, mime, &bytes)).enqueue(&self.conn);
}

/// Make the source the selected seat's regular clipboard.
pub fn publish(self: *Self, source: Source) !void {
    var bytes: [64]u8 = undefined;
    try (try clipboard.setSelection(&self.conn.objects, self.device orelse return error.ClipboardSeatMissing, .clipboard, source.raw, &bytes)).enqueue(&self.conn);
}

/// Queue a receive. The send queue duplicates the caller-owned write end.
pub fn receive(self: *Self, offer: Offer, mime: []const u8, writer: i32) !void {
    var bytes: [256]u8 = undefined;
    try (try clipboard.receive(&self.conn.objects, offer.raw, mime, writer, &bytes)).enqueue(&self.conn);
}

/// Retire an offer after denying it or queuing its last receive.
pub fn discard(self: *Self, offer: Offer) !void {
    try self.destroy(offer.raw);
    self.reap_needed = true;
}

/// Retire the exact published source. Previously conveyed send FDs stay caller-owned.
pub fn retire(self: *Self, source: Source) !void {
    try self.destroy(source.raw);
}

fn destroy(self: *Self, handle: Handle) !void {
    var bytes: [wire.header_size]u8 = undefined;
    try (try clipboard.destroy(&self.conn.objects, handle, &bytes)).enqueue(&self.conn);
}

fn close(descriptor: i32) void {
    // zig-audit: acknowledge discard
    // reason: Linux retires the descriptor even when close reports interruption.
    _ = linux.close(descriptor);
}

/// Consume one admitted frame. Internal frames return progress so the
/// caller's event budget still bounds work even during discovery.
pub fn next(self: *Self) !?Event {
    var rights: [1]i32 = undefined;
    const packet = (try self.conn.next(&rights)) orelse return null;
    var descriptor: ?i32 = if (packet.descriptor_count == 1) rights[0] else null;
    defer if (descriptor) |owned| close(owned);
    switch (packet.value) {
        .discarded, .deleted => return .progress,
        .orphan => |child| {
            if (child.interface != &clipboard.offer) return error.ClipboardUnexpectedEvent;
            try self.discard(.{ .raw = child.object });
            return .progress;
        },
        .message => |message| {
            if (message.interface == &registry_type) {
                if (!matches(self.registry, message.object)) return error.ClipboardUnexpectedEvent;
                try self.onRegistry(message);
            } else if (message.interface == &clipboard.seat) {
                if (try clipboard.seatName(message)) |name| {
                    if (std.mem.eql(u8, name, self.seat_name)) {
                        if (self.selected != null and !matches(self.selected, message.object)) return error.AmbiguousClipboardSeat;
                        self.selected = message.object;
                    }
                }
            } else if (matches(self.discovery_fence, message.object)) {
                try self.onDiscoverySync();
            } else if (matches(self.reap_fence, message.object)) {
                self.reap_fence = null;
            } else if (message.interface == &clipboard.device) {
                if (!matches(self.device, message.object)) return error.ClipboardUnexpectedEvent;
                return switch (try clipboard.decode(&self.conn.objects, message)) {
                    .new_offer => |offer| .{ .offer = .{ .raw = offer } },
                    .selection => |offer| .{ .selection = if (offer) |o| .{ .raw = o } else null },
                    .primary_selection => |offer| .{ .primary = if (offer) |o| .{ .raw = o } else null },
                    .finished => error.ClipboardDeviceFinished,
                    else => error.ClipboardUnexpectedEvent,
                };
            } else if (message.interface == &clipboard.offer) {
                const event = try clipboard.decode(&self.conn.objects, message);
                if (event != .mime) return error.ClipboardUnexpectedEvent;
                return .{ .mime = .{ .offer = .{ .raw = message.object }, .name = event.mime } };
            } else if (message.interface == &clipboard.source) {
                const source: Source = .{ .raw = message.object };
                switch (try clipboard.decode(&self.conn.objects, message)) {
                    .send => |mime| {
                        const writer = descriptor orelse return error.ClipboardUnexpectedDescriptor;
                        descriptor = null;
                        return .{ .send = .{ .source = source, .mime = mime, .fd = writer } };
                    },
                    .cancelled => return .{ .cancelled = source },
                    else => return error.ClipboardUnexpectedEvent,
                }
            } else if (std.mem.eql(u8, message.interface.name, "wl_callback")) {
                return .{ .fenced = .{ .raw = message.object } };
            } else return error.ClipboardUnexpectedEvent;
            return .progress;
        },
    }
}

fn connect(io: std.Io, env: *const std.process.Environ.Map) !Connection {
    var storage: [std.fs.max_path_bytes]u8 = undefined;
    // The clipboard owner cannot consume the UI's inherited Wayland descriptor.
    if (env.get("WAYLAND_SOCKET") != null) return error.ClipboardNeedsDedicatedConnection;
    const name = env.get("WAYLAND_DISPLAY") orelse return error.WaylandDisplayMissing;
    if (name.len == 0) return error.WaylandDisplayMissing;
    const path = if (std.fs.path.isAbsolute(name)) name else blk: {
        if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
            return error.InvalidWaylandPath;
        const runtime = env.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing;
        break :blk try std.fmt.bufPrint(&storage, "{s}/{s}", .{ runtime, name });
    };
    return Connection.connect(io, path);
}

fn requestWords(conn: *Connection, object: Handle, opcode: u16, words: []const u32) !void {
    var bytes: [64]u8 = undefined;
    var encoded = try wire.Builder.init(&bytes, try conn.objects.requestId(object), opcode);
    for (words) |word| try encoded.word(word);
    try conn.queue(encoded.finish(), &.{});
}

fn enqueueSync(conn: *Connection) !Handle {
    const callback = try conn.objects.createSync();
    try requestWords(conn, display, 0, &.{callback.id});
    return callback;
}

fn bind(conn: *Connection, registry: Handle, name: u32, interface: *const objects.Interface, version: u32) !Handle {
    var bytes: [96]u8 = undefined;
    const object = try conn.objects.create(interface, version);
    var encoded = try wire.Builder.init(&bytes, try conn.objects.requestId(registry), 0);
    try encoded.word(name);
    try encoded.string(interface.name);
    try encoded.word(version);
    try encoded.word(object.id);
    try conn.queue(encoded.finish(), &.{});
    return object;
}

fn onRegistry(self: *Self, message: @FieldType(objects.Event, "message")) !void {
    const conn = &self.conn;
    var body: wire.Reader = .{ .bytes = message.payload };
    const name = try body.word();
    if (message.opcode == 0) {
        const interface = (try body.string()) orelse return error.InvalidRegistryGlobal;
        const version = try body.word();
        if (!body.exhausted() or version == 0) return error.InvalidRegistryGlobal;
        if (std.mem.eql(u8, interface, clipboard.manager.name)) {
            if (self.manager != null) return error.DuplicateClipboardManager;
            self.manager = try bind(conn, message.object, name, &clipboard.manager, 1);
            self.manager_global = name;
        } else if (std.mem.eql(u8, interface, clipboard.seat.name) and version >= 5) {
            for (&self.seats) |*slot| {
                if (slot.* != null) continue;
                slot.* = .{ .global = name, .object = try bind(conn, message.object, name, &clipboard.seat, 5) };
                return;
            }
            return error.ClipboardSeatLimit;
        }
    } else {
        if (!body.exhausted()) return error.InvalidRegistryGlobal;
        if (self.manager_global == name) return error.ClipboardManagerRemoved;
        for (&self.seats) |*slot| {
            const seat = slot.* orelse continue;
            if (seat.global != name) continue;
            if (matches(self.selected, seat.object)) return error.ClipboardSeatRemoved;
            try requestWords(conn, seat.object, 3, &.{}); // wl_seat.release
            try conn.objects.retire(seat.object);
            slot.* = null;
            break;
        }
    }
}

fn onDiscoverySync(self: *Self) !void {
    const conn = &self.conn;
    const manager = self.manager orelse return error.ClipboardControlUnavailable;
    if (!self.discovered) {
        self.discovered = true;
        self.discovery_fence = try enqueueSync(conn);
        return;
    }
    self.discovery_fence = null;
    var bytes: [64]u8 = undefined;
    const created = try clipboard.getDevice(&conn.objects, manager, self.selected orelse return error.ClipboardSeatMissing, &bytes);
    try created.request.enqueue(conn);
    self.device = created.handle;
}

/// Fake object admission for consumer unit tests, absent from product builds.
pub const Test = if (@import("builtin").is_test) struct {
    /// Adopt one end of a private test socket.
    pub fn adopt(descriptor: i32) Self {
        return .{ .conn = Connection.adopt(descriptor), .seat_name = "seat0" };
    }

    /// Create an offer without depending on a compositor.
    pub fn offer(self: *Self) !Offer {
        return .{ .raw = try self.conn.objects.create(&clipboard.offer, 1) };
    }

    /// Create a source for a test of the consumer’s restore policy.
    pub fn source(self: *Self) !Source {
        return .{ .raw = try self.conn.objects.create(&clipboard.source, 1) };
    }

    /// Create the expected callback for a test.
    pub fn fence(self: *Self) !Fence {
        return .{ .raw = try self.conn.objects.createSync() };
    }

    /// Flush just the encoded test request without scheduling a reap.
    pub fn flush(self: *Self) !usize {
        return self.conn.flush();
    }

    /// Check the peer sees exactly one destructor for this object.
    pub fn expectDestroy(peer: i32, id: u32) !void {
        var buf: [64]u8 = undefined;
        const n = linux.recvfrom(peer, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
        try std.testing.expectEqual(@as(usize, 8), n);
        var received: []const u8 = buf[0..8];
        const frame = (try wire.Message.take(&received)).?;
        try std.testing.expectEqual(id, frame.object);
        try std.testing.expectEqual(1, frame.opcode);
    }
} else struct {};

test "offer and source tokens are distinct and keep generation identity" {
    const t = std.testing;
    const first: Offer = .{ .raw = .{ .id = 8, .incarnation = 1 } };
    const second: Offer = .{ .raw = .{ .id = 8, .incarnation = 2 } };
    try t.expect(Offer != Source);
    try t.expect(first.eql(first));
    try t.expect(!first.eql(second));
}
