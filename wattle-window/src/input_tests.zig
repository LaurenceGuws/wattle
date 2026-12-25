//! Wayland CPU role owner. No product policy, renderer,
//! background thread, blocking dispatch or implicit repaint scheduling.
const std = @import("std");
const linux = std.os.linux;
const client = @import("client");
const protocol = @import("wire");
const protocols = @import("protocols");
const wl = protocols.wl;
const xdg = protocols.xdg;
const zwlr = protocols.zwlr;
const wp = protocols.wp;
const geometry = @import("geometry.zig");
const window = @import("window.zig").InputModel(client, @import("input-abi"));
const Limits = window.Limits;
const Display = window.Display;
const Surface = window.Surface;
const input = @import("input.zig");
const proof = @import("socket-proof");
const testing = std.testing;
const test_limits: Limits = .{
    .surfaces = 2,
    .buffers_per_surface = 2,
    .max_side = 128,
    .max_buffer_bytes = 4096,
    .mapped_bytes = 4096,
    .seat_name = "seat0",
};
const TestPeer = struct {
    domain: client.Domain = client.Domain.init(1),
    display: *Display = undefined,
    fd: protocol.Fd = -1,

    fn init(f: *TestPeer, limits: Limits) !void {
        var pair: [2]protocol.Fd = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
        errdefer proof.close(pair[1]);
        f.fd = pair[1];
        var source = pair[0];
        defer if (source >= 0) {
            proof.close(source);
        };
        f.display = try Display.adopt(testing.allocator, &f.domain, &source, limits);
    }

    fn deinit(f: *TestPeer) void {
        for (f.display.surfaces) |slot| if (slot) |s| {
            s.destroy() catch |err| std.debug.panic("fixture surface cleanup: {t}", .{err});
        };
        f.display.destroy() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        f.domain.deinit() catch |err| std.debug.panic("fixture retirement: {t}", .{err});
        proof.close(f.fd);
    }

    fn event(f: *TestPeer, object: protocol.ObjectId, iface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg) !void {
        var bytes: [protocol.wire.max_message_size]u8 = undefined;
        const size = try protocol.wire.encodedSize(iface.events[opcode].args, args);
        protocol.wire.encode(bytes[0..size], object, opcode, args);
        try testing.expectEqual(size, linux.write(f.fd, &bytes, size));
        var ready = try f.display.interest();
        ready.poll.revents = linux.POLL.IN;
        try f.display.advance(ready);
    }

    fn global(f: *TestPeer, name: u32, iface: [:0]const u8, version: u32) !void {
        try f.event(@fromBackingInt(2), &wl.Registry.interface, 0, &.{ .{ .uint = name }, .{ .string = iface }, .{ .uint = version } });
    }

    fn fence(f: *TestPeer) !void {
        const cb = f.display.sync.?;
        try f.event(cb.id, &wl.Callback.interface, 0, &.{.{ .uint = 1 }});
        try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(cb.id) }});
    }

    fn discover(f: *TestPeer, fractional: bool) !void {
        const d = f.display;
        try testing.expect(!d.ready());
        try f.global(1, "wl_compositor", 6);
        try f.global(2, "wl_shm", 1);
        try f.global(3, "xdg_wm_base", 1);
        try f.global(4, "zwlr_layer_shell_v1", 1);
        try f.global(5, "wp_viewporter", 1);
        if (fractional) try f.global(6, "wp_fractional_scale_manager_v1", 1);
        try f.global(7, "wl_output", 4);
        try f.fence();
        try testing.expect(!d.ready());
        try testing.expectEqual(@as(u64, 1), d.syncs);
        try f.event(d.shm.?.id, &wl.Shm.interface, 0, &.{.{ .uint = 1 }});
        const output = d.outputs[0].?.object;
        try f.event(output.id, &wl.Output.interface, 4, &.{.{ .string = "test-output" }});
        try f.event(output.id, &wl.Output.interface, 3, &.{.{ .int = 1 }});
        try f.event(output.id, &wl.Output.interface, 2, &.{});
        try f.fence();
        try testing.expect(d.ready());
        try testing.expectEqual(@as(u64, 2), d.syncs);
    }

    fn top(f: *TestPeer) !*Surface {
        return Surface.create(f.display, .{ .width = 16, .height = 16 }, .{ .toplevel = .{ .title = "test", .app_id = "test" } });
    }

    fn layer(f: *TestPeer) !*Surface {
        return Surface.create(f.display, .{ .width = 8, .height = 8 }, .{ .layer = .{
            .output = f.display.outputNamed("test-output") orelse return error.MissingOutput,
            .namespace = "test",
            .level = .overlay,
            .anchor = .{ .top = true, .right = true },
            .exclusive_zone = -1,
            .keyboard = .none,
            .margin = .{ 1, 1, 0, 0 },
        } });
    }
};

// Self-contained keymap from accepted Wayspot surface_test.zig.
const input_keymap = "xkb_keymap { xkb_keycodes { minimum=8; maximum=255; <AC01>=38; <AC02>=39; <TAB>=23; <LFSH>=50; <LCTL>=37; }; xkb_types { type \"ONE_LEVEL\" { modifiers=None; level_name[Level1]=\"Any\"; }; type \"TWO_LEVEL\" { modifiers=Shift; map[Shift]=Level2; level_name[Level1]=\"Base\"; level_name[Level2]=\"Shift\"; }; }; xkb_compatibility {}; xkb_symbols { key <AC01> { type=\"TWO_LEVEL\", [ a, A ] }; key <AC02> { type=\"ONE_LEVEL\", [ dead_acute ] }; key <TAB> { type=\"ONE_LEVEL\", [ Tab ] }; key <LFSH> { type=\"ONE_LEVEL\", [ Shift_L ] }; key <LCTL> { type=\"ONE_LEVEL\", [ Control_L ] }; modifier_map Shift { <LFSH> }; modifier_map Control { <LCTL> }; }; };\x00";

