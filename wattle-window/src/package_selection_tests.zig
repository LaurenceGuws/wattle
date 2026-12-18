//! Exercise the public module graph, not direct imports of implementation files.
const std = @import("std");
const zig_client = @import("zig-cpu");
const lib = @import("lib-cpu");
const fixture = @import("socket-proof");
const testing = std.testing;

fn open(comptime api: type, domain: *zig_client.Domain, fd: *zig_client.wire.Fd) !*api.Window.Display {
    var limits: api.Window.Limits = .{
        .surfaces = 1,
        .buffers_per_surface = 2,
        .max_side = 128,
        .max_buffer_bytes = 4096,
        .mapped_bytes = 8192,
    };
    if (comptime api.Window.InputOwner != void) {
        limits.seat_name = "seat0";
        limits.compose_locale = "C.UTF-8";
        limits.ime = true;
    }
    return api.Window.Display.adopt(testing.allocator, domain, fd, limits);
}

fn exercise(comptime a_api: type, comptime b_api: type) !void {
    try testing.expect(a_api.geometry.Extent == b_api.geometry.Extent);
    try testing.expect(a_api.Domain == b_api.Domain);
    const before = try fixture.fdCount();
    {
        var domain = zig_client.Domain.init(2);
        defer domain.deinit() catch |err| std.debug.panic("package fixture domain retirement: {t}", .{err});
        const a_pair = try fixture.sockets();
        defer fixture.close(a_pair[1]);
        var a_fd = a_pair[0];
        defer if (a_fd >= 0) fixture.close(a_fd);
        const a = try open(a_api, &domain, &a_fd);
        defer a.destroy() catch |err| std.debug.panic("package fixture display retirement: {t}", .{err});
        const b_pair = try fixture.sockets();
        defer fixture.close(b_pair[1]);
        var b_fd = b_pair[0];
        defer if (b_fd >= 0) fixture.close(b_fd);
        const b = try open(b_api, &domain, &b_fd);
        defer b.destroy() catch |err| std.debug.panic("package fixture display retirement: {t}", .{err});
        try testing.expectEqual(@as(usize, 2), domain.count);
        try testing.expectEqual(@as(zig_client.wire.Fd, -1), a_fd);
        try testing.expectEqual(@as(zig_client.wire.Fd, -1), b_fd);
        const a_interest = try a.interest();
        const b_interest = try b.interest();
        try testing.expect(a_interest.occurrence != b_interest.occurrence);
        try testing.expectError(error.StaleInterest, a.cancel(b_interest));
        try testing.expectError(error.StaleInterest, b.cancel(a_interest));
        try b.cancel(b_interest);
        try a.cancel(a_interest);
    }
    try testing.expectEqual(before, try fixture.fdCount());
}

test "public CPU modules coexist in one binary and one canonical domain" {
    try exercise(zig_client, lib);
}

test "public input and CPU specializations share one model identity" {
    if (comptime !@import("selection").input) return error.SkipZigTest;
    const ni = @import("zig-input");
    const li = @import("lib-input");
    try testing.expect(ni.input.Event == li.input.Event);
    try testing.expect(ni.ime.Event == li.ime.Event);
    try testing.expect(ni.cursor.Focus == li.cursor.Focus);
    try exercise(ni, li);
    try exercise(zig_client, li);
    try exercise(ni, lib);
}

test "CPU-only modules refuse optional input authorities before consuming a socket" {
    const before = try fixture.fdCount();
    inline for (.{ zig_client, lib }) |api| {
        for (0..4) |feature| {
            const sockets = try fixture.sockets();
            defer fixture.close(sockets[1]);
            var fd = sockets[0];
            defer if (fd >= 0) fixture.close(fd);
            var domain = api.Domain.init(1);
            defer domain.deinit() catch |err| std.debug.panic("package fixture domain retirement: {t}", .{err});
            try testing.expectError(error.BackendUnavailable, api.Window.Display.adopt(testing.allocator, &domain, &fd, .{
                .surfaces = 1,
                .buffers_per_surface = 2,
                .max_side = 128,
                .max_buffer_bytes = 4096,
                .mapped_bytes = 8192,
                .clipboard = feature == 0,
                .primary_selection = feature == 1,
                .activation = feature == 2,
                .extended_keyboard = feature == 3,
            }));
            try testing.expectEqual(sockets[0], fd);
            try testing.expectEqual(@as(usize, 0), domain.count);
        }
    }
    try testing.expectEqual(before, try fixture.fdCount());
}
