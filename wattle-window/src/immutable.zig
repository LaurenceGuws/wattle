//! Immutable CPU background publication. No retained writable mapping,
//! repaint pool, release wait, image selection, scaling, or output policy.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire");
const protocols = @import("protocols");
const wl = protocols.wl;
const zwlr = protocols.zwlr;
const wp = protocols.wp;
const geometry = @import("geometry.zig");
const resources = @import("resources");

/// Specialized immutable presentation mechanisms on one selected transport.
/// Caller owns manager discovery, stable role listeners, output eligibility
/// and the transaction deciding which candidate buffers to publish.
pub fn Model(comptime client: type) type {
    return struct {
        const Connection = client.Connection;
        /// An admitted immutable XRGB buffer. After transport flush, no
        /// client-side backing descriptor remains. One owning candidate slot;
        /// never copy it into another publication or retire it twice.
        pub const Buffer = struct {
            object: wl.Buffer,
            layout: geometry.Layout,

            /// Fully populate backing before any wire admission. After the
            /// successful pool request the transport owns the moved FD;
            /// a compound wire failure poisons the connection. No reuse.
            pub fn prepare(conn: *Connection, shm: wl.Shm, io: std.Io, extent: geometry.Extent, max_bytes: usize, bytes: []const u8) !Buffer {
                const layout = try extent.layout(16384, max_bytes);
                if (bytes.len != layout.bytes) return error.ImmutableLength;
                var fd = try createBacking(io, bytes);
                defer if (fd >= 0) resources.closeOwned(fd);
                const req = conn.requests();
                const pool = try shm.createPool(req, .{ .move = &fd }, @intCast(layout.bytes));
                return finishPrepare(conn, pool, layout) catch |err| {
                    conn.abandon(err);
                    return err;
                };
            }

            fn finishPrepare(conn: *Connection, pool: wl.ShmPool, layout: geometry.Layout) !Buffer {
                const req = conn.requests();
                const object = try pool.createBuffer(req, 0, @intCast(layout.extent.width), @intCast(layout.extent.height), @intCast(layout.stride), .xrgb8888);
                try pool.destroy(req);
                return .{ .object = object, .layout = layout };
            }

            /// Retire an uncommitted candidate or a superseded buffer. The
            /// compositor may still own a committed immutable backing.
            pub fn destroy(b: Buffer, conn: *Connection) !void {
                b.object.destroy(conn.requests()) catch |err| {
                    conn.abandon(err);
                    return err;
                };
            }
        };

        /// Noninteractive fully anchored background role. Its configure
        /// facts are independent of the physical immutable buffer extent.
        /// Keep one owning role value and retire it exactly once.
        pub const Layer = struct {
            surface: wl.Surface,
            role: zwlr.LayerSurfaceV1,
            viewport: wp.Viewport,
            configured: ?geometry.Extent = null,
            buffer: ?Buffer = null,

            /// Queue the exact empty role commit. Caller must install its
            /// typed role listener before driving the connection again.
            pub fn create(conn: *Connection, compositor: wl.Compositor, shell: zwlr.LayerShellV1, viewporter: wp.Viewporter, output: wl.Output, namespace: [:0]const u8) !Layer {
                const req = conn.requests();
                const surface = try compositor.createSurface(req);
                return finishCreate(conn, compositor, shell, viewporter, output, namespace, surface) catch |err| {
                    conn.abandon(err);
                    return err;
                };
            }

            fn finishCreate(conn: *Connection, compositor: wl.Compositor, shell: zwlr.LayerShellV1, viewporter: wp.Viewporter, output: wl.Output, namespace: [:0]const u8, surface: wl.Surface) !Layer {
                const req = conn.requests();
                const region = try compositor.createRegion(req);
                try surface.setInputRegion(req, region);
                try region.destroy(req);
                const role = try shell.getLayerSurface(req, surface, output, .background, namespace);
                try role.setSize(req, 0, 0);
                try role.setAnchor(req, .{ .top = true, .bottom = true, .left = true, .right = true });
                try role.setExclusiveZone(req, -1);
                try role.setKeyboardInteractivity(req, .none);
                const viewport = try viewporter.getViewport(req, surface);
                try surface.commit(req);
                return .{ .surface = surface, .role = role, .viewport = viewport };
            }

            /// Acknowledge the exact role configure; invalid/zero extents
            /// suppress new publication without detaching current content.
            pub fn acknowledge(l: *Layer, conn: *Connection, role: zwlr.LayerSurfaceV1, serial: u32, width: u32, height: u32) !void {
                if (!std.meta.eql(l.role, role)) return error.ImmutableRole;
                try role.ackConfigure(conn.requests(), serial);
                const extent: geometry.Extent = .{ .width = width, .height = height };
                extent.validate(16384) catch {
                    l.configured = null;
                    return;
                };
                l.configured = extent;
            }

            /// Publish an admitted immutable candidate; consume its owning
            /// slot only after commit admission, then retire the prior
            /// buffer proxy without waiting for release. On partial wire
            /// failure the connection is terminal, never claim rollback.
            pub fn publish(l: *Layer, conn: *Connection, candidate: *?Buffer, logical: geometry.Extent) !void {
                const value = candidate.* orelse return error.ImmutableCandidate;
                const configured = l.configured orelse return error.ImmutableConfigure;
                if (!std.meta.eql(logical, configured)) return error.ImmutableConfigure;
                const req = conn.requests();
                if (req.interfaceOf(wire.handle(value.object)) != &wl.Buffer.interface) return error.ImmutableCandidate;
                if (l.buffer) |old| if (std.meta.eql(old.object, value.object)) return error.ImmutableCandidate;
                try l.viewport.setDestination(req, @intCast(logical.width), @intCast(logical.height));
                l.commit(conn, value) catch |err| {
                    conn.abandon(err);
                    return err;
                };
                const previous = l.buffer;
                l.buffer = value;
                candidate.* = null;
                if (previous) |old| try old.destroy(conn);
            }

            fn commit(l: *Layer, conn: *Connection, value: Buffer) !void {
                const req = conn.requests();
                try l.surface.attach(req, value.object, 0, 0);
                try l.surface.damageBuffer(req, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
                try l.surface.commit(req);
            }

            /// Retire a role and its current immutable buffer. No NULL
            /// attach, reuse, or release dependency. Caller drops the local
            /// role on error and closes the failed connection.
            pub fn destroy(l: Layer, conn: *Connection) !void {
                l.retire(conn) catch |err| {
                    conn.abandon(err);
                    return err;
                };
            }

            fn retire(l: Layer, conn: *Connection) !void {
                if (l.buffer) |b| try b.destroy(conn);
                const req = conn.requests();
                try l.viewport.destroy(req);
                try l.role.destroy(req);
                try l.surface.destroy(req);
            }
        };
    };
}

fn createBacking(io: std.Io, bytes: []const u8) !wire.Fd {
    if (bytes.len == 0) return error.ImmutableLength;
    const rc = linux.memfd_create("wattle-immutable-buffer", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
    if (linux.errno(rc) != .SUCCESS) return error.Memfd;
    const fd: wire.Fd = @intCast(rc);
    errdefer resources.closeOwned(fd);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try writeBacking(file, io, bytes);
    // Pin the extent, not F_SEAL_WRITE: a valid SHM compositor may map
    // the pool read/write. Immutability is our no-retained-writer contract.
    if (linux.errno(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL)) != .SUCCESS) return error.Seal;
    return fd;
}

fn writeBacking(file: std.Io.File, io: std.Io, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const count = try file.writePositional(io, &.{bytes[written..]}, written);
        if (count == 0 or count > bytes.len - written) return error.ImmutableBackingWrite;
        written += count;
    }
}

test "immutable backing exact bytes and sealed extent, ordinary write failure" {
    const t = std.testing;
    const bytes = "wallpaper backing";
    const fd = try createBacking(t.io, bytes);
    defer resources.closeOwned(fd);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try t.expectEqual(@as(u64, bytes.len), (try file.stat(t.io)).size);
    var actual: [bytes.len]u8 = undefined;
    try t.expectEqual(bytes.len, try file.readPositionalAll(t.io, &actual, 0));
    try t.expectEqualStrings(bytes, &actual);
    const seals = linux.fcntl(fd, linux.F.GET_SEALS, 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(seals));
    try t.expectEqual(@as(usize, linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL), seals);
    try t.expectEqual(linux.E.PERM, linux.errno(linux.ftruncate(fd, bytes.len + 1)));
    const full = try std.Io.Dir.openFileAbsolute(t.io, "/dev/full", .{ .mode = .write_only });
    defer full.close(t.io);
    try t.expectError(error.NoSpaceLeft, writeBacking(full, t.io, bytes));
}
