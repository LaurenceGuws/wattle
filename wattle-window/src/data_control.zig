//! One named seat's clipboard control connection. The caller drives polling,
//! storage and transfer policy; Window owns protocol objects and descriptors.
const std = @import("std");
const linux = std.os.linux;
const client = @import("zig-client");
const wire = @import("wire");
const bindings = @import("bindings");
const wl = bindings.wl;
const ext = bindings.ext;
const Manager = ext.DataControlManagerV1;
const Device = ext.DataControlDeviceV1;
const DataOffer = ext.DataControlOfferV1;
const DataSource = ext.DataControlSourceV1;
const Self = @This();

const Handle = struct { id: u32, incarnation: u64 };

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

// These are connection-local limits, not clipboard payload limits. Payload
// bytes flow through caller-owned pipes, not through the Wayland socket.
const limits: wire.Session.Limits = .{
    .incoming_bytes = 64 * 1024 + 4096,
    .incoming_fds = 64,
    .outgoing_fds = 64,
    .client_slots = 128,
    .server_slots = 1024,
};

owner: client.Owner = .{},
domain: client.Domain = client.Domain.init(1),
conn: *client.Connection = undefined,
seat_name: []const u8,
manager: ?struct { global: u32, object: Manager } = null,
seats: [16]?struct { global: u32, object: wl.Seat } = @splat(null),
selected: ?wl.Seat = null,
device: ?Device = null,
registry: wl.Registry = undefined,
discovery_fence: ?wl.Callback = null,
discovered: bool = false,

fn same(left: Handle, right: Handle) bool {
    return left.id == right.id and left.incarnation == right.incarnation;
}

// zig-audit: acknowledge anytype
// reason: Generated types share a stamped handle; tokens do not export those types.
fn handle(value: anytype) Handle {
    const stamped = wire.handle(value);
    return .{ .id = @backingInt(stamped.id), .incarnation = stamped.stamp };
}

fn object(comptime T: type, raw: Handle) T {
    return .{ .id = @fromBackingInt(raw.id), .stamp = raw.incarnation };
}

fn display(self: *Self) wl.Display {
    const id = self.conn.requests().display();
    return .{ .id = id.id, .stamp = id.stamp };
}

/// Open a dedicated connection in caller-owned stable storage. Keep this
/// slot and the exact seat name alive until deinit. Never adopt the UI socket.
pub fn open(self: *Self, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, seat_name: []const u8) !void {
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
    if (!std.fs.path.isAbsolute(path)) return error.InvalidWaylandPath;
    self.* = .{ .seat_name = seat_name };
    self.conn = try self.owner.connectPath(&self.domain, gpa, path, limits);
    errdefer self.deinit();
    self.registry = try self.display().getRegistry(self.conn.requests());
    self.discovery_fence = try self.display().sync(self.conn.requests());
}

/// Retire the connection and every unsent or unread descriptor it owns.
pub fn deinit(self: *Self) void {
    // zig-audit: acknowledge panic
    // reason: Only moving or copying this stable slot can violate close ownership.
    self.owner.close() catch @panic("invalid clipboard connection owner");
    // zig-audit: acknowledge panic
    // reason: The only possible domain claim was retired by owner.close above.
    self.domain.deinit() catch @panic("invalid clipboard connection domain");
}

/// Borrow the descriptor for the caller's readiness loop after a successful flush.
pub fn fd(self: *const Self) !i32 {
    return (try self.conn.pollInterest()).fd;
}

/// Ask for writable readiness only with queued requests.
pub fn wantsWrite(self: *const Self) bool {
    const interest = self.conn.pollInterest() catch return false;
    return interest.events & linux.POLL.OUT != 0;
}

/// Attempt one nonblocking read, preserving the terminal-close error.
pub fn read(self: *Self) !void {
    switch (self.conn.readSome() catch |err| return if (err == error.ConnectionClosed) error.ClipboardDisconnected else err) {
        .idle, .blocked, .interrupted, .transferred => {},
    }
}

/// Attempt one nonblocking flush; transferred bytes count as progress.
pub fn flush(self: *Self) !usize {
    return switch (try self.conn.flushSome()) {
        .idle, .blocked, .interrupted => 0,
        .transferred => |sent| sent.bytes,
    };
}

/// Queue a round trip after all prior requests.
pub fn fence(self: *Self) !Fence {
    return .{ .raw = handle(try self.display().sync(self.conn.requests())) };
}

/// Allocate a source for the selected seat.
pub fn createSource(self: *Self) !Source {
    const manager = self.manager orelse return error.ClipboardControlUnavailable;
    return .{ .raw = handle(try manager.object.createDataSource(self.conn.requests())) };
}

