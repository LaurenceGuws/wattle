//! Opt-in SHM and clipboard proofs. The small request set below comes
//! from the protocol XML, not vendor bindings.
//! It never discovers a desktop: only the supplied disposable socket is read.
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const wire = @import("wayland_wire.zig");
const socket = @import("wayland_socket.zig");
const objects = @import("wayland_objects.zig");
const Handle = objects.Handle;
const Interface = objects.Interface;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

// Version-1 event signatures used by this proof.
const display = objects.Table.display;
const registry_type: Interface = .{ .name = "wl_registry", .events = &.{ .{}, .{} } };
const callback_type: Interface = .{ .name = "wl_callback", .events = &.{.{ .destructor = true, .payload_size = 4 }} };
const compositor_type: Interface = .{ .name = "wl_compositor", .events = &.{} };
const shm_type: Interface = .{ .name = "wl_shm", .events = &.{.{ .payload_size = 4 }} };
const wm_type: Interface = .{ .name = "xdg_wm_base", .events = &.{.{ .payload_size = 4 }} };
const surface_type: Interface = .{ .name = "wl_surface", .events = &.{ .{}, .{} } };
const xdg_surface_type: Interface = .{ .name = "xdg_surface", .events = &.{.{ .payload_size = 4 }} };
const toplevel_type: Interface = .{ .name = "xdg_toplevel", .events = &.{ .{}, .{} } };
const pool_type: Interface = .{ .name = "wl_shm_pool", .events = &.{} };
const buffer_type: Interface = .{ .name = "wl_buffer", .events = &.{.{ .payload_size = 0 }} };

const seat_type: Interface = .{ .name = "wl_seat", .events = &.{.{ .payload_size = 4 }} };
const manager_type: Interface = .{ .name = "ext_data_control_manager_v1", .events = &.{} };
const offer_type: Interface = .{ .name = "ext_data_control_offer_v1", .events = &.{.{}} };
const device_type: Interface = .{ .name = "ext_data_control_device_v1", .events = &.{
    .{ .payload_size = 4, .introduces = .{ .interface = &offer_type } },
    .{ .payload_size = 4 },
    .{ .payload_size = 0 },
    .{ .payload_size = 4 },
} };
const source_type: Interface = .{ .name = "ext_data_control_source_v1", .events = &.{ .{ .descriptors = 1 }, .{ .payload_size = 0 } } };
const clipboard_mime = "text/plain;charset=utf-8";

const width = 64;
const height = 48;
const format_xrgb8888 = 1;

