//! Matched transport benchmark. The two builds differ only in selected API.
const std = @import("std");
const linux = std.os.linux;
const api = @import("bench-api");
const client = api.client;
const wl = api.protocols.wl;
const zwlr = api.protocols.zwlr;
const wire = api.wire;
const h = @import("harness");
const resources = @import("resources");
const wait = api.wait;

const Work = enum {
    single,
    batch,
    region,
    fd_duplicate,
    fd_move,

    fn rounds(w: Work) usize {
        return switch (w) {
            .single => 2000,
            .batch, .region => 400,
            .fd_duplicate, .fd_move => 300,
        };
    }
    fn units(w: Work) usize {
        return switch (w) {
            .single => 1,
            .batch, .region => 64,
            .fd_duplicate, .fd_move => 24,
        };
    }
    fn fdWork(w: Work) bool {
        return w == .fd_duplicate or w == .fd_move;
    }
};

const Caller = struct {
    domain: api.Domain = api.Domain.init(1),
    owner: client.Owner = .{},
    conn: *client.Connection = undefined,
    compositor: ?wl.Compositor = null,
    shm: ?wl.Shm = null,
    shell: ?zwlr.LayerShellV1 = null,
    globals: u32 = 0,
    formats: u32 = 0,
    callbacks: u64 = 0,
    regions: u64 = 0,
    pools: u64 = 0,
    moves: u64 = 0,
    expected: [64]wl.Callback = undefined,
    count: usize = 0,
    delivered: usize = 0,

    fn onGlobal(s: *Caller, c: *client.Connection, registry: wl.Registry, event: wl.Registry.Event) !void {
        switch (event) {
            .global => |g| {
                s.globals += 1;
                if (std.mem.eql(u8, g.interface, "wl_compositor")) {
                    if (s.compositor != null or g.version < 4) return error.Compositor;
                    s.compositor = try registry.bind(c.requests(), g.name, wl.Compositor, 4);
                } else if (std.mem.eql(u8, g.interface, "wl_shm")) {
                    if (s.shm != null) return error.Shm;
                    s.shm = try registry.bind(c.requests(), g.name, wl.Shm, 1);
                    try c.setListener(s.shm.?, s, onFormat);
                } else if (std.mem.eql(u8, g.interface, "zwlr_layer_shell_v1")) {
                    if (s.shell != null) return error.LayerShell;
                    s.shell = try registry.bind(c.requests(), g.name, zwlr.LayerShellV1, 1);
                }
            },
            .global_remove => return error.GlobalRemoved,
        }
    }
    fn onFormat(s: *Caller, _: *client.Connection, _: wl.Shm, _: wl.Shm.Event) void {
        s.formats += 1;
    }
    fn onSync(s: *Caller, _: *client.Connection, cb: wl.Callback, _: wl.Callback.Event) !void {
        if (s.delivered >= s.count or !std.meta.eql(s.expected[s.delivered], cb)) return error.CallbackOrder;
        s.delivered += 1;
        s.callbacks += 1;
    }

    fn open(s: *Caller, allocator: std.mem.Allocator, env: *std.process.Environ.Map) !void {
        s.conn = try s.owner.connect(&s.domain, allocator, env, .{});
        errdefer s.owner.close() catch |err| std.debug.panic("benchmark constructor rollback: {t}", .{err});
        const req = s.conn.requests();
        const registry = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
        try s.conn.setListener(registry, s, onGlobal);
        try s.sync(1);
        if (s.compositor == null or s.shm == null or s.shell == null) return error.Globals;
        try s.sync(1);
        if (s.formats == 0) return error.Formats;
    }
    fn pump(s: *Caller, deadline: u64) !void {
        if (try wait.nowNs() >= deadline) return error.Timeout;
        if (try s.conn.dispatchPending() != 0) return;
        switch (try s.conn.flushSome()) {
            .idle, .transferred, .blocked, .interrupted => {},
        }
        var interest = try s.owner.interest();
        var pending = true;
        defer if (pending) s.owner.cancel(interest) catch |err| std.debug.panic("benchmark lease retirement: {t}", .{err});
        var fds = [_]linux.pollfd{interest.poll};
        switch (try wait.until(&fds, deadline)) {
            .timeout => return error.Timeout,
            .interrupted => return,
            .ready => {},
        }
        interest.poll.revents = fds[0].revents;
        pending = false;
        if (comptime @hasDecl(client.Owner, "leaseStats")) {
            try s.owner.advance(interest);
        } else {
            // zig-audit: acknowledge discard
            // reason: Ordered callback identities witness completed work; native turn progress counters are not a second completion oracle.
            _ = try s.owner.advance(interest);
        }
    }
    fn sync(s: *Caller, n: usize) !void {
        if (s.delivered != s.count or n == 0 or n > s.expected.len) return error.CallbackAdmission;
        s.count = n;
        s.delivered = 0;
        const req = s.conn.requests();
        for (s.expected[0..n]) |*slot| {
            slot.* = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).sync(req);
            try s.conn.setListener(slot.*, s, onSync);
        }
        const deadline = (try wait.nowNs()) + 2 * std.time.ns_per_s;
        while (s.delivered != n) try s.pump(deadline);
    }
    fn region(s: *Caller) !void {
        const req = s.conn.requests();
        const reg = try s.compositor.?.createRegion(req);
        try reg.add(req, 0, 0, 64, 32);
        try reg.destroy(req);
        s.regions += 1;
    }
    fn pool(s: *Caller, source: wire.SendFd) !void {
        const req = s.conn.requests();
        const p = try s.shm.?.createPool(req, source, 4096);
        const buffer = try p.createBuffer(req, 0, 16, 16, 64, .xrgb8888);
        try p.destroy(req);
        try buffer.destroy(req);
        s.pools += 1;
    }
    fn batch(s: *Caller, work: Work, fd: wire.Fd) !void {
        switch (work) {
            .single => try s.sync(1),
            .batch => try s.sync(64),
            .region => {
                for (0..work.units()) |_| try s.region();
                try s.sync(1);
            },
            .fd_duplicate => {
                for (0..work.units()) |_| try s.pool(.{ .duplicate = fd });
                try s.sync(1);
            },
            .fd_move => {
                for (0..work.units()) |_| {
                    // Both callers create exactly one fresh CLOEXEC owning
                    // slot. Native may transfer it directly; C may duplicate
                    // internally, but both must consume this same source.
                    const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
                    if (linux.errno(rc) != .SUCCESS) return error.Duplicate;
                    var source: wire.Fd = @intCast(rc);
                    defer if (source >= 0) resources.closeOwned(source);
                    try s.pool(.{ .move = &source });
                    if (source != -1) return error.MoveNotConsumed;
                    s.moves += 1;
                }
                try s.sync(1);
            },
        }
    }
};

