//! Real Windows CPU Zoo consumer. Private mode isolates the clipboard and
//! window station; visible mode only presents and verifies the client pixels.
const std = @import("std");
const window = @import("wattle_window_win32");
const platform = @import("wattle_platform_win32");
const render = @import("wattle_render");
const ui = if (@import("builtin").is_test) void else @import("wattle_ui");
const abi = @import("win32-abi");
const Scene = @import("scene.zig").Scene;
const Extent = window.Extent;

const initial: Extent = .{ .width = 720, .height = 520 };
const resized: Extent = .{ .width = 832, .height = 584 };
const limits: window.Limits = .{ .windows = 2, .max_side = 2048, .max_surface_bytes = 4 * 1024 * 1024, .max_mapped_bytes = 4 * 1024 * 1024 };
const seed = 7;
const dose = 64;

const PrivateStation = struct {
    station: abi.HWINSTA,
    desktop: abi.HDESK,
    original_station: abi.HWINSTA,
    original_desktop: abi.HDESK,

    fn create() !PrivateStation {
        const original_station = abi.GetProcessWindowStation() orelse return error.WindowStation;
        const original_desktop = abi.GetThreadDesktop(abi.GetCurrentThreadId()) orelse return error.Desktop;
        var ascii: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&ascii, "WattleCpuProof-{d}", .{abi.GetCurrentProcessId()});
        var wide: [65]u16 = undefined;
        const count = try std.unicode.utf8ToUtf16Le(&wide, name);
        wide[count] = 0;
        const station = abi.CreateWindowStationW(wide[0..count :0], abi.CWF_CREATE_ONLY, abi.WINSTA_ALL_ACCESS, null) orelse return error.WindowStation;
        errdefer require(abi.CloseWindowStation(station) != 0);
        if (abi.SetProcessWindowStation(station) == 0) return error.WindowStation;
        errdefer require(abi.SetProcessWindowStation(original_station) != 0);
        var flags: abi.USEROBJECTFLAGS = undefined;
        var required: u32 = 0;
        if (abi.GetUserObjectInformationW(station, abi.UOI_FLAGS, &flags, @sizeOf(abi.USEROBJECTFLAGS), &required) == 0 or
            flags.dwFlags & abi.WSF_VISIBLE != 0) return error.InteractiveStation;
        const desktop = abi.CreateDesktopW(std.unicode.utf8ToUtf16LeStringLiteral("Proof"), null, null, 0, abi.DESKTOP_CREATEWINDOW | abi.DESKTOP_READOBJECTS | abi.DESKTOP_WRITEOBJECTS, null) orelse return error.Desktop;
        errdefer require(abi.CloseDesktop(desktop) != 0);
        if (abi.SetThreadDesktop(desktop) == 0) return error.Desktop;
        return .{ .station = station, .desktop = desktop, .original_station = original_station, .original_desktop = original_desktop };
    }

    fn destroy(self: PrivateStation) void {
        require(abi.SetProcessWindowStation(self.original_station) != 0);
        require(abi.SetThreadDesktop(self.original_desktop) != 0);
        require(abi.CloseDesktop(self.desktop) != 0);
        require(abi.CloseWindowStation(self.station) != 0);
    }
};

fn require(success: bool) void {
    // zig-audit: acknowledge panic
    // reason: A failed retirement of a resource uniquely owned by the canary invalidates its lifecycle proof.
    if (!success) @panic("Win32 Zoo retirement failed");
}

