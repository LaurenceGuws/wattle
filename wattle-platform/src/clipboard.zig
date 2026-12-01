//! Focused selection ownership, specialized on the exact
//! selected Window API. No separate registry, connection, seat or reactor.
//! Payloads remain opaque bytes; drag acceptance is outside this slice.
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
    publication: ?PublicationLimits = null,
};

/// Explicit opt-in publication bounds, including retained cancelled sources.
pub const PublicationLimits = struct {
    writers: u8,
    sources: u8,
    retained_bytes: usize,
    total_ns: u64,
    idle_ns: u64,
};

/// An exact advertised name maps to one captured blob. Multiple names
/// may reference the same blob, without making another payload copy.
pub const Representation = struct { mime: [:0]const u8, blob: usize };

/// Exact send occurrence, distinct from receives and reused FD numbers.
pub const SendId = struct { device: u64, slot: u8, serial: u64 };
/// Borrowed interest in an admitted send.
pub const SendInterest = struct { id: SendId, poll: linux.pollfd, deadline_ns: u64 };

/// Actual device retirement result. Both outcomes consume the owner.
pub const Retirement = enum { retired, connection_failed };

/// Specialize on a Window transport with input/seat authority.
/// Both explicitly selected transports provide the same typed clipboard seam.
pub fn Owner(comptime api: type) type {
    return SelectionOwner(api, .clipboard);
}

/// Optional primary selection, with independent lease and job identity.
pub fn PrimaryOwner(comptime api: type) type {
    return SelectionOwner(api, .primary);
}