fn validated(text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.InvalidString;
    return text;
}

fn mimeName(mime: []const u8, storage: *[244]u8) ![:0]const u8 {
    if (mime.len >= storage.len) return error.ClipboardMimeTooLong;
    @memcpy(storage[0..mime.len], try validated(mime));
    storage[mime.len] = 0;
    return storage[0..mime.len :0];
}

/// Advertise a borrowed MIME name before setting the selection.
pub fn advertise(self: *Self, source: Source, mime: []const u8) !void {
    var storage: [244]u8 = undefined;
    try object(DataSource, source.raw).offer(self.conn.requests(), try mimeName(mime, &storage));
}

/// Make the source the selected seat's regular clipboard.
pub fn publish(self: *Self, source: Source) !void {
    const device = self.device orelse return error.ClipboardSeatMissing;
    try device.setSelection(self.conn.requests(), object(DataSource, source.raw));
}

/// Queue a receive. The send queue duplicates the caller-owned write end.
pub fn receive(self: *Self, offer: Offer, mime: []const u8, writer: i32) !void {
    var storage: [244]u8 = undefined;
    try object(DataOffer, offer.raw).receive(self.conn.requests(), try mimeName(mime, &storage), .{ .duplicate = writer });
}

/// Retire an offer after denying it or queuing its last receive. The shared
/// protocol session keeps its event signature until ordered server ID reuse.
pub fn discard(self: *Self, offer: Offer) !void {
    try object(DataOffer, offer.raw).destroy(self.conn.requests());
}

/// Retire the exact published source. Previously conveyed send FDs stay caller-owned.
pub fn retire(self: *Self, source: Source) !void {
    try object(DataSource, source.raw).destroy(self.conn.requests());
}

fn close(descriptor: i32) void {
    // zig-audit: acknowledge discard
    // reason: Linux retires the descriptor even when close reports interruption.
    _ = linux.close(descriptor);
}

fn optionalOffer(offer: ?DataOffer) ?Offer {
    return if (offer) |value| .{ .raw = handle(value) } else null;
}

/// Consume one admitted frame. Internal frames count against the caller's
/// event budget, and the caller receives at most one transferred descriptor.
pub fn next(self: *Self) !?Event {
    const frame = (try self.conn.nextFrame()) orelse return null;
    if (frame == .internal) return .progress;
    const msg = frame.message;
    const raw: Handle = .{ .id = @backingInt(msg.object), .incarnation = msg.stamp };
    if (msg.matches(&DataSource.interface)) {
        // After a successful typed decode, only a send transfers an FD.
        errdefer for (msg.args) |arg| {
            if (arg == .fd) close(arg.fd);
        };
        return switch (try DataSource.Event.decode(msg)) {
            .send => |send| .{ .send = .{ .source = .{ .raw = raw }, .mime = try validated(send.mime_type), .fd = send.fd } },
            .cancelled => .{ .cancelled = .{ .raw = raw } },
        };
    }
    defer for (msg.args) |arg| {
        if (arg == .fd) close(arg.fd);
    };
    if (msg.matches(&DataOffer.interface)) {
        const event = try DataOffer.Event.decode(msg);
        return .{ .mime = .{ .offer = .{ .raw = raw }, .name = try validated(event.offer.mime_type) } };
    }
    if (msg.matches(&Device.interface)) {
        if (!same(handle(self.device), raw)) return error.ClipboardUnexpectedEvent;
        return switch (try Device.Event.decode(msg)) {
            .data_offer => |offer| .{ .offer = .{ .raw = handle(offer.id) } },
            .selection => |selection| .{ .selection = optionalOffer(selection.id) },
            .primary_selection => |selection| .{ .primary = optionalOffer(selection.id) },
            .finished => error.ClipboardDeviceFinished,
        };
    }
    if (msg.matches(&wl.Registry.interface)) {
        if (!same(handle(self.registry), raw)) return error.ClipboardUnexpectedEvent;
        try self.onRegistry(try wl.Registry.Event.decode(msg));
    } else if (msg.matches(&wl.Seat.interface)) {
        const event = try wl.Seat.Event.decode(msg);
        if (event == .name and std.mem.eql(u8, try validated(event.name.name), self.seat_name)) {
            if (self.selected != null and !same(handle(self.selected), raw)) return error.AmbiguousClipboardSeat;
            self.selected = object(wl.Seat, raw);
        }
    } else if (msg.matches(&wl.Callback.interface)) {
        if (!same(handle(self.discovery_fence), raw)) return .{ .fenced = .{ .raw = raw } };
        const manager = self.manager orelse return error.ClipboardControlUnavailable;
        if (!self.discovered) {
            self.discovered = true;
            self.discovery_fence = try self.display().sync(self.conn.requests());
        } else {
            self.discovery_fence = null;
            self.device = try manager.object.getDataDevice(self.conn.requests(), self.selected orelse return error.ClipboardSeatMissing);
        }
    } else return error.ClipboardUnexpectedEvent;
    return .progress;
}

