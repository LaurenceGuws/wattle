//! Opt-in, independent SHM lifecycle proof. Requests are the small fixed
//! subset below from wayland.xml and xdg-shell.xml, not vendor bindings.
//! It never discovers a desktop: only the supplied disposable socket is read.
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const wire = @import("wayland_wire.zig");
const socket = @import("wayland_socket.zig");

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const display = 1;
const registry = 2;
const registry_barrier = 3;
const compositor = 4;
const shm = 5;
const wm_base = 6;
const surface = 7;
const xdg_surface = 8;
const toplevel = 9;
const pool = 10;
const buffer = 11;
const frame_callback = 12;
const teardown_barrier = 13;

const width = 64;
const height = 48;
const format_xrgb8888 = 1;

const Fixture = struct {
    rx: socket.Receive,
    compositor_name: ?u32 = null,
    shm_name: ?u32 = null,
    wm_name: ?u32 = null,
    callback_done: bool = false,
    released: bool = false,
    xrgb: bool = false,
    configures: usize = 0,
    barriers: u2 = 0,
    destroyed: std.StaticBitSet(14) = .empty,

    fn wait(self: *Fixture, events: i16) !void {
        var fds: [1]linux.pollfd = .{.{ .fd = self.rx.socket, .events = events, .revents = 0 }};
        const result = linux.poll(&fds, fds.len, 750);
        if (linux.errno(result) != .SUCCESS or result != 1 or fds[0].revents & events == 0)
            return error.FixtureSocketNotReady;
    }

    fn send(self: *Fixture, bytes: []const u8, descriptors: []const linux.fd_t) !void {
        var tx = try socket.Send.init(bytes, descriptors);
        for (0..16) |_| {
            if (tx.complete()) return;
            if (try tx.advance(self.rx.socket) == 0) try self.wait(linux.POLL.OUT);
        }
        if (!tx.complete()) return error.FixtureShortWrite;
    }

    fn request(self: *Fixture, object: u32, opcode: u16, words: []const u32, descriptors: []const linux.fd_t) !void {
        var storage: [64]u8 = undefined;
        var request_bytes = try wire.Builder.init(&storage, object, opcode);
        for (words) |word| try request_bytes.word(word);
        try self.send(request_bytes.finish(), descriptors);
    }

    fn bind(self: *Fixture, name: u32, interface: []const u8, id: u32) !void {
        var storage: [64]u8 = undefined;
        var request_bytes = try wire.Builder.init(&storage, registry, 0);
        try request_bytes.word(name);
        try request_bytes.string(interface);
        try request_bytes.word(1);
        try request_bytes.word(id);
        try self.send(request_bytes.finish(), &.{});
    }

    fn next(self: *Fixture) !wire.Message {
        for (0..16) |_| {
            if (try self.rx.take(&.{})) |event| return event;
            switch (try self.rx.advance()) {
                .progress => {},
                .blocked => try self.wait(linux.POLL.IN),
                .closed => return error.FixtureDisconnected,
            }
        }
        return error.FixtureIncompleteFrame;
    }

    const Stage = enum { registry, configure, frame, release, teardown };

    fn ready(self: Fixture, stage: Stage) bool {
        return switch (stage) {
            .registry => self.barriers & 1 != 0 and self.destroyed.isSet(registry_barrier),
            .configure => self.configures != 0 and self.xrgb,
            .frame => self.callback_done and self.destroyed.isSet(frame_callback),
            .release => self.released,
            .teardown => self.barriers & 2 != 0 and self.destroyed.isSet(teardown_barrier),
        };
    }

    fn until(self: *Fixture, stage: Stage) !void {
        for (0..128) |_| {
            if (self.ready(stage)) return;
            const event = try self.next();
            var body: wire.Reader = .{ .bytes = event.payload };
            switch (event.object) {
                display => switch (event.opcode) {
                    0 => return error.FixtureProtocolError,
                    1 => {
                        const id = try body.word();
                        try testing.expect(body.exhausted() and id < 14 and id > 1);
                        try testing.expect(!self.destroyed.isSet(id));
                        self.destroyed.set(id);
                    },
                    else => return error.FixtureUnknownEvent,
                },
                registry => {
                    if (event.opcode != 0) continue;
                    const name = try body.word();
                    const interface = (try body.string()) orelse return error.FixtureBadGlobal;
                    const version = try body.word();
                    try testing.expect(body.exhausted() and version != 0);
                    if (std.mem.eql(u8, interface, "wl_compositor")) self.compositor_name = name;
                    if (std.mem.eql(u8, interface, "wl_shm")) self.shm_name = name;
                    if (std.mem.eql(u8, interface, "xdg_wm_base")) self.wm_name = name;
                },
                registry_barrier, teardown_barrier, frame_callback => {
                    try testing.expect(event.opcode == 0 and event.payload.len == 4);
                    if (event.object == frame_callback) {
                        self.callback_done = true;
                    } else {
                        self.barriers |= if (event.object == registry_barrier) 1 else 2;
                    }
                },
                shm => {
                    try testing.expectEqual(@as(u16, 0), event.opcode);
                    self.xrgb = (try body.word()) == format_xrgb8888 or self.xrgb;
                    try testing.expect(body.exhausted());
                },
                wm_base => {
                    try testing.expectEqual(@as(u16, 0), event.opcode); // ping
                    const serial = try body.word();
                    try testing.expect(body.exhausted());
                    try self.request(wm_base, 3, &.{serial}, &.{}); // pong
                },
                xdg_surface => {
                    try testing.expectEqual(@as(u16, 0), event.opcode);
                    const serial = try body.word();
                    try testing.expect(body.exhausted());
                    try self.request(xdg_surface, 4, &.{serial}, &.{}); // ack_configure
                    self.configures += 1;
                },
                buffer => {
                    try testing.expect(event.opcode == 0 and body.exhausted());
                    self.released = true;
                },
                toplevel => if (event.opcode == 1) return error.FixtureWindowClosed,
                surface => {},
                else => return error.FixtureUnknownEvent,
            }
        }
        if (!self.ready(stage)) return error.FixtureEventBudget;
    }
};