fn addSeat(f: *TestPeer, global: u32, name: [:0]const u8) !wl.Seat {
    try f.global(global, "wl_seat", 8);
    const seat = for (f.display.input.seats) |slot| {
        if (slot) |s| {
            if (s.global == global) break s.object;
        }
    } else return error.MissingSeat;
    // capabilities may precede the name.
    try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 3 }});
    try f.event(seat.id, &wl.Seat.interface, 1, &.{.{ .string = name }});
    return seat;
}
fn keymap(f: *TestPeer, keyboard: wl.Keyboard, declared: u32) !void {
    const before = try proof.fdCount();
    {
        const rc = linux.memfd_create("input-keymap-test", linux.MFD.CLOEXEC);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: wire.Fd = @intCast(rc);
        defer proof.close(fd);
        try testing.expectEqual(input_keymap.len, linux.write(fd, input_keymap.ptr, input_keymap.len));
        const words = [_]u32{ @backingInt(keyboard.id), 16 << 16, 1, declared };
        try proof.sendFragment(f.fd, std.mem.asBytes(&words), &.{fd});
        var ready = try f.display.interest();
        ready.poll.revents = linux.POLL.IN;
        try f.display.advance(ready);
    }
    try testing.expectEqual(before, try proof.fdCount());
}
const wire = protocol;
fn enterKey(f: *TestPeer, s: *Surface, keys: []const u8) !void {
    try f.event(f.display.input.keyboard.?.id, &wl.Keyboard.interface, 1, &.{ .{ .uint = 2 }, .{ .object = s.surface.id }, .{ .array = keys } });
}
fn key(f: *TestPeer, code: u32, pressed: bool) !void {
    try f.event(f.display.input.keyboard.?.id, &wl.Keyboard.interface, 3, &.{ .{ .uint = 3 }, .{ .uint = 4 }, .{ .uint = code }, .{ .uint = @intFromBool(pressed) } });
}
fn modifiers(f: *TestPeer, mask: u32) !void {
    try f.event(f.display.input.keyboard.?.id, &wl.Keyboard.interface, 4, &.{ .{ .uint = 5 }, .{ .uint = mask }, .{ .uint = 0 }, .{ .uint = 0 }, .{ .uint = 0 } });
}
fn next(f: *TestPeer, s: *Surface, tag: std.meta.Tag(@FieldType(input.Event, "value"))) !input.Event {
    const event = f.display.input.popFor(s.surface) orelse return error.MissingInput;
    try testing.expectEqual(tag, std.meta.activeTag(event.value));
    try testing.expectEqual(s.surface, event.surface);
    return event;
}
fn expectNext(f: *TestPeer, s: *Surface, comptime tag: std.meta.Tag(@FieldType(input.Event, "value"))) !void {
    const event = try next(f, s, tag);
    switch (tag) {
        .keyboard_enter => try testing.expectEqual(@as(u32, 2), event.value.keyboard_enter),
        .pointer_enter => try testing.expectEqual(@as(u32, 11), event.value.pointer_enter.serial),
        .axis_source => try testing.expectEqual(wl.Pointer.AxisSource.wheel, event.value.axis_source),
        .axis_stop => {
            try testing.expectEqual(wl.Pointer.Axis.vertical_scroll, event.value.axis_stop.axis);
            try testing.expectEqual(@as(u32, 8), event.value.axis_stop.time);
        },
        .keyboard_leave, .pointer_leave, .pointer_frame => try testing.expectEqual(s.surface, event.surface),
        else => @compileError("Use an explicit payload assertion for this input event"),
    }
}
fn pointerEnter(f: *TestPeer, s: *Surface, x: f64, y: f64) !void {
    try f.event(f.display.input.pointer.?.id, &wl.Pointer.interface, 0, &.{ .{ .uint = 11 }, .{ .object = s.surface.id }, .{ .fixed = .fromDouble(x) }, .{ .fixed = .fromDouble(y) } });
}
fn pointerFrame(f: *TestPeer) !void {
    try f.event(f.display.input.pointer.?.id, &wl.Pointer.interface, 5, &.{});
}
fn button(f: *TestPeer, pressed: bool) !void {
    try f.event(f.display.input.pointer.?.id, &wl.Pointer.interface, 3, &.{ .{ .uint = 12 }, .{ .uint = 13 }, .{ .uint = 272 }, .{ .uint = @intFromBool(pressed) } });
}

test "integrated registry chooses named seat and inherited key releases are not emitted" {
    const baseline = try proof.fdCount();
    {
        var f: TestPeer = .{};
        try f.init(test_limits);
        defer f.deinit();
        try f.discover(true);
        const ignored_seat = try addSeat(&f, 20, "agent-seat");
        try testing.expectEqual(@as(?u32, 8), f.display.conn.requests().versionOf(protocol.handle(ignored_seat)));
        try testing.expect(f.display.input.selected == null and f.display.input.keyboard == null);
        const seat = try addSeat(&f, 21, "seat0");
        const p = &f.display.input;
        try testing.expectEqual(seat.stamp, p.selected.?.stamp);
        const top = try f.top();
        const layer = try f.layer();
        try keymap(&f, p.keyboard.?, input_keymap.len);
        const held = [_]u32{30};
        try enterKey(&f, top, std.mem.asBytes(&held));
        try expectNext(&f, top, .keyboard_enter);
        try testing.expect(p.keys.isSet(30) and !p.emitted.isSet(30));
        try key(&f, 30, true);
        try key(&f, 30, false);
        try testing.expectEqual(@as(usize, 0), p.count);
        try key(&f, 30, true);
        const a = (try next(&f, top, .key)).value.key;
        try testing.expect(a.pressed and a.repeatable);
        try testing.expectEqualStrings("a", a.utf8());
        try key(&f, 30, false);
        try testing.expect(!(try next(&f, top, .key)).value.key.pressed);
        try modifiers(&f, 1);
        try key(&f, 30, true);
        const upper = (try next(&f, top, .key)).value.key;
        try testing.expect(upper.modifiers.shift);
        try testing.expectEqualStrings("A", upper.utf8());
        try key(&f, 30, false);
        try testing.expect(!(try next(&f, top, .key)).value.key.pressed);
        try modifiers(&f, 4);
        try key(&f, 30, true);
        const ctrl = (try next(&f, top, .key)).value.key;
        try testing.expect(ctrl.modifiers.control and ctrl.text_len == 0);
        try key(&f, 30, false);
        try testing.expect(!(try next(&f, top, .key)).value.key.pressed);
        try modifiers(&f, 0);
        try enterKey(&f, layer, &.{});
        try expectNext(&f, top, .keyboard_leave);
        try key(&f, 30, true);
        try testing.expectEqual(@as(usize, 0), p.count);
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

test "integrated selected device removal and reacquisition never revive held input" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const seat = try addSeat(&f, 20, "seat0");
    const p = &f.display.input;
    const old_key = p.keyboard.?;
    const old_ptr = p.pointer.?;
    const s = try f.top();
    try keymap(&f, old_key, input_keymap.len);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    try key(&f, 30, true);
    try testing.expect((try next(&f, s, .key)).value.key.pressed);
    try pointerEnter(&f, s, 1, 2);
    try pointerFrame(&f);
    try expectNext(&f, s, .pointer_enter);
    try expectNext(&f, s, .pointer_frame);
    try button(&f, true); // incomplete frame, must not publish on removal
    try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 0 }});
    try testing.expect(p.keyboard == null and p.pointer == null and p.state == null and p.keys.count() == 0 and p.buttons.count() == 0 and p.pending_count == 0);
    try expectNext(&f, s, .keyboard_leave);
    try expectNext(&f, s, .pointer_leave);
    try testing.expectEqual(@as(usize, 0), p.count);
    // Old keyboard descriptor delivery is discarded by the transport.
    try keymap(&f, old_key, input_keymap.len);
    try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(old_key.id) }});
    try f.event(.display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(old_ptr.id) }});
    try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 3 }});
    try testing.expect(p.keyboard.?.stamp != old_key.stamp and p.pointer.?.stamp != old_ptr.stamp and p.state == null);
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    try key(&f, 30, false);
    try testing.expectEqual(@as(usize, 0), p.count);
    try key(&f, 30, true);
    try key(&f, 30, false);
    try testing.expect((try next(&f, s, .key)).value.key.pressed);
    try testing.expect(!(try next(&f, s, .key)).value.key.pressed);
    // Remove the selected registry global, then a fresh name can bind.
    try f.event(@fromBackingInt(2), &wl.Registry.interface, 1, &.{.{ .uint = 20 }});
    try testing.expect(p.selected == null and p.keyboard == null and p.pointer == null);
    try expectNext(&f, s, .keyboard_leave);
    const replacement = try addSeat(&f, 21, "seat0");
    try testing.expect(replacement.stamp != seat.stamp and p.selected.?.stamp == replacement.stamp);
}

