//! Focused selection ownership, specialized on the exact
//! selected Window API. No separate registry, connection, seat or reactor.
//! Payloads remain opaque bytes; copy drags require explicit caller consent.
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
    /// Optional incoming copy-only DnD on the ordinary device.
    accept_drops: bool = false,
    /// Optional outgoing copy-only pointer drags; requires publication.
    start_drags: bool = false,
};

/// Exact offered drag occurrence, not an input serial or clipboard offer.
pub const DragId = struct { device: u64, offer: u64, surface: u64 };

/// Last compositor-selected action. Only copy can be negotiated here.
pub const DragAction = enum(u32) { none = 0, copy = 1, move = 2, ask = 4 };

/// Copyable hover snapshot. Coordinates are signed Wayland fixed units
/// (1/256 logical pixel). Revision invalidates stale position decisions.
pub const DragHover = struct {
    id: DragId,
    revision: u64,
    x_256: i32,
    y_256: i32,
    copy_offered: bool,
    action: DragAction,
};

/// Exact retained drop read/consumption phase; only ready can finish.
pub const DropPhase = enum { awaiting_read, reading, ready, failed };

/// Exact accepted drop remains separate from subsequent hover/selection.
pub const DropView = struct { id: DragId, phase: DropPhase, x_256: i32, y_256: i32 };

/// Exact outgoing source occurrence, distinct from an incoming DragId.
pub const DragSourceId = struct { device: u64, source: u64 };

/// A queued request is not compositor acceptance. Finished records the
/// compositor's successful copy notification, not independent byte evidence.
pub const DragSourcePhase = enum { queued, dropped, finished, cancelled, aborted, connection_failed };