fn marker() !wire.Fd {
    const rc = linux.memfd_create("wattle-bench-source", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.Memfd;
    const fd: wire.Fd = @intCast(rc);
    errdefer resources.closeOwned(fd);
    if (linux.errno(linux.ftruncate(fd, 4096)) != .SUCCESS) return error.Truncate;
    if (linux.pwrite(fd, "Q", 1, 0) != 1) return error.Marker;
    return fd;
}
fn checkMarker(fd: wire.Fd) !void {
    if (fd < 0) return;
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS or flags & linux.FD_CLOEXEC == 0) return error.SourceRetired;
    var byte: [1]u8 = undefined;
    if (linux.pread(fd, &byte, 1, 0) != 1 or byte[0] != 'Q') return error.SourceChanged;
}
fn command(expected: u8) !void {
    if (try h.readByte() != expected) return error.Command;
}

/// Run one matched transport workload under an explicit private fixture.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.WorkloadRequired;
    const work = std.meta.stringToEnum(Work, args[1]) orelse return error.InvalidWorkload;
    try @import("private.zig").requirePrivate(init.environ_map);
    var tracker: h.Tracker = .{ .backing = std.heap.c_allocator };
    var caller: Caller = .{};
    defer caller.domain.deinit() catch |err| std.debug.panic("benchmark domain retirement: {t}", .{err});
    try h.stage("cold", &tracker, 0);
    try command('s');
    const open_wall = try h.clock(.MONOTONIC);
    const open_cpu = try h.clock(.PROCESS_CPUTIME_ID);
    try caller.open(tracker.allocator(), init.environ_map);
    var live = true;
    defer if (live) caller.owner.close() catch |err| std.debug.panic("benchmark owner retirement: {t}", .{err});
    try h.record("discovery {d} {d} {d} {d}\n", .{ caller.globals, caller.formats, (try h.clock(.PROCESS_CPUTIME_ID)) - open_cpu, (try h.clock(.MONOTONIC)) - open_wall });
    var fd = if (work.fdWork()) try marker() else -1;
    defer if (fd >= 0) resources.closeOwned(fd);
    try h.stage("ready", &tracker, 0);
    try command('w');
    for (0..20) |_| try caller.batch(work, fd);
    try checkMarker(fd);
    try h.stage("warm", &tracker, 0);
    try command('r');
    const cb0 = caller.callbacks;
    const region0 = caller.regions;
    const pool0 = caller.pools;
    const move0 = caller.moves;
    const wall = try h.clock(.MONOTONIC);
    const cpu = try h.clock(.PROCESS_CPUTIME_ID);
    for (0..work.rounds()) |_| try caller.batch(work, fd);
    const cpu_ns = (try h.clock(.PROCESS_CPUTIME_ID)) - cpu;
    const wall_ns = (try h.clock(.MONOTONIC)) - wall;
    try checkMarker(fd);
    const callbacks = caller.callbacks - cb0;
    const regions = caller.regions - region0;
    const pools = caller.pools - pool0;
    const moves = caller.moves - move0;
    const units = work.rounds() * work.units();
    if (callbacks != (if (work == .batch) units else work.rounds()) or regions != (if (work == .region) units else 0) or pools != (if (work.fdWork()) units else 0) or moves != (if (work == .fd_move) units else 0)) return error.WorkloadMismatch;
    try h.record("timing {d} {d} {d} {d} {d} {d} {d} {d}\n", .{ work.rounds(), work.units(), cpu_ns, wall_ns, callbacks, regions, pools, moves });
    if (comptime @hasDecl(client.Owner, "leaseStats")) {
        const stats = try caller.owner.leaseStats();
        if (stats.prepared != stats.completed + stats.cancelled) return error.LeaseLeak;
        try h.record("leases {d} {d} {d} {d}\n", .{ stats.prepared, stats.completed, stats.cancelled, stats.blocked });
    } else try h.record("leases 0 0 0 0\n", .{});
    try h.stage("post", &tracker, 0);
    try command('d');
    try caller.owner.close();
    live = false;
    if (fd >= 0) resources.closeOwned(fd);
    fd = -1;
    if (tracker.live != 0 or tracker.allocations != tracker.frees or caller.domain.count != 0) return error.Retirement;
    try h.stage("released", &tracker, 0);
    try command('q');
}
