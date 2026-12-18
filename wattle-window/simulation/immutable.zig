//! Finite immutable presentation caller. No product image/rotation policy.
const std = @import("std");
const h = @import("harness");
const reactor = @import("reactor.zig");

/// Exercise exactly the same immutable caller on either public CPU API.
pub fn Scenario(comptime api: type) type {
    return struct {
        const Display = api.Window.Display;
        const Extent = api.geometry.Extent;
        const Layer = api.LayerSurface;
        const Buffer = api.StaticBuffer;
        const wl = api.protocols.wl;
        const zwlr = api.protocols.zwlr;
        const client = api.client;
        const color_a: u32 = 0x0014325a;
        const color_b: u32 = 0x00461e82;
        const a_extent: Extent = .{ .width = 1280, .height = 720 };
        const b_logical: Extent = .{ .width = 1024, .height = 640 };
        const b_initial: Extent = .{ .width = 1536, .height = 960 };
        const b_changed: Extent = .{ .width = 1792, .height = 1120 };
        const budget = 16 * 1024 * 1024;

        const Slot = struct {
            layer: ?Layer = null,
            output: ?wl.Output = null,
            closed: bool = false,
            configures: u32 = 0,
            publishes: u32 = 0,
            color: u32 = 0,

            fn event(slot: *Slot, conn: *client.Connection, role: zwlr.LayerSurfaceV1, e: zwlr.LayerSurfaceV1.Event) !void {
                const l = if (slot.layer) |*value| value else return error.MissingRole;
                if (!std.meta.eql(l.role, role)) return error.WrongRole;
                switch (e) {
                    .configure => |c| {
                        try l.acknowledge(conn, role, c.serial, c.width, c.height);
                        slot.configures += 1;
                    },
                    .closed => slot.closed = true,
                }
            }

            fn create(slot: *Slot, d: *Display, out: wl.Output) !void {
                if (slot.layer != null or slot.output != null) return error.RoleLive;
                slot.* = .{ .output = out };
                slot.layer = try Layer.create(d.conn, d.compositor.?, d.layers orelse return error.LayerShellMissing, d.viewporter orelse return error.ViewporterMissing, out, .background, "wattle-immutable-sim");
                d.conn.setListener(slot.layer.?.role, slot, event) catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
            }

            fn retire(slot: *Slot, d: *Display) !void {
                const l = slot.layer orelse return error.MissingRole;
                slot.* = .{};
                try l.destroy(d.conn);
            }

            fn publish(slot: *Slot, d: *Display, io: std.Io, allocator: std.mem.Allocator, logical: Extent, physical: Extent, color: u32) !void {
                if (slot.closed) return error.UnexpectedClosed;
                const l = if (slot.layer) |*value| value else return error.MissingRole;
                const layout = try physical.layout(4096, budget);
                const pixels = try allocator.alloc(u32, layout.bytes / @sizeOf(u32));
                defer allocator.free(pixels);
                @memset(pixels, color);
                var candidate: ?Buffer = try Buffer.prepare(d.conn, d.shm.?, io, physical, budget, std.mem.sliceAsBytes(pixels));
                errdefer if (candidate) |b| {
                    if (d.conn.failure() == null) b.destroy(d.conn) catch |err| std.log.err("sim candidate retirement: {t}", .{err});
                };
                const previous = if (l.buffer) |b| b.object.stamp else 0;
                try l.publish(d.conn, &candidate, logical);
                if (candidate != null or l.buffer.?.object.stamp == previous) return error.PublicationIdentity;
                slot.publishes += 1;
                slot.color = color;
            }

            fn describe(slot: Slot, name: []const u8) !void {
                const l = slot.layer orelse return error.MissingRole;
                const configured = l.configured orelse return error.NotConfigured;
                const buffer = l.buffer orelse return error.NotPublished;
                if (slot.closed) return error.UnexpectedClosed;
                try h.record("immutable {s} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{ name, slot.output.?.stamp, l.role.stamp, buffer.object.stamp, configured.width, configured.height, buffer.layout.extent.width, buffer.layout.extent.height, slot.configures, slot.publishes, slot.color });
            }
        };

        fn pump(d: *Display, deadline: u64, control: bool) !?u8 {
            return switch (try reactor.turn(api, api, d, null, deadline, if (control) 0 else -1, false)) {
                .timeout => error.Timeout,
                .control => try h.readByte(),
                .interrupted, .progress => null,
            };
        }
        fn barrier(d: *Display) !void {
            try d.barrier();
            const deadline = (try api.wait.nowNs()) + 3 * std.time.ns_per_s;
            while (d.sync != null) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
        }
        fn command(d: *Display) !u8 {
            const deadline = (try api.wait.nowNs()) + 15 * std.time.ns_per_s;
            while (true) if (try pump(d, deadline, true)) |ch| return ch;
        }
        fn waitConfigured(d: *Display, slot: *const Slot, expected: Extent) !void {
            const deadline = (try api.wait.nowNs()) + 3 * std.time.ns_per_s;
            while (true) {
                if (slot.closed) return error.UnexpectedClosed;
                if (slot.layer.?.configured) |e| if (std.meta.eql(e, expected)) return;
                if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            }
        }
        fn waitOutput(d: *Display, name: []const u8, present: bool) !void {
            const deadline = (try api.wait.nowNs()) + 3 * std.time.ns_per_s;
            while ((d.outputNamed(name) != null) != present) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            try barrier(d);
        }
        fn removed(d: *Display, slot: *Slot, name: []const u8) !void {
            try waitOutput(d, name, false);
            const deadline = (try api.wait.nowNs()) + 3 * std.time.ns_per_s;
            while (!slot.closed) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            const old = slot.output.?;
            if (d.conn.requests().versionOf(api.wire.handle(old)) != null) return error.StaleOutputLive;
            try slot.retire(d);
        }

        /// Execute a bounded scripted scenario against the private compositor.
        pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
            if (args.len != 0) return error.InvalidArgument;
            var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
            var domain = api.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("immutable sim domain retirement: {t}", .{err});
            try h.stage("cold", &tracker, 0);
            if (try h.readByte() != 's') return error.Command;
            const allocator = tracker.allocator();
            const d = try Display.open(allocator, &domain, init.environ_map, .{ .surfaces = 1, .buffers_per_surface = 1, .max_side = 4096, .max_buffer_bytes = budget, .mapped_bytes = budget });
            var alive = true;
            // The connection is the final owner of failed/abandoned roles.
            // Do not attempt additional wire cleanup after a terminal error.
            defer if (alive) d.destroy() catch |err| std.debug.panic("immutable sim display retirement: {t}", .{err});
            const deadline = (try api.wait.nowNs()) + 3 * std.time.ns_per_s;
            while (!d.ready()) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            var a: Slot = .{};
            var b: Slot = .{};
            const original_a = d.outputNamed("HEADLESS-2") orelse return error.MissingOutput;
            const original_b = d.outputNamed("HEADLESS-1") orelse return error.MissingOutput;
            try a.create(d, original_a);
            try b.create(d, original_b);
            try waitConfigured(d, &a, a_extent);
            try waitConfigured(d, &b, b_logical);
            var color = color_a;
            var b_physical = b_initial;
            var a_name: []const u8 = "HEADLESS-2";
            const steps = "srrcrrrudoehnq";
            var stage: usize = 0;
            for (steps) |ch| {
                if (ch == ' ') continue;
                if (stage != 0 and try command(d) != ch) return error.Command;
                const cpu = try h.clock(.PROCESS_CPUTIME_ID);
                switch (ch) {
                    's', 'r' => {
                        if (ch == 'r') color = if (color == color_a) color_b else color_a;
                        try a.publish(d, init.io, allocator, a_extent, a_extent, color);
                        try b.publish(d, init.io, allocator, b_logical, b_physical, color);
                    },
                    'c', 'u' => {}, // unrelated occlusion/reveal, no publication
                    'd' => {
                        try barrier(d);
                        try waitConfigured(d, &b, b_logical);
                        b_physical = b_changed;
                        try b.publish(d, init.io, allocator, b_logical, b_physical, color);
                    },
                    'o' => try removed(d, &b, "HEADLESS-1"),
                    'e' => {
                        try waitOutput(d, "HEADLESS-1", true);
                        const out = d.outputNamed("HEADLESS-1").?;
                        if (out.stamp == original_b.stamp) return error.StaleOutputReused;
                        try b.create(d, out);
                        try waitConfigured(d, &b, b_logical);
                        try b.publish(d, init.io, allocator, b_logical, b_physical, color);
                    },
                    'h' => try removed(d, &a, "HEADLESS-2"),
                    'n' => {
                        a_name = "HEADLESS-3";
                        try waitOutput(d, a_name, true);
                        const out = d.outputNamed(a_name).?;
                        if (out.stamp == original_a.stamp) return error.StaleOutputReused;
                        try a.create(d, out);
                        try waitConfigured(d, &a, a_extent);
                        try a.publish(d, init.io, allocator, a_extent, a_extent, color);
                    },
                    'q' => {
                        try a.retire(d);
                        try b.retire(d);
                    },
                    else => return error.Command,
                }
                try barrier(d);
                if (a.layer != null) try a.describe(a_name);
                if (b.layer != null) try b.describe("HEADLESS-1");
                try h.record("immutable-stage {d} {c} {d} {d} {d}\n", .{ stage, ch, @as(u8, @intFromBool(a.layer != null)) + @as(u8, @intFromBool(b.layer != null)), (try h.clock(.PROCESS_CPUTIME_ID)) - cpu, d.mapped_bytes });
                try h.stage("sample", &tracker, d.mapped_bytes);
                stage += 1;
            }
            // Keep the connected final snapshot alive until the independent
            // controller has captured the empty outputs and FD table.
            if (try command(d) != 'd') return error.Command;
            if (d.mapped_bytes != 0 or d.peak_mapped_bytes != 0) return error.ImmutableMapping;
            if (comptime @hasDecl(client.Owner, "leaseStats")) {
                const stats = try d.owner.leaseStats();
                if (stats.prepared != stats.completed + stats.cancelled) return error.PreparedReadLeak;
                try h.record("leases {d} {d} {d} {d}\n", .{ stats.prepared, stats.completed, stats.cancelled, stats.blocked });
            } else try h.record("leases 0 0 0 0\n", .{});
            try d.destroy();
            alive = false;
            if (tracker.live != 0 or tracker.allocations != tracker.frees or domain.count != 0) return error.AllocationLeak;
            try h.stage("released", &tracker, 0);
            if (try h.readByte() != 'x') return error.Command;
        }
    };
}
