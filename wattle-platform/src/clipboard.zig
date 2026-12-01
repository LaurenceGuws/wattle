//! Ordinary focused clipboard receive ownership, specialized on the exact
//! selected Window API. No separate registry, connection, seat or reactor.
//! Publication and DnD acceptance are deliberately outside this slice.
const std = @import("std");
const linux = std.os.linux;
const transfer = @import("transfer.zig");

/// Complete bounded MIME inventory; no policy or text decoding.
pub const Inventory = struct {
    /// Maximum retained name count.
    pub const max_names = 256;
    /// Maximum total bytes including one terminator per name.
    pub const max_bytes = 4096;

    bytes: [max_bytes]u8 = undefined,
    len: u16 = 0,
    count: u16 = 0,

    /// Borrow an exact name from the caller's copied snapshot.
    pub fn name(self: *const Inventory, index: usize) ?[:0]const u8 {
        if (index >= self.count or self.count > max_names or self.len > max_bytes) return null;
        var start: usize = 0;
        for (0..self.count) |i| {
            const end = start + (std.mem.indexOfScalar(u8, self.bytes[start..self.len], 0) orelse return null);
            if (i == index) return self.bytes[start..end :0];
            start = end + 1;
        }
        return null;
    }

    fn find(self: *const Inventory, mime: []const u8) ?[:0]const u8 {
        var start: usize = 0;
        while (start < self.len) {
            const end = start + (std.mem.indexOfScalar(u8, self.bytes[start..self.len], 0) orelse return null);
            if (std.mem.eql(u8, mime, self.bytes[start..end])) return self.bytes[start..end :0];
            start = end + 1;
        }
        return null;
    }

    fn append(self: *Inventory, mime: [:0]const u8) error{MimeLimit}!void {
        if (mime.len == 0 or mime.len >= max_bytes or std.mem.indexOfScalar(u8, mime, 0) != null) return error.MimeLimit;
        if (self.find(mime) != null) return;
        if (self.count == max_names or mime.len >= max_bytes - @as(usize, self.len)) return error.MimeLimit;
        @memcpy(self.bytes[self.len..][0..mime.len], mime);
        self.len += @intCast(mime.len);
        self.bytes[self.len] = 0;
        self.len += 1;
        self.count += 1;
    }
};

/// Copyable exact published offer/focus occurrence. No borrowed pointer.
pub const OfferId = struct {
    device: u64,
    offer: u64,
    surface: u64,
    focus: u64,
};

/// Copyable receive occurrence, distinct even after slot/FD number reuse.
pub const ReadId = struct { device: u64, slot: u8, serial: u64 };

/// Borrowed poll interest, usable only for its exact live job.
pub const Interest = struct { id: ReadId, poll: linux.pollfd, deadline_ns: u64 };

/// Caller chooses bounded concurrent jobs and sum of their requested caps.
/// This is admission accounting, not a physical-memory measurement.
pub const Limits = struct {
    readers: u8 = 1,
    committed_bytes: usize,
};

/// Actual device retirement result. Both outcomes consume the owner.
pub const Retirement = enum { retired, connection_failed };