fn close(fd: linux.fd_t) void {
    // zig-audit: acknowledge discard
    // reason: Linux retires the descriptor even when close reports EINTR.
    _ = linux.close(fd);
}

test "owned client configures, presents and retires a real SHM buffer on the private compositor" {
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    const path = std.mem.span(getenv("WATTLE_SHM_PROOF_SOCKET") orelse return error.SkipZigTest);
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(testing.io);
    var fixture: Fixture = .{ .rx = socket.Receive.init(stream.socket.handle) };
    defer fixture.rx.deinit();

    try fixture.request(display, 1, &.{registry}, &.{}); // get_registry
    try fixture.request(display, 0, &.{registry_barrier}, &.{}); // sync
    try fixture.until(.registry);
    try fixture.bind(fixture.compositor_name orelse return error.MissingCompositor, "wl_compositor", compositor);
    try fixture.bind(fixture.shm_name orelse return error.MissingShm, "wl_shm", shm);
    try fixture.bind(fixture.wm_name orelse return error.MissingXdgShell, "xdg_wm_base", wm_base);

    try fixture.request(compositor, 0, &.{surface}, &.{}); // create_surface
    try fixture.request(wm_base, 2, &.{ xdg_surface, surface }, &.{}); // get_xdg_surface
    try fixture.request(xdg_surface, 1, &.{toplevel}, &.{}); // get_toplevel
    try fixture.request(surface, 6, &.{}, &.{}); // initial bufferless commit
    try fixture.until(.configure);

    {
        const size = width * height * @sizeOf(u32);
        const rc = linux.memfd_create("wattle-shm-proof", linux.MFD.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.FixtureMemfd;
        const fd: linux.fd_t = @intCast(rc);
        defer close(fd);
        if (linux.errno(linux.ftruncate(fd, size)) != .SUCCESS) return error.FixtureTruncate;
        const pixel_words: [width * height]u32 = @splat(0xff26b879);
        const contents = std.mem.asBytes(&pixel_words);
        if (linux.write(fd, contents.ptr, contents.len) != contents.len) return error.FixturePixelWrite;
        try fixture.request(shm, 0, &.{ pool, size }, &.{fd}); // create_pool
        try fixture.request(pool, 0, &.{ buffer, 0, width, height, width * @sizeOf(u32), format_xrgb8888 }, &.{}); // create_buffer
        try fixture.request(pool, 1, &.{}, &.{}); // the buffer keeps its backing
    }

    try fixture.request(surface, 3, &.{frame_callback}, &.{}); // frame
    try fixture.request(surface, 1, &.{ buffer, 0, 0 }, &.{}); // attach
    try fixture.request(surface, 2, &.{ 0, 0, width, height }, &.{}); // damage
    try fixture.request(surface, 6, &.{}, &.{}); // commit
    try fixture.until(.frame);

    try fixture.request(surface, 1, &.{ 0, 0, 0 }, &.{}); // detach
    try fixture.request(surface, 6, &.{}, &.{}); // commit unmap
    try fixture.until(.release);
    try fixture.request(buffer, 0, &.{}, &.{}); // destroy buffer
    try fixture.request(toplevel, 0, &.{}, &.{}); // destroy toplevel
    try fixture.request(xdg_surface, 0, &.{}, &.{}); // destroy role
    try fixture.request(surface, 0, &.{}, &.{}); // destroy surface
    try fixture.request(display, 0, &.{teardown_barrier}, &.{}); // sync
    try fixture.until(.teardown);
    for ([_]u32{ pool, buffer, toplevel, xdg_surface, surface }) |id| {
        try testing.expect(fixture.destroyed.isSet(id));
    }
}