test "pointer frame facts stay ordered, coalesce adjacent motion and survive sibling retirement" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const p = &f.display.input;
    const top = try f.top();
    const layer = try f.layer();
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try enterKey(&f, top, &.{});
    try expectNext(&f, top, .keyboard_enter);
    try pointerEnter(&f, layer, 21.25, 15.5);
    try testing.expect(p.popFor(layer.surface) == null);
    const pointer = p.pointer.?.id;
    for (0..100) |i| try f.event(pointer, &wl.Pointer.interface, 2, &.{ .{ .uint = 6 }, .{ .fixed = .fromDouble(@floatFromInt(i)) }, .{ .fixed = .fromDouble(20.25) } });
    try button(&f, true);
    try button(&f, true);
    try button(&f, false);
    try f.event(pointer, &wl.Pointer.interface, 6, &.{.{ .uint = 0 }}); // source wheel
    try f.event(pointer, &wl.Pointer.interface, 9, &.{ .{ .uint = 0 }, .{ .int = 60 } });
    try f.event(pointer, &wl.Pointer.interface, 4, &.{ .{ .uint = 7 }, .{ .uint = 0 }, .{ .fixed = .fromInt(5) } });
    try f.event(pointer, &wl.Pointer.interface, 4, &.{ .{ .uint = 7 }, .{ .uint = 1 }, .{ .fixed = .fromInt(-3) } });
    try f.event(pointer, &wl.Pointer.interface, 7, &.{ .{ .uint = 8 }, .{ .uint = 0 } });
    try testing.expectEqual(@as(usize, 0), p.count);
    try pointerFrame(&f);
    const entered = (try next(&f, layer, .pointer_enter)).value.pointer_enter;
    try testing.expectEqual(@as(u32, 11), entered.serial);
    try testing.expectEqual(@as(f64, 21.25), entered.at.x.toDouble());
    const motion = (try next(&f, layer, .motion)).value.motion;
    try testing.expectEqual(@as(f64, 99), motion.at.x.toDouble());
    try testing.expectEqual(@as(f64, 20.25), motion.at.y.toDouble());
    try testing.expect((try next(&f, layer, .button)).value.button.pressed);
    try testing.expect(!(try next(&f, layer, .button)).value.button.pressed);
    try expectNext(&f, layer, .axis_source);
    try testing.expectEqual(@as(i32, 60), (try next(&f, layer, .axis_value120)).value.axis_value120.units);
    try testing.expectEqual(@as(i32, 5), (try next(&f, layer, .axis)).value.axis.value.toInt());
    try testing.expectEqual(@as(i32, -3), (try next(&f, layer, .axis)).value.axis.value.toInt());
    try expectNext(&f, layer, .axis_stop);
    try expectNext(&f, layer, .pointer_frame);
    try testing.expectEqual(@as(usize, 0), p.count);
    // A queued sibling key survives removal of a focused layer.
    try key(&f, 30, true);
    try key(&f, 30, false);
    try button(&f, true);
    try pointerFrame(&f);
    const retired = layer.surface;
    try layer.destroy();
    try testing.expect(p.pointer_focus == null and p.pointer_serial == null and p.buttons.count() == 0 and p.popFor(retired) == null);
    try testing.expect((try next(&f, top, .key)).value.key.pressed);
    try testing.expect(!(try next(&f, top, .key)).value.key.pressed);
    // Actual late leave referencing the zombie target is harmless.
    try f.event(pointer, &wl.Pointer.interface, 1, &.{ .{ .uint = 9 }, .{ .object = retired.id } });
    try pointerFrame(&f);
    try pointerEnter(&f, top, 4, 5);
    try pointerFrame(&f);
    try expectNext(&f, top, .pointer_enter);
    try expectNext(&f, top, .pointer_frame);
    try button(&f, false);
    try pointerFrame(&f);
    try testing.expectEqual(@as(usize, 0), p.count);
}

test "full input queue rejects whole pointer frame rather than dropping a release" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const p = &f.display.input;
    const s = try f.top();
    try pointerEnter(&f, s, 1, 2);
    try pointerFrame(&f);
    try expectNext(&f, s, .pointer_enter);
    try expectNext(&f, s, .pointer_frame);
    // 63 one-button frames consume126 slots. A two-transition frame
    // needs three; no prefix may enter the public queue.
    for (0..63) |i| {
        try button(&f, i % 2 == 0);
        try pointerFrame(&f);
    }
    try testing.expectEqual(@as(usize, 126), p.count);
    try button(&f, false);
    try button(&f, true);
    try testing.expectError(error.InputOverflow, pointerFrame(&f));
    try testing.expectEqual(@as(usize, 126), p.count);
    try testing.expect(!f.display.ready());
}

