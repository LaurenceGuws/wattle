//! Real Windows CPU Zoo consumer. Private mode isolates the clipboard and
//! window station; visible mode only presents and verifies the client pixels.
const std = @import("std");
const window = @import("wattle_window_win32");
const platform = @import("wattle_platform_win32");
const render = @import("wattle_render");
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
    const first_frame = try first.begin();
    try std.testing.expectError(error.FrameActive, first.begin());
    try std.testing.expectError(error.FrameActive, display.pump(16));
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

fn proveVisible(allocator: std.mem.Allocator) !void {
    const display = try window.Display.create(allocator, limits);
    // All admitted surfaces retire before the display.
    defer display.destroy() catch |err| std.debug.panic("display retirement: {t}", .{err});
    const surface = try window.Surface.create(display, initial, "Wattle CPU Zoo");
    // The visible proof retires its frame before destroying the surface.
    defer surface.destroy() catch |err| std.debug.panic("surface retirement: {t}", .{err});
    var scene = try Scene.init(allocator, .{ .width = initial.width, .height = initial.height }, dose);
    defer scene.deinit();
    try draw(true, allocator, surface, &scene, 0, true);
    const deadline = abi.GetTickCount64() + 5000;
    while (abi.GetTickCount64() < deadline and !(try surface.status()).close_requested) {
        if ((try display.pump(128)).quit) break;
        const remaining = deadline -| abi.GetTickCount64();
        if (remaining == 0) break;
        if (try display.wait(@intCast(remaining)) == .timeout) break;
    }
    std.debug.print("PASS visible CPU Zoo\n", .{});
}

/// Execute an explicitly private or operator-visible finite proof.
pub fn main(init: std.process.Init) !void {
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    if (args.len != 1) return error.InvalidOptions;
    if (std.mem.eql(u8, args[0], "--private")) return provePrivate(init.gpa, true);
    if (std.mem.eql(u8, args[0], "--visible")) return proveVisible(init.gpa);
    return error.InvalidOptions;
}

test "native Win32 CPU ownership, resize and clipboard integration in a private station" {
    try provePrivate(std.testing.allocator, false);
}
