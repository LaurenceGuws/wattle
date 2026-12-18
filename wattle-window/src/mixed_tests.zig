//! Real cross-backend socket claims in one reactor domain.
const std = @import("std");
const linux = std.os.linux;
const t = std.testing;
const zig_client = @import("zig-client");
const lib = @import("lib-client");
const wire = @import("wire");
const wl = @import("protocols").wl;
const proof = @import("socket-proof");
const Fd = wire.Fd;

fn registry(comptime backend: type, conn: *backend.Connection) !wl.Registry {
    const req = conn.requests();
    return (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
}
fn dup(fd: Fd) !Fd {
    const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    return @intCast(rc);
}
fn expectClosed(fd: Fd) !void {
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
}

test "one actual domain rejects same socket and dup aliases across both backends" {
    try t.expect(zig_client.Domain == lib.Domain);
    try t.expect(zig_client.Owner.Interest == lib.Owner.Interest);
    const before = try proof.fdCount();
    {
        var domain = zig_client.Domain.init(2);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var raw: zig_client.Owner = .{};
        defer raw.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var alt: lib.Owner = .{};
        defer alt.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        const a = try proof.sockets();
        defer proof.close(a[1]);
        var af = a[0];
        const ca = try raw.adopt(&domain, t.allocator, &af, .{});
        var same = a[0];
        try t.expectError(error.DuplicateSocket, alt.adopt(&domain, t.allocator, &same, .{}));
        try t.expectEqual(@as(Fd, -1), same);
        const alias = try dup(a[0]);
        var alias_source = alias;
        try t.expectError(error.DuplicateSocket, alt.adopt(&domain, t.allocator, &alias_source, .{}));
        try expectClosed(alias);
        try t.expectEqual(@as(Fd, -1), alias_source);
        const b = try proof.sockets();
        defer proof.close(b[1]);
        var bf = b[0];
        const cb = try alt.adopt(&domain, t.allocator, &bf, .{});
        var second_raw: zig_client.Owner = .{};
        defer second_raw.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        same = b[0];
        try t.expectError(error.DuplicateSocket, second_raw.adopt(&domain, t.allocator, &same, .{}));
        const alias_b = try dup(b[0]);
        var source_b = alias_b;
        try t.expectError(error.DuplicateSocket, second_raw.adopt(&domain, t.allocator, &source_b, .{}));
        try expectClosed(alias_b);
        try t.expectEqual(@as(usize, 2), domain.count);
        try t.expectError(error.DomainBusy, domain.deinit());
        // Shared stamp allocator must distinguish independent backends.
        try t.expect(ca.requests().display().stamp != cb.requests().display().stamp);
        const ra = try registry(zig_client, ca);
        const rb = try registry(lib, cb);
        try t.expectError(error.InvalidObject, ra.bind(cb.requests(), 1, wl.Shm, 1));
        try t.expectError(error.InvalidObject, rb.bind(ca.requests(), 1, wl.Shm, 1));
        // Wrong transport readiness must not consume either owner.
        const ia = try raw.interest();
        const ib = try alt.interest();
        try t.expectError(error.StaleInterest, raw.advance(ib));
        try t.expectError(error.StaleInterest, alt.advance(ia));
        try t.expectError(error.StaleInterest, alt.cancel(ia));
        try alt.cancel(ib);
        try raw.cancel(ia);
        try raw.close(); // non-head retirement.
        try t.expectEqual(@as(usize, 1), domain.count);
        try expectClosed(a[0]);
        try t.expectEqual(cb, try alt.borrow());
        try alt.close();
        try t.expectEqual(@as(usize, 0), domain.count);
        try expectClosed(b[0]);
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "mixed domain protects raw queued and unread descriptors from alternate admission" {
    const before = try proof.fdCount();
    {
        var domain = zig_client.Domain.init(3);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var raw: zig_client.Owner = .{};
        defer raw.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var alt: lib.Owner = .{};
        defer alt.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var spare: lib.Owner = .{};
        defer spare.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        const a = try proof.sockets();
        defer proof.close(a[1]);
        const b = try proof.sockets();
        defer proof.close(b[1]);
        var af = a[0];
        var bf = b[0];
        const ca = try raw.adopt(&domain, t.allocator, &af, .{});
        const cb = try alt.adopt(&domain, t.allocator, &bf, .{});
        const ra = try registry(zig_client, ca);
        const rb = try registry(lib, cb);
        const sa = try ra.bind(ca.requests(), 1, wl.Shm, 1);
        const sb = try rb.bind(cb.requests(), 1, wl.Shm, 1);
        var source = try proof.marker(71);
        defer if (source >= 0) {
            proof.close(source);
        };
        const owned = source;
        {
            const pool = try sa.createPool(ca.requests(), .{ .move = &source }, 4096);
            try t.expectEqual(@as(?u32, 1), ca.requests().versionOf(wire.handle(pool)));
        }
        try t.expectEqual(@as(Fd, -1), source);
        var alias = owned;
        try t.expectError(error.DescriptorOwned, spare.adopt(&domain, t.allocator, &alias, .{}));
        try t.expectEqual(@as(Fd, -1), alias);
        try t.expectError(error.DescriptorAliased, sb.createPool(cb.requests(), .{ .duplicate = owned }, 4096));
        var move_alias = owned;
        try t.expectError(error.DescriptorAliased, sb.createPool(cb.requests(), .{ .move = &move_alias }, 4096));
        try t.expectEqual(owned, move_alias);
        try proof.expectMarker(owned, 71);
        const original = try proof.marker(72);
        defer proof.close(original);
        try proof.sendFragment(a[1], &.{0}, &.{original});
        const read = try ca.readSome();
        try t.expectEqual(@as(usize, 1), read.transferred.bytes);
        try t.expectEqual(@as(usize, 1), read.transferred.fds);
        const unread = ca.testSession().unreadFds()[0];
        var stolen = unread;
        try t.expectError(error.DescriptorOwned, spare.adopt(&domain, t.allocator, &stolen, .{}));
        try t.expectError(error.DescriptorAliased, sb.createPool(cb.requests(), .{ .duplicate = unread }, 4096));
        try proof.expectMarker(unread, 72);
        // A raw queue cannot consume the alternative connection socket.
        var other = b[0];
        try t.expectError(error.DescriptorAliased, sa.createPool(ca.requests(), .{ .move = &other }, 4096));
        try t.expectEqual(b[0], other);
        try raw.close();
        try expectClosed(owned);
        try expectClosed(unread);
        try proof.expectMarker(original, 72);
        try t.expectEqual(@as(usize, 1), domain.count);
        // The alternate remains able to issue actual requests.
        {
            const pool = try sb.createPool(cb.requests(), .{ .duplicate = original }, 4096);
            try t.expectEqual(@as(?u32, 1), cb.requests().versionOf(wire.handle(pool)));
        }
        try alt.close();
    }
    try t.expectEqual(before, try proof.fdCount());
}

test "mixed domain aggregate capacity, allocation failure and stale readiness on backend switch" {
    const before = try proof.fdCount();
    {
        var domain = zig_client.Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var raw: zig_client.Owner = .{};
        defer raw.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        var alt: lib.Owner = .{};
        defer alt.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        const a = try proof.sockets();
        defer proof.close(a[1]);
        var af = a[0];
        {
            const adopted = try raw.adopt(&domain, t.allocator, &af, .{});
            try t.expectEqual(adopted, try raw.borrow());
            try t.expectEqual(@as(Fd, -1), af);
        }
        const old = try raw.interest();
        const b = try proof.sockets();
        defer proof.close(b[1]);
        var bf = b[0];
        try t.expectError(error.ConnectionLimit, alt.adopt(&domain, t.allocator, &bf, .{}));
        try t.expectEqual(@as(Fd, -1), bf);
        try expectClosed(b[0]);
        try raw.close();
        // Fresh alias-free socket at the old numeric descriptor.
        for (0..2) |fail_index| {
            const fail = try proof.sockets();
            defer proof.close(fail[1]);
            var ff = fail[0];
            var alloc = t.FailingAllocator.init(t.allocator, .{ .fail_index = fail_index });
            try t.expectError(error.OutOfMemory, alt.adopt(&domain, alloc.allocator(), &ff, .{}));
            try expectClosed(fail[0]);
            try t.expectEqual(@as(usize, 0), domain.count);
        }
        const next = try proof.sockets();
        defer proof.close(next[1]);
        var nf = next[0];
        try t.expectEqual(old.poll.fd, nf);
        {
            const adopted = try alt.adopt(&domain, t.allocator, &nf, .{});
            try t.expectEqual(adopted, try alt.borrow());
            try t.expectEqual(@as(Fd, -1), nf);
        }
        const fresh = try alt.interest();
        try t.expectError(error.StaleInterest, alt.advance(old));
        try alt.cancel(fresh);
        try t.expectEqual(@as(usize, 1), domain.count);
        try alt.close();
        try domain.deinit();
        var copied = domain;
        try t.expectError(error.InvalidDomain, copied.deinit());
    }
    try t.expectEqual(before, try proof.fdCount());
}

fn rejectInteriorNul(comptime backend: type) !void {
    var domain = zig_client.Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    var owner: backend.Owner = .{};
    defer owner.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    const pair = try proof.sockets();
    defer proof.close(pair[1]);
    var fd = pair[0];
    const conn = try owner.adopt(&domain, t.allocator, &fd, .{});
    const req = conn.requests();
    const reg = try registry(backend, conn);
    const wm = try reg.bind(req, 1, @import("protocols").xdg.WmBase, 1);
    const compositor = try reg.bind(req, 2, wl.Compositor, 4);
    const surf = try compositor.createSurface(req);
    const xs = try wm.getXdgSurface(req, surf);
    const top = try xs.getToplevel(req);
    try t.expectError(error.InvalidArgument, top.setTitle(req, "one\x00two"));
    try top.setTitle(req, "one");
}

test "R4 Zig checked string rejects interior NUL" {
    try rejectInteriorNul(zig_client);
}
test "R4 libwayland checked string rejects interior NUL" {
    try rejectInteriorNul(lib);
}

/// Check both encoders against the same independently constructed
/// byte stream. Refused requests must leave no wire publication.
fn admittedTranscript(comptime backend: type, result: []u8) !usize {
    var domain = zig_client.Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    var owner: backend.Owner = .{};
    defer owner.close() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
    const pair = try proof.sockets();
    defer proof.close(pair[1]);
    var fd = pair[0];
    const conn = try owner.adopt(&domain, t.allocator, &fd, .{});
    const req = conn.requests();
    const reg = try registry(backend, conn);
    const xdg = @import("protocols").xdg;
    const reserved = try req.reserve(&wl.Compositor.interface, 4);
    try t.expectError(error.InvalidArgument, req.requestKnown(wire.handle(reg), &wl.Registry.interface, 0, &.{
        .{ .uint = 1 }, .{ .string = "wl_shm" }, .{ .uint = 4 }, .{ .new_id = reserved },
    }));
    try t.expectEqual(@as(?u32, null), req.versionOf(reserved));
    try req.requestKnown(wire.handle(reg), &wl.Registry.interface, 0, &.{
        .{ .uint = 1 }, .{ .string = "wl_compositor" }, .{ .uint = 4 }, .{ .new_id = reserved },
    });
    try t.expectEqual(@as(?u32, 4), req.versionOf(reserved));
    const comp: wl.Compositor = .{ .id = reserved.id, .stamp = reserved.stamp };
    const wm = try reg.bind(req, 2, xdg.WmBase, 1);
    const surf = try comp.createSurface(req);
    const xs = try wm.getXdgSurface(req, surf);
    const top = try xs.getToplevel(req);
    try t.expectError(error.InvalidArgument, top.setTitle(req, "bad\x00tail"));
    const large: [4096:0]u8 = @splat('a');
    try t.expectError(error.MessageTooLarge, top.setTitle(req, &large));
    // Wrong occurrence and non-null invalid stamp on a nullable object.
    const wrong: wire.Handle = .{ .id = surf.id, .stamp = surf.stamp + 1 };
    try t.expectError(error.InvalidObject, req.requestKnown(wire.handle(surf), &wl.Surface.interface, 1, &.{
        .{ .object = wrong }, .{ .int = 0 }, .{ .int = 0 },
    }));
    try t.expectError(error.InvalidArgument, req.requestKnown(wire.handle(surf), &wl.Surface.interface, 1, &.{
        .{ .object = .{ .id = .null, .stamp = 1 } }, .{ .int = 0 }, .{ .int = 0 },
    }));
    try top.setTitle(req, "one");
    try surf.attach(req, null, 0, 0);
    try surf.commit(req);
    try t.expect((try conn.flushSome()) == .transferred);
    var count: usize = 0;
    while (count < result.len) {
        const n = linux.recvfrom(pair[1], result[count..].ptr, result.len - count, linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(n)) {
            .AGAIN => break,
            .SUCCESS => {
                if (n == 0) return error.Closed;
                count += n;
            },
            else => return error.Read,
        }
    }
    return count;
}

test "Zig and libwayland admit identical actual request bytes after shared negative cases" {
    var a: [1024]u8 = undefined;
    var b: [1024]u8 = undefined;
    const alen = try admittedTranscript(zig_client, &a);
    const blen = try admittedTranscript(lib, &b);
    try t.expectEqualSlices(u8, a[0..alen], b[0..blen]);
    // Explicit independent words: get_registry, compositor bind, wm bind,
    // create_surface, get_xdg_surface, get_toplevel, title, null attach,
    // commit. Host byte order is checked by the actual word values.
    var expected: [172]u8 = undefined;
    var used: usize = 0;
    const Oracle = struct {
        fn words(dest: []u8, pos: *usize, list: []const u32) void {
            for (list) |word| {
                std.mem.writeInt(u32, dest[pos.*..][0..4], word, @import("builtin").cpu.arch.endian());
                pos.* += 4;
            }
        }
        fn string(dest: []u8, pos: *usize, text: []const u8) void {
            words(dest, pos, &.{@intCast(text.len + 1)});
            const padded = std.mem.alignForward(usize, text.len + 1, 4);
            @memset(dest[pos.*..][0..padded], 0);
            @memcpy(dest[pos.*..][0..text.len], text);
            pos.* += padded;
        }
    };
    Oracle.words(&expected, &used, &.{ 1, 12 << 16 | 1, 2 });
    Oracle.words(&expected, &used, &.{ 2, 40 << 16, 1 });
    Oracle.string(&expected, &used, "wl_compositor");
    Oracle.words(&expected, &used, &.{ 4, 3 });
    Oracle.words(&expected, &used, &.{ 2, 36 << 16, 2 });
    Oracle.string(&expected, &used, "xdg_wm_base");
    Oracle.words(&expected, &used, &.{ 1, 4 });
    Oracle.words(&expected, &used, &.{ 3, 12 << 16, 5, 4, 16 << 16 | 2, 6, 5, 6, 12 << 16 | 1, 7, 7, 16 << 16 | 2 });
    Oracle.string(&expected, &used, "one");
    Oracle.words(&expected, &used, &.{ 5, 20 << 16 | 1, 0, 0, 0, 5, 8 << 16 | 6 });
    try t.expectEqualSlices(u8, expected[0..used], a[0..alen]);
    std.debug.print("shared request proof: {d} exact independently encoded bytes on both transports\n", .{alen});
}