test "truncated keymap and ambiguous exact seat fail closed" {
    const baseline = try proof.fdCount();
    {
        var f: TestPeer = .{};
        try f.init(test_limits);
        defer f.deinit();
        try f.discover(true);
        try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
        try testing.expectError(error.KeymapTruncated, keymap(&f, f.display.input.keyboard.?, input_keymap.len + 1));
        try testing.expect(f.display.input.state == null and !f.display.ready());
    }
    {
        var f: TestPeer = .{};
        try f.init(test_limits);
        defer f.deinit();
        try f.discover(true);
        try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
        try testing.expectError(error.AmbiguousSeat, addSeat(&f, 21, "seat0"));
        try testing.expect(!f.display.ready());
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

const xkb = @import("input-abi");
const ms = std.time.ns_per_ms;
fn rate(f: *TestPeer, r: i32, delay: i32) !void {
    try f.event(f.display.input.keyboard.?.id, &wl.Keyboard.interface, 5, &.{ .{ .int = r }, .{ .int = delay } });
}
fn terminal(_: input.Key) bool {
    return true;
}
fn picker(k: input.Key) bool {
    return !k.modifiers.control and !k.modifiers.alt and !k.modifiers.logo and k.text_len != 0;
}
fn press(f: *TestPeer, s: *Surface, code: u32) !input.Event {
    try key(f, code, true);
    const event = try next(f, s, .key);
    try testing.expect(event.value.key.pressed and !event.value.key.repeated and event.value.key.serial == 3 and event.value.key.time == 4);
    return event;
}
fn releaseKey(f: *TestPeer, s: *Surface, code: u32) !void {
    try key(f, code, false);
    const event = try next(f, s, .key);
    try testing.expect(!event.value.key.pressed and !event.value.key.repeated and event.value.key.press_ticket == 0 and event.value.key.code == code and event.value.key.text_len == 0);
}

test "compose table is lazy, exact Unicode and ignored modifier preserve sequence" {
    const baseline = try proof.fdCount();
    {
        var f: TestPeer = .{};
        var limits = test_limits;
        limits.compose_locale = "C.UTF-8";
        try f.init(limits);
        defer f.deinit();
        try f.discover(true);
        try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
        const p = &f.display.input;
        const top = try f.top();
        const layer = try f.layer();
        try keymap(&f, p.keyboard.?, input_keymap.len);
        try rate(&f, 25, 400);
        try enterKey(&f, layer, &.{});
        try testing.expect(p.compose == null);
        try enterKey(&f, top, &.{});
        try expectNext(&f, top, .keyboard_enter);
        try testing.expect(p.compose != null);
        const dead = try press(&f, top, 31);
        try testing.expect(dead.value.key.compose_consumed and dead.value.key.text_len == 0 and !dead.value.key.repeatable);
        try testing.expect(!try f.display.armRepeat(dead, 100, 100));
        try releaseKey(&f, top, 31);
        const shift = try press(&f, top, 42);
        try testing.expect(shift.value.key.symbol == xkb.XKB_KEY_Shift_L and !shift.value.key.compose_consumed);
        try releaseKey(&f, top, 42);
        const composed = try press(&f, top, 30);
        try testing.expectEqualStrings("á", composed.value.key.utf8());
        try testing.expect(composed.value.key.compose_consumed and composed.value.key.press_ticket == 0);
        try releaseKey(&f, top, 30);
        try testing.expect(f.display.repeatDeadline() == null);
        // Leave cancels a partial sequence, including inherited-held facts.
        try testing.expect((try press(&f, top, 31)).value.key.compose_consumed);
        try releaseKey(&f, top, 31);
        try enterKey(&f, layer, &.{});
        try expectNext(&f, top, .keyboard_leave);
        try enterKey(&f, top, &.{});
        try expectNext(&f, top, .keyboard_enter);
        const plain = try press(&f, top, 30);
        try testing.expectEqualStrings("a", plain.value.key.utf8());
        try releaseKey(&f, top, 30);
        // An actual keymap replacement cancels a pending composition.
        try testing.expect((try press(&f, top, 31)).value.key.compose_consumed);
        try releaseKey(&f, top, 31);
        try keymap(&f, p.keyboard.?, input_keymap.len);
        try testing.expectEqualStrings("a", (try press(&f, top, 30)).value.key.utf8());
        try releaseKey(&f, top, 30);
        // Shortcut cancels rather than composing the next text key.
        try testing.expect((try press(&f, top, 31)).value.key.compose_consumed);
        try releaseKey(&f, top, 31);
        try modifiers(&f, 4);
        try testing.expect((try press(&f, top, 30)).value.key.text_len == 0);
        try releaseKey(&f, top, 30);
        try modifiers(&f, 0);
        try testing.expectEqualStrings("a", (try press(&f, top, 30)).value.key.utf8());
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

test "compose cancellation and bounded text result use actual XKB parser" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const s = try f.top();
    const p = &f.display.input;
    try keymap(&f, p.keyboard.?, input_keymap.len);
    // Independent deterministic table, not the production locale path.
    const context = xkb.xkb_context_new(xkb.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.ComposeFixture;
    defer xkb.xkb_context_unref(context);
    const source = "<dead_acute> <a> : \"á\" U00E1\n";
    const table = xkb.xkb_compose_table_new_from_buffer(context, source.ptr, source.len, "C.UTF-8", xkb.XKB_COMPOSE_FORMAT_TEXT_V1, xkb.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.ComposeFixture;
    defer xkb.xkb_compose_table_unref(table);
    p.compose = xkb.xkb_compose_state_new(table, xkb.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.ComposeFixture;
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    try testing.expect((try press(&f, s, 31)).value.key.compose_consumed);
    try releaseKey(&f, s, 31);
    const cancelled = try press(&f, s, 15);
    try testing.expect(cancelled.value.key.compose_consumed and cancelled.value.key.text_len == 0);
    try releaseKey(&f, s, 15);
    try testing.expectEqualStrings("a", (try press(&f, s, 30)).value.key.utf8());
}

test "requested unavailable compose locale refuses instead of silent direct fallback" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.compose_locale = "wattle-no-such-compose-locale";
    try f.init(limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const s = try f.top();
    try keymap(&f, f.display.input.keyboard.?, input_keymap.len);
    try testing.expectError(error.ComposeUnavailable, enterKey(&f, s, &.{}));
    try testing.expect(!f.display.ready() and f.display.input.compose == null);
}

test "repeat exact ticket, caller ceiling, late wake and actual input priority" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const s = try f.top();
    const sibling = try f.top();
    const p = &f.display.input;
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try rate(&f, 25, 400);
    const inherited = [_]u32{30};
    try enterKey(&f, s, std.mem.asBytes(&inherited));
    try expectNext(&f, s, .keyboard_enter);
    try key(&f, 30, true);
    try key(&f, 30, false);
    try testing.expect(p.count == 0 and f.display.repeatDeadline() == null);
    const real = try press(&f, s, 30);
    var wrong = real;
    wrong.surface = sibling.surface;
    try testing.expect(!try f.display.armRepeat(wrong, 1000 * ms, 100));
    try testing.expectError(error.InvalidRepeatLimit, f.display.armRepeat(real, 1000 * ms, 0));
    try testing.expectError(error.RepeatDeadlineOverflow, f.display.armRepeat(real, std.math.maxInt(u64), 100));
    try testing.expect(try f.display.armRepeat(real, 1000 * ms, 10));
    try testing.expect(!try f.display.armRepeat(real, 1000 * ms, 10));
    const first = 1400 * ms;
    try testing.expectEqual(@as(?u64, first), f.display.repeatDeadline());
    try testing.expect(!try f.display.advanceRepeat(first - 1, terminal));
    // An incomplete real pointer frame blocks both exposed deadline and tick.
    try pointerEnter(&f, sibling, 3, 4);
    try testing.expect(f.display.repeatDeadline() == null);
    try testing.expect(!try f.display.advanceRepeat(first, terminal));
    try pointerFrame(&f);
    try testing.expect(p.hasFor(sibling.surface));
    try testing.expect(!p.hasFor(s.surface));
    try testing.expect(f.display.repeatDeadline() == null);
    try testing.expect(!try f.display.advanceRepeat(first, terminal));
    try expectNext(&f, sibling, .pointer_enter);
    try expectNext(&f, sibling, .pointer_frame);
    try testing.expect(try f.display.advanceRepeat(first, terminal));
    const repeated = try next(&f, s, .key);
    try testing.expect(repeated.value.key.repeated and repeated.value.key.serial == null and repeated.value.key.time == null and repeated.value.key.press_ticket == 0);
    try testing.expectEqualStrings("a", repeated.value.key.utf8());
    try testing.expect(!try f.display.armRepeat(repeated, first, 10));
    try testing.expectEqual(@as(?u64, 1500 * ms), f.display.repeatDeadline());
    try modifiers(&f, 1);
    try testing.expect(try f.display.advanceRepeat(2500 * ms, terminal));
    try testing.expectEqualStrings("A", (try next(&f, s, .key)).value.key.utf8());
    try testing.expect(!try f.display.advanceRepeat(2500 * ms, terminal));
    try testing.expectEqual(@as(?u64, 2600 * ms), f.display.repeatDeadline());
    try releaseKey(&f, s, 30);
    try testing.expect(f.display.repeatDeadline() == null);
    // Same wire serial/time, same key, new physical press ticket.
    const fresh = try press(&f, s, 30);
    p.cancelActiveRepeat();
    try testing.expect(real.value.key.press_ticket != fresh.value.key.press_ticket);
    try testing.expect(!try f.display.armRepeat(real, 2700 * ms, 100));
    try testing.expect(try f.display.armRepeat(fresh, 2700 * ms, 100));
    try testing.expectEqual(@as(?u64, 3100 * ms), f.display.repeatDeadline());
    p.cancelActiveRepeat();
    try testing.expect(f.display.repeatDeadline() == null);
    try testing.expect(!try f.display.armRepeat(fresh, 2700 * ms, 100));
    try enterKey(&f, sibling, &.{});
    try expectNext(&f, s, .keyboard_leave);
    try expectNext(&f, sibling, .keyboard_enter);
    try testing.expect(!try f.display.advanceRepeat(4000 * ms, terminal));
    try testing.expect(f.display.repeatDeadline() == null);
}

test "repeat policy is caller-owned and rechecked against current modifiers" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const s = try f.top();
    const p = &f.display.input;
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try rate(&f, 25, 400);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    const plain = try press(&f, s, 30);
    try testing.expect(picker(plain.value.key));
    try testing.expect(try f.display.armRepeat(plain, 0, 100));
    try modifiers(&f, 4);
    try testing.expect(!try f.display.advanceRepeat(400 * ms, picker));
    try testing.expect(f.display.repeatDeadline() == null);
    try releaseKey(&f, s, 30);
    const ctrl = try press(&f, s, 30);
    try testing.expect(!picker(ctrl.value.key) and ctrl.value.key.modifiers.control and ctrl.value.key.repeatable);
    try testing.expect(try f.display.armRepeat(ctrl, 500 * ms, 100));
    try testing.expect(try f.display.advanceRepeat(900 * ms, terminal));
    const repeated = (try next(&f, s, .key)).value.key;
    try testing.expect(repeated.repeated and repeated.modifiers.control and repeated.text_len == 0);
    try releaseKey(&f, s, 30);
    try modifiers(&f, 0);
    const tab = try press(&f, s, 15);
    try testing.expect(!picker(tab.value.key));
    // No automatic platform policy: the caller declines this one.
    try testing.expect(f.display.repeatDeadline() == null);
    try releaseKey(&f, s, 15);
}

test "repeat cancels on rate/keymap/capability/target retirement and never resurrects tickets" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const seat = try addSeat(&f, 20, "seat0");
    const s = try f.top();
    const p = &f.display.input;
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try rate(&f, 25, 400);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    const first = try press(&f, s, 30);
    try testing.expect(try f.display.armRepeat(first, 0, 100));
    try rate(&f, 0, 0);
    try testing.expect(f.display.repeatDeadline() == null);
    try rate(&f, 25, 400);
    try testing.expect(!try f.display.armRepeat(first, 0, 100));
    try releaseKey(&f, s, 30);
    const second = try press(&f, s, 30);
    try testing.expect(try f.display.armRepeat(second, 0, 100));
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try testing.expect(f.display.repeatDeadline() == null and !try f.display.armRepeat(second, 0, 100));
    try releaseKey(&f, s, 30);
    const third = try press(&f, s, 30);
    try testing.expect(try f.display.armRepeat(third, 0, 100));
    try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 1 }});
    try testing.expect(f.display.repeatDeadline() == null and p.keyboard == null);
    try expectNext(&f, s, .keyboard_leave);
    try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 3 }});
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try rate(&f, 25, 400);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    const fourth = try press(&f, s, 30);
    try testing.expect(!try f.display.armRepeat(third, 0, 100));
    try testing.expect(try f.display.armRepeat(fourth, 0, 100));
    try s.destroy();
    try testing.expect(f.display.repeatDeadline() == null and !try f.display.advanceRepeat(1000 * ms, terminal));
}