fn SelectionOwner(comptime api: type, comptime channel: api.Window.SelectionChannel) type {
    const wl = api.protocols.wl;
    const zwp = api.protocols.zwp;
    const primary = channel == .primary;
    const Device = if (primary) zwp.PrimarySelectionDeviceV1 else wl.DataDevice;
    const OfferObject = if (primary) zwp.PrimarySelectionOfferV1 else wl.DataOffer;
    const SourceObject = if (primary) zwp.PrimarySelectionSourceV1 else wl.DataSource;
    const client = api.client;
    const Window = api.Window;
    const Display = Window.Display;
    const max_readers = 8;
    const max_offers = 4;
    const Offer = struct {
        object: OfferObject,
        kind: enum { pending, selection, drag } = .pending,
        inventory: Inventory = .{},
        usable: bool = true,
    };
    const Job = struct { serial: u64, receiver: transfer.Receiver, cap: usize };
    const max_writers = 8;
    const max_sources = 10;
    const Range = struct { offset: usize, len: usize };
    const Source = struct {
        const Owned = @This();
        object: ?SourceObject = null,
        inventory: Inventory,
        ranges: []Range,
        bytes: []u8,
        jobs: usize = 0,

        fn capture(allocator: std.mem.Allocator, blobs: []const []const u8, representations: []const Representation, budget: usize) !*Owned {
            if (blobs.len == 0 or blobs.len > Inventory.max_names or representations.len == 0 or representations.len > Inventory.max_names)
                return error.InvalidPublication;
            var names: Inventory = .{};
            var used: std.StaticBitSet(Inventory.max_names) = .empty;
            var ranges: [Inventory.max_names]Range = undefined;
            var total: usize = 0;
            for (blobs, 0..) |blob, i| {
                if (blob.len > budget - total) return error.SourceBudget;
                ranges[i] = .{ .offset = total, .len = blob.len };
                total += blob.len;
            }
            for (representations) |representation| {
                if (representation.blob >= blobs.len or names.find(representation.mime) != null) return error.InvalidPublication;
                try names.append(representation.mime);
                used.set(representation.blob);
            }
            if (used.count() != blobs.len) return error.InvalidPublication;
            const source = try allocator.create(Owned);
            errdefer allocator.destroy(source);
            const map = try allocator.alloc(Range, representations.len);
            errdefer allocator.free(map);
            const bytes = try allocator.alloc(u8, total);
            errdefer allocator.free(bytes);
            for (blobs, ranges[0..blobs.len]) |blob, range|
                @memcpy(bytes[range.offset..][0..range.len], blob);
            for (representations, map) |representation, *range| range.* = ranges[representation.blob];
            source.* = .{ .inventory = names, .ranges = map, .bytes = bytes };
            return source;
        }

        fn payload(source: *const Owned, mime: []const u8) ?[]const u8 {
            // Inventory and range entries have exactly the same order.
            var offset: usize = 0;
            for (source.ranges) |range| {
                const end = offset + (std.mem.indexOfScalar(u8, source.inventory.bytes[offset..source.inventory.len], 0) orelse return null);
                if (std.mem.eql(u8, mime, source.inventory.bytes[offset..end]))
                    return source.bytes[range.offset..][0..range.len];
                offset = end + 1;
            }
            return null;
        }

        fn deinit(source: *Owned, allocator: std.mem.Allocator) void {
            std.debug.assert(source.jobs == 0);
            allocator.free(source.bytes);
            allocator.free(source.ranges);
            allocator.destroy(source);
        }
    };
    const SendJob = struct { serial: u64, source: *Source, sender: transfer.Sender };
    const Publication = struct {
        const P = @This();
        limits: PublicationLimits,
        sources: [max_sources]?*Source = @splat(null),
        sends: [max_writers]?SendJob = @splat(null),
        retained: usize = 0,
        next_serial: u64 = 0,
        refused: u64 = 0,

        fn collect(pub_owner: *P, allocator: std.mem.Allocator, source: *Source) void {
            if (source.object != null or source.jobs != 0) return;
            for (&pub_owner.sources) |*slot| {
                if (slot.* != source) continue;
                pub_owner.retained -= source.bytes.len;
                source.deinit(allocator);
                slot.* = null;
                return;
            }
            // zig-audit: acknowledge unreachable
            // reason: Only exact sources retained in this owner's table enter collection.
            unreachable;
        }

        fn job(pub_owner: *P, device: u64, id: SendId) !*SendJob {
            if (id.device != device or id.slot >= pub_owner.limits.writers) return error.StaleSend;
            const value = if (pub_owner.sends[id.slot]) |*value| value else return error.StaleSend;
            if (id.serial != value.serial) return error.StaleSend;
            return value;
        }

        fn retireJob(pub_owner: *P, allocator: std.mem.Allocator, id: SendId, value: *SendJob) void {
            const source = value.source;
            value.sender.cancel();
            std.debug.assert(source.jobs != 0);
            source.jobs -= 1;
            pub_owner.sends[id.slot] = null;
            pub_owner.collect(allocator, source);
        }
    };
    const State = struct {
        const S = @This();
        allocator: std.mem.Allocator,
        display: *Display,
        lease: Window.SelectionLease(channel),
        device: Device,
        readers: u8,
        read_budget: usize,
        offers: [max_offers]?*Offer = @splat(null),
        current: ?*Offer = null,
        drag: if (primary) void else ?*Offer = if (primary) {} else null,
        drag_active: if (primary) void else bool = if (primary) {} else false,
        jobs: [max_readers]?Job = @splat(null),
        next_serial: u64 = 0,
        committed: usize = 0,
        publication: ?*Publication = null,

        fn find(s: *S, object: OfferObject) ?*Offer {
            for (s.offers) |slot| if (slot) |offer| {
                if (std.meta.eql(offer.object, object)) return offer;
            };
            return null;
        }

        fn pending(s: *S, object: OfferObject) !*Offer {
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
            if (comptime !primary) {
                if (s.drag == offer) s.drag = null;
            }
            s.allocator.destroy(offer);
        }

        fn onOffer(s: *S, _: *client.Connection, object: OfferObject, event: OfferObject.Event) !void {
            const offer = s.find(object) orelse return error.UnknownOffer;
            if (event == .offer) {
                if (offer.kind != .pending) return error.LateMime;
                if (!offer.usable) return;
                offer.inventory.append(event.offer.mime_type) catch {
                    // No partially published inventory.
                    offer.usable = false;
                    offer.inventory = .{};
                };
            }
        }

        fn onDevice(s: *S, conn: *client.Connection, object: Device, event: Device.Event) !void {
            if (!std.meta.eql(s.device, object)) return error.DeviceOccurrence;
            if (event == .data_offer) {
                const slot = for (&s.offers) |*slot| {
                    if (slot.* == null) break slot;
                } else return error.OfferLimit;
                const offer = try s.allocator.create(Offer);
                errdefer s.allocator.destroy(offer);
                const introduced = if (primary) event.data_offer.offer else event.data_offer.id;
                offer.* = .{ .object = introduced };
                try conn.setListener(introduced, s, onOffer);
                slot.* = offer;
            } else if (event == .selection) {
                const next = if (event.selection.id) |id| try s.pending(id) else null;
                if (s.current) |old| try s.retireOffer(conn, old);
                if (next) |offer| offer.kind = .selection;
                s.current = next;
            } else if (comptime !primary) {
                if (event == .enter) {
                    const e = event.enter;
                    if (s.drag_active) return error.DragAlreadyActive;
                    if (e.id) |id| {
                        const offer = try s.pending(id);
                        try id.accept(conn.requests(), e.serial, null);
                        offer.kind = .drag;
                        s.drag = offer;
                    }
                    s.drag_active = true;
                } else if (event == .leave or event == .drop) {
                    if (s.drag) |offer| try s.retireOffer(conn, offer);
                    s.drag_active = false;
                }
            }
        }

        fn identify(s: *S) !?OfferId {
            const focus = (try s.display.dataDeviceFocus(channel, s.lease)) orelse return error.NotFocused;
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
            if (id.device != s.device.stamp or id.slot >= s.readers) return error.StaleRead;
            const value = if (s.jobs[id.slot]) |*value| value else return error.StaleRead;
            if (id.serial != value.serial) return error.StaleRead;
            return value;
        }

        fn retireJob(s: *S, id: ReadId, value: *Job) void {
            value.receiver.cancel();
            s.committed -= value.cap;
            s.jobs[id.slot] = null;
        }

        fn onSource(s: *S, conn: *client.Connection, object: SourceObject, event: SourceObject.Event) !void {
            // The event's descriptor belongs to this callback even when
            // the MIME, source occurrence or job capacity is refused.
            var fd: transfer.Fd = if (event == .send) event.send.fd else -1;
            defer if (fd >= 0) {
                // zig-audit: acknowledge discard
                // reason: Refused incoming FD is exclusively ours; Linux close consumes it.
                _ = linux.close(fd);
            };
            const pub_owner = s.publication orelse return error.SourceOccurrence;
            const source = for (pub_owner.sources) |entry| {
                const candidate = entry orelse continue;
                if (candidate.object != null and std.meta.eql(candidate.object.?, object)) break candidate;
            } else return error.SourceOccurrence;
            if (event == .send) {
                const e = event.send;
                const bytes = source.payload(e.mime_type) orelse {
                    pub_owner.refused +|= 1;
                    return;
                };
                const slot = for (pub_owner.sends[0..pub_owner.limits.writers], 0..) |entry, i| {
                    if (entry == null) break i;
                } else {
                    pub_owner.refused +|= 1;
                    return;
                };
                const serial = std.math.add(u64, pub_owner.next_serial, 1) catch return error.IdentityExhausted;
                const now = try api.wait.nowNs();
                const sender = transfer.Sender.adopt(&fd, bytes, now, .{
                    .deadline_ns = now +| pub_owner.limits.total_ns,
                    .idle_ns = pub_owner.limits.idle_ns,
                    .max_bytes = bytes.len,
                }) catch {
                    pub_owner.refused +|= 1;
                    return;
                };
                pub_owner.next_serial = serial;
                source.jobs += 1;
                pub_owner.sends[slot] = .{ .serial = serial, .source = source, .sender = sender };
            } else if (event == .cancelled) {
                try object.destroy(conn.requests());
                source.object = null;
                pub_owner.collect(s.allocator, source);
            } else if (comptime !primary) {
                if (event != .target) return error.UnexpectedDragSourceEvent;
            }
        }

        fn retireWire(s: *S, conn: *client.Connection) !void {
            if (s.publication) |pub_owner| {
                for (pub_owner.sources) |entry| if (entry) |source| {
                    if (source.object) |object| try object.destroy(conn.requests());
                    source.object = null;
                };
            }
            for (s.offers) |slot| if (slot) |offer| try s.retireOffer(conn, offer);
            // Each protocol has an independent late-child destructor.
            const destroy_opcode = if (primary) 1 else 2;
            try conn.retireWithLateChild(s.device, destroy_opcode, 0, destroy_opcode);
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
            if (limits.publication) |config| {
                if (config.writers == 0 or config.writers > max_writers or config.sources == 0 or config.sources > max_sources or
                    config.total_ns == 0 or config.idle_ns == 0) return error.InvalidLimits;
            }
            const pub_owner = if (limits.publication) |config| blk: {
                const value = try allocator.create(Publication);
                value.* = .{ .limits = config };
                break :blk value;
            } else null;
            errdefer if (pub_owner) |value| allocator.destroy(value);
            const s = try allocator.create(State);
            errdefer allocator.destroy(s);
            const lease = try display.claimDataDevice(channel);
            errdefer display.releaseDataDevice(channel, lease) catch |err| std.debug.panic("data device borrow rollback: {t}", .{err});
            const conn = try display.borrowDataDevice(channel, lease);
            const device = if (primary)
                try lease.manager.getDevice(conn.requests(), lease.seat)
            else
                try lease.manager.getDataDevice(conn.requests(), lease.seat);
            s.* = .{ .allocator = allocator, .display = display, .lease = lease, .device = device, .readers = limits.readers, .read_budget = limits.committed_bytes, .publication = pub_owner };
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
            if (limits.max_bytes > s.read_budget - s.committed) return error.ReadBudget;
            const slot = for (s.jobs[0..s.readers], 0..) |value, i| {
                if (value == null) break i;
            } else return error.ReadLimit;
            const serial = std.math.add(u64, s.next_serial, 1) catch return error.IdentityExhausted;
            const conn = try s.display.borrowDataDevice(channel, s.lease);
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

        /// Capture the caller's immutable representations once, sharing
        /// explicit aliases. Queue publication using one exact delivered
        /// physical trigger. Success proves local queue admission only.
        /// Old sources remain live until their compositor cancellation.
        pub fn publish(self: *Self, trigger: Window.DataTrigger, blobs: []const []const u8, representations: []const Representation) !void {
            const s = self.state();
            const pub_owner = s.publication orelse return error.PublicationDisabled;
            const conn = try s.display.borrowDataDevice(channel, s.lease);
            try s.display.checkDataDeviceTrigger(channel, s.lease, trigger);
            const slot = for (pub_owner.sources[0..pub_owner.limits.sources]) |*entry| {
                if (entry.* == null) break entry;
            } else return error.SourceLimit;
            const source = try Source.capture(s.allocator, blobs, representations, pub_owner.limits.retained_bytes - pub_owner.retained);
            errdefer source.deinit(s.allocator);
            const serial = try s.display.takeDataDeviceSerial(channel, s.lease, trigger);
            const object = if (primary)
                try s.lease.manager.createSource(conn.requests())
            else
                try s.lease.manager.createDataSource(conn.requests());
            // A compound publication prefix is never retried as though
            // nothing happened. No callback may run after this failure.
            errdefer conn.abandon(error.PublicationInterrupted);
            try conn.setListener(object, s, State.onSource);
            for (0..source.inventory.count) |i| try object.offer(conn.requests(), source.inventory.name(i).?);
            try s.device.setSelection(conn.requests(), object, serial);
            source.object = object;
            pub_owner.retained += source.bytes.len;
            slot.* = source;
        }

        /// Explicitly queue a null selection using a fresh input trigger.
        /// Existing sources and sends retain their independent lifetimes.
        pub fn clear(self: *Self, trigger: Window.DataTrigger) !void {
            const s = self.state();
            if (s.publication == null) return error.PublicationDisabled;
            const conn = try s.display.borrowDataDevice(channel, s.lease);
            const serial = try s.display.takeDataDeviceSerial(channel, s.lease, trigger);
            try s.device.setSelection(conn.requests(), null, serial);
        }

        /// Exact captured payload bytes still retained across all sources.
        pub fn retainedBytes(self: *Self) usize {
            return if (self.state().publication) |pub_owner| pub_owner.retained else 0;
        }

        /// Count refused source-send events, including unsupported MIME,
        /// invalid descriptors and writer pressure. Saturating diagnostic.
        pub fn refusedSends(self: *Self) u64 {
            return if (self.state().publication) |pub_owner| pub_owner.refused else 0;
        }

        /// Number of caller-selectable send slots; zero when disabled.
        pub fn sendSlots(self: *Self) usize {
            return if (self.state().publication) |pub_owner| pub_owner.limits.writers else 0;
        }

        /// Discover one exact borrowed send interest without allocation.
        pub fn sendInterest(self: *Self, slot: usize) !?SendInterest {
            const s = self.state();
            const pub_owner = s.publication orelse return error.PublicationDisabled;
            if (slot >= pub_owner.limits.writers) return error.StaleSend;
            const value = if (pub_owner.sends[slot]) |*value| value else return null;
            return .{ .id = .{ .device = s.device.stamp, .slot = @intCast(slot), .serial = value.serial }, .poll = value.sender.interest().?, .deadline_ns = value.sender.deadline().? };
        }

        /// Advance the exact admitted send; completion is local delivery,
        /// not proof of a consumer's receipt. Failure retires that job.
        pub fn stepSend(self: *Self, id: SendId, now: u64, ready: bool) !transfer.Progress {
            const s = self.state();
            const conn = try s.display.dataDeviceRetirementConnection(channel, s.lease);
            const pub_owner = s.publication orelse return error.PublicationDisabled;
            const value = try pub_owner.job(s.device.stamp, id);
            if (conn.failure() != null) {
                pub_owner.retireJob(s.allocator, id, value);
                return error.ConnectionFailed;
            }
            const progress = value.sender.step(now, ready) catch |err| {
                pub_owner.retireJob(s.allocator, id, value);
                return err;
            };
            if (progress == .complete) pub_owner.retireJob(s.allocator, id, value);
            return progress;
        }

        /// Cancel one exact admitted send without revoking sibling jobs.
        pub fn cancelSend(self: *Self, id: SendId) !void {
            const s = self.state();
            // zig-audit: acknowledge discard
            // reason: Verify retirement authority even when the connection is failed.
            _ = try s.display.dataDeviceRetirementConnection(channel, s.lease);
            const pub_owner = s.publication orelse return error.PublicationDisabled;
            const value = try pub_owner.job(s.device.stamp, id);
            pub_owner.retireJob(s.allocator, id, value);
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
            if (self.state().publication) |pub_owner| {
                bytes += @sizeOf(Publication);
                for (pub_owner.sources) |slot| if (slot) |source| {
                    bytes += @sizeOf(Source) + source.ranges.len * @sizeOf(Range);
                };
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
            const conn = try s.display.dataDeviceRetirementConnection(channel, s.lease);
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
            _ = try s.display.dataDeviceRetirementConnection(channel, s.lease);
            const value = try s.job(id);
            s.retireJob(id, value);
        }

        /// Retire after all local reads finish or are cancelled. On a
        /// partial wire retirement failure poison the connection before
        /// freeing listener state. Both return variants consume self.
        pub fn close(self: *Self) !Retirement {
            const s = self.state();
            const conn = try s.display.dataDeviceRetirementConnection(channel, s.lease);
            for (s.jobs) |value| if (value != null) return error.ReadsLive;
            if (s.publication) |pub_owner| {
                for (pub_owner.sends) |value| if (value != null) return error.SendsLive;
            }
            std.debug.assert(s.committed == 0);
            if (conn.failure() == null) s.retireWire(conn) catch |err| conn.abandon(err);
            const result: Retirement = if (conn.failure() == null) .retired else .connection_failed;
            // Failed transport never dispatches another callback. Free
            // any metadata retained across the failed destructor prefix.
            for (s.offers) |slot| if (slot) |offer| s.allocator.destroy(offer);
            if (s.publication) |pub_owner| {
                for (pub_owner.sources) |slot| if (slot) |source| source.deinit(s.allocator);
                s.allocator.destroy(pub_owner);
            }
            try s.display.releaseDataDevice(channel, s.lease);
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
