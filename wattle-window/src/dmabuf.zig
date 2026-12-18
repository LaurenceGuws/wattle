//! Bounded v4 feedback and exact DMA-BUF import/release ownership.
//! The window owns the protocol and DRM timeline, never the GPU image.
const std = @import("std");
const linux = std.os.linux;
const geometry = @import("geometry.zig");
const protocols = @import("protocols");
const wl = protocols.wl;
const zwp = protocols.zwp;
const wp = protocols.wp;
const drm = @import("drm_sync.zig");
const resources = @import("resources");
const endian = @import("builtin").cpu.arch.endian();
const xr24: u32 = 0x34325258;
const max_pairs = 4096;
const max_tranches = 16;

/// Explicit render node and bounded live import extent budget.
pub const Config = struct {
    render_node: [:0]const u8,
    max_import_bytes: u64,
    bridge: drm.Bridge = .transfer,
};
/// Caller-proven Vulkan physical-device identity, with its render and optional primary node.
pub const PhysicalDevice = struct {
    render: u64,
    primary: ?u64,
    fn matches(self: PhysicalDevice, number: u64) bool {
        return self.render == number or self.primary == number;
    }
};
/// Exact foreign allocation identity; the renderer retains its storage.
pub const Source = struct { owner_identity: u64, slot: u32, generation: u64 };
/// Exact GPU write occurrence on an imported source.
pub const Write = struct { source: Source, serial: u64 };
/// Owned sync-file receipt for one exact compositor release.
pub const Release = struct { write: Write, fd: i32 };
/// Exact import occurrence scoped to one surface.
pub const Id = struct { surface_stamp: u64, slot: u32, serial: u64 };
/// Borrowed poll descriptor for one exact committed write. The role
/// owns it; expiry on replacement or import retirement forbids polling
/// or closing an old descriptor number. Observation revalidates identity.
pub const Interest = struct { id: Id, write: Write, point: u64, fd: i32 };
/// Borrowed one-plane opaque XRGB descriptor and its checked layout.
pub const Plane = struct { source: Source, extent: geometry.Extent, modifier: u64, stride: u32, offset: u32, fd_bytes: u64, fd: i32 };
/// Exact published default and surface feedback generations.
pub const Offer = struct { surface_stamp: u64, default_generation: u64, surface_generation: u64, device: PhysicalDevice };
/// Asynchronous buffer creation outcome.
pub const Status = enum { creating, ready, failed };
const Pair = struct { format: u32, modifier: u64 };
const Tranche = struct { device: u64, flags: u32, start: usize, len: usize };

fn deviceValue(bytes: []const u8) !u64 {
    if (bytes.len != 8) return error.InvalidDevice;
    return std.mem.readInt(u64, bytes[0..8], endian);
}