test "actual ready socket release wins over already due local repeat" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const s = try f.top();
    const p = &f.display.input;
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try rate(&f, 25, 0);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    const real = try press(&f, s, 30);
    const now = try client.wait.nowNs();
    try testing.expect(try f.display.armRepeat(real, now, 100));
    const words = [_]u32{ @backingInt(p.keyboard.?.id), 24 << 16 | 3, 9, 10, 30, 0 };
    try proof.sendFragment(f.fd, std.mem.asBytes(&words), &.{});
    var interest = try f.display.interest();
    var fds = [_]linux.pollfd{interest.poll};
    // Exact expired wait contract unchanged; sample actual readiness
    // before advancing a due timer.
    try testing.expectEqual(client.wait.Result.timeout, try client.wait.until(&fds, now));
    try testing.expectEqual(client.wait.Result.ready, try client.wait.readyNow(&fds));
    interest.poll.revents = fds[0].revents;
    try f.display.advance(interest);
    try testing.expect(!try f.display.advanceRepeat(try client.wait.nowNs(), terminal));
    try testing.expect(!(try next(&f, s, .key)).value.key.pressed);
    try testing.expect(f.display.repeatDeadline() == null);
}

test "oversized composed result refuses without truncated text publication" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const s = try f.top();
    const p = &f.display.input;
    try keymap(&f, p.keyboard.?, input_keymap.len);
    const context = xkb.xkb_context_new(xkb.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.ComposeFixture;
    defer xkb.xkb_context_unref(context);
    const source = "<dead_acute> <a> : \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n";
    const table = xkb.xkb_compose_table_new_from_buffer(context, source.ptr, source.len, "C.UTF-8", xkb.XKB_COMPOSE_FORMAT_TEXT_V1, xkb.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.ComposeFixture;
    defer xkb.xkb_compose_table_unref(table);
    p.compose = xkb.xkb_compose_state_new(table, xkb.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.ComposeFixture;
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    try testing.expect((try press(&f, s, 31)).value.key.compose_consumed);
    try releaseKey(&f, s, 31);
    try testing.expectError(error.InputTextLimit, key(&f, 30, true));
    try testing.expect(p.count == 0 and !f.display.ready());
    try testing.expect(f.display.repeatDeadline() == null);
}

test "repeat reschedule overflow and explicit cancellation do not publish a prefix" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    try testing.expectEqual(try addSeat(&f, 20, "seat0"), f.display.input.selected.?);
    const s = try f.top();
    const p = &f.display.input;
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try rate(&f, 25, 0);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    const real = try press(&f, s, 30);
    try testing.expect(try f.display.armRepeat(real, std.math.maxInt(u64) - 1, 100));
    try testing.expectError(error.RepeatDeadlineOverflow, f.display.advanceRepeat(std.math.maxInt(u64), terminal));
    try testing.expectEqual(@as(usize, 0), p.count);
    p.cancelRepeat();
    try testing.expect(!try f.display.armRepeat(real, 0, 100));
    try releaseKey(&f, s, 30);
    try rate(&f, 0, 0);
    const disabled = try press(&f, s, 30);
    try testing.expectEqual(@as(u64, 0), disabled.value.key.press_ticket);
    try testing.expect(!try f.display.armRepeat(disabled, 0, 100));
    std.debug.print("bounded input owner {d} bytes, event {d} bytes\n", .{ @sizeOf(window.InputOwner), @sizeOf(input.Event) });
}

const cursor = @import("cursor.zig");
fn cursorFixture(f: *TestPeer, mode: cursor.Mode) !void {
    var limits = test_limits;
    limits.cursor_mode = mode;
    try f.init(limits);
    errdefer f.deinit();
    try f.discover(true);
    try f.event(f.display.shm.?.id, &wl.Shm.interface, 0, &.{.{ .uint = 0 }}); // ARGB8888
    try testing.expectEqual(try addSeat(f, 20, "seat0"), f.display.input.selected.?);
}
fn cursorRequest(d: *Display, id: wire.ObjectId, opcode: u16, expected: []const u32) !usize {
    const data = d.conn.testSession().pending().bytes;
    var offset: usize = 0;
    var count: usize = 0;
    while (offset < data.len) {
        const header = wire.wire.Header.decode(data[offset..][0..8]);
        if (header.object == id and header.opcode == opcode) {
            const payload = data[offset + 8 ..][0 .. header.size - 8];
            if (expected.len != 0) {
                try testing.expectEqual(expected.len * 4, payload.len);
                for (expected, 0..) |word, i| try testing.expectEqual(word, std.mem.readInt(u32, payload[i * 4 ..][0..4], @import("builtin").cpu.arch.endian()));
            }
            count += 1;
        }
        offset += header.size;
    }
    return count;
}

test "cursor fallback is one sealed immutable buffer, exact enter serial and remap" {
    const baseline = try proof.fdCount();
    {
        var f: TestPeer = .{};
        try cursorFixture(&f, .prefer_shape);
        defer f.deinit();
        const s = try f.top();
        const p = &f.display.input;
        const c = &p.cursor;
        try pointerEnter(&f, s, 5, 6);
        try pointerFrame(&f);
        const focus = p.cursorFocus().?;
        try testing.expect(c.manager == null and c.device == null and c.applied == .fallback and c.allocations == 1);
        const surface = c.surface.?;
        const buffer = c.buffer.?;
        const raw = f.display.conn.testSession();
        try testing.expectEqual(@as(usize, 1), raw.pending().fds.len);
        const fd = raw.pending().fds[0];
        const seals = linux.F.SEAL_GROW | linux.F.SEAL_SHRINK | linux.F.SEAL_SEAL;
        try testing.expectEqual(@as(usize, seals), linux.fcntl(fd, linux.F.GET_SEALS, 0));
        var actual: [cursor.side * cursor.side]u32 = undefined;
        try testing.expectEqual(@as(usize, cursor.bytes), linux.pread(fd, std.mem.asBytes(&actual), cursor.bytes, 0));
        // Independent logical grid oracle, each logical pixel becomes a 2x2 block.
        for (0..24) |y| for (0..24) |x| {
            const outline = y >= 1 and y <= 20 and x >= 1 and (x <= @min(y, 13) or (y >= 12 and x >= 5 and x <= 8));
            const fill = y >= 3 and y <= 17 and x >= 2 and x + 1 <= @min(y, 12);
            const expected: u32 = if (!outline) 0 else if (fill) 0xffffffff else 0xff151515;
            for (0..2) |dy| for (0..2) |dx| try testing.expectEqual(expected, actual[(y * 2 + dy) * 48 + x * 2 + dx]);
        };
        // Pinned libwayland server wl_shm_create_pool maps shared RW.
        // The fallback must admit that mapping without retaining client
        // write authority or modifying the published bytes.
        const server_map = linux.mmap(null, cursor.bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(server_map));
        // zig-audit: acknowledge ptr_from_int
        // reason: The immediately preceding successful mmap returned this page-aligned server-style test mapping.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.munmap(@ptrFromInt(server_map), cursor.bytes)));
        try testing.expectEqual(linux.E.PERM, linux.errno(linux.ftruncate(fd, 1)));
        try testing.expectEqual(@as(usize, 1), try cursorRequest(f.display, focus.pointer.id, 0, &.{ 11, @backingInt(surface.id), 1, 1 }));
        try testing.expectEqual(@as(usize, 1), try cursorRequest(f.display, surface.id, 1, &.{ @backingInt(buffer.id), 0, 0 }));
        try testing.expectEqual(@as(usize, 1), try cursorRequest(f.display, surface.id, 8, &.{2}));
        try testing.expectEqual(@as(usize, 0), try cursorRequest(f.display, surface.id, 3, &.{}));
        const size = raw.queuedBytes();
        try f.display.setCursor(focus, .default);
        try testing.expectEqual(size, raw.queuedBytes());
        try testing.expectError(error.CursorShapeUnavailable, f.display.setCursor(focus, .text));
        try testing.expectEqual(size, raw.queuedBytes());
        try f.display.setCursor(focus, null);
        try testing.expect(c.applied == .hidden);
        try f.display.setCursor(focus, .default);
        try testing.expectEqual(@as(usize, 2), try cursorRequest(f.display, surface.id, 6, &.{}));
        try testing.expectEqual(buffer.stamp, c.buffer.?.stamp);
        // Re-enter with same numeric serial: exact local occurrence still changes.
        try pointerEnter(&f, s, 8, 9);
        try pointerFrame(&f);
        const next_focus = p.cursorFocus().?;
        try testing.expect(next_focus.serial == focus.serial and next_focus.occurrence != focus.occurrence);
        try testing.expectError(error.StaleCursorFocus, f.display.setCursor(focus, null));
        try testing.expectEqual(@as(usize, 3), try cursorRequest(f.display, surface.id, 1, &.{ @backingInt(buffer.id), 0, 0 }));
        try testing.expectEqual(@as(u64, 1), c.allocations);
        try testing.expectEqual(@as(usize, 1), raw.pending().fds.len);
        try testing.expectEqual(@as(usize, 0), f.display.mapped_bytes);
        try testing.expectError(error.CursorFocusLive, f.display.retireCursor());
        try s.destroy();
        try testing.expectError(error.StaleCursorFocus, f.display.setCursor(next_focus, .default));
        try f.display.retireCursor();
        try testing.expect(c.buffer == null and c.surface == null and c.mode == .disabled);
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}

test "shape version, exact focus and pointer capability own one device" {
    var f: TestPeer = .{};
    try cursorFixture(&f, .prefer_shape);
    defer f.deinit();
    try f.global(21, "wp_cursor_shape_manager_v1", 1);
    const p = &f.display.input;
    const c = &p.cursor;
    const s = try f.top();
    const layer = try f.layer();
    try pointerEnter(&f, s, 5, 6);
    try pointerFrame(&f);
    const first = p.cursorFocus().?;
    const device = c.device.?;
    try testing.expect(c.applied == .shape and c.applied.shape == .default and c.allocations == 0);
    try testing.expectEqual(@as(usize, 1), try cursorRequest(f.display, device.id, 1, &.{ first.serial, 1 }));
    const size = f.display.conn.testSession().queuedBytes();
    try testing.expectError(error.CursorShapeUnavailable, f.display.setCursor(first, .all_resize));
    try testing.expectEqual(size, f.display.conn.testSession().queuedBytes());
    try f.display.setCursor(first, .text);
    try testing.expect(c.applied == .shape and c.applied.shape == .text);
    try f.display.setCursor(first, null);
    try f.display.setCursor(first, .default);
    try pointerEnter(&f, layer, 5, 6);
    try pointerFrame(&f);
    const second = p.cursorFocus().?;
    try testing.expectError(error.StaleCursorFocus, f.display.setCursor(first, .text));
    try testing.expectEqual(device.stamp, c.device.?.stamp);
    try f.event(p.selected.?.id, &wl.Seat.interface, 0, &.{.{ .uint = 2 }});
    try testing.expect(c.device == null and p.pointer == null and p.cursorFocus() == null);
    try testing.expectError(error.StaleCursorFocus, f.display.setCursor(second, .default));
    try f.event(p.selected.?.id, &wl.Seat.interface, 0, &.{.{ .uint = 3 }});
    try pointerEnter(&f, s, 6, 7);
    try pointerFrame(&f);
    try testing.expect(c.device.?.stamp != device.stamp and p.pointer.?.stamp != first.pointer.stamp);
    try testing.expect(c.allocations == 0 and c.surface == null);
}

test "late advertised shape manager replaces fallback, v2 shape and manager loss are explicit" {
    var f: TestPeer = .{};
    try cursorFixture(&f, .prefer_shape);
    defer f.deinit();
    const p = &f.display.input;
    const c = &p.cursor;
    const s = try f.top();
    try pointerEnter(&f, s, 1, 2);
    try pointerFrame(&f);
    const focus = p.cursorFocus().?;
    const fallback = c.buffer.?;
    try f.global(21, "wp_cursor_shape_manager_v1", 2);
    try testing.expect(c.applied == .shape and c.applied.shape == .default and c.device != null);
    try testing.expectEqual(fallback.stamp, c.buffer.?.stamp);
    try f.display.setCursor(focus, .all_resize);
    try testing.expect(c.applied.shape == .all_resize);
    try testing.expectError(error.CursorManagerRemoved, f.event(@fromBackingInt(2), &wl.Registry.interface, 1, &.{.{ .uint = 21 }}));
    try testing.expect(!f.display.ready());
}

test "partial cursor buffer construction closes exact queued descriptor on owner teardown" {
    const before = try proof.fdCount();
    {
        var f: TestPeer = .{};
        try cursorFixture(&f, .shm);
        defer f.deinit();
        const s = try f.top();
        try testing.expect((try f.display.flushSome()) == .transferred);
        const raw = f.display.conn.testSession();
        try testing.expectEqual(@as(usize, 0), raw.queuedBytes());
        // create_pool fits; create_buffer does not.
        raw.limits.outgoing_bytes = 16;
        try testing.expectError(error.CapacityExceeded, pointerEnter(&f, s, 1, 2));
        try testing.expect((f.display.conn.failure() orelse return error.ExpectedFailure) == error.CapacityExceeded);
        try testing.expectEqual(@as(usize, 1), raw.pending().fds.len);
        try testing.expect(f.display.input.cursor.applied == .none and f.display.input.cursor.allocations == 0);
    }
    try testing.expectEqual(before, try proof.fdCount());
}

test "exact Hyprland seat selection and duplicate global preserve existing device authority" {
    var f: TestPeer = .{};
    var limits = test_limits;
    limits.seat_name = "Hyprland";
    try f.init(limits);
    defer f.deinit();
    try f.discover(true);
    const ignored_seat = try addSeat(&f, 19, "seat0");
    try testing.expectEqual(@as(?u32, 8), f.display.conn.requests().versionOf(protocol.handle(ignored_seat)));
    const p = &f.display.input;
    try testing.expect(p.selected == null and p.keyboard == null and p.pointer == null);
    const selected = try addSeat(&f, 20, "Hyprland");
    try testing.expectEqual(selected, p.selected.?);
    const keyboard = p.keyboard.?;
    const pointer = p.pointer.?;
    const s = try f.top();
    try keymap(&f, keyboard, input_keymap.len);
    try enterKey(&f, s, &.{});
    try testing.expectEqual(s.surface, (try next(&f, s, .keyboard_enter)).surface);
    try key(&f, 30, true);
    try testing.expectEqualStrings("a", (try next(&f, s, .key)).value.key.utf8());
    try testing.expectError(error.DuplicateSeat, f.global(20, "wl_seat", 8));
    try testing.expectEqual(selected, p.selected.?);
    try testing.expectEqual(keyboard, p.keyboard.?);
    try testing.expectEqual(pointer, p.pointer.?);
}

test "click sequences follow real reception time motion modifiers and pointer occurrence" {
    var f: TestPeer = .{};
    try f.init(test_limits);
    defer f.deinit();
    try f.discover(true);
    const seat = try addSeat(&f, 20, "seat0");
    const p = &f.display.input;
    const s = try f.top();
    const other = try f.layer();
    try keymap(&f, p.keyboard.?, input_keymap.len);
    try enterKey(&f, s, &.{});
    try expectNext(&f, s, .keyboard_enter);
    try pointerEnter(&f, s, 10, 10);
    try pointerFrame(&f);
    try expectNext(&f, s, .pointer_enter);
    try expectNext(&f, s, .pointer_frame);
    const Step = struct { time: u32, code: u32 = 272, press: bool, count: u8 };
    const Sequence = struct {
        fn send(peer: *TestPeer, target: *Surface, step: Step) !void {
            try peer.event(peer.display.input.pointer.?.id, &wl.Pointer.interface, 3, &.{ .{ .uint = 12 }, .{ .uint = step.time }, .{ .uint = step.code }, .{ .uint = @intFromBool(step.press) } });
            try pointerFrame(peer);
            const event = try next(peer, target, .button);
            try testing.expectEqual(step.count, event.value.button.clicks);
            try testing.expectEqual(step.press, event.value.button.pressed);
            try expectNext(peer, target, .pointer_frame);
        }
    };
    for ([_]Step{
        .{ .time = 0xffffff00, .press = true, .count = 1 },
        .{ .time = 0xffffff01, .press = false, .count = 0 },
        .{ .time = 0xffffff80, .press = true, .count = 2 },
        .{ .time = 0xffffff81, .press = false, .count = 0 },
        .{ .time = 20, .press = true, .count = 3 },
        .{ .time = 21, .press = false, .count = 0 },
        .{ .time = 520, .press = true, .count = 1 },
        .{ .time = 521, .press = false, .count = 0 },
    }) |step| try Sequence.send(&f, s, step);
    // Motion away and back, even coalesced in one frame, cancels sequence.
    for ([_]f64{ 15, 10 }) |x| try f.event(p.pointer.?.id, &wl.Pointer.interface, 2, &.{ .{ .uint = 530 }, .{ .fixed = .fromDouble(x) }, .{ .fixed = .fromInt(10) } });
    try pointerFrame(&f);
    try testing.expectEqual(@as(f64, 10), (try next(&f, s, .motion)).value.motion.at.x.toDouble());
    try expectNext(&f, s, .pointer_frame);
    try Sequence.send(&f, s, .{ .time = 540, .press = true, .count = 1 });
    // Duplicate press is ignored, and a chord cannot extend a sequence.
    try button(&f, true);
    try testing.expectEqual(@as(usize, 0), p.pending_count);
    try Sequence.send(&f, s, .{ .time = 550, .code = 273, .press = true, .count = 1 });
    try Sequence.send(&f, s, .{ .time = 560, .press = false, .count = 0 });
    try Sequence.send(&f, s, .{ .time = 570, .code = 273, .press = false, .count = 0 });
    try Sequence.send(&f, s, .{ .time = 580, .press = true, .count = 1 });
    try Sequence.send(&f, s, .{ .time = 590, .press = false, .count = 0 });
    try modifiers(&f, 1);
    try Sequence.send(&f, s, .{ .time = 600, .press = true, .count = 1 });
    try Sequence.send(&f, s, .{ .time = 610, .press = false, .count = 0 });
    try pointerEnter(&f, other, 10, 10);
    try pointerFrame(&f);
    try expectNext(&f, s, .pointer_leave);
    try expectNext(&f, s, .pointer_frame);
    try expectNext(&f, other, .pointer_enter);
    try expectNext(&f, other, .pointer_frame);
    try Sequence.send(&f, other, .{ .time = 620, .press = true, .count = 1 });
    try Sequence.send(&f, other, .{ .time = 630, .press = false, .count = 0 });
    try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 2 }});
    try expectNext(&f, other, .pointer_leave);
    try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 3 }});
    try pointerEnter(&f, other, 10, 10);
    try pointerFrame(&f);
    try expectNext(&f, other, .pointer_enter);
    try expectNext(&f, other, .pointer_frame);
    try Sequence.send(&f, other, .{ .time = 640, .press = true, .count = 1 });
    try Sequence.send(&f, other, .{ .time = 650, .press = false, .count = 0 });
}