/// Independent DIB readback of the actual HWND. Private stations can issue
/// WM_PRINTCLIENT; the operator-authorized visible path reads the client DC.
fn compareClient(hwnd: window.Hwnd, layout: window.geometry.Layout, expected: []const u8, visible: bool) !void {
    const dc = abi.CreateCompatibleDC(null) orelse return error.CaptureDC;
    defer require(abi.DeleteDC(dc) != 0);
    var bitmap_info: abi.BITMAPINFO = std.mem.zeroes(abi.BITMAPINFO);
    bitmap_info.bmiHeader.biSize = @sizeOf(abi.BITMAPINFOHEADER);
    bitmap_info.bmiHeader.biWidth = @intCast(layout.extent.width);
    bitmap_info.bmiHeader.biHeight = -@as(i32, @intCast(layout.extent.height));
    bitmap_info.bmiHeader.biPlanes = 1;
    bitmap_info.bmiHeader.biBitCount = 32;
    bitmap_info.bmiHeader.biCompression = abi.BI_RGB;
    var bits: abi.LPVOID = null;
    const bitmap = abi.CreateDIBSection(dc, &bitmap_info, abi.DIB_RGB_COLORS, &bits, null, 0) orelse return error.CaptureBitmap;
    defer require(abi.DeleteObject(bitmap) != 0);
    const previous = abi.SelectObject(dc, bitmap) orelse return error.CaptureBitmap;
    if (@intFromPtr(previous) == std.math.maxInt(usize)) return error.CaptureBitmap;
    defer require(abi.SelectObject(dc, previous) != null);
    if (visible) {
        const source = abi.GetDC(hwnd) orelse return error.CaptureDC;
        defer require(abi.ReleaseDC(hwnd, source) != 0);
        if (abi.BitBlt(dc, 0, 0, @intCast(layout.extent.width), @intCast(layout.extent.height), source, 0, 0, abi.SRCCOPY) == 0) return error.CapturePixels;
    } else {
        // zig-audit: acknowledge discard
        // reason: WM_PRINTCLIENT has no useful return value; the independent pixel comparison observes the draw.
        _ = abi.SendMessageW(hwnd, abi.WM_PRINTCLIENT, @intFromPtr(dc), 0);
    }
    if (abi.GdiFlush() == 0) return error.CapturePixels;
    // zig-audit: acknowledge ptr_cast
    // reason: Read exactly the declared GDI allocation owned by this canary.
    const pixels: [*]const u8 = @ptrCast(bits orelse return error.CaptureBitmap);
    for (0..layout.bytes / 4) |i| {
        const offset = i * 4;
        if (!std.mem.eql(u8, expected[offset..][0..3], pixels[offset..][0..3])) return error.PixelMismatch;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(expected, &digest, .{});
    std.debug.print("CPU {d}x{d} RGB {d} exact sha256 {s}\n", .{ layout.extent.width, layout.extent.height, layout.bytes / 4, std.fmt.bytesToHex(digest, .lower) });
}

fn draw(comptime with_scene: bool, allocator: std.mem.Allocator, surface: *window.Surface, scene: if (with_scene) *Scene else void, iteration: u32, visible: bool) !void {
    const frame = try surface.begin();
    var borrowed = true;
    // The canary owns this exact active frame until submission.
    errdefer if (borrowed) surface.cancel(frame) catch |err| std.debug.panic("frame retirement: {t}", .{err});
    const buffer = try frame.buffer(surface);
    const target = try render.Target.init(buffer.pixels, .{
        .width_px = buffer.layout.extent.width,
        .height_px = buffer.layout.extent.height,
        .stride_bytes = buffer.layout.stride,
        .max_bytes = buffer.layout.bytes,
    });
    if (comptime !with_scene) {
        const canvas = try render.Canvas.root(target);
        try canvas.fill(.{ .red = 18, .green = 47, .blue = 91 });
        try canvas.fillRect(.{ .x = 1, .y = 1, .width = 31, .height = 23 }, .{ .red = 201, .green = 79, .blue = 27 });
    } else {
        try scene.draw(target, seed, iteration, dose);
    }
    const expected = try allocator.dupe(u8, buffer.pixels);
    defer allocator.free(expected);
    borrowed = false;
    try surface.present(frame);
    try std.testing.expectError(error.StaleFrame, frame.buffer(surface));
    try surface.show();
    try compareClient(try surface.windowHandle(), buffer.layout, expected, visible);
}

fn send(hwnd: window.Hwnd, message: u32, wparam: usize, payload: u32) void {
    // zig-audit: acknowledge discard
    // reason: The private proof observes the ordered input events, not the default procedure's message-specific result.
    _ = abi.SendMessageW(hwnd, message, wparam, @intCast(payload));
}

fn drainInput(surface: *window.Surface) !void {
    for (0..window.input_capacity) |_| {
        if ((try surface.nextInput()) == null) return;
    }
    try std.testing.expect((try surface.nextInput()) == null);
}

fn packedPoint(x: i32, y: i32) !u32 {
    const sx = std.math.cast(i16, x) orelse return error.PointRange;
    const sy = std.math.cast(i16, y) orelse return error.PointRange;
    return @as(u16, @bitCast(sx)) | (@as(u32, @as(u16, @bitCast(sy))) << 16);
}

fn proveInput(display: *window.Display, first: *window.Surface, second: *window.Surface) !void {
    const t = std.testing;
    try t.expect(!(try display.pump(128)).quit);
    try drainInput(first);
    try drainInput(second);
    const hwnd = try first.windowHandle();
    try t.expectError(error.PointerCaptureUnavailable, first.capturePointer());
    try t.expectError(error.PointerNotCaptured, first.releasePointer());

    // Private HWND messages exercise the actual procedure and queue path.
    // They are not claims of physical input or foreground capture authority.
    send(hwnd, abi.WM_SETFOCUS, 0, 0);
    send(hwnd, abi.WM_KEYDOWN, 'A', (0x1e << 16) | 1);
    send(hwnd, abi.WM_SYSKEYDOWN, abi.VK_MENU, (1 << 30) | (1 << 29) | (1 << 24) | (0x38 << 16) | 3);
    send(hwnd, abi.WM_KEYUP, 'A', (1 << 31) | (1 << 30) | (0x1e << 16) | 1);
    send(hwnd, abi.WM_CHAR, 0xd83e, 1);
    send(hwnd, abi.WM_CHAR, 0xdd89, 1);
    try t.expectEqual(@as(isize, 1), abi.SendMessageW(hwnd, abi.WM_UNICHAR, abi.UNICODE_NOCHAR, 0));
    send(hwnd, abi.WM_UNICHAR, 0x1f642, 1);
    try t.expect((try first.nextInput()).?.focus);
    const key = (try first.nextInput()).?.key;
    try t.expect(key.pressed and !key.previously_down and !key.system);
    try t.expectEqual(@as(u8, 'A'), key.virtual_key);
    try t.expectEqual(@as(?u21, 'A'), key.unshifted);
    const repeated = (try first.nextInput()).?.key;
    try t.expect(repeated.system and repeated.extended and repeated.previously_down);
    try t.expectEqual(@as(u16, 3), repeated.repeat_count);
    try t.expect(!(try first.nextInput()).?.key.pressed);
    try t.expectEqual(@as(u21, 0x1f989), (try first.nextInput()).?.text.scalar);
    try t.expectEqual(@as(u21, 0x1f642), (try first.nextInput()).?.text.scalar);
    send(hwnd, abi.WM_IME_CHAR, 0x65e5, 1);
    const ime_text = (try first.nextInput()).?.text;
    try t.expectEqual(@as(u21, 0x65e5), ime_text.scalar);
    try t.expectEqual(.ime, ime_text.source);
    try t.expect((try first.nextInput()) == null);
    try t.expect((try second.nextInput()) == null);

    send(hwnd, abi.WM_MOUSEMOVE, abi.MK_CONTROL, try packedPoint(20, 30));
    const motion = (try first.nextInput()).?.pointer_move;
    try t.expectEqual(@as(i32, 20), motion.position.x);
    try t.expectEqual(@as(i32, 30), motion.position.y);
    try t.expect(motion.keys.control);
    send(hwnd, abi.WM_XBUTTONDBLCLK, (@as(usize, abi.XBUTTON2) << 16) | abi.MK_XBUTTON2, try packedPoint(-16, -6));
    const button = (try first.nextInput()).?.pointer_button;
    try t.expect(button.pressed and button.pointer.keys.x2);
    try t.expectEqual(@as(u8, 2), button.clicks);
    try t.expectEqual(@as(i32, -16), button.pointer.position.x);
    try t.expectEqual(@as(i32, -6), button.pointer.position.y);
    var screen: abi.POINT = .{ .x = 11, .y = 13 };
    if (abi.ClientToScreen(hwnd, &screen) == 0) return error.PointRange;
    send(hwnd, abi.WM_MOUSEHWHEEL, 0xff880000, try packedPoint(screen.x, screen.y));
    const wheel = (try first.nextInput()).?.wheel;
    try t.expect(wheel.horizontal);
    try t.expectEqual(@as(i16, -120), wheel.delta);
    try t.expectEqual(@as(i32, 11), wheel.pointer.position.x);
    try t.expectEqual(@as(i32, 13), wheel.pointer.position.y);
    send(hwnd, abi.WM_MOUSELEAVE, 0, 0);
    try t.expectEqual(window.InputEvent.pointer_leave, (try first.nextInput()).?);
    send(hwnd, abi.WM_CAPTURECHANGED, 0, 0);
    try t.expectEqual(window.InputEvent.capture_lost, (try first.nextInput()).?);
    send(hwnd, abi.WM_CHAR, 0xd800, 1);
    send(hwnd, abi.WM_KILLFOCUS, 0, 0);
    try t.expect(!(try first.nextInput()).?.focus);
    try t.expect((try first.nextInput()) == null);

    try t.expect(!(try display.pump(128)).quit);
    try drainInput(first);
    if (abi.PostMessageW(hwnd, abi.WM_CHAR, 'a', 1) == 0 or abi.PostMessageW(hwnd, abi.WM_CHAR, 'b', 1) == 0) return error.PostInput;
    try t.expectEqual(@as(u16, 1), (try display.pump(1)).messages);
    try t.expectEqual(@as(u21, 'a'), (try first.nextInput()).?.text.scalar);
    try t.expect((try first.nextInput()) == null);
    try t.expectEqual(@as(u16, 1), (try display.pump(1)).messages);
    try t.expectEqual(@as(u21, 'b'), (try first.nextInput()).?.text.scalar);
    for (0..window.input_capacity + 1) |_| send(hwnd, abi.WM_CHAR, 'a', 1);
    try t.expectError(error.InputOverflow, first.nextInput());
    try t.expect((try first.nextInput()) == null);
    try t.expect(!(try first.inputSnapshot()).captured);
    send(hwnd, abi.WM_CHAR, 'z', 1);
    try t.expectEqual(@as(u21, 'z'), (try first.nextInput()).?.text.scalar);
    try t.expect((try first.nextInput()) == null);
    try t.expect((try second.nextInput()) == null);
    std.debug.print("PASS ordered key, Unicode text, pointer, focus, bounded dispatch and input invalidation\n", .{});
}

fn proveIme(first: *window.Surface, second: *window.Surface) !void {
    const t = std.testing;
    const hwnd = try first.windowHandle();
    const other = try second.windowHandle();
    const caret: window.ImeCaret = .{ .x = 12, .y = 30, .width = 2, .height = 22 };
    // zig-audit: acknowledge discard
    // reason: SetFocus returns the previous HWND; the actual focus is checked below.
    _ = abi.SetFocus(hwnd);
    try t.expectEqual(@intFromPtr(hwnd), @intFromPtr(abi.GetFocus()));
    try drainInput(first);
    try drainInput(second);
    try t.expectError(error.ImeFocus, second.beginIme(caret));
    const field = try first.beginIme(caret);
    try t.expectError(error.ImePending, first.beginIme(caret));
    try first.updateImeCaret(field, .{ .x = 24, .y = 44, .width = 1, .height = 24 });
    try t.expect(!try first.inputPending());
    send(hwnd, abi.WM_CHAR, 'a', 1);
    send(hwnd, abi.WM_IME_COMPOSITION, 0, 0);
    try t.expect(try first.inputPending());
    send(hwnd, abi.WM_IME_CHAR, 0x65e5, 1);
    send(hwnd, abi.WM_CHAR, 'b', 1);
    try t.expectEqual(@as(u21, 'a'), (try first.nextInput()).?.text.scalar);
    const marker = (try first.nextInput()).?.ime;
    try t.expectEqual(field, marker.field);
    try t.expectError(error.ImePending, first.nextInput());
    try t.expectError(error.ImePending, first.endIme(field));
    try t.expectError(error.ImeField, second.takeIme(marker, null));
    var transaction: window.ImeTransaction = undefined;
    try first.takeIme(marker, &transaction);
    try t.expectEqualStrings("", transaction.preedit.?.text.utf8());
    try t.expect(transaction.commit == null);
    try t.expectError(error.ImeOccurrence, first.takeIme(marker, null));
    try t.expectEqual(@as(u21, 'b'), (try first.nextInput()).?.text.scalar);
    try t.expect(!try first.inputPending());
    try t.expect((try first.nextInput()) == null);
    try first.endIme(field);
    const next_field = try first.beginIme(caret);
    try t.expectError(error.ImeField, first.endIme(field));
    for (0..9) |_| send(hwnd, abi.WM_IME_COMPOSITION, 0, 0);
    try t.expectError(error.ImeOverflow, first.nextInput());
    try t.expect((try first.nextInput()) == null);
    try first.endIme(next_field);
    const layout_field = try first.beginIme(caret);
    send(hwnd, abi.WM_IME_COMPOSITION, 0, 0);
    // zig-audit: acknowledge discard
    // reason: The private HWND receives a layout boundary using its current thread layout; observe the ordered marker and retirement below.
    _ = abi.SendMessageW(hwnd, abi.WM_INPUTLANGCHANGE, 0, @bitCast(@intFromPtr(abi.GetKeyboardLayout(0))));
    const before_layout = (try first.nextInput()).?.ime;
    try t.expectEqual(layout_field, before_layout.field);
    try first.takeIme(before_layout, null);
    try t.expectEqual(.layout_changed, std.meta.activeTag((try first.nextInput()).?));
    try t.expectError(error.ImeFocus, first.updateImeCaret(layout_field, caret));
    try first.endIme(layout_field);
    const last_field = try first.beginIme(caret);
    // zig-audit: acknowledge discard
    // reason: SetFocus returns the previous HWND; the actual focus is checked below.
    _ = abi.SetFocus(other);
    try t.expectEqual(@intFromPtr(other), @intFromPtr(abi.GetFocus()));
    try t.expectError(error.ImeFocus, first.updateImeCaret(last_field, caret));
    try first.endIme(last_field);
    try drainInput(first);
    try drainInput(second);
    std.debug.print("PASS managed IME occurrence, ordered markers, overflow, layout/focus retirement and duplicate character exclusion\n", .{});
}

fn signalWake(event: std.os.windows.HANDLE) void {
    abi.Sleep(25);
    require(abi.SetEvent(event) != 0);
}

fn proveWait(display: *window.Display, first: *window.Surface) !void {
    const wake = abi.CreateEventW(null, 0, 0, null) orelse return error.WakeEvent;
    defer require(abi.CloseHandle(wake) != 0);
    const other = abi.CreateEventW(null, 0, 0, null) orelse return error.WakeEvent;
    defer require(abi.CloseHandle(other) != 0);
    try std.testing.expectError(error.InvalidWait, display.wait(&.{ wake, wake }, 0));
    try std.testing.expectError(error.InvalidWait, display.wait(&(@as([window.wait_handle_limit + 1]std.os.windows.HANDLE, @splat(wake))), 0));
    try std.testing.expectError(error.InvalidWait, display.wait(&.{}, std.math.maxInt(u32)));
    try std.testing.expect(abi.SetEvent(other) != 0);
    var selected: ?usize = null;
    for (0..16) |_| {
        switch (try display.wait(&.{ wake, other }, 100)) {
            .handle => |index| {
                selected = index;
                break;
            },
            .messages => try std.testing.expect(!(try display.pump(128)).quit),
            .timeout => return error.WakeEvent,
        }
    }
    try std.testing.expectEqual(@as(?usize, 1), selected);
    try std.testing.expect(abi.WaitForSingleObject(other, 0) == abi.WAIT_TIMEOUT);
    try std.testing.expect(abi.SetEvent(wake) != 0);
    try std.testing.expect(abi.PostMessageW(try first.windowHandle(), abi.WM_APP, 0, 0) != 0);
    var saw_message = false;
    selected = null;
    for (0..16) |_| {
        switch (try display.wait(&.{wake}, 100)) {
            .handle => |index| selected = index,
            .messages => {
                const pump = try display.pump(128);
                try std.testing.expect(!pump.quit);
                saw_message = saw_message or pump.messages != 0;
            },
            .timeout => break,
        }
    }
    try std.testing.expectEqual(@as(?usize, 0), selected);
    try std.testing.expect(saw_message);
    try std.testing.expect(abi.WaitForSingleObject(wake, 0) == abi.WAIT_TIMEOUT);
    for (0..16) |_| {
        if ((try display.wait(&.{ wake, other }, 0)) == .timeout) break;
        try std.testing.expect(!(try display.pump(128)).quit);
    } else return error.WakeEvent;
    {
        const signaler = try std.Thread.spawn(.{}, signalWake, .{wake});
        defer signaler.join();
        // The worker can signal after the UI thread enters the wait.
        // A real queued message may arrive first and must be dispatched normally.
        selected = null;
        for (0..16) |_| {
            switch (try display.wait(&.{wake}, 1000)) {
                .handle => |index| {
                    selected = index;
                    break;
                },
                .messages => try std.testing.expect(!(try display.pump(128)).quit),
                .timeout => return error.WakeEvent,
            }
        }
        try std.testing.expectEqual(@as(?usize, 0), selected);
        try std.testing.expect(abi.WaitForSingleObject(wake, 0) == abi.WAIT_TIMEOUT);
    }
    std.debug.print("PASS message wait, exact caller wake index, auto-reset and bounded admission\n", .{});
}

fn provePrivate(allocator: std.mem.Allocator, comptime with_scene: bool) !void {
    const station = try PrivateStation.create();
    defer station.destroy();
    const display = try window.Display.create(allocator, limits);
    // All admitted surfaces retire before the display.
    defer display.destroy() catch |err| std.debug.panic("display retirement: {t}", .{err});
    const first = try window.Surface.create(display, initial, "Wattle CPU proof");
    // All frame leases have been retired before surface destruction.
    defer first.destroy() catch |err| std.debug.panic("surface retirement: {t}", .{err});
    const second = try window.Surface.create(display, initial, "Wattle clipboard proof");
    // All frame leases have been retired before surface destruction.
    defer second.destroy() catch |err| std.debug.panic("surface retirement: {t}", .{err});
    try std.testing.expectError(error.WindowLimit, window.Surface.create(display, initial, "Limit"));
    try std.testing.expectError(error.WindowsLive, display.destroy());
    try proveWait(display, first);
    const first_frame = try first.begin();
    try std.testing.expectError(error.FrameActive, first.begin());
    try std.testing.expectError(error.FrameActive, display.pump(16));
    try std.testing.expectError(error.FrameActive, display.wait(&.{}, 0));
    try std.testing.expectError(error.WrongOwner, first_frame.buffer(second));
    try std.testing.expectError(error.WrongOwner, second.present(first_frame));
    try first.cancel(first_frame);
    try std.testing.expectError(error.StaleFrame, first.present(first_frame));

    const second_frame = try second.begin();
    try second.cancel(second_frame);
    try second.setExtent(.{ .width = 1024, .height = 768 });
    try std.testing.expectError(error.BufferBudget, second.begin());
    try second.setExtent(initial);
    const recovered = try second.begin();
    try second.cancel(recovered);
    var scene: if (with_scene) Scene else void = if (with_scene) try Scene.init(allocator, .{ .width = initial.width, .height = initial.height }, dose) else {};
    defer if (with_scene) scene.deinit();
    const extents = [_]Extent{ initial, resized, initial };
    for (extents, 0..) |extent, index| {
        try first.setExtent(extent);
        const painter = if (with_scene) &scene else {};
        try draw(with_scene, allocator, first, painter, @intCast(index % 2), false);
    }

    try proveInput(display, first, second);
    try proveIme(first, second);
    const owner = try first.windowHandle();
    const reader = try second.windowHandle();
    const text = "Wattle ♥ café 日本語 🦉";
    try platform.publish(owner, text, 1024);
    var bytes: [128]u8 = @splat(0xcc);
    try std.testing.expectError(error.ClipboardLimit, platform.read(reader, &bytes, 2));
    try std.testing.expectError(error.InvalidText, platform.publish(owner, "a\x00b", 1024));
    for (bytes) |byte| try std.testing.expectEqual(@as(u8, 0xcc), byte);
    try std.testing.expectEqualStrings(text, try platform.read(reader, &bytes, 1024));
    try std.testing.expectEqual(@intFromPtr(owner), @intFromPtr(abi.GetClipboardOwner()));
    // zig-audit: acknowledge discard
    // reason: The close message requests application policy; status proves that the HWND remains owned.
    _ = abi.SendMessageW(owner, abi.WM_CLOSE, 0, 0);
    try std.testing.expect((try first.status()).close_requested);
    try std.testing.expect((try first.status()).extent != null);
    try std.testing.expect(!(try display.pump(128)).quit);
    std.debug.print("PASS private resize, frame ownership, mapping budget, clipboard and close\n", .{});
}

const InputProof = struct {
    const expected = "Wattle42";
    events: u16 = 0,
    text_count: u8 = 0,
    focus_gained: bool = false,
    shift_seen: bool = false,
    arrow_down: bool = false,
    arrow_up: bool = false,
    key_down: u16 = 0,
    key_up: u16 = 0,
    moves: u16 = 0,
    wheels: u16 = 0,
    capture_acquired: bool = false,
    capture_released: bool = false,
    capture_lost: bool = false,
    captured_outside: bool = false,

    fn consume(self: *InputProof, surface: *window.Surface, event: window.InputEvent) !void {
        if (self.events == 4096) return error.InputProofLimit;
        self.events += 1;
        switch (event) {
            .focus => |focused| self.focus_gained = self.focus_gained or focused,
            .key => |key| {
                if (key.pressed) self.key_down += 1 else self.key_up += 1;
                if (key.virtual_key == 'W' and key.pressed and key.modifiers.shift) self.shift_seen = true;
                const bytes = key.utf8();
                if (bytes.len != 0) {
                    if (@as(usize, key.repeat_count) * bytes.len > expected.len - self.text_count) return error.InputProofText;
                    for (0..key.repeat_count) |_| {
                        if (!std.mem.eql(u8, bytes, expected[self.text_count..][0..bytes.len])) return error.InputProofText;
                        self.text_count += @intCast(bytes.len);
                    }
                }
                if (key.virtual_key == abi.VK_RIGHT and key.extended) {
                    if (key.pressed) self.arrow_down = true else self.arrow_up = true;
                }
            },
            .text => |text| {
                if (text.repeat_count > expected.len - self.text_count) return error.InputProofText;
                for (0..text.repeat_count) |_| {
                    if (text.scalar != expected[self.text_count]) return error.InputProofText;
                    self.text_count += 1;
                }
            },
            .pointer_move => |pointer| {
                self.moves += 1;
                const position = pointer.position;
                if (self.capture_acquired and !self.capture_released and
                    (position.x < 0 or position.y < 0 or position.x >= initial.width or position.y >= initial.height)) self.captured_outside = true;
            },
            .pointer_button => |button| if (button.button == .left) {
                if (button.pressed) {
                    try surface.capturePointer();
                    self.capture_acquired = (try surface.inputSnapshot()).captured;
                    self.capture_released = false;
                    self.capture_lost = false;
                } else if ((try surface.inputSnapshot()).captured) {
                    try surface.releasePointer();
                    self.capture_released = !(try surface.inputSnapshot()).captured;
                }
            },
            .capture_lost => self.capture_lost = true,
            .ime => return error.UnexpectedIme,
            .wheel => |wheel| if (wheel.delta != 0) {
                self.wheels += 1;
            },
            else => {},
        }
    }

    fn complete(self: InputProof) bool {
        return self.focus_gained and self.text_count == expected.len and self.shift_seen and self.arrow_down and self.arrow_up and
            self.key_down != 0 and self.key_up != 0 and self.moves != 0 and self.wheels != 0 and
            self.capture_acquired and self.capture_released and self.capture_lost;
    }

    fn receipt(self: InputProof) void {
        std.debug.print("INPUT focus={} text={d}/{d} shift={} arrow_down={} arrow_up={} key_down={d} key_up={d} moves={d} wheels={d} capture={} released={} loss={} outside={}\n", .{
            self.focus_gained, self.text_count, expected.len, self.shift_seen, self.arrow_down, self.arrow_up, self.key_down, self.key_up, self.moves, self.wheels, self.capture_acquired, self.capture_released, self.capture_lost, self.captured_outside,
        });
    }
};

fn proveVisible(allocator: std.mem.Allocator, interactive: bool) !void {
    const display = try window.Display.create(allocator, limits);
    // All admitted surfaces retire before the display.
    defer display.destroy() catch |err| std.debug.panic("display retirement: {t}", .{err});
    const surface = try window.Surface.create(display, initial, if (interactive) "Wattle input proof" else "Wattle CPU Zoo");
    // The visible proof retires its frame before destroying the surface.
    defer surface.destroy() catch |err| std.debug.panic("surface retirement: {t}", .{err});
    var scene = try Scene.init(allocator, .{ .width = initial.width, .height = initial.height }, dose);
    defer scene.deinit();
    try draw(true, allocator, surface, &scene, 0, true);
    var receipt: InputProof = .{};
    const deadline = abi.GetTickCount64() + @as(u64, if (interactive) 45000 else 5000);
    while (abi.GetTickCount64() < deadline and !(try surface.status()).close_requested) {
        if ((try display.pump(64)).quit) break;
        for (0..window.input_capacity) |_| {
            const event = (try surface.nextInput()) orelse break;
            if (interactive) try receipt.consume(surface, event);
        }
        if (interactive and receipt.complete()) break;
        const remaining = deadline -| abi.GetTickCount64();
        if (remaining == 0) break;
        if (try display.wait(&.{}, @intCast(remaining)) == .timeout) break;
    }
    if (interactive) {
        receipt.receipt();
        if (!receipt.complete()) return error.InputProofIncomplete;
        std.debug.print("PASS interactive Win32 input\n", .{});
    } else {
        std.debug.print("PASS visible CPU Zoo\n", .{});
    }
}

fn drawIme(surface: *window.Surface, renderer: *render.Renderer, painter: *ui.Painter, preedit: []const u8, cursor: ?u16, committed: []const u8) !window.ImeCaret {
    const lease = try surface.begin();
    var borrowed = true;
    errdefer if (borrowed) surface.cancel(lease) catch |err| std.debug.panic("IME surface retirement: {t}", .{err});
    const buffer = try lease.buffer(surface);
    const target = try render.Target.init(buffer.pixels, .{
        .width_px = buffer.layout.extent.width,
        .height_px = buffer.layout.extent.height,
        .stride_bytes = buffer.layout.stride,
        .max_bytes = buffer.layout.bytes,
    });
    const frame = try renderer.begin(target, null);
    var rendering = true;
    errdefer if (rendering) frame.abort() catch |err| std.debug.panic("IME render retirement: {t}", .{err});
    const ink: render.Rgb = .{ .red = 236, .green = 242, .blue = 250 };
    try frame.clear(.{ .red = 21, .green = 29, .blue = 42 });
    const canvas = try frame.canvas();
    try painter.draw(canvas, "Japanese IME proof", ink, 24, 24);
    try painter.draw(canvas, "Select Japanese / Hiragana, type a,", ink, 24, 64);
    try painter.draw(canvas, "pause at the preedit, then Enter to commit.", ink, 24, 96);
    try painter.draw(canvas, "Composition", ink, 24, 160);
    const field = try canvas.child(.{ .x = 24, .y = 208, .width = 672, .height = 48 });
    try field.fill(.{ .red = 45, .green = 57, .blue = 75 });
    try painter.draw(field, preedit, ink, 8, 4);
    const prefix_width = try painter.width(preedit[0 .. cursor orelse @as(u16, @intCast(preedit.len))]);
    const caret_x: i32 = @intFromFloat(@min(660, @round(prefix_width + 8)));
    try field.fillRect(.{ .x = caret_x, .y = 4, .width = 2, .height = 32 }, ink);
    try painter.draw(canvas, "Committed", ink, 24, 296);
    try painter.draw(canvas, committed, ink, 32, 344);
    try frame.end();
    rendering = false;
    borrowed = false;
    try surface.present(lease);
    return .{ .x = 24 + caret_x, .y = 212, .width = 2, .height = 32 };
}

fn proveImeVisible(allocator: std.mem.Allocator) !void {
    const display = try window.Display.create(allocator, limits);
    defer display.destroy() catch |err| std.debug.panic("IME display retirement: {t}", .{err});
    const surface = try window.Surface.create(display, initial, "Wattle Japanese IME proof");
    defer surface.destroy() catch |err| std.debug.panic("IME surface retirement: {t}", .{err});
    const renderer = try render.Renderer.init(allocator, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity,
        .max_texture_bytes = 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    defer renderer.deinit();
    const painter = try ui.Painter.initPath(allocator, renderer, .{ .font_size = 24, .primary = "C:/Windows/Fonts/YuGothM.ttc" });
    defer painter.deinit();
    var caret = try drawIme(surface, renderer, painter, "", null, "");
    try surface.show();
    var field: ?window.ImeField = null;
    var transaction: window.ImeTransaction = undefined;
    var preedit: [3072]u8 = undefined;
    var preedit_len: u16 = 0;
    var cursor: ?u16 = null;
    var committed: [3072]u8 = undefined;
    var committed_len: u16 = 0;
    var starts: u16 = 0;
    var updates: u16 = 0;
    var ends: u16 = 0;
    var results: u16 = 0;
    var placement = false;
    var expected_preedit = false;
    var focuses: u16 = 0;
    var keys: u16 = 0;
    var characters: u16 = 0;
    var events: u32 = 0;
    const deadline = abi.GetTickCount64() + 60000;
    while (abi.GetTickCount64() < deadline and !(try surface.status()).close_requested) {
        if ((try display.pump(64)).quit) break;
        var changed = false;
        for (0..window.input_capacity) |_| {
            const event = (try surface.nextInput()) orelse break;
            if (events == 8192) return error.InputProofLimit;
            events += 1;
            switch (event) {
                .focus => |focused| {
                    if (focused and field == null) {
                        field = try surface.beginIme(caret);
                        focuses += 1;
                        std.debug.print("IME focus layout={x} selected={}\n", .{ @intFromPtr(abi.GetKeyboardLayout(0)), abi.ImmIsIME(abi.GetKeyboardLayout(0)) != 0 });
                    }
                    if (!focused and field != null) {
                        try surface.endIme(field.?);
                        field = null;
                        preedit_len = 0;
                        cursor = null;
                        changed = true;
                    }
                },
                .layout_changed => {
                    if (field) |previous| try surface.endIme(previous);
                    field = null;
                    preedit_len = 0;
                    cursor = null;
                    if ((try surface.inputSnapshot()).focused) field = try surface.beginIme(caret);
                    changed = true;
                },
                .ime => |marker| {
                    try surface.takeIme(marker, &transaction);
                    switch (transaction.kind) {
                        .start => starts += 1,
                        .update => updates += 1,
                        .end => ends += 1,
                    }
                    if (transaction.preedit) |value| {
                        preedit_len = value.text.length;
                        @memcpy(preedit[0..preedit_len], value.text.utf8());
                        cursor = value.cursor;
                        if (std.mem.eql(u8, value.text.utf8(), "あ")) expected_preedit = true;
                    }
                    if (transaction.commit) |value| {
                        if (results != 0) return error.DuplicateImeCommit;
                        results += 1;
                        committed_len = value.length;
                        @memcpy(committed[0..committed_len], value.utf8());
                    }
                    std.debug.print("IME {t} preedit={s} cursor={any} result={s}\n", .{ transaction.kind, preedit[0..preedit_len], cursor, committed[0..committed_len] });
                    changed = true;
                },
                .key => keys += 1,
                .text => |value| {
                    characters += 1;
                    if (value.scalar > 127) return error.DuplicateImeCommit;
                },
                else => {},
            }
        }
        if (changed) {
            caret = try drawIme(surface, renderer, painter, preedit[0..preedit_len], cursor, committed[0..committed_len]);
            if (field) |active| {
                try surface.updateImeCaret(active, caret);
                if (preedit_len != 0) {
                    const hwnd = try surface.windowHandle();
                    const context = abi.ImmGetContext(hwnd) orelse return error.ImeContext;
                    defer require(abi.ImmReleaseContext(hwnd, context) != 0);
                    var candidate: abi.CANDIDATEFORM = undefined;
                    if (abi.ImmGetCandidateWindow(context, 0, &candidate) == 0) return error.ImePlacement;
                    placement = candidate.dwStyle == abi.CFS_EXCLUDE and candidate.ptCurrentPos.x == caret.x and candidate.ptCurrentPos.y == caret.y + @as(i32, @intCast(caret.height));
                    if (!placement) return error.ImePlacement;
                }
            }
        }
        if (results == 1 and ends > 0) break;
        const remaining = deadline -| abi.GetTickCount64();
        if (remaining == 0 or try display.wait(&.{}, @intCast(remaining)) == .timeout) break;
    }
    if (field) |active| try surface.endIme(active);
    std.debug.print("IME starts={d} updates={d} ends={d} results={d} placement={} focus={d} keys={d} characters={d} layout={x}\n", .{ starts, updates, ends, results, placement, focuses, keys, characters, @intFromPtr(abi.GetKeyboardLayout(0)) });
    if (starts == 0 or updates == 0 or ends == 0 or !placement or !expected_preedit or results != 1) return error.ImeProofIncomplete;
    try std.testing.expectEqualStrings("あ", committed[0..committed_len]);
    std.debug.print("PASS real Japanese preedit, caret placement and exact single commit\n", .{});
}

/// Execute an explicitly private or operator-visible finite proof.
pub fn main(init: std.process.Init) !void {
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    if (args.len != 1) return error.InvalidOptions;
    if (std.mem.eql(u8, args[0], "--private")) return provePrivate(init.gpa, true);
    if (std.mem.eql(u8, args[0], "--visible")) return proveVisible(init.gpa, false);
    if (std.mem.eql(u8, args[0], "--input")) return proveVisible(init.gpa, true);
    if (std.mem.eql(u8, args[0], "--ime")) return proveImeVisible(init.gpa);
    return error.InvalidOptions;
}

test "native Win32 CPU ownership, resize and clipboard integration in a private station" {
    try provePrivate(std.testing.allocator, false);
}
