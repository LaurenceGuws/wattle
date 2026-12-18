//! Single-use CPU shared-memory buffers. No writable mapping or repaint pool.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire");
const wl = @import("protocols").wl;
const geometry = @import("geometry.zig");
const resources = @import("resources");

/// A single-use XRGB buffer; only the compositor keeps its backing after flush.
pub fn StaticBuffer(comptime client: type) type {
    const Connection = client.Connection;
    return struct {
        const Self = @This();

        object: wl.Buffer,
        layout: geometry.Layout,

        /// Fully populate backing before any wire admission. After the
        /// successful pool request the transport owns the moved FD;
        /// a compound wire failure poisons the connection. No reuse.
        pub fn prepare(conn: *Connection, shm: wl.Shm, io: std.Io, extent: geometry.Extent, max_bytes: usize, bytes: []const u8) !Self {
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

        fn finishPrepare(conn: *Connection, pool: wl.ShmPool, layout: geometry.Layout) !Self {
            const req = conn.requests();
            const object = try pool.createBuffer(req, 0, @intCast(layout.extent.width), @intCast(layout.extent.height), @intCast(layout.stride), .xrgb8888);
            try pool.destroy(req);
            return .{ .object = object, .layout = layout };
        }

        /// Retire an uncommitted candidate or a superseded buffer. The
        /// compositor may still own a committed immutable backing.
        pub fn destroy(b: Self, conn: *Connection) !void {
            b.object.destroy(conn.requests()) catch |err| {
                conn.abandon(err);
                return err;
            };
        }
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
    const bytes = "background backing";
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