test "pointer capture keeps exact signed metadata and ready AR24 image epochs" {
    const ext = protocols.ext;
    const Cursor = ext.ImageCopyCaptureCursorSessionV1;
    const Session = ext.ImageCopyCaptureSessionV1;
    const Copy = ext.ImageCopyCaptureFrameV1;
    const baseline = try proof.fdCount();
    {
        var f: TestPeer = .{};
        var limits = test_limits;
        limits.output_capture = true;
        try f.init(limits);
        defer f.deinit();
        try f.discover(false);
        const d = f.display;
        try f.global(18, "ext_output_image_capture_source_manager_v1", 1);
        try f.global(19, "ext_image_copy_capture_manager_v1", 1);
        const out = d.outputs[0].?.object;
        const id: window.OutputId = @fromBackingInt(out.stamp);
        try testing.expect(!d.cursorCaptureAvailable());
        try testing.expectError(error.CaptureUnavailable, d.beginCaptureWithCursor(id));
        const seat = try addSeat(&f, 20, "seat0");
        // zig-audit: acknowledge discard
        // reason: The unselected seat is deliberately not a cursor authority.
        _ = try addSeat(&f, 21, "other");
        try testing.expect(d.cursorCaptureAvailable());
        try d.beginCaptureWithCursor(id);
        const owner = d.capture_owner.?;
        const metadata = owner.cursor.?.metadata;
        const session = owner.cursor.?.session;
        const main = owner.live.?.session;
        const source = owner.live.?.source;
        const manager = owner.copies.?.object;
        try testing.expectEqual(@as(usize, 1), try cursorRequest(d, manager.id, 0, &.{ @backingInt(main.id), @backingInt(source.id), 0 }));
        try testing.expectEqual(@as(usize, 1), try cursorRequest(d, manager.id, 1, &.{ @backingInt(metadata.id), @backingInt(source.id), @backingInt(d.input.pointer.?.id) }));
        try testing.expectEqual(@as(usize, 1), try cursorRequest(d, metadata.id, 1, &.{@backingInt(session.id)}));
        try f.event(main.id, &Session.interface, 0, &.{ .{ .uint = 8 }, .{ .uint = 8 } });
        try f.event(main.id, &Session.interface, 1, &.{.{ .uint = 1 }});
        try f.event(main.id, &Session.interface, 4, &.{});
        try testing.expectEqual(.ready, d.captureStatus());

        // Initial empty cursor constraints while outside the captured output.
        try f.event(session.id, &Session.interface, 0, &.{ .{ .uint = 0 }, .{ .uint = 0 } });
        try f.event(session.id, &Session.interface, 4, &.{});
        try testing.expectEqual(.constraints, d.cursorCaptureStatus());
        try testing.expect(!d.capturedCursor().?.visible);
        try d.requestCursorCapture();
        try testing.expect(owner.cursor.?.frame == null);

        try f.event(metadata.id, &Cursor.interface, 0, &.{});
        try f.event(metadata.id, &Cursor.interface, 2, &.{ .{ .int = -2 }, .{ .int = 13 } });
        try f.event(metadata.id, &Cursor.interface, 3, &.{ .{ .int = 1 }, .{ .int = 2 } });
        try f.event(session.id, &Session.interface, 0, &.{ .{ .uint = 2 }, .{ .uint = 2 } });
        try f.event(session.id, &Session.interface, 1, &.{.{ .uint = 1 }}); // XRGB is not a cursor image.
        try f.event(session.id, &Session.interface, 1, &.{.{ .uint = 0 }});
        try f.event(session.id, &Session.interface, 4, &.{});
        try testing.expectEqual(.ready, d.cursorCaptureStatus());
        try testing.expect(!d.capturedCursor().?.visible);
        try d.requestCursorCapture();
        var frame = owner.cursor.?.frame.?;
        try testing.expectEqual(.copying, d.cursorCaptureStatus());
        try testing.expectError(error.CaptureNotReady, d.requestCursorCapture());
        // Actual server-side SHM descriptor received on the peer socket.
        try testing.expect((try d.flushSome()) == .transferred);
        var request_bytes: [8192]u8 = undefined;
        var received: [4]wire.Fd = undefined;
        var used: usize = 0;
        try testing.expect((try proof.receiveFragment(f.fd, &request_bytes, &received, &used)) > 0);
        try testing.expectEqual(@as(usize, 1), used);
        const old_fd = received[0];
        defer proof.close(old_fd);
        const first: [16]u8 = .{ 1, 2, 3, 64, 4, 8, 12, 128, 16, 32, 48, 192, 20, 40, 60, 255 };
        try testing.expectEqual(first.len, linux.pwrite(old_fd, &first, first.len, 0));
        try f.event(frame.id, &Copy.interface, 0, &.{.{ .uint = 0 }});
        try f.event(frame.id, &Copy.interface, 2, &.{ .{ .uint = 0 }, .{ .uint = 1 }, .{ .uint = 12 } });
        try testing.expect(!d.capturedCursor().?.visible);
        try f.event(frame.id, &Copy.interface, 3, &.{});
        const published = d.capturedCursor().?;
        try testing.expect(published.visible);
        try testing.expectEqual([2]i32{ -2, 13 }, published.position);
        try testing.expectEqual([2]i32{ 1, 2 }, published.hotspot);
        try testing.expectEqual(wl.Shm.Format.argb8888, published.pixels.?.format);
        try testing.expectEqualSlices(u8, &first, published.pixels.?.bytes);

        try d.requestCursorCapture();
        frame = owner.cursor.?.frame.?;
        const second: [16]u8 = @splat(27);
        try testing.expectEqual(second.len, linux.pwrite(old_fd, &second, second.len, 0));
        try f.event(metadata.id, &Cursor.interface, 2, &.{ .{ .int = 4 }, .{ .int = -3 } });
        try f.event(metadata.id, &Cursor.interface, 3, &.{ .{ .int = 0 }, .{ .int = 1 } });
        const moved = d.capturedCursor().?;
        try testing.expect(moved.sequence > published.sequence);
        try testing.expectEqual([2]i32{ 4, -3 }, moved.position);
        try testing.expectEqual([2]i32{ 1, 2 }, moved.hotspot);
        try testing.expectEqualSlices(u8, &first, moved.pixels.?.bytes);
        try f.event(frame.id, &Copy.interface, 0, &.{.{ .uint = 0 }});
        try f.event(frame.id, &Copy.interface, 2, &.{ .{ .uint = 0 }, .{ .uint = 2 }, .{ .uint = 12 } });
        try f.event(frame.id, &Copy.interface, 3, &.{});
        try testing.expectEqual([2]i32{ 0, 1 }, d.capturedCursor().?.hotspot);
        try testing.expectEqualSlices(u8, &second, d.capturedCursor().?.pixels.?.bytes);

        // Resize invalidates old pixels and cancels the exact pending backing.
        try d.requestCursorCapture();
        const stale = owner.cursor.?.frame.?;
        try f.event(session.id, &Session.interface, 0, &.{ .{ .uint = 3 }, .{ .uint = 1 } });
        try testing.expect(!d.capturedCursor().?.visible);
        try f.event(session.id, &Session.interface, 1, &.{.{ .uint = 0 }});
        try f.event(session.id, &Session.interface, 4, &.{});
        try testing.expectEqual(.ready, d.cursorCaptureStatus());
        try testing.expect(owner.cursor.?.frame == null);
        try f.event(stale.id, &Copy.interface, 3, &.{});
        try testing.expect(!d.capturedCursor().?.visible);
        try d.requestCursorCapture();
        frame = owner.cursor.?.frame.?;
        try testing.expect(!std.meta.eql(stale, frame));
        try f.event(frame.id, &Copy.interface, 4, &.{.{ .uint = 1 }}); // buffer_constraints
        try testing.expectEqual(.ready, d.cursorCaptureStatus());
        try testing.expect(!d.capturedCursor().?.visible);
        try d.requestCursorCapture();
        frame = owner.cursor.?.frame.?;
        try testing.expect((try d.flushSome()) == .transferred);
        used = 0;
        try testing.expect((try proof.receiveFragment(f.fd, &request_bytes, &received, &used)) > 0);
        try testing.expectEqual(@as(usize, 2), used);
        defer for (received[0..used]) |fd| proof.close(fd);
        const latest_fd = received[1];
        const third: [12]u8 = @splat(37);
        try testing.expectEqual(third.len, linux.pwrite(latest_fd, &third, third.len, 0));
        try testing.expectEqual(second.len, linux.pwrite(old_fd, &second, second.len, 0));
        try f.event(frame.id, &Copy.interface, 0, &.{.{ .uint = 0 }});
        try f.event(frame.id, &Copy.interface, 2, &.{ .{ .uint = 0 }, .{ .uint = 3 }, .{ .uint = 12 } });
        try f.event(frame.id, &Copy.interface, 3, &.{});
        try testing.expectEqualSlices(u8, &third, d.capturedCursor().?.pixels.?.bytes);
        try testing.expectEqual(@as(u32, 3), d.capturedCursor().?.pixels.?.extent.width);

        try d.requestCursorCapture();
        const canceled = owner.cursor.?.frame.?;
        try f.event(metadata.id, &Cursor.interface, 1, &.{});
        try testing.expect(!d.capturedCursor().?.visible);
        try testing.expect(d.capturedCursor().?.pixels == null);
        try f.event(canceled.id, &Copy.interface, 3, &.{});
        try d.requestCursorCapture();
        try testing.expect(owner.cursor.?.frame == null);
        try f.event(metadata.id, &Cursor.interface, 0, &.{});
        try f.event(metadata.id, &Cursor.interface, 2, &.{ .{ .int = 1 }, .{ .int = 1 } });
        try f.event(metadata.id, &Cursor.interface, 3, &.{ .{ .int = 2 }, .{ .int = 0 } });
        try testing.expect(!d.capturedCursor().?.visible);
        try d.requestCursorCapture();
        try f.event(seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 2 }}); // removes exact pointer
        try testing.expectEqual(.idle, d.cursorCaptureStatus());
        try testing.expectEqual(.idle, d.captureStatus());
        try testing.expect(d.capturedCursor() == null);
    }
    try testing.expectEqual(baseline, try proof.fdCount());
}