fn onRegistry(self: *Self, event: wl.Registry.Event) !void {
    const requests = self.conn.requests();
    switch (event) {
        .global => |global| {
            if (global.version == 0) return error.InvalidRegistryGlobal;
            const interface = try validated(global.interface);
            if (std.mem.eql(u8, interface, Manager.interface.name)) {
                if (self.manager != null) return error.DuplicateClipboardManager;
                self.manager = .{ .global = global.name, .object = try self.registry.bind(requests, global.name, Manager, 1) };
            } else if (std.mem.eql(u8, interface, wl.Seat.interface.name) and global.version >= 5) {
                for (&self.seats) |*slot| {
                    if (slot.* != null) continue;
                    slot.* = .{ .global = global.name, .object = try self.registry.bind(requests, global.name, wl.Seat, 5) };
                    return;
                }
                return error.ClipboardSeatLimit;
            }
        },
        .global_remove => |removed| {
            if (self.manager) |manager| if (manager.global == removed.name) return error.ClipboardManagerRemoved;
            for (&self.seats) |*slot| {
                const seat = slot.* orelse continue;
                if (seat.global != removed.name) continue;
                if (same(handle(self.selected), handle(seat.object))) return error.ClipboardSeatRemoved;
                try seat.object.release(requests);
                slot.* = null;
                break;
            }
        },
    }
}

/// Fake object admission for consumer unit tests, absent from product builds.
pub const Test = if (@import("builtin").is_test) struct {
    /// Adopt one end of a private test socket.
    pub fn adopt(self: *Self, descriptor: i32) !void {
        self.* = .{ .seat_name = "seat0" };
        var fd_slot = descriptor;
        errdefer if (fd_slot >= 0) close(fd_slot);
        self.conn = try self.owner.adopt(&self.domain, std.testing.allocator, &fd_slot, limits);
    }

    fn admit(self: *Self, interface: *const wire.Interface) !Handle {
        const session = self.conn.testSession();
        const id = try session.reserve(interface, 1);
        session.objects.get(id.id).?.info.state = .live;
        return handle(id);
    }

    /// Create an offer without depending on a compositor.
    pub fn offer(self: *Self) !Offer {
        return .{ .raw = try admit(self, &DataOffer.interface) };
    }

    /// Create a source for a test of the consumer's restore policy.
    pub fn source(self: *Self) !Source {
        return .{ .raw = try admit(self, &DataSource.interface) };
    }

    /// Create an expected callback without sending a request.
    pub fn fence(self: *Self) !Fence {
        return .{ .raw = try admit(self, &wl.Callback.interface) };
    }

    /// Check the peer sees exactly one destructor for this object.
    pub fn expectDestroy(peer: i32, id: u32) !void {
        var buf: [64]u8 = undefined;
        const n = linux.recvfrom(peer, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
        try std.testing.expectEqual(@as(usize, 8), n);
        const frame = wire.wire.Header.decode(buf[0..8]);
        try std.testing.expectEqual(id, @backingInt(frame.object));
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

test "each callback, delete and retired event spends one frame" {
    const t = std.testing;
    var conn: Self = undefined;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair));
    defer close(pair[1]);
    try Test.adopt(&conn, pair[0]);
    defer conn.deinit();

    const first = try Test.fence(&conn);
    const source = try Test.source(&conn);
    const last = try Test.fence(&conn);
    try conn.retire(source);
    try t.expectEqual(8, try conn.flush());
    try Test.expectDestroy(pair[1], source.raw.id);

    const frames = [_]u32{
        first.raw.id,  12 << 16,     0,
        1,             12 << 16 | 1, first.raw.id,
        source.raw.id, 8 << 16 | 1,  last.raw.id,
        12 << 16,      0,
    };
    const bytes = std.mem.asBytes(&frames);
    try t.expectEqual(bytes.len, linux.write(pair[1], bytes, bytes.len));
    try conn.read();
    try t.expect((try conn.next()).?.fenced.eql(first));
    try t.expectEqual(.progress, (try conn.next()).?);
    try t.expectEqual(.progress, (try conn.next()).?);
    try t.expect((try conn.next()).?.fenced.eql(last));
    try t.expectEqual(null, try conn.next());
}