/// Bounded atomic feedback decoder. Keep the last published batch separate
/// from the table and indices used to assemble its replacement.
pub fn Model(comptime client: type) type {
    return struct {
        /// Bounded decoder retaining the last complete feedback batch.
        pub const Feedback = struct {
            object: ?zwp.LinuxDmabufFeedbackV1 = null,
            table: [max_pairs]Pair = undefined,
            table_len: usize = 0,
            indices: [max_pairs]u16 = undefined,
            index_len: usize = 0,
            tranches: [max_tranches]Tranche = undefined,
            tranche_len: usize = 0,
            main: ?u64 = null,
            target: ?u64 = null,
            flags: ?u32 = null,
            start: usize = 0,
            published: [max_pairs]Pair = undefined,
            published_tranches: [max_tranches]Tranche = undefined,
            published_len: usize = 0,
            published_tranche_len: usize = 0,
            published_main: ?u64 = null,
            generation: u64 = 0,
            table_received: bool = false,

            fn readTable(self: *Feedback, fd: i32, size: u32) !void {
                if (self.table_received or self.index_len != 0 or size == 0 or size % 16 != 0 or size / 16 > max_pairs) {
                    std.log.err("feedback table order/size: received={} main={?d} indices={d} size={d}", .{ self.table_received, self.main, self.index_len, size });
                    return error.InvalidTable;
                }
                var st: linux.Statx = undefined;
                const result = linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st));
                if (result != .SUCCESS) return error.InvalidTable;
                if (!st.mask.TYPE or !st.mask.SIZE or st.mode & linux.S.IFMT != linux.S.IFREG or st.size < size) {
                    std.log.err("feedback table descriptor: mask={x} mode={x} size={d} requested={d}", .{ @as(u32, @bitCast(st.mask)), st.mode, st.size, size });
                    return error.InvalidTable;
                }
                // The v4 protocol requires a read-only private mapping
                // and promises the compositor will not mutate the file.
                const address = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
                if (linux.errno(address) != .SUCCESS) return error.InvalidTable;
                // zig-audit: acknowledge ptr_from_int
                // reason: Successful mmap supplies a live mapping of the checked file extent.
                const bytes = @as([*]const u8, @ptrFromInt(address))[0..size];
                // zig-audit: acknowledge discard
                // reason: Retire this exact successful mapping; no retry of a consumed address.
                defer _ = linux.munmap(bytes.ptr, bytes.len);
                for (0..size / 16) |i| {
                    const row = bytes[i * 16 ..][0..16];
                    self.table[i] = .{ .format = std.mem.readInt(u32, row[0..4], endian), .modifier = std.mem.readInt(u64, row[8..16], endian) };
                }
                self.table_len = size / 16;
                self.table_received = true;
            }

            fn append(self: *Feedback, bytes: []const u8) !void {
                if (self.target == null or bytes.len == 0 or bytes.len % 2 != 0 or bytes.len / 2 > self.indices.len - self.index_len) return error.InvalidTranche;
                for (0..bytes.len / 2) |i| {
                    const index = std.mem.readInt(u16, bytes[i * 2 ..][0..2], endian);
                    if (index >= self.table_len) return error.InvalidIndex;
                    for (self.indices[self.start..self.index_len]) |prior| {
                        if (std.meta.eql(self.table[index], self.table[prior])) return error.DuplicatePair;
                    }
                    self.indices[self.index_len] = index;
                    self.index_len += 1;
                }
            }

            fn endTranche(self: *Feedback) !void {
                const target = self.target orelse return error.InvalidTranche;
                const flags = self.flags orelse return error.InvalidTranche;
                if (self.start == self.index_len or self.tranche_len == self.tranches.len) return error.InvalidTranche;
                for (self.tranches[0..self.tranche_len]) |prior| {
                    if (prior.device != target or prior.flags != flags) continue;
                    for (self.indices[prior.start..][0..prior.len]) |index| {
                        for (self.indices[self.start..self.index_len]) |next| {
                            if (std.meta.eql(self.table[index], self.table[next])) return error.DuplicatePair;
                        }
                    }
                }
                self.tranches[self.tranche_len] = .{ .device = target, .flags = flags, .start = self.start, .len = self.index_len - self.start };
                self.tranche_len += 1;
                self.target = null;
                self.flags = null;
                self.start = self.index_len;
            }

            fn publish(self: *Feedback) !void {
                const main = self.main orelse return error.InvalidDevice;
                if (self.table_len == 0 or self.target != null or self.flags != null or self.start != self.index_len or self.tranche_len == 0) return error.IncompleteFeedback;
                var main_found = false;
                for (self.tranches[0..self.tranche_len]) |t| if (t.device == main) {
                    main_found = true;
                };
                if (!main_found) return error.MissingMainTranche;
                if (self.generation == std.math.maxInt(u64)) return error.IdentityExhausted;
                // Published pair storage survives subsequent format-table replacement.
                for (self.indices[0..self.index_len], 0..) |index, i| self.published[i] = self.table[index];
                @memcpy(self.published_tranches[0..self.tranche_len], self.tranches[0..self.tranche_len]);
                self.published_len = self.index_len;
                self.published_tranche_len = self.tranche_len;
                self.published_main = main;
                self.generation += 1;
                self.main = null;
                self.start = 0;
                self.index_len = 0;
                self.tranche_len = 0;
                self.table_received = false;
            }

            fn event(self: *Feedback, _: *client.Connection, object: zwp.LinuxDmabufFeedbackV1, ev: zwp.LinuxDmabufFeedbackV1.Event) !void {
                if (ev == .format_table) {
                    // zig-audit: acknowledge discard
                    // reason: Linux close consumes this owned fd; retry could close a reused number.
                    defer _ = linux.close(ev.format_table.fd);
                    if (self.object == null or self.object.?.stamp != object.stamp) return error.StaleFeedback;
                    try self.readTable(ev.format_table.fd, ev.format_table.size);
                    return;
                }
                if (self.object == null or self.object.?.stamp != object.stamp) return error.StaleFeedback;
                switch (ev) {
                    .format_table => return error.InvalidTable,
                    .main_device => |m| {
                        if (self.main != null or self.index_len != 0) return error.DuplicateDevice;
                        self.main = try deviceValue(m.device);
                    },
                    .tranche_target_device => |t| {
                        if (self.main == null or self.target != null) return error.InvalidTranche;
                        self.target = try deviceValue(t.device);
                    },
                    .tranche_flags => |f| {
                        if (self.target == null or self.flags != null) return error.InvalidTranche;
                        const flags: u32 = @bitCast(f.flags);
                        if (flags & ~@as(u32, 1) != 0) return error.InvalidTranche;
                        self.flags = flags;
                    },
                    .tranche_formats => |f| try self.append(f.indices),
                    .tranche_done => try self.endTranche(),
                    .done => try self.publish(),
                }
            }

            fn startListener(self: *Feedback, conn: *client.Connection, object: zwp.LinuxDmabufFeedbackV1) !void {
                self.object = object;
                try conn.setListener(object, self, event);
            }

            fn supports(self: *const Feedback, device: PhysicalDevice, modifier: u64) bool {
                if (self.generation == 0 or !device.matches(self.published_main.?)) return false;
                if (modifier == 0x00ff_ffff_ffff_ffff) return false;
                for (self.published_tranches[0..self.published_tranche_len]) |t| {
                    if (!device.matches(t.device)) continue;
                    for (self.published[t.start..][0..t.len]) |p| if (p.format == xr24 and p.modifier == modifier) return true;
                }
                return false;
            }
        };

        /// Stable display-owned factory, feedback and DRM node.
        pub const Display = struct {
            node: drm.Device,
            factory: ?zwp.LinuxDmabufV1 = null,
            manager: ?wp.LinuxDrmSyncobjManagerV1 = null,
            globals: [2]?u32 = @splat(null),
            feedback: Feedback = .{},
            limit_bytes: u64,
            imported_bytes: u64 = 0,
            // Borrowed from the exact Zig wire transport owner until close.
            transport_fd: ?i32 = null,
            terminal: bool = false,

            /// Admit local device and import budget before registry discovery.
            pub fn open(allocator: std.mem.Allocator, config: Config) !*Display {
                if (config.max_import_bytes == 0) return error.BufferBudget;
                const self = try allocator.create(Display);
                errdefer allocator.destroy(self);
                self.* = .{ .node = try drm.Device.open(config.render_node, config.bridge), .limit_bytes = config.max_import_bytes };
                return self;
            }

            /// End wire authority without destroying the connection metadata.
            /// Socket shutdown is not a compositor release. All committed
            /// writes still need their actual timeline point.
            pub fn terminate(self: *Display, conn: *client.Connection) !void {
                if (self.terminal) return;
                const fd = self.transport_fd orelse return error.NotReady;
                conn.abandon(error.TerminalPresentation);
                const result = linux.errno(linux.shutdown(fd, linux.SHUT.RDWR));
                if (result != .SUCCESS and result != .NOTCONN) return error.TransportShutdown;
                self.terminal = true;
            }

            /// Retire local feedback storage and the node after connection closure.
            pub fn close(self: *Display, allocator: std.mem.Allocator) void {
                std.debug.assert(self.imported_bytes == 0);
                self.node.close();
                allocator.destroy(self);
            }

            /// True after both factories and initial default feedback are admitted.
            pub fn ready(self: *const Display) bool {
                return self.factory != null and self.manager != null and self.feedback.generation != 0;
            }

            /// Detect removal of an admitted required global.
            pub fn removed(self: *const Display, name: u32) bool {
                return self.globals[0] == name or self.globals[1] == name;
            }

            /// Bind only explicitly selected v4 DMA-BUF and v1 syncobj globals.
            pub fn registry(self: *Display, conn: *client.Connection, reg: wl.Registry, name: u32, iface: []const u8, version: u32) !void {
                const req = conn.requests();
                if (std.mem.eql(u8, iface, "zwp_linux_dmabuf_v1") and self.factory == null) {
                    if (version < 4) return error.RequiredVersion;
                    self.factory = try reg.bind(req, name, zwp.LinuxDmabufV1, 4);
                    self.globals[0] = name;
                    try self.feedback.startListener(conn, try self.factory.?.getDefaultFeedback(req));
                } else if (std.mem.eql(u8, iface, "wp_linux_drm_syncobj_manager_v1") and self.manager == null) {
                    if (version < 1) return error.RequiredVersion;
                    self.manager = try reg.bind(req, name, wp.LinuxDrmSyncobjManagerV1, 1);
                    self.globals[1] = name;
                }
            }
        };

        const Buffer = struct {
            id: Id,
            source: Source,
            extent: geometry.Extent,
            modifier: u64,
            bytes: u64,
            handle: u32,
            timeline: wp.LinuxDrmSyncobjTimelineV1,
            params: ?zwp.LinuxBufferParamsV1,
            buffer: ?wl.Buffer = null,
            failed: bool = false,
            last_write: ?Write = null,
            release_point: u64 = 0,
            // High-water mark includes refused/uncommitted preparations.
            // Never bind a new producer to a possibly populated old point.
            point_cursor: u64 = 0,
            release_event: ?i32 = null,
            // Monotonic fact for this exact committed point. Reset only
            // when a new commit consumes the old write identity.
            release_observed: bool = false,

            fn released(self: *Buffer, node: drm.Device, deadline: u64) !bool {
                if (self.last_write == null or self.release_observed) return true;
                self.release_observed = try node.ready(self.handle, self.release_point, deadline);
                return self.release_observed;
            }

            fn created(self: *Buffer, conn: *client.Connection, object: zwp.LinuxBufferParamsV1, ev: zwp.LinuxBufferParamsV1.Event) !void {
                if (self.params == null or self.params.?.stamp != object.stamp or self.buffer != null or self.failed) return error.StaleBuffer;
                switch (ev) {
                    .created => |c| self.buffer = c.buffer,
                    .failed => self.failed = true,
                }
                try object.destroy(conn.requests());
                self.params = null;
            }

            fn status(self: *const Buffer) Status {
                if (self.params != null) return .creating;
                return if (self.failed) .failed else if (self.buffer != null) .ready else .creating;
            }
        };

        /// Stable surface feedback, import slots and explicit synchronization authority.
        pub const Role = struct {
            surface: wl.Surface,
            feedback: Feedback = .{},
            sync_surface: ?wp.LinuxDrmSyncobjSurfaceV1 = null,
            slots: [4]?Buffer = @splat(null),
            next_serial: u64 = 1,
            attached: bool = false,

            /// Admit a sync surface and request its initial feedback.
            pub fn create(allocator: std.mem.Allocator, conn: *client.Connection, display: *Display, surface: wl.Surface) !*Role {
                const self = try allocator.create(Role);
                errdefer allocator.destroy(self);
                self.* = .{ .surface = surface };
                const req = conn.requests();
                self.sync_surface = try display.manager.?.getSurface(req, surface);
                try self.feedback.startListener(conn, try display.factory.?.getSurfaceFeedback(req, surface));
                return self;
            }

            /// Snapshot both complete feedback generations for the exact device.
            pub fn offer(self: *const Role, display: *const Display, device: PhysicalDevice) !Offer {
                if (device.render != display.node.number()) return error.ForeignDevice;
                if (display.feedback.generation == 0 or self.feedback.generation == 0) return error.FeedbackPending;
                if (!device.matches(display.feedback.published_main.?) or !device.matches(self.feedback.published_main.?)) return error.ForeignDevice;
                return .{ .surface_stamp = self.surface.stamp, .default_generation = display.feedback.generation, .surface_generation = self.feedback.generation, .device = device };
            }

            fn checkOffer(self: *const Role, display: *const Display, offered: Offer) !void {
                const actual = try self.offer(display, offered.device);
                if (!std.meta.eql(actual, offered)) return error.StaleFeedback;
            }

            /// Return ordered deduplicated explicit modifiers shared by both feedback batches.
            pub fn modifiers(self: *const Role, display: *const Display, offered: Offer, output: []u64) ![]const u64 {
                try self.checkOffer(display, offered);
                var used: usize = 0;
                for (self.feedback.published_tranches[0..self.feedback.published_tranche_len]) |t| {
                    if (!offered.device.matches(t.device)) continue;
                    for (self.feedback.published[t.start..][0..t.len]) |p| {
                        if (p.format != xr24 or p.modifier == 0x00ff_ffff_ffff_ffff or !display.feedback.supports(offered.device, p.modifier)) continue;
                        if (std.mem.findScalar(u64, output[0..used], p.modifier) != null) continue;
                        if (used == output.len) return error.ModifierLimit;
                        output[used] = p.modifier;
                        used += 1;
                    }
                }
                return output[0..used];
            }

            fn lookup(self: *Role, id: Id) !*Buffer {
                if (id.surface_stamp != self.surface.stamp or id.slot >= self.slots.len) return error.StaleBuffer;
                if (self.slots[id.slot]) |*slot| if (std.meta.eql(slot.id, id)) return slot;
                return error.StaleBuffer;
            }

            /// Source uniqueness includes failed and pending imports
            /// until their exact retirement, across the whole display.
            pub fn containsSource(self: *const Role, source: Source) bool {
                for (self.slots) |entry| if (entry) |slot| {
                    if (std.meta.eql(slot.source, source)) return true;
                };
                return false;
            }

            /// Queue one bounded asynchronous import without consuming the supplied fd.
            pub fn register(self: *Role, conn: *client.Connection, display: *Display, offered: Offer, plane: Plane, limit: usize, max_side: u32, max_bytes: usize) !Id {
                try self.checkOffer(display, offered);
                if (!display.feedback.supports(offered.device, plane.modifier) or !self.feedback.supports(offered.device, plane.modifier)) return error.ModifierUnavailable;
                try plane.extent.validate(max_side);
                const min_stride = @as(u64, plane.extent.width) * 4;
                if (plane.fd < 0 or plane.stride < min_stride or plane.offset >= plane.fd_bytes or @as(u64, plane.stride) * plane.extent.height > plane.fd_bytes - plane.offset or plane.fd_bytes > max_bytes or plane.fd_bytes > display.limit_bytes - display.imported_bytes) return error.BufferBudget;
                const size = linux.lseek(plane.fd, 0, linux.SEEK.END);
                if (linux.errno(size) != .SUCCESS or size != plane.fd_bytes) return error.InvalidPlane;
                if (self.next_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
                var free: ?usize = null;
                for (self.slots[0..limit], 0..) |entry, i| {
                    if (entry == null and free == null) free = i;
                }
                const index = free orelse return error.BufferLimit;
                const handle = try display.node.create();
                errdefer display.node.destroy(handle) catch |err| std.debug.panic("timeline rollback: {t}", .{err});
                const fd = try display.node.exportTimeline(handle);
                // zig-audit: acknowledge discard
                // reason: Linux close consumes this owned fd; retry could close a reused number.
                defer _ = linux.close(fd);
                const req = conn.requests();
                // Any failure once requests are queued is terminal for the
                // connection. No further dispatch of a partial import.
                errdefer conn.abandon(error.PartialImport);
                const timeline = try display.manager.?.importTimeline(req, .{ .duplicate = fd });
                const params = try display.factory.?.createParams(req);
                const id: Id = .{ .surface_stamp = self.surface.stamp, .slot = @intCast(index), .serial = self.next_serial };
                self.slots[index] = .{
                    .id = id,
                    .source = plane.source,
                    .extent = plane.extent,
                    .modifier = plane.modifier,
                    .bytes = plane.fd_bytes,
                    .handle = handle,
                    .timeline = timeline,
                    .params = params,
                };
                errdefer self.slots[index] = null;
                try conn.setListener(params, &self.slots[index].?, Buffer.created);
                try params.add(req, .{ .duplicate = plane.fd }, 0, plane.offset, plane.stride, @truncate(plane.modifier >> 32), @truncate(plane.modifier));
                try params.create(req, @intCast(plane.extent.width), @intCast(plane.extent.height), xr24, .{});
                self.next_serial += 1;
                display.imported_bytes += plane.fd_bytes;
                return id;
            }

            /// Inspect the exact buffer creation occurrence.
            pub fn status(self: *Role, id: Id) !Status {
                return (try self.lookup(id)).status();
            }

            /// A nonblocking release readiness query, without creating an fd.
            pub fn releaseReady(self: *Role, display: *const Display, id: Id, now: u64) !bool {
                const slot = try self.lookup(id);
                return slot.released(display.node, now);
            }

            /// Borrow one stable notification descriptor for this exact
            /// published release. No duplicate registrations for the point.
            pub fn interest(self: *Role, display: *const Display, id: Id) !?Interest {
                const slot = try self.lookup(id);
                const write = slot.last_write orelse return null;
                if (slot.release_event == null) slot.release_event = try display.node.watch(slot.handle, slot.release_point);
                return .{ .id = id, .write = write, .point = slot.release_point, .fd = slot.release_event.? };
            }

            /// A notification is only a wakeup; verify actual kernel
            /// completion and exact live write before reporting readiness.
            pub fn observe(self: *Role, display: *const Display, token: Interest, now: u64) !bool {
                const slot = try self.lookup(token.id);
                if (slot.release_event != token.fd or slot.last_write == null or
                    !std.meta.eql(slot.last_write.?, token.write) or slot.release_point != token.point) return error.StaleReleaseInterest;
                return slot.released(display.node, now);
            }

            /// The exact previous write can be borrowed as a fresh sync-file
            /// receipt only after the compositor signals its release point.
            pub fn release(self: *Role, display: *const Display, id: Id, deadline: u64) !?Release {
                const slot = try self.lookup(id);
                const write = slot.last_write orelse return null;
                if (!try slot.released(display.node, deadline)) return error.BufferBusy;
                return .{ .write = write, .fd = try display.node.exportSyncFile(slot.handle, slot.release_point) };
            }

            /// One reserved pair, consumed by the same serialized commit call.
            pub const Points = struct { acquire: u64, release: u64 };

            /// Preflight exact image/write identity, current feedback and release.
            pub fn prepare(self: *Role, display: *Display, offered: Offer, id: Id, write: Write, extent: geometry.Extent, completion_fd: i32, now: u64) !Points {
                try self.checkOffer(display, offered);
                const slot = try self.lookup(id);
                if (slot.status() != .ready or !std.meta.eql(slot.source, write.source) or !std.meta.eql(slot.extent, extent)) return error.InvalidBuffer;
                if (!display.feedback.supports(offered.device, slot.modifier) or !self.feedback.supports(offered.device, slot.modifier)) return error.ModifierUnavailable;
                if (slot.last_write) |previous| {
                    if (write.serial <= previous.serial) return error.StaleWrite;
                    if (!try slot.released(display.node, now)) return error.BufferBusy;
                }
                if (slot.point_cursor > std.math.maxInt(u64) - 2 or write.serial == 0) return error.IdentityExhausted;
                const points: Points = .{ .acquire = slot.point_cursor + 1, .release = slot.point_cursor + 2 };
                slot.point_cursor = points.release;
                try display.node.importSyncFile(slot.handle, points.acquire, completion_fd);
                return points;
            }

            /// Queue the explicit points and attachment; the existing surface
            /// owner queues geometry, callback, damage and commit.
            pub fn attach(self: *Role, conn: *client.Connection, id: Id, points: Points) !void {
                const slot = try self.lookup(id);
                if (points.release != slot.point_cursor or points.acquire + 1 != points.release or points.release <= slot.release_point) return error.StaleWrite;
                const req = conn.requests();
                try self.sync_surface.?.setAcquirePoint(req, slot.timeline, @truncate(points.acquire >> 32), @truncate(points.acquire));
                try self.sync_surface.?.setReleasePoint(req, slot.timeline, @truncate(points.release >> 32), @truncate(points.release));
                try self.surface.attach(req, slot.buffer.?, 0, 0);
            }

            /// Consume an admitted write only after its complete commit is queued.
            pub fn committed(self: *Role, id: Id, write: Write, points: Points) void {
                const slot = &self.slots[id.slot].?;
                std.debug.assert(std.meta.eql(slot.id, id));
                std.debug.assert(points.release == slot.point_cursor);
                if (slot.release_event) |fd| resources.closeOwned(fd);
                slot.release_event = null;
                slot.release_observed = false;
                slot.release_point = points.release;
                slot.last_write = write;
                self.attached = true;
            }

            /// Retire an import only after creation and its last release complete.
            pub fn destroyBuffer(self: *Role, conn: *client.Connection, display: *Display, id: Id, now: u64) !void {
                const slot = try self.lookup(id);
                if (slot.params != null and !display.terminal) return error.BufferBusy;
                if (!try slot.released(display.node, now)) return error.BufferBusy;
                errdefer conn.abandon(error.PartialRetirement);
                if (!display.terminal) {
                    if (slot.buffer) |buffer| try buffer.destroy(conn.requests());
                    try slot.timeline.destroy(conn.requests());
                }
                // No fallible operation follows consumption of this handle.
                try display.node.destroy(slot.handle);
                if (slot.release_event) |fd| resources.closeOwned(fd);
                display.imported_bytes -= slot.bytes;
                self.slots[id.slot] = null;
            }

            /// Queue a null attachment and commit; do not infer a buffer release.
            pub fn detach(self: *Role, conn: *client.Connection) !void {
                if (!self.attached) return;
                errdefer conn.abandon(error.PartialRetirement);
                try self.surface.attach(conn.requests(), null, 0, 0);
                try self.surface.commit(conn.requests());
                self.attached = false;
            }

            /// Retire protocol objects after all imports and attachment retire.
            pub fn retire(self: *Role, allocator: std.mem.Allocator, conn: *client.Connection, terminal: bool) !void {
                if (self.attached and !terminal) return error.BufferBusy;
                for (self.slots) |slot| if (slot != null) return error.BuffersLive;
                if (!terminal) {
                    errdefer conn.abandon(error.PartialRetirement);
                    try self.feedback.object.?.destroy(conn.requests());
                    try self.sync_surface.?.destroy(conn.requests());
                }
                allocator.destroy(self);
            }
        };
    };
}