const Fixture = struct {
    rx: socket.Receive,
    compositor_name: ?u32 = null,
    shm_name: ?u32 = null,
    wm_name: ?u32 = null,
    seat_name: ?u32 = null,
    manager_name: ?u32 = null,
    objects: objects.Table = .{},
    released: bool = false,
    xrgb: bool = false,
    configures: usize = 0,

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

    fn request(self: *Fixture, object: Handle, opcode: u16, words: []const u32, descriptors: []const linux.fd_t) !void {
        var storage: [64]u8 = undefined;
        var request_bytes = try wire.Builder.init(&storage, try self.objects.requestId(object), opcode);
        for (words) |word| try request_bytes.word(word);
        try self.send(request_bytes.finish(), descriptors);
    }

    fn bind(self: *Fixture, registry: Handle, name: u32, interface: *const Interface) !Handle {
        const handle = try self.objects.create(interface, 1);
        var storage: [64]u8 = undefined;
        var request_bytes = try wire.Builder.init(&storage, try self.objects.requestId(registry), 0);
        try request_bytes.word(name);
        try request_bytes.string(interface.name);
        try request_bytes.word(1);
        try request_bytes.word(handle.id);
        try self.send(request_bytes.finish(), &.{});
        return handle;
    }

    const Packet = struct { frame: wire.Message, descriptor_count: u8 };

    fn next(self: *Fixture, descriptors: []linux.fd_t) !Packet {
        for (0..16) |_| {
            if (try self.rx.peek()) |event| {
                const count = try self.objects.descriptorCount(event);
                if (count > descriptors.len) return error.FixtureUnexpectedDescriptor;
                if (try self.rx.take(descriptors[0..count])) |frame|
                    return .{ .frame = frame, .descriptor_count = count };
            }
            switch (try self.rx.advance()) {
                .progress => {},
                .blocked => try self.wait(linux.POLL.IN),
                .closed => return error.FixtureDisconnected,
            }
        }
        return error.FixtureIncompleteFrame;
    }

    fn destroy(self: *Fixture, handle: Handle, opcode: u16) !void {
        try self.request(handle, opcode, &.{}, &.{});
        try self.objects.retire(handle);
    }

    const Stage = union(enum) { deleted: Handle, configured, released };

    fn ready(self: *const Fixture, stage: Stage) bool {
        return switch (stage) {
            .deleted => |handle| !self.objects.tracked(handle),
            .configured => self.configures != 0 and self.xrgb,
            .released => self.released,
        };
    }

    fn until(self: *Fixture, stage: Stage) !void {
        for (0..128) |_| {
            if (self.ready(stage)) return;
            const packet = try self.next(&.{});
            const event = switch (try self.objects.dispatch(packet.frame, packet.descriptor_count)) {
                .message => |message| message,
                .discarded, .deleted => continue,
                .orphan => return error.FixtureUnexpectedOrphan,
            };
            var body: wire.Reader = .{ .bytes = event.payload };
            if (event.interface == &registry_type) {
                if (event.opcode != 0) continue;
                const name = try body.word();
                const interface = (try body.string()) orelse return error.FixtureBadGlobal;
                const version = try body.word();
                try testing.expect(body.exhausted() and version != 0);
                if (std.mem.eql(u8, interface, compositor_type.name)) self.compositor_name = name;
                if (std.mem.eql(u8, interface, shm_type.name)) self.shm_name = name;
                if (std.mem.eql(u8, interface, wm_type.name)) self.wm_name = name;
                if (std.mem.eql(u8, interface, seat_type.name)) self.seat_name = name;
                if (std.mem.eql(u8, interface, manager_type.name)) self.manager_name = name;
            } else if (event.interface == &callback_type) {
                try testing.expectEqual(@as(usize, 4), event.payload.len);
            } else if (event.interface == &shm_type) {
                self.xrgb = (try body.word()) == format_xrgb8888 or self.xrgb;
                try testing.expect(body.exhausted());
            } else if (event.interface == &wm_type or event.interface == &xdg_surface_type) {
                const serial = try body.word();
                try testing.expect(body.exhausted());
                if (event.interface == &wm_type) {
                    try self.request(event.object, 3, &.{serial}, &.{}); // pong
                } else {
                    try self.request(event.object, 4, &.{serial}, &.{}); // ack_configure
                    self.configures += 1;
                }
            } else if (event.interface == &buffer_type) {
                try testing.expect(body.exhausted());
                self.released = true;
            } else if (event.interface == &toplevel_type and event.opcode == 1) {
                return error.FixtureWindowClosed;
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

    const registry = try fixture.objects.create(&registry_type, 1);
    const startup = try fixture.objects.create(&callback_type, 1);
    try fixture.request(display, 1, &.{registry.id}, &.{}); // get_registry
    try fixture.request(display, 0, &.{startup.id}, &.{}); // sync
    try fixture.until(.{ .deleted = startup });
    const compositor = try fixture.bind(registry, fixture.compositor_name orelse return error.MissingCompositor, &compositor_type);
    try testing.expectEqual(startup.id, compositor.id);
    try testing.expectError(error.InvalidObject, fixture.objects.requestId(startup));
    const shm = try fixture.bind(registry, fixture.shm_name orelse return error.MissingShm, &shm_type);
    const wm_base = try fixture.bind(registry, fixture.wm_name orelse return error.MissingXdgShell, &wm_type);
    const surface = try fixture.objects.create(&surface_type, 1);
    const xdg_surface = try fixture.objects.create(&xdg_surface_type, 1);
    const toplevel = try fixture.objects.create(&toplevel_type, 1);

    try fixture.request(compositor, 0, &.{surface.id}, &.{}); // create_surface
    try fixture.request(wm_base, 2, &.{ xdg_surface.id, surface.id }, &.{}); // get_xdg_surface
    try fixture.request(xdg_surface, 1, &.{toplevel.id}, &.{}); // get_toplevel
    try fixture.request(surface, 6, &.{}, &.{}); // initial bufferless commit
    try fixture.until(.configured);

    const pool = try fixture.objects.create(&pool_type, 1);
    const buffer = try fixture.objects.create(&buffer_type, 1);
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
        try fixture.request(shm, 0, &.{ pool.id, size }, &.{fd}); // create_pool
        try fixture.request(pool, 0, &.{ buffer.id, 0, width, height, width * @sizeOf(u32), format_xrgb8888 }, &.{}); // create_buffer
        try fixture.destroy(pool, 1); // the buffer keeps its backing
    }

    const frame_callback = try fixture.objects.create(&callback_type, 1);
    try fixture.request(surface, 3, &.{frame_callback.id}, &.{}); // frame
    try fixture.request(surface, 1, &.{ buffer.id, 0, 0 }, &.{}); // attach
    try fixture.request(surface, 2, &.{ 0, 0, width, height }, &.{}); // damage
    try fixture.request(surface, 6, &.{}, &.{}); // commit
    try fixture.until(.{ .deleted = frame_callback });

    try fixture.request(surface, 1, &.{ 0, 0, 0 }, &.{}); // detach
    try fixture.request(surface, 6, &.{}, &.{}); // commit unmap
    try fixture.until(.released);
    try fixture.destroy(buffer, 0); // destroy buffer
    try fixture.destroy(toplevel, 0); // destroy toplevel
    try fixture.destroy(xdg_surface, 0); // destroy role
    try fixture.destroy(surface, 0); // destroy surface
    const teardown = try fixture.objects.create(&callback_type, 1);
    try fixture.request(display, 0, &.{teardown.id}, &.{}); // sync
    try fixture.until(.{ .deleted = teardown });
    for ([_]Handle{ pool, buffer, toplevel, xdg_surface, surface }) |handle| {
        try testing.expect(!fixture.objects.tracked(handle));
    }
}

test "compositor-created clipboard offer transfers an exact payload and retires at sync" {
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    const path = std.mem.span(getenv("WATTLE_SHM_PROOF_SOCKET") orelse return error.SkipZigTest);
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(testing.io);
    var fixture: Fixture = .{ .rx = socket.Receive.init(stream.socket.handle) };
    defer fixture.rx.deinit();

    const registry = try fixture.objects.create(&registry_type, 1);
    const startup = try fixture.objects.createSync();
    try fixture.request(display, 1, &.{registry.id}, &.{}); // get_registry
    try fixture.request(display, 0, &.{startup.id}, &.{}); // sync
    try fixture.until(.{ .deleted = startup });
    const seat = try fixture.bind(registry, fixture.seat_name orelse return error.MissingSeat, &seat_type);
    const manager = try fixture.bind(registry, fixture.manager_name orelse return error.MissingDataControl, &manager_type);
    const device = try fixture.objects.create(&device_type, 1);
    const source = try fixture.objects.create(&source_type, 1);
    try fixture.request(manager, 1, &.{ device.id, seat.id }, &.{}); // get_data_device
    try fixture.request(manager, 0, &.{source.id}, &.{}); // create_data_source
    var bytes: [80]u8 = undefined;
    var advertise = try wire.Builder.init(&bytes, source.id, 0);
    try advertise.string(clipboard_mime);
    try fixture.send(advertise.finish(), &.{});
    try fixture.request(device, 0, &.{source.id}, &.{}); // set_selection

    var announced: ?Handle = null;
    var advertised_mime = false;
    const offer = found: {
        for (0..64) |_| {
            const packet = try fixture.next(&.{});
            const message = switch (try fixture.objects.dispatch(packet.frame, packet.descriptor_count)) {
                .message => |message| message,
                .discarded, .deleted => continue,
                .orphan => return error.FixtureUnexpectedOrphan,
            };
            var payload: wire.Reader = .{ .bytes = message.payload };
            if (message.interface == &device_type and message.opcode == 0) {
                announced = message.introduced orelse return error.MissingClipboardOffer;
                try testing.expect(announced.?.id >= objects.server_id_base);
                try testing.expectEqual(announced.?.id, try payload.word());
            } else if (message.interface == &offer_type) {
                try testing.expectEqual(announced orelse return error.MissingClipboardOffer, message.object);
                const mime = (try payload.string()) orelse return error.MissingMime;
                advertised_mime = advertised_mime or std.mem.eql(u8, mime, clipboard_mime);
            } else if (message.interface == &device_type and message.opcode == 1) {
                const id = try payload.word();
                if (id == 0) continue; // Initial empty selection.
                const handle = try fixture.objects.resolve(id, &offer_type);
                try testing.expectEqual(announced orelse return error.MissingClipboardOffer, handle);
                try testing.expect(advertised_mime);
                break :found handle;
            }
        }
        return error.MissingClipboardSelection;
    };

    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS)
        return error.FixturePipe;
    defer close(pipe[0]);
    {
        defer close(pipe[1]);
        var receive = try wire.Builder.init(&bytes, try fixture.objects.requestId(offer), 0);
        try receive.string(clipboard_mime);
        try fixture.send(receive.finish(), &.{pipe[1]});
    }

    const contents = "Wattle owned clipboard transport";
    const written = for (0..64) |_| {
        var rights: [1]linux.fd_t = undefined;
        const packet = try fixture.next(&rights);
        defer for (rights[0..packet.descriptor_count]) |fd| close(fd);
        const message = switch (try fixture.objects.dispatch(packet.frame, packet.descriptor_count)) {
            .message => |message| message,
            .discarded, .deleted => continue,
            .orphan => return error.FixtureUnexpectedOrphan,
        };
        if (message.interface != &source_type or message.opcode != 0) continue;
        try testing.expectEqual(source, message.object);
        try testing.expectEqual(@as(u8, 1), packet.descriptor_count);
        var payload: wire.Reader = .{ .bytes = message.payload };
        try testing.expectEqualStrings(clipboard_mime, (try payload.string()) orelse return error.MissingMime);
        try testing.expect(payload.exhausted());
        try testing.expectEqual(contents.len, linux.write(rights[0], contents.ptr, contents.len));
        break true;
    } else false;
    try testing.expect(written);
    var received: [contents.len + 1]u8 = undefined;
    try testing.expectEqual(contents.len, linux.read(pipe[0], &received, received.len));
    try testing.expectEqualStrings(contents, received[0..contents.len]);

    try fixture.destroy(offer, 1);
    try fixture.request(device, 0, &.{0}, &.{}); // clear selection on this private server
    try fixture.destroy(device, 1);
    try fixture.destroy(source, 1);
    try fixture.destroy(manager, 2);
    const fence = try fixture.objects.createSync();
    try testing.expect(fixture.objects.tracked(offer));
    try fixture.request(display, 0, &.{fence.id}, &.{}); // sync
    try fixture.until(.{ .deleted = fence });
    try testing.expect(!fixture.objects.tracked(offer));
    try testing.expectError(error.InvalidObject, fixture.objects.requestId(offer));
}