/// Bounded copyable source feedback, retained until the next drag starts.
/// The target MIME index refers to the original representations order.
pub const DragSourceView = struct {
    id: DragSourceId,
    origin: u64,
    phase: DragSourcePhase = .queued,
    action: DragAction = .none,
    target_mime_index: ?u16 = null,
    pending_sends: u8 = 0,
    completed_sends: u64 = 0,
    failed_sends: u64 = 0,

    /// Both queued and physically dropped sources await a terminal event.
    pub fn active(view: DragSourceView) bool {
        return view.phase == .queued or view.phase == .dropped;
    }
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
        kind: enum { pending, selection, drag, drop } = .pending,
        inventory: Inventory = .{},
        usable: bool = true,
        actions: if (primary) void else struct { source: u32 = 0, chosen: DragAction = .none } = if (primary) {} else .{},
    };
    const Hover = struct {
        id: DragId,
        target: wl.Surface,
        serial: u32,
        revision: u64 = 1,
        x_256: i32,
        y_256: i32,
        mime_index: ?u16 = null,
    };
    const Drop = struct {
        offer: *Offer,
        hover: Hover,
        phase: DropPhase = .awaiting_read,
        read: ?ReadId = null,
    };
    // One retained post-drop occurrence and one active hover. Both
    // borrow the same bounded offer table. Allocate only on opt-in.
    const Drops = struct { hover: ?Hover = null, pending: ?Drop = null };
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
        drag_stamp: if (primary) void else u64 = if (primary) {} else 0,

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
                // Both source.offer requests carry one length-prefixed
                // string. Validate each before creating any protocol object.
                const wire = api.wire.wire;
                const max_name = wire.max_message_size - wire.header_size - @sizeOf(u32) - 1;
                if (representation.mime.len > max_name) return error.MimeLimit;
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
        drag_enabled: if (primary) void else bool = if (primary) {} else false,
        drag: if (primary) void else ?DragSourceView = if (primary) {} else null,

        fn dragFor(pub_owner: *P, source: *Source) ?*DragSourceView {
            if (comptime primary) return null;
            const view = if (pub_owner.drag) |*value| value else return null;
            if (source.drag_stamp == 0 or source.drag_stamp != view.id.source) return null;
            return view;
        }

        fn refuseSend(pub_owner: *P, source: *Source) void {
            pub_owner.refused +|= 1;
            if (pub_owner.dragFor(source)) |view| view.failed_sends +|= 1;
        }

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

        fn retireJob(pub_owner: *P, allocator: std.mem.Allocator, id: SendId, value: *SendJob, complete: bool) void {
            const source = value.source;
            if (pub_owner.dragFor(source)) |view| {
                std.debug.assert(view.pending_sends != 0);
                view.pending_sends -= 1;
                if (complete) view.completed_sends +|= 1 else view.failed_sends +|= 1;
            }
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
        drops: if (primary) void else ?*Drops = if (primary) {} else null,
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
            if (conn.failure() == null) try offer.object.destroy(conn.requests());
            s.freeOffer(offer);
        }

        fn freeOffer(s: *S, offer: *Offer) void {
            const slot = for (&s.offers) |*entry| {
                if (entry.* == offer) break entry;
                // zig-audit: acknowledge unreachable
                // reason: Every retired offer is an exact live allocation in this owner's slot table.
            } else unreachable;
            slot.* = null;
            if (s.current == offer) s.current = null;
            if (comptime !primary) {
                if (s.drag == offer) s.drag = null;
                if (s.drops) |drops| {
                    if (drops.pending) |drop| {
                        if (drop.offer == offer) {
                            std.debug.assert(drop.read == null);
                            drops.pending = null;
                        }
                    }
                }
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
            } else if (comptime !primary) {
                if (event == .source_actions) {
                    const mask: u32 = @bitCast(event.source_actions.source_actions);
                    if (mask & ~@as(u32, 7) != 0) return error.InvalidDragAction;
                    if (offer.kind == .drop and mask & 1 == 0) return error.InvalidDragAction;
                    offer.actions.source = mask;
                } else if (event == .action) {
                    const mask: u32 = @bitCast(event.action.dnd_action);
                    const action: DragAction = switch (mask) {
                        0 => .none,
                        1 => .copy,
                        2 => .move,
                        4 => .ask,
                        else => return error.InvalidDragAction,
                    };
                    if (offer.kind == .drop and action != .copy) return error.InvalidDragAction;
                    offer.actions.chosen = action;
                }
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
                        if (s.drops) |drops| {
                            if (s.display.dataTargetLive(e.surface)) drops.hover = .{
                                .id = .{ .device = s.device.stamp, .offer = id.stamp, .surface = e.surface.stamp },
                                .target = e.surface,
                                .serial = e.serial,
                                .x_256 = @backingInt(e.x),
                                .y_256 = @backingInt(e.y),
                            };
                        }
                    }
                    s.drag_active = true;
                } else if (event == .motion) {
                    if (s.drops) |drops| if (drops.hover) |*hover| {
                        hover.revision = std.math.add(u64, hover.revision, 1) catch return error.IdentityExhausted;
                        hover.x_256 = @backingInt(event.motion.x);
                        hover.y_256 = @backingInt(event.motion.y);
                    };
                } else if (event == .leave or event == .drop) {
                    // A compositor may emit leave after drop. Retire
                    // only the active hover, never an admitted drop.
                    if (s.drag) |offer| {
                        var accepted = false;
                        if (s.drops) |drops| {
                            if (event == .drop and drops.pending == null and offer.usable and
                                offer.actions.source & 1 != 0 and offer.actions.chosen == .copy)
                            {
                                if (drops.hover) |hover| {
                                    if (hover.mime_index != null and s.display.dataTargetLive(hover.target)) {
                                        offer.kind = .drop;
                                        drops.pending = .{ .offer = offer, .hover = hover };
                                        accepted = true;
                                    }
                                }
                            }
                        }
                        if (!accepted) try s.retireOffer(conn, offer);
                    }
                    s.drag = null;
                    s.drag_active = false;
                    if (s.drops) |drops| drops.hover = null;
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

        fn retireJob(s: *S, id: ReadId, value: *Job, complete: bool) void {
            if (comptime !primary) {
                if (s.drops) |drops| if (drops.pending) |*drop| {
                    if (drop.read != null and std.meta.eql(drop.read.?, id)) {
                        drop.read = null;
                        drop.phase = if (complete) .ready else .failed;
                    }
                };
            }
            value.receiver.cancel();
            s.committed -= value.cap;
            s.jobs[id.slot] = null;
        }

        fn beginRead(s: *S, conn: *client.Connection, offer: *Offer, name: [:0]const u8, now: u64, limits: transfer.Limits) !ReadId {
            if (limits.max_bytes > s.read_budget - s.committed) return error.ReadBudget;
            const slot = for (s.jobs[0..s.readers], 0..) |value, i| {
                if (value == null) break i;
            } else return error.ReadLimit;
            const serial = std.math.add(u64, s.next_serial, 1) catch return error.IdentityExhausted;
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

        fn exactHover(s: *S, id: DragId) !*Hover {
            if (comptime primary) return error.DragDisabled;
            const drops = s.drops orelse return error.DragDisabled;
            const hover = if (drops.hover) |*value| value else return error.StaleDrag;
            if (!std.meta.eql(hover.id, id) or !s.display.dataTargetLive(hover.target) or s.drag == null) return error.StaleDrag;
            return hover;
        }

        fn exactDrop(s: *S, id: DragId) !*Drop {
            if (comptime primary) return error.DragDisabled;
            const drops = s.drops orelse return error.DragDisabled;
            const drop = if (drops.pending) |*value| value else return error.StaleDrop;
            if (!std.meta.eql(drop.hover.id, id)) return error.StaleDrop;
            return drop;
        }

        fn sourceSlot(pub_owner: *Publication) !*?*Source {
            for (pub_owner.sources[0..pub_owner.limits.sources]) |*entry| {
                if (entry.* == null) return entry;
            }
            return error.SourceLimit;
        }

        fn queueSource(s: *S, conn: *client.Connection, slot: *?*Source, source: *Source, serial: u32, origin: ?wl.Surface) !SourceObject {
            const pub_owner = s.publication.?;
            const object = if (primary)
                try s.lease.manager.createSource(conn.requests())
            else
                try s.lease.manager.createDataSource(conn.requests());
            // No retry of a partial compound source operation. No
            // callback may run after the prepared bundle is released.
            errdefer conn.abandon(error.PublicationInterrupted);
            try conn.setListener(object, s, S.onSource);
            for (0..source.inventory.count) |i| try object.offer(conn.requests(), source.inventory.name(i).?);
            if (comptime !primary) {
                if (origin) |surface| {
                    // Copy only; no icon or move/delete authority.
                    try object.setActions(conn.requests(), .{ .copy = true });
                    try s.device.startDrag(conn.requests(), object, surface, null, serial);
                    source.drag_stamp = object.stamp;
                    pub_owner.drag = .{ .id = .{ .device = s.device.stamp, .source = object.stamp }, .origin = surface.stamp };
                } else try s.device.setSelection(conn.requests(), object, serial);
            } else {
                std.debug.assert(origin == null);
                try s.device.setSelection(conn.requests(), object, serial);
            }
            source.object = object;
            pub_owner.retained += source.bytes.len;
            slot.* = source;
            return object;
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
                    pub_owner.refuseSend(source);
                    return;
                };
                const slot = for (pub_owner.sends[0..pub_owner.limits.writers], 0..) |entry, i| {
                    if (entry == null) break i;
                } else {
                    pub_owner.refuseSend(source);
                    return;
                };
                const serial = std.math.add(u64, pub_owner.next_serial, 1) catch return error.IdentityExhausted;
                const now = try api.wait.nowNs();
                const sender = transfer.Sender.adopt(&fd, bytes, now, .{
                    .deadline_ns = now +| pub_owner.limits.total_ns,
                    .idle_ns = pub_owner.limits.idle_ns,
                    .max_bytes = bytes.len,
                }) catch {
                    pub_owner.refuseSend(source);
                    return;
                };
                pub_owner.next_serial = serial;
                source.jobs += 1;
                if (pub_owner.dragFor(source)) |view| view.pending_sends += 1;
                pub_owner.sends[slot] = .{ .serial = serial, .source = source, .sender = sender };
            } else if (event == .cancelled) {
                try object.destroy(conn.requests());
                if (pub_owner.dragFor(source)) |view| view.phase = .cancelled;
                source.object = null;
                pub_owner.collect(s.allocator, source);
            } else if (comptime !primary) {
                const view = pub_owner.dragFor(source) orelse {
                    if (event == .target) return;
                    return error.UnexpectedDragSourceEvent;
                };
                switch (event) {
                    .target => |e| {
                        view.target_mime_index = if (e.mime_type) |mime| blk: {
                            // KWin's observed unaccepted-target feedback
                            // is an empty string rather than NULL. Both
                            // explicitly convey no accepted representation.
                            if (mime.len == 0) break :blk null;
                            for (0..source.inventory.count) |i| {
                                if (std.mem.eql(u8, source.inventory.name(i).?, mime)) break :blk @intCast(i);
                            }
                            return error.InvalidDragMime;
                        } else null;
                    },
                    .action => |e| {
                        const mask: u32 = @bitCast(e.dnd_action);
                        const action: DragAction = switch (mask) {
                            0 => .none,
                            1 => .copy,
                            else => return error.InvalidDragAction,
                        };
                        if (view.phase == .dropped and action != view.action) return error.InvalidDragAction;
                        view.action = action;
                    },
                    .dnd_drop_performed => {
                        if (view.phase != .queued) return error.DragSourceState;
                        view.phase = .dropped;
                    },
                    .dnd_finished => {
                        if (view.phase != .dropped or view.action != .copy) return error.DragSourceState;
                        try object.destroy(conn.requests());
                        view.phase = .finished;
                        source.object = null;
                        pub_owner.collect(s.allocator, source);
                    },
                    // Already handled before the core-only branch.
                    .send, .cancelled => return error.DragSourceState,
                }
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
            if (primary and (limits.accept_drops or limits.start_drags)) return error.DragDisabled;
            if (limits.start_drags and limits.publication == null) return error.PublicationDisabled;
            if (limits.publication) |config| {
                if (config.writers == 0 or config.writers > max_writers or config.sources == 0 or config.sources > max_sources or
                    config.total_ns == 0 or config.idle_ns == 0) return error.InvalidLimits;
            }
            const pub_owner = if (limits.publication) |config| blk: {
                const value = try allocator.create(Publication);
                value.* = .{ .limits = config };
                if (comptime !primary) value.drag_enabled = limits.start_drags;
                break :blk value;
            } else null;
            errdefer if (pub_owner) |value| allocator.destroy(value);
            const drops = if (!primary and limits.accept_drops) blk: {
                const value = try allocator.create(Drops);
                value.* = .{};
                break :blk value;
            } else null;
            errdefer if (drops) |value| allocator.destroy(value);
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
            if (comptime !primary) s.drops = drops;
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
            const conn = try s.display.borrowDataDevice(channel, s.lease);
            return s.beginRead(conn, offer, name, now, limits);
        }

        /// Snapshot the exact live hover without reading data. DnD
        /// authority follows enter's target, not keyboard focus.
        pub fn dragHover(self: *Self) !?DragHover {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            // zig-audit: acknowledge discard
            // reason: Check the live selected-seat lease before exposing hover authority.
            _ = try s.display.borrowDataDevice(channel, s.lease);
            const drops = s.drops orelse return error.DragDisabled;
            const hover = drops.hover orelse return null;
            if (!s.display.dataTargetLive(hover.target)) return null;
            const offer = s.drag orelse return error.StaleDrag;
            if (!offer.usable) return error.MimeLimit;
            return .{ .id = hover.id, .revision = hover.revision, .x_256 = hover.x_256, .y_256 = hover.y_256, .copy_offered = offer.actions.source & 1 != 0, .action = offer.actions.chosen };
        }

        /// Copy only the exact hovered offer's complete MIME inventory.
        pub fn dragInventory(self: *Self, id: DragId, out: *Inventory) !void {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            // zig-audit: acknowledge discard
            // reason: Check selected-seat admission and exact current target before copying metadata.
            _ = try s.display.borrowDataDevice(channel, s.lease);
            // zig-audit: acknowledge discard
            // reason: The matching live hover determines the offer.
            _ = try s.exactHover(id);
            const offer = s.drag.?;
            if (!offer.usable) return error.MimeLimit;
            out.len = offer.inventory.len;
            out.count = offer.inventory.count;
            @memcpy(out.bytes[0..out.len], offer.inventory.bytes[0..out.len]);
        }

        /// Explicitly negotiate copy of one exact MIME, or reject with
        /// null. A stale position revision cannot grant fresh consent.
        /// No pipe or transfer is admitted until compositor drop.
        pub fn chooseDrag(self: *Self, view: DragHover, mime: ?[]const u8) !void {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            const conn = try s.display.borrowDataDevice(channel, s.lease);
            const hover = try s.exactHover(view.id);
            if (view.revision != hover.revision) return error.StaleDrag;
            const offer = s.drag.?;
            var index: ?u16 = null;
            if (mime) |name| {
                if (!offer.usable) return error.MimeLimit;
                if (s.drops.?.pending != null) return error.DropPending;
                if (offer.actions.source & 1 == 0) return error.CopyUnavailable;
                for (0..offer.inventory.count) |i| {
                    if (std.mem.eql(u8, offer.inventory.name(i).?, name)) {
                        index = @intCast(i);
                        break;
                    }
                }
                if (index == null) return error.MimeUnavailable;
            }
            const name = if (index) |i| offer.inventory.name(i).? else null;
            try offer.object.accept(conn.requests(), hover.serial, name);
            // A partial negotiation cannot be retried as if nothing
            // happened. No more application callbacks after poison.
            errdefer conn.abandon(error.DragNegotiationInterrupted);
            const actions: wl.DataDeviceManager.DndAction = .{ .copy = index != null };
            try offer.object.setActions(conn.requests(), actions, actions);
            hover.mime_index = index;
        }

        /// A retained copy drop, independent of a subsequent hover.
        /// No keyboard focus requirement; the exact target must remain
        /// live to admit a read or finish. Discard remains available.
        pub fn pendingDrop(self: *Self) !?DropView {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            // zig-audit: acknowledge discard
            // reason: The live channel lease is required for new drop use.
            _ = try s.display.borrowDataDevice(channel, s.lease);
            const drops = s.drops orelse return error.DragDisabled;
            const drop = drops.pending orelse return null;
            return .{ .id = drop.hover.id, .phase = drop.phase, .x_256 = drop.hover.x_256, .y_256 = drop.hover.y_256 };
        }

        /// Admit exactly one bounded read of the accepted representation.
        /// Shares the ordinary read budget and reactor/job API.
        pub fn receiveDrop(self: *Self, id: DragId, now: u64, limits: transfer.Limits) !ReadId {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            const conn = try s.display.borrowDataDevice(channel, s.lease);
            const drop = try s.exactDrop(id);
            if (!s.display.dataTargetLive(drop.hover.target)) return error.StaleDrop;
            if (drop.phase != .awaiting_read) return error.DropReadState;
            const name = drop.offer.inventory.name(drop.hover.mime_index.?).?;
            const read = try s.beginRead(conn, drop.offer, name, now, limits);
            drop.read = read;
            drop.phase = .reading;
            return read;
        }

        /// Only explicit caller consumption after successful EOF can
        /// finish the copy. Finish and destroy are ordered exactly once.
        pub fn finishDrop(self: *Self, id: DragId) !void {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            const conn = try s.display.borrowDataDevice(channel, s.lease);
            const drop = try s.exactDrop(id);
            if (!s.display.dataTargetLive(drop.hover.target)) return error.StaleDrop;
            if (drop.phase != .ready or drop.offer.actions.chosen != .copy) return error.DropNotComplete;
            try drop.offer.object.finish(conn.requests());
            errdefer conn.abandon(error.DropRetirementInterrupted);
            try s.retireOffer(conn, drop.offer);
        }

        /// Refuse a retained drop without successful finish. Retire only
        /// its exact associated read; ordinary clipboard jobs survive.
        pub fn discardDrop(self: *Self, id: DragId) !void {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            const conn = try s.display.dataDeviceRetirementConnection(channel, s.lease);
            const drop = try s.exactDrop(id);
            const job = if (drop.read) |read| try s.job(read) else null;
            // A failed queue admission must preserve the active local
            // read and its exact drop. After admission no fallible
            // operation remains, even when discarding a live pipe.
            if (conn.failure() == null) try drop.offer.object.destroy(conn.requests());
            if (job) |value| s.retireJob(drop.read.?, value, false);
            s.freeOffer(drop.offer);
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
            const slot = try State.sourceSlot(pub_owner);
            const source = try Source.capture(s.allocator, blobs, representations, pub_owner.limits.retained_bytes - pub_owner.retained);
            errdefer source.deinit(s.allocator);
            const serial = try s.display.takeDataDeviceSerial(channel, s.lease, trigger);
            // zig-audit: acknowledge discard
            // reason: Selection callers need no source handle; the publication owner retains it.
            _ = try s.queueSource(conn, slot, source, serial, null);
        }

        /// Capture and queue an outgoing copy source for the exact active
        /// delivered first left press. No clipboard selection mutation.
        /// At most one drag occurrence (including its draining sends).
        pub fn startDrag(self: *Self, trigger: Window.DragTrigger, blobs: []const []const u8, representations: []const Representation) !DragSourceId {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            const pub_owner = s.publication orelse return error.PublicationDisabled;
            if (!pub_owner.drag_enabled) return error.DragDisabled;
            const conn = try s.display.borrowDataDevice(channel, s.lease);
            try s.display.checkDragTrigger(s.lease, trigger);
            if (pub_owner.drag) |view| {
                if (view.active() or view.pending_sends != 0) return error.DragSourceBusy;
            }
            const slot = try State.sourceSlot(pub_owner);
            const source = try Source.capture(s.allocator, blobs, representations, pub_owner.limits.retained_bytes - pub_owner.retained);
            errdefer source.deinit(s.allocator);
            const serial = try s.display.takeDragSerial(s.lease, trigger);
            const object = try s.queueSource(conn, slot, source, serial, trigger.surface);
            return .{ .device = s.device.stamp, .source = object.stamp };
        }

        /// Snapshot the latest exact source state, including local send
        /// progress. A terminal transport is not compositor success.
        pub fn dragSource(self: *Self) !?DragSourceView {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            const conn = try s.display.dataDeviceRetirementConnection(channel, s.lease);
            const pub_owner = s.publication orelse return error.PublicationDisabled;
            if (!pub_owner.drag_enabled) return error.DragDisabled;
            var view = pub_owner.drag orelse return null;
            if (conn.failure() != null and view.active()) view.phase = .connection_failed;
            return view;
        }

        /// Explicit local withdrawal of the exact active source. Destroy
        /// it before retiring only its own jobs. Queue refusal changes
        /// neither the source nor its local send interests.
        pub fn cancelDrag(self: *Self, id: DragSourceId) !void {
            if (comptime primary) return error.DragDisabled;
            const s = self.state();
            const conn = try s.display.dataDeviceRetirementConnection(channel, s.lease);
            const pub_owner = s.publication orelse return error.PublicationDisabled;
            if (!pub_owner.drag_enabled) return error.DragDisabled;
            const view = if (pub_owner.drag) |*value| value else return error.StaleDragSource;
            if (!std.meta.eql(view.id, id) or !view.active()) return error.StaleDragSource;
            const source = for (pub_owner.sources) |entry| {
                const candidate = entry orelse continue;
                if (candidate.drag_stamp == id.source and candidate.object != null) break candidate;
            } else return error.StaleDragSource;
            if (conn.failure() == null) try source.object.?.destroy(conn.requests());
            view.phase = if (conn.failure() == null) .aborted else .connection_failed;
            // Keep source.object non-null until the last local send
            // retires so collect cannot free source during this loop.
            for (&pub_owner.sends, 0..) |*entry, i| {
                const job = if (entry.*) |*value| value else continue;
                if (job.source != source) continue;
                pub_owner.retireJob(s.allocator, .{ .device = id.device, .slot = @intCast(i), .serial = job.serial }, job, false);
            }
            source.object = null;
            pub_owner.collect(s.allocator, source);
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
                pub_owner.retireJob(s.allocator, id, value, false);
                return error.ConnectionFailed;
            }
            const progress = value.sender.step(now, ready) catch |err| {
                pub_owner.retireJob(s.allocator, id, value, false);
                return err;
            };
            if (progress == .complete) pub_owner.retireJob(s.allocator, id, value, true);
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
            pub_owner.retireJob(s.allocator, id, value, false);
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
            if (comptime !primary) {
                if (self.state().drops != null) bytes += @sizeOf(Drops);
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
                s.retireJob(id, value, false);
                return error.ConnectionFailed;
            }
            const progress = value.receiver.step(now, ready, destination) catch |err| {
                if (value.receiver.interest() == null) s.retireJob(id, value, false);
                return err;
            };
            if (progress == .complete) s.retireJob(id, value, true);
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
            s.retireJob(id, value, false);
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
            if (comptime !primary) {
                if (s.drops) |drops| s.allocator.destroy(drops);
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