test "feedback batches publish atomically across table replacement" {
    if (comptime !@hasDecl(protocols.zwp, "LinuxDmabufFeedbackV1")) return error.SkipZigTest;
    const Decoder = Model(@import("client")).Feedback;
    const f = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(f);
    f.* = .{};
    const identity: PhysicalDevice = .{ .render = 57984, .primary = 57856 };
    f.table[0] = .{ .format = xr24, .modifier = 0 };
    f.table[1] = .{ .format = xr24, .modifier = 7 };
    f.table_len = 2;
    f.main = identity.primary;
    f.target = identity.primary;
    f.flags = 0;
    try f.append(&.{ 0, 0 });
    try f.endTranche();
    try std.testing.expect(!f.supports(identity, 0));
    try f.publish();
    try std.testing.expectEqual(@as(u64, 1), f.generation);
    try std.testing.expect(f.supports(identity, 0));
    try std.testing.expect(!f.supports(identity, 7));
    // The published snapshot must not borrow the replacement table.
    f.table[0] = .{ .format = xr24, .modifier = 9 };
    f.main = identity.render;
    f.target = identity.render;
    f.flags = 0;
    try f.append(&.{ 0, 0, 1, 0 });
    try std.testing.expect(f.supports(identity, 0));
    try std.testing.expect(!f.supports(identity, 9));
    try f.endTranche();
    try f.publish();
    try std.testing.expectEqual(@as(u64, 2), f.generation);
    try std.testing.expect(!f.supports(identity, 0));
    try std.testing.expect(f.supports(identity, 7));
    try std.testing.expect(f.supports(identity, 9));
    try std.testing.expect(!f.supports(.{ .render = 1, .primary = null }, 9));
    // A new batch may reuse the last immutable table.
    f.main = identity.render;
    f.target = identity.render;
    f.flags = 0;
    try f.append(&.{ 1, 0 });
    try f.endTranche();
    try f.publish();
    try std.testing.expectEqual(@as(u64, 3), f.generation);
    try std.testing.expect(f.supports(identity, 7));
    try std.testing.expect(!f.supports(identity, 9));
}

test "feedback refuses malformed indices, duplicate pairs and missing main tranche" {
    if (comptime !@hasDecl(protocols.zwp, "LinuxDmabufFeedbackV1")) return error.SkipZigTest;
    const Decoder = Model(@import("client")).Feedback;
    const f = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(f);
    f.* = .{};
    f.table_len = 2;
    f.table[0] = .{ .format = xr24, .modifier = 0 };
    f.table[1] = f.table[0];
    f.main = 57984;
    f.target = 57856;
    f.flags = 0;
    try std.testing.expectError(error.InvalidTranche, f.append(&.{0}));
    try std.testing.expectError(error.InvalidIndex, f.append(&.{ 2, 0 }));
    try f.append(&.{ 0, 0 });
    try std.testing.expectError(error.DuplicatePair, f.append(&.{ 1, 0 }));
    try f.endTranche();
    try std.testing.expectError(error.MissingMainTranche, f.publish());
    try std.testing.expectEqual(@as(u64, 0), f.generation);
    f.target = 57856;
    f.flags = 0;
    try f.append(&.{ 1, 0 });
    try std.testing.expectError(error.DuplicatePair, f.endTranche());
}
