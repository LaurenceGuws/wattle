//! One optional cursor owner per input display. Compositor owns themes;
//! fallback is exactly one immutable 48x48 ARGB image, logical24x24.
//! Never repaint a busy buffer, never request a cursor frame callback.
const std = @import("std");
const linux = std.os.linux;
const resources = @import("resources");
const wire = @import("wire");
const wl = @import("protocols").wl;
const wp = @import("protocols").wp;

/// Explicit cursor policy: disabled, compositor shape, or immutable SHM.
pub const Mode = enum { disabled, prefer_shape, shm };
/// Upstream cursor-shape protocol enumeration.
pub const Shape = wp.CursorShapeDeviceV1.Shape;
/// Null requests a hidden cursor, otherwise the requested shape.
pub const Choice = ?Shape; // null explicitly hides the cursor.
/// Exact pointer, surface, enter serial and focus occurrence.
pub const Focus = struct {
    surface: wl.Surface,
    pointer: wl.Pointer,
    serial: u32,
    occurrence: u64,
};

/// Physical side of the immutable 2x cursor image.
pub const side = 48;
/// Exact byte extent of the fallback ARGB image.
pub const bytes = side * side * 4;
/// Logical hotspot coordinate for both axes.
pub const hotspot = 1;

// Original accepted Wayspot arrow geometry. Compile-time pixels;
// no theme/font lookup or persistent writable pixel storage.
/// Compile-time premultiplied ARGB fallback image, never repainted.
pub const pixels = blk: {
    @setEvalBranchQuota(20000);
    var result: [side * side]u32 = @splat(0);
    for (0..side) |y| for (0..side) |x| {
        const lx = x / 2;
        const ly = y / 2;
        const inside = ly >= 1 and ly <= 20 and lx >= 1 and (lx <= @min(ly, 13) or (ly >= 12 and lx >= 5 and lx <= 8));
        if (!inside) continue;
        const white = ly >= 3 and ly <= 17 and lx >= 2 and lx + 1 <= @min(ly, 12);
        result[y * side + x] = if (white) 0xffffffff else 0xff151515;
    };
    break :blk result;
};

