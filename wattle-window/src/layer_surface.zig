//! Output-bound, noninteractive layer-shell surfaces backed by StaticBuffer.
const std = @import("std");
const wire = @import("wire");
const protocols = @import("protocols");
const wl = protocols.wl;
const zwlr = protocols.zwlr;
const wp = protocols.wp;
const geometry = @import("geometry.zig");

/// Noninteractive fully anchored role; the caller chooses the output and placement.
pub fn LayerSurface(comptime client: type) type {
    const Connection = client.Connection;
    const StaticBuffer = @import("static_buffer.zig").StaticBuffer(client);
    return struct {
        const Self = @This();
        /// Stacking layer, separate from the lifetime and content of the surface.
        pub const Placement = zwlr.LayerShellV1.Layer;

        surface: wl.Surface,
        role: zwlr.LayerSurfaceV1,
        viewport: wp.Viewport,
        configured: ?geometry.Extent = null,
        buffer: ?StaticBuffer = null,
        closed: bool = false,

        /// Queue the exact empty role commit. Caller must install its
        /// typed role listener before driving the connection again.
        pub fn create(conn: *Connection, compositor: wl.Compositor, shell: zwlr.LayerShellV1, viewporter: wp.Viewporter, output: wl.Output, placement: Placement, namespace: [:0]const u8) !Self {
            const req = conn.requests();
            const surface = try compositor.createSurface(req);
            return finishCreate(conn, compositor, shell, viewporter, output, placement, namespace, surface) catch |err| {
                conn.abandon(err);
                return err;
            };
        }

        fn finishCreate(conn: *Connection, compositor: wl.Compositor, shell: zwlr.LayerShellV1, viewporter: wp.Viewporter, output: wl.Output, placement: Placement, namespace: [:0]const u8, surface: wl.Surface) !Self {
            const req = conn.requests();
            const region = try compositor.createRegion(req);
            try surface.setInputRegion(req, region);
            try region.destroy(req);
            const role = try shell.getLayerSurface(req, surface, output, placement, namespace);
            try role.setSize(req, 0, 0);
            try role.setAnchor(req, .{ .top = true, .bottom = true, .left = true, .right = true });
            try role.setExclusiveZone(req, -1);
            try role.setKeyboardInteractivity(req, .none);
            const viewport = try viewporter.getViewport(req, surface);
            try surface.commit(req);
            return .{ .surface = surface, .role = role, .viewport = viewport };
        }

        /// Own configure/close dispatch at the final address of this surface.
        /// Use this or register a custom listener, never both.
        pub fn listen(l: *Self, conn: *Connection) !void {
            conn.setListener(l.role, l, onEvent) catch |err| {
                conn.abandon(err);
                return err;
            };
        }

        fn onEvent(l: *Self, conn: *Connection, role: zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event) !void {
            switch (event) {
                .configure => |c| try l.acknowledge(conn, role, c.serial, c.width, c.height),
                .closed => l.closed = true,
            }
        }

        /// Acknowledge the exact role configure; invalid/zero extents
        /// suppress new publication without detaching current content.
        pub fn acknowledge(l: *Self, conn: *Connection, role: zwlr.LayerSurfaceV1, serial: u32, width: u32, height: u32) !void {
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
        pub fn publish(l: *Self, conn: *Connection, candidate: *?StaticBuffer, logical: geometry.Extent) !void {
            if (l.closed) return error.LayerClosed;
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

        fn commit(l: *Self, conn: *Connection, value: StaticBuffer) !void {
            const req = conn.requests();
            try l.surface.attach(req, value.object, 0, 0);
            try l.surface.damageBuffer(req, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
            try l.surface.commit(req);
        }

        /// Retire a role and its current immutable buffer. No NULL
        /// attach, reuse, or release dependency. Caller drops the local
        /// role on error and closes the failed connection.
        pub fn destroy(l: Self, conn: *Connection) !void {
            l.retire(conn) catch |err| {
                conn.abandon(err);
                return err;
            };
        }

        fn retire(l: Self, conn: *Connection) !void {
            if (l.buffer) |b| try b.destroy(conn);
            const req = conn.requests();
            try l.viewport.destroy(req);
            try l.role.destroy(req);
            try l.surface.destroy(req);
        }
    };
}