/// Specialize on a Window transport with input/seat authority.
/// Currently the Zig-wire lane is admitted. The C adapter needs explicit
/// server-object and descriptor event admission before it can participate.
pub fn Owner(comptime api: type) type {
    const wl = api.protocols.wl;
    const client = api.client;
    const Window = api.Window;
    const Display = Window.Display;
    const max_readers = 8;
    const max_offers = 4;
    const Offer = struct {
        object: wl.DataOffer,
        kind: enum { pending, selection, drag } = .pending,
        inventory: Inventory = .{},
        usable: bool = true,
    };
    const Job = struct { serial: u64, receiver: transfer.Receiver, cap: usize };
    const State = struct {
        const S = @This();
        allocator: std.mem.Allocator,
        display: *Display,
        lease: Window.DataDeviceLease,
        device: wl.DataDevice,
        limits: Limits,
        offers: [max_offers]?*Offer = @splat(null),
        current: ?*Offer = null,
        drag: ?*Offer = null,
        drag_active: bool = false,
        jobs: [max_readers]?Job = @splat(null),
        next_serial: u64 = 0,
        committed: usize = 0,

        fn find(s: *S, object: wl.DataOffer) ?*Offer {
            for (s.offers) |slot| if (slot) |offer| {
                if (std.meta.eql(offer.object, object)) return offer;
            };
            return null;
        }

        fn pending(s: *S, object: wl.DataOffer) !*Offer {
            const offer = s.find(object) orelse return error.UnknownOffer;
            if (offer.kind != .pending) return error.OfferAlreadyClassified;
            return offer;
        }

        fn retireOffer(s: *S, conn: *client.Connection, offer: *Offer) !void {
            // A successful destructor removes callback authority. On
            // failure retain the allocation until terminal close.
            try offer.object.destroy(conn.requests());
            const slot = for (&s.offers) |*entry| {
                if (entry.* == offer) break entry;
                // zig-audit: acknowledge unreachable
                // reason: Every retired offer is an exact live allocation in this owner's slot table.
            } else unreachable;
            slot.* = null;
            if (s.current == offer) s.current = null;
            if (s.drag == offer) s.drag = null;
            s.allocator.destroy(offer);
        }

        fn onOffer(s: *S, _: *client.Connection, object: wl.DataOffer, event: wl.DataOffer.Event) !void {
            const offer = s.find(object) orelse return error.UnknownOffer;
            switch (event) {
                .offer => |e| {
                    if (offer.kind != .pending) return error.LateMime;
                    if (!offer.usable) return;
                    offer.inventory.append(e.mime_type) catch {
                        // An oversized inventory is not a partial selection.
                        // Keep object ownership for its ordered retirement.
                        offer.usable = false;
                        offer.inventory = .{};
                    };
                },
                .source_actions, .action => {},
            }
        }

        fn onDevice(s: *S, conn: *client.Connection, object: wl.DataDevice, event: wl.DataDevice.Event) !void {
            if (!std.meta.eql(s.device, object)) return error.DeviceOccurrence;
            switch (event) {
                .data_offer => |e| {
                    const slot = for (&s.offers) |*slot| {
                        if (slot.* == null) break slot;
                    } else return error.OfferLimit;
                    const offer = try s.allocator.create(Offer);
                    errdefer s.allocator.destroy(offer);
                    offer.* = .{ .object = e.id };
                    try conn.setListener(e.id, s, onOffer);
                    slot.* = offer;
                },
                .selection => |e| {
                    const next = if (e.id) |id| try s.pending(id) else null;
                    if (s.current) |old| try s.retireOffer(conn, old);
                    if (next) |offer| offer.kind = .selection;
                    s.current = next;
                },
                .enter => |e| {
                    if (s.drag_active) return error.DragAlreadyActive;
                    if (e.id) |id| {
                        const offer = try s.pending(id);
                        // Never interpret a drag offer as clipboard data.
                        // Refuse acceptance; retain until leave/drop.
                        try id.accept(conn.requests(), e.serial, null);
                        offer.kind = .drag;
                        s.drag = offer;
                    }
                    s.drag_active = true;
                },
                .leave, .drop => {
                    if (s.drag) |offer| try s.retireOffer(conn, offer);
                    s.drag_active = false;
                },
                .motion => {},
            }
        }

        fn identify(s: *S) !?OfferId {
            const focus = (try s.display.dataDeviceFocus(s.lease)) orelse return error.NotFocused;
            const current = s.current orelse return null;
            if (!current.usable) return error.MimeLimit;
            return .{ .device = s.device.stamp, .offer = current.object.stamp, .surface = focus.surface.stamp, .focus = focus.sequence };
        }

        fn exactOffer(s: *S, id: OfferId) !*Offer {
            const current = (try s.identify()) orelse return error.StaleOffer;
            if (!std.meta.eql(current, id)) return error.StaleOffer;
            return s.current.?;
        }

        fn job(s: *S, id: ReadId) !*Job {
            if (id.device != s.device.stamp or id.slot >= s.limits.readers) return error.StaleRead;
            const value = if (s.jobs[id.slot]) |*value| value else return error.StaleRead;
            if (id.serial != value.serial) return error.StaleRead;
            return value;
        }

        fn retireJob(s: *S, id: ReadId, value: *Job) void {
            value.receiver.cancel();
            s.committed -= value.cap;
            s.jobs[id.slot] = null;
        }

        fn retireWire(s: *S, conn: *client.Connection) !void {
            for (s.offers) |slot| if (slot) |offer| try s.retireOffer(conn, offer);
            // The pinned core release opcode is 2, data_offer event 0,
            // and wl_data_offer.destroy opcode 2. A late introduced offer
            // is independent of its retired parent. The transport owns
            // its exact destructor until ordered device delete_id.
            try conn.retireWithLateChild(s.device, 2, 0, 2);
        }
    };

    // zig-audit: acknowledge opaque_type
    // reason: Stable listener context and exclusive transfer ownership must not be publicly mutated.
    return opaque {
        const Self = @This();

        fn state(self: *Self) *State {
            // zig-audit: acknowledge ptr_cast
            // reason: The opaque pointer originates from the exact stable State allocation.
            // zig-audit: acknowledge align_cast
            // reason: State allocation supplies its alignment.
            return @ptrCast(@alignCast(self));
        }

        /// Attach after Window discovery to its exact selected seat.
        /// The Display refuses retirement while this owner is attached.
        pub fn open(allocator: std.mem.Allocator, display: *Display, limits: Limits) !*Self {
            if (limits.readers == 0 or limits.readers > max_readers) return error.InvalidLimits;
            const s = try allocator.create(State);
            errdefer allocator.destroy(s);
            const lease = try display.claimDataDevice();
            errdefer display.releaseDataDevice(lease) catch |err| std.debug.panic("data device borrow rollback: {t}", .{err});
            const conn = try display.borrowDataDevice(lease);
            const device = try lease.manager.getDataDevice(conn.requests(), lease.seat);
            s.* = .{ .allocator = allocator, .display = display, .lease = lease, .device = device, .limits = limits };
            conn.setListener(device, s, State.onDevice) catch |err| {
                conn.abandon(err);
                return err;
            };
            // zig-audit: acknowledge ptr_cast
            // reason: Hide the uniquely allocated stable callback owner.
            return @ptrCast(s);
        }

        /// Snapshot current focused selection identity, without reading data.
        pub fn selection(self: *Self) !?OfferId {
            return self.state().identify();
        }

        /// Copy the complete bounded inventory for this exact occurrence.
        pub fn inventory(self: *Self, id: OfferId, out: *Inventory) !void {
            const offer = try self.state().exactOffer(id);
            out.len = offer.inventory.len;
            out.count = offer.inventory.count;
            @memcpy(out.bytes[0..out.len], offer.inventory.bytes[0..out.len]);
        }

        /// Admit one caller-authorized receive. Queue one producer FD move;
        /// neither selection replacement nor a later focus switch retargets it.
        pub fn receive(self: *Self, id: OfferId, mime: []const u8, now: u64, limits: transfer.Limits) !ReadId {
            const s = self.state();
            const offer = try s.exactOffer(id);
            const name = offer.inventory.find(mime) orelse return error.MimeUnavailable;
            if (limits.max_bytes > s.limits.committed_bytes - s.committed) return error.ReadBudget;
            const slot = for (s.jobs[0..s.limits.readers], 0..) |value, i| {
                if (value == null) break i;
            } else return error.ReadLimit;
            const serial = std.math.add(u64, s.next_serial, 1) catch return error.IdentityExhausted;
            const conn = try s.display.borrowDataDevice(s.lease);
            var producer: transfer.Fd = -1;
            var receiver = try transfer.Receiver.open(now, limits, &producer);
            errdefer receiver.cancel();
            defer if (producer >= 0) {
                // zig-audit: acknowledge discard
                // reason: Failed queue admission retains our producer FD; Linux close consumes it exactly once.
                _ = linux.close(producer);
            };
            try offer.object.receive(conn.requests(), name, .{ .move = &producer });
            std.debug.assert(producer == -1);
            s.next_serial = serial;
            s.jobs[slot] = .{ .serial = serial, .receiver = receiver, .cap = limits.max_bytes };
            s.committed += limits.max_bytes;
            return .{ .device = s.device.stamp, .slot = @intCast(slot), .serial = serial };
        }

        /// Sum of admitted byte caps, not actual payload allocation.
        pub fn committedBytes(self: *Self) usize {
            return self.state().committed;
        }

        /// Exact Platform-owned object allocations, excluding transport,
        /// allocator overhead, caller payloads and kernel storage.
        pub fn metadataBytes(self: *Self) usize {
            var bytes: usize = @sizeOf(State);
            for (self.state().offers) |slot| {
                if (slot != null) bytes += @sizeOf(Offer);
            }
            return bytes;
        }

        /// Borrow one exact live pipe interest. HUP/ERR also require service.
        pub fn interest(self: *Self, id: ReadId) !Interest {
            const value = try self.state().job(id);
            return .{ .id = id, .poll = value.receiver.interest().?, .deadline_ns = value.receiver.deadline().? };
        }

        /// One bounded service step for the exact admitted read occurrence.
        /// Connection loss is failure, not proof of an empty clipboard.
        pub fn step(self: *Self, id: ReadId, now: u64, ready: bool, destination: []u8) !transfer.Progress {
            const s = self.state();
            const conn = try s.display.dataDeviceRetirementConnection(s.lease);
            const value = try s.job(id);
            if (conn.failure() != null) {
                s.retireJob(id, value);
                return error.ConnectionFailed;
            }
            const progress = value.receiver.step(now, ready, destination) catch |err| {
                if (value.receiver.interest() == null) s.retireJob(id, value);
                return err;
            };
            if (progress == .complete) s.retireJob(id, value);
            return progress;
        }

        /// Cancel exactly one admitted read; stale occurrences cannot
        /// close a later job that reused the same slot or descriptor.
        pub fn cancel(self: *Self, id: ReadId) !void {
            const s = self.state();
            // zig-audit: acknowledge discard
            // reason: Validate the exact attached lifetime before retiring its local descriptor.
            _ = try s.display.dataDeviceRetirementConnection(s.lease);
            const value = try s.job(id);
            s.retireJob(id, value);
        }

        /// Retire after all local reads finish or are cancelled. On a
        /// partial wire retirement failure poison the connection before
        /// freeing listener state. Both return variants consume self.
        pub fn close(self: *Self) !Retirement {
            const s = self.state();
            const conn = try s.display.dataDeviceRetirementConnection(s.lease);
            for (s.jobs) |value| if (value != null) return error.ReadsLive;
            std.debug.assert(s.committed == 0);
            if (conn.failure() == null) s.retireWire(conn) catch |err| conn.abandon(err);
            const result: Retirement = if (conn.failure() == null) .retired else .connection_failed;
            // Failed transport never dispatches another callback. Free
            // any metadata retained across the failed destructor prefix.
            for (s.offers) |slot| if (slot) |offer| s.allocator.destroy(offer);
            try s.display.releaseDataDevice(s.lease);
            s.allocator.destroy(s);
            return result;
        }
    };
}

test "bounded inventory deduplicates names and refuses partial metadata" {
    var value: Inventory = .{};
    try value.append("text/plain");
    try value.append("text/plain");
    try value.append("application/octet-stream");
    try std.testing.expectEqual(@as(u16, 2), value.count);
    try std.testing.expectEqualStrings("text/plain", value.name(0).?);
    try std.testing.expectEqualStrings("application/octet-stream", value.name(1).?);
    try std.testing.expect(value.name(2) == null);
    try std.testing.expectError(error.MimeLimit, value.append(""));
    try std.testing.expectError(error.MimeLimit, value.append("text/plain\x00text/html"));
    try std.testing.expectEqual(@as(u16, 2), value.count);
}