/// One cursor owner per display, specialized for its transport.
pub fn Cursor(comptime client: type) type {
    return struct {
        const Self = @This();
        mode: Mode = .disabled,
        compositor: ?wl.Compositor = null,
        shm: ?wl.Shm = null,
        argb: bool = false,
        global: ?u32 = null,
        manager: ?wp.CursorShapeManagerV1 = null,
        device: ?wp.CursorShapeDeviceV1 = null,
        pointer_stamp: u64 = 0,
        surface: ?wl.Surface = null,
        buffer: ?wl.Buffer = null,
        applied: union(enum) { none, hidden, shape: Shape, fallback } = .none,
        allocations: u64 = 0,
        publications: u64 = 0,

        /// Bind or retire the exact advertised cursor-shape manager.
        pub fn registry(p: *Self, conn: *client.Connection, reg: wl.Registry, event: wl.Registry.Event) !bool {
            if (p.mode != .prefer_shape) return false;
            switch (event) {
                .global => |g| {
                    if (!std.mem.eql(u8, g.interface, "wp_cursor_shape_manager_v1")) return false;
                    if (p.manager != null) return true;
                    p.manager = try reg.bind(conn.requests(), g.name, wp.CursorShapeManagerV1, @min(g.version, 2));
                    p.global = g.name;
                    return true;
                },
                .global_remove => |r| {
                    // Preserve accepted Wayspot fail-closed manager
                    // policy rather than silently change a chosen shape.
                    if (p.global == r.name) return error.CursorManagerRemoved;
                    return false;
                },
            }
        }

        /// Invalidate publication state without destroying reusable cursor resources.
        pub fn forgetFocus(p: *Self) void {
            p.applied = .none;
        }

        /// Retire the device belonging to the old pointer occurrence.
        pub fn releasePointer(p: *Self, conn: *client.Connection) !void {
            p.forgetFocus();
            if (p.device) |device| try device.destroy(conn.requests());
            p.device = null;
            p.pointer_stamp = 0;
        }

        /// Validate shape/version/format support before emitting a request.
        pub fn supported(p: *Self, conn: *client.Connection, choice: Choice) !void {
            if (p.mode == .disabled) return error.CursorDisabled;
            if (choice) |shape| {
                const value = @backingInt(shape);
                if (value < 1 or value > 36) return error.InvalidCursorShape;
                if (p.manager) |manager| {
                    const version = conn.requests().versionOf(wire.handle(manager)) orelse return error.InvalidObject;
                    if (value > 34 and version < 2) return error.CursorShapeUnavailable;
                } else {
                    if (shape != .default) return error.CursorShapeUnavailable;
                    if (p.compositor == null or p.shm == null or !p.argb) return error.CursorFormatUnavailable;
                }
            }
        }

        /// Publish one admitted cursor choice; poison on partial wire failure.
        pub fn show(p: *Self, conn: *client.Connection, focus: Focus, choice: Choice) !void {
            try p.supported(conn, choice);
            // Refusals above are pure. A failure after a wire prefix
            // poisons the connection, preserving exact owner teardown.
            p.publish(conn, focus, choice) catch |err| {
                conn.abandon(err);
                return err;
            };
        }

        fn publish(p: *Self, conn: *client.Connection, focus: Focus, choice: Choice) !void {
            const req = conn.requests();
            if (choice) |shape| {
                if (p.manager) |manager| {
                    if (p.applied == .shape and p.applied.shape == shape) return;
                    if (p.device == null) {
                        p.device = try manager.getPointer(req, focus.pointer);
                        p.pointer_stamp = focus.pointer.stamp;
                    }
                    if (p.pointer_stamp != focus.pointer.stamp) return error.CursorOccurrence;
                    try p.device.?.setShape(req, focus.serial, shape);
                    p.applied = .{ .shape = shape };
                } else {
                    if (p.applied == .fallback) return;
                    if (p.surface == null) try p.createFallback(conn);
                    // wl_pointer.set_cursor assigns the cursor role.
                    // Reattach immutable bytes after any prior unmap.
                    try focus.pointer.setCursor(req, focus.serial, p.surface.?, hotspot, hotspot);
                    try p.surface.?.setBufferScale(req, 2);
                    try p.surface.?.attach(req, p.buffer.?, 0, 0);
                    try p.surface.?.damageBuffer(req, 0, 0, side, side);
                    try p.surface.?.commit(req);
                    p.applied = .fallback;
                }
            } else {
                if (p.applied == .hidden) return;
                try focus.pointer.setCursor(req, focus.serial, null, 0, 0);
                p.applied = .hidden;
            }
            p.publications += 1;
        }

        fn createFallback(p: *Self, conn: *client.Connection) !void {
            std.debug.assert(p.surface == null and p.buffer == null);
            const rc = linux.memfd_create("wattle-cursor", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
            if (linux.errno(rc) != .SUCCESS) return error.CursorMemfd;
            var fd: wire.Fd = @intCast(rc);
            defer if (fd >= 0) {
                resources.closeOwned(fd);
            };
            if (linux.errno(linux.ftruncate(fd, bytes)) != .SUCCESS) return error.CursorTruncate;
            const image = std.mem.asBytes(&pixels);
            var offset: usize = 0;
            while (offset < image.len) {
                const n = linux.pwrite(fd, image[offset..].ptr, image.len - offset, @intCast(offset));
                switch (linux.errno(n)) {
                    .SUCCESS => {
                        if (n == 0) return error.CursorWrite;
                        offset += n;
                    },
                    .INTR => continue,
                    else => return error.CursorWrite,
                }
            }
            // No client writable mapping or retained source FD. The
            // server must be allowed a shared RW map (wl_shm.c). Extent
            // seals prevent truncation, immutability is an owner rule.
            const seals = linux.F.SEAL_GROW | linux.F.SEAL_SHRINK | linux.F.SEAL_SEAL;
            if (linux.errno(linux.fcntl(fd, linux.F.ADD_SEALS, seals)) != .SUCCESS) return error.CursorSeal;
            const req = conn.requests();
            const pool = try p.shm.?.createPool(req, .{ .move = &fd }, bytes);
            p.buffer = try pool.createBuffer(req, 0, side, side, side * 4, .argb8888);
            try pool.destroy(req);
            p.surface = try p.compositor.?.createSurface(req);
            p.allocations += 1;
        }

        /// Healthy callers can explicitly retire cursor resources before
        /// closing; on poison the transport owns final proxy/FD cleanup.
        pub fn retire(p: *Self, conn: *client.Connection) !void {
            try p.releasePointer(conn);
            const req = conn.requests();
            if (p.surface) |surface| try surface.destroy(req);
            if (p.buffer) |buffer| try buffer.destroy(req);
            if (p.manager) |manager| try manager.destroy(req);
            p.surface = null;
            p.buffer = null;
            p.manager = null;
            p.global = null;
        }
    };
}
