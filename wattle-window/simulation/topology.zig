const std = @import("std");
const linux = std.os.linux;
const h = @import("harness");
const reactor = @import("reactor.zig");

/// Specialize the topology scenario for one public API.
pub fn Scenario(comptime api: type) type {
    return struct {
        const client = api.client;
        const window = api.Window;
        const wait = client.wait;

        fn pump(d: *window.Display, deadline: u64, control: bool) !?u8 {
            return switch (try reactor.turn(api, api, d, null, deadline, if (control) 0 else -1, false)) {
                .timeout => error.Timeout,
                .control => try h.readByte(),
                .interrupted, .progress => null,
            };
        }

        fn paint(color: u32, frame: window.Frame) !void {
            @memset(frame.pixels, color);
        }

        fn barrier(d: *window.Display) !void {
            try d.barrier();
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (d.sync != null) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
        }

        fn command(d: *window.Display) !u8 {
            const deadline = (try wait.nowNs()) + 15 * std.time.ns_per_s;
            while (true) if (try pump(d, deadline, true)) |ch| return ch;
        }

        const wl = api.protocols.wl;
        const A = "HEADLESS-2";
        const B = "HEADLESS-1";
        const C = "HEADLESS-3";
        const color_top: u32 = 0x002244aa;
        const color_a: u32 = 0x0011cc55;
        const color_b: u32 = 0x00cc9933;
        const layer_extent: window.Extent = .{ .width = 128, .height = 64 };

        fn newLayer(d: *window.Display, target_output: wl.Output, namespace: [:0]const u8) !*window.Surface {
            return window.Surface.create(d, layer_extent, .{ .layer = .{
                .output = target_output,
                .namespace = namespace,
                .level = .overlay,
                .anchor = .{ .top = true, .right = true },
                .exclusive_zone = -1,
                .keyboard = .none,
                .margin = .{ 16, 16, 0, 0 },
            } });
        }

        const Target = struct {
            surface: *window.Surface,
            scale: u32,
            logical: window.Extent,
            color: u32,
        };

        fn settle(d: *window.Display, targets: []const Target) !void {
            const deadline = (try wait.nowNs()) + 5 * std.time.ns_per_s;
            // Drain topology and configure changes before drawing the new
            // expected shape. The caller still owns all paint decisions.
            try barrier(d);
            while (true) {
                var done = true;
                for (targets) |t| {
                    const s = t.surface;
                    if (s.closed) return error.UnexpectedClose;
                    const correct = s.logical != null and std.meta.eql(s.logical.?, t.logical) and s.scale == t.scale;
                    if (correct or s.presents == 0) if (try s.draw(t.color, paint) == .closed) return error.UnexpectedClose;
                    done = done and correct and !s.dirty and s.callback == null and s.last_layout != null and
                        s.frames == s.presents and s.releases == s.presents;
                }
                if (done) return;
                if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            }
        }

        fn describe(s: *window.Surface, name: []const u8) !void {
            const logical = s.logical.?;
            const physical = s.last_layout.?.extent;
            try h.record("role {s} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
                name,           s.surface.stamp, s.scale,      logical.width, logical.height,
                physical.width, physical.height, s.configures, s.presents,    s.frames,
                s.releases,
            });
        }

        fn output(d: *window.Display, name: []const u8) !wl.Output {
            return d.outputNamed(name) orelse error.OutputMissing;
        }

        fn outputReceipt(d: *window.Display) !void {
            try h.record("outputs {d} {d} {d}\n", .{
                if (d.outputNamed(A)) |o| o.stamp else 0,
                if (d.outputNamed(B)) |o| o.stamp else 0,
                if (d.outputNamed(C)) |o| o.stamp else 0,
            });
        }

        fn waitOutput(d: *window.Display, name: []const u8, present: bool) !void {
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while ((d.outputNamed(name) != null) != present) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            try barrier(d);
        }

        fn waitClosed(d: *window.Display, surface: *window.Surface) !void {
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (!surface.closed) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
        }

        fn retire(slot: *?*window.Surface) !void {
            const s = slot.* orelse return;
            slot.* = null;
            try s.destroy();
        }

        fn staleOutput(d: *window.Display, old: wl.Output) !void {
            if (d.conn.requests().versionOf(api.wire.handle(old)) != null) return error.StaleOutputLive;
            if (newLayer(d, old, "stale-output")) |s| {
                try s.destroy();
                return error.StaleOutputAccepted;
            } else |err| if (err != error.InvalidOutput) return err;
        }

        /// Execute the finite private topology scenario.
        pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
            if (args.len != 0) return error.InvalidArgument;
            var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
            var domain = client.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            try h.stage("cold", &tracker, 0);
            if (try h.readByte() != 's') return error.Command;
            const d = try window.Display.open(tracker.allocator(), &domain, init.environ_map, .{
                .surfaces = 3,
                .buffers_per_surface = 3,
                .max_side = 8192,
                .max_buffer_bytes = 64 * 1024 * 1024,
                .mapped_bytes = 128 * 1024 * 1024,
            });
            var alive = true;
            defer if (alive) d.destroy() catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const deadline = (try wait.nowNs()) + 3 * std.time.ns_per_s;
            while (!d.ready()) if (try pump(d, deadline, false) != null) return error.UnexpectedControl;
            const original_a = try output(d, A);
            const original_b = try output(d, B);
            var top: ?*window.Surface = try window.Surface.create(d, .{ .width = 640, .height = 480 }, .{ .toplevel = .{ .title = "Wattle mixed topology", .app_id = "wattle-mixed-topology" } });
            defer retire(&top) catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            var layer_a: ?*window.Surface = try newLayer(d, original_a, "topology-a");
            defer retire(&layer_a) catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            var layer_b: ?*window.Surface = try newLayer(d, original_b, "topology-b");
            defer retire(&layer_b) catch |err| std.debug.panic("sim owner retirement: {t}", .{err});
            const top_stamp = top.?.surface.stamp;
            const layer_a_stamp = layer_a.?.surface.stamp;
            const original_b_layer = layer_b.?.surface.stamp;
            var new_b: ?wl.Output = null;
            var new_c: ?wl.Output = null;
            const steps = "s d m a o e t h n r l q";
            var iter = std.mem.tokenizeScalar(u8, steps, ' ');
            var stage: usize = 0;
            while (iter.next()) |step| : (stage += 1) {
                const ch = step[0];
                const cpu = try h.clock(.PROCESS_CPUTIME_ID);
                if (stage != 0 and ch != 'h') {
                    if (try command(d) != ch) return error.Command;
                }
                const wall = try wait.nowNs();
                switch (ch) {
                    'o' => {
                        try waitOutput(d, B, false);
                        try waitClosed(d, layer_b.?);
                        try staleOutput(d, original_b);
                        try retire(&layer_b);
                    },
                    'e' => {
                        try waitOutput(d, B, true);
                        new_b = try output(d, B);
                        if (new_b.?.stamp == original_b.stamp) return error.OutputOccurrenceReused;
                        try staleOutput(d, original_b);
                        layer_b = try newLayer(d, new_b.?, "topology-b-restored");
                        if (layer_b.?.surface.stamp == original_b_layer) return error.SurfaceOccurrenceReused;
                    },
                    'h' => {
                        try waitOutput(d, A, false);
                        try waitClosed(d, layer_a.?);
                        try staleOutput(d, original_a);
                        const closing = layer_a.?;
                        try h.record("closed-pending {d} {d} {d}\n", .{ closing.presents, closing.frames, closing.releases });
                        try retire(&layer_a);
                    },
                    'n' => {
                        try waitOutput(d, C, true);
                        new_c = try output(d, C);
                        if (new_c.?.stamp == original_a.stamp or new_c.?.stamp == original_b.stamp) return error.OutputOccurrenceReused;
                        try staleOutput(d, original_a);
                        layer_a = try newLayer(d, new_c.?, "topology-c");
                        if (layer_a.?.surface.stamp == layer_a_stamp) return error.SurfaceOccurrenceReused;
                    },
                    'r' => try retire(&layer_a),
                    'l' => try retire(&layer_b),
                    'q' => try retire(&top),
                    else => {},
                }
                var targets: [3]Target = undefined;
                var count: usize = 0;
                const top_on_b = ch == 'm' or stage >= 6;
                if (top) |s| {
                    if (s.surface.stamp != top_stamp) return error.ToplevelRecreated;
                    targets[count] = .{ .surface = s, .scale = if (top_on_b) 210 else 120, .logical = if (top_on_b) .{ .width = 1024, .height = 640 } else .{ .width = 1280, .height = 720 }, .color = color_top };
                    count += 1;
                }
                if (layer_a) |s| {
                    targets[count] = .{ .surface = s, .scale = 120, .logical = layer_extent, .color = color_a };
                    count += 1;
                }
                if (layer_b) |s| {
                    targets[count] = .{ .surface = s, .scale = if (ch == 's') 180 else 210, .logical = layer_extent, .color = color_b };
                    count += 1;
                }
                try settle(d, targets[0..count]);
                // Check the stage after another fence, so delayed bound output
                // metadata and role configures have a chance to be delivered.
                try settle(d, targets[0..count]);
                if (top) |s| try describe(s, "top");
                if (layer_a) |s| try describe(s, "a");
                if (layer_b) |s| try describe(s, "b");
                try outputReceipt(d);
                try h.stage("sample", &tracker, d.mapped_bytes);
                try h.record("stage {d} {c} {d} {d} {d} {d}\n", .{ stage, ch, (try h.clock(.PROCESS_CPUTIME_ID)) - cpu, (try wait.nowNs()) - wall, d.mapped_bytes, d.peak_mapped_bytes });
                if (ch == 't') {
                    // Queue one actual repaint and leave its local frame/release
                    // ownership outstanding while the controller destroys A.
                    if (try command(d) != 'p') return error.Command;
                    const a = layer_a.?;
                    a.invalidate();
                    if (try a.draw(color_a, paint) != .presented) return error.ArmFailed;
                    switch (try d.flushSome()) {
                        .transferred, .idle => {},
                        .blocked, .interrupted => return error.ArmedPublicationBlocked,
                    }
                    if (a.callback == null) return error.ArmFailed;
                    var busy: usize = 0;
                    for (a.buffers) |buffer| busy += @intFromBool(buffer.busy);
                    if (busy == 0) return error.ArmFailed;
                    try h.record("armed {d} {d} {d}\n", .{ a.surface.stamp, a.callback.?.stamp, busy });
                    // Do not dispatch between the armed receipt and topology
                    // change. The controller sends the next 'h' command only
                    // after the actual backend removal. This proves local
                    // outstanding ownership, not a forced compositor event order.
                    if (try h.readByte() != 'h') return error.Command;
                    // The next stage consumes the already acknowledged removal.
                }
            }
            if (d.mapped_bytes != 0) return error.MappingLeak;
            if (@hasDecl(client.Owner, "leaseStats")) {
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
