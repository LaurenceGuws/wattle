//! Actual flip presentation through Wattle's independent Win32 HWND owner.
//! Visible capture is an explicit, finite operator-selected canary.
const std = @import("std");
const abi = @import("win32-abi");
const render = @import("wattle_render");
const gpu = @import("wattle_render_d3d12");
const window = @import("wattle_window_win32");
const scene = @import("scene.zig");
const d3d12_scene = @import("d3d12_scene.zig");
const selection = @import("selection");

const timeout_ms = 5000;

fn require(success: bool) void {
    // zig-audit: acknowledge panic
    // reason: Failed retirement of an exact canary resource invalidates its proof.
    if (!success) @panic("Win32 D3D12 canary retirement");
}

fn retireChain(chain: *gpu.Swapchain) void {
    chain.discardReady(timeout_ms) catch |err| switch (err) {
        error.PresentRequired, error.DeviceLost => {},
        else => std.debug.panic("unpresented frame retirement: {t}", .{err}),
    };
    chain.destroy(timeout_ms) catch |err| std.debug.panic("swapchain retirement: {t}", .{err});
}

fn present(display: *window.Display, surface: *window.Surface, lease: window.PresentationLease, chain: *gpu.Swapchain, interval: u32) !void {
    const previous = try chain.currentIndex();
    const deadline = abi.GetTickCount64() + timeout_ms;
    for (0..512) |_| {
        switch (try chain.present(interval)) {
            .presented => {
                const extent = chain.extent().?;
                try lease.presented(surface, .{ .width = extent.width, .height = extent.height });
                try std.testing.expect(try chain.currentIndex() != previous);
                try std.testing.expect(!(try surface.status()).needs_frame);
                return;
            },
            .busy => {
                if ((try display.pump(64)).quit or (try surface.status()).close_requested) return error.WindowClosed;
                if (abi.GetTickCount64() >= deadline) break;
                // zig-audit: acknowledge discard
                // reason: A bounded message wait makes the nonblocking presentation retry responsive.
                _ = try display.wait(&.{}, 2);
            },
            .status => |status| {
                std.debug.print("Unexpected flip presentation status {x}\n", .{@as(u32, @bitCast(status))});
                return error.PresentationFailed;
            },
        }
    }
    return error.PresentTimeout;
}

fn placeVisible(surface: *window.Surface) !void {
    // zig-audit: acknowledge ptr_cast
    // reason: The surface lends the exact native HWND at its thread.
    const hwnd: abi.HWND = @ptrCast(try surface.windowHandle());
    // A full rectangular pixel comparison needs the compositor to leave
    // the canary's client corners intact. Older DWM versions do not admit
    // the corner attribute; the exact comparison remains mandatory.
    const corners: abi.DWM_WINDOW_CORNER_PREFERENCE = abi.DWMWCP_DONOTROUND;
    const result = abi.DwmSetWindowAttribute(hwnd, abi.DWMWA_WINDOW_CORNER_PREFERENCE, &corners, @sizeOf(@TypeOf(corners)));
    if (result < 0 and result != abi.E_INVALIDARG) return error.WindowGeometry;
    const monitor = abi.MonitorFromWindow(hwnd, abi.MONITOR_DEFAULTTONEAREST) orelse return error.WindowGeometry;
    var info: abi.MONITORINFO = .{ .cbSize = @sizeOf(abi.MONITORINFO) };
    if (abi.GetMonitorInfoW(monitor, &info) == 0) return error.WindowGeometry;
    if (abi.SetWindowPos(hwnd, abi.HWND_TOPMOST, info.rcWork.left + 8, info.rcWork.top + 8, 0, 0, abi.SWP_NOACTIVATE | abi.SWP_NOSIZE) == 0) return error.WindowGeometry;
    try surface.show();
}

/// Read only the actual visible client rectangle from the compositor output.
/// No screenshot is persisted; compare encoded RGB with CPU reference pixels.
fn compareVisible(display: *window.Display, surface: *window.Surface, expected: render.Target) !void {
    // zig-audit: acknowledge ptr_cast
    // reason: The surface lends the exact live native HWND.
    const hwnd: abi.HWND = @ptrCast(try surface.windowHandle());
    const width: i32 = @intCast(expected.width_px);
    const height: i32 = @intCast(expected.height_px);
    var origin: abi.POINT = .{ .x = 0, .y = 0 };
    if (abi.ClientToScreen(hwnd, &origin) == 0) return error.WindowGeometry;
    const monitor = abi.MonitorFromWindow(hwnd, abi.MONITOR_DEFAULTTONEAREST) orelse return error.WindowGeometry;
    var info: abi.MONITORINFO = .{ .cbSize = @sizeOf(abi.MONITORINFO) };
    if (abi.GetMonitorInfoW(monitor, &info) == 0 or origin.x < info.rcMonitor.left or origin.y < info.rcMonitor.top or
        @as(i64, origin.x) + width > info.rcMonitor.right or @as(i64, origin.y) + height > info.rcMonitor.bottom) return error.ClientOutsideMonitor;
    const source = abi.GetDC(null) orelse return error.CaptureDC;
    defer require(abi.ReleaseDC(null, source) != 0);
    const dc = abi.CreateCompatibleDC(source) orelse return error.CaptureDC;
    defer require(abi.DeleteDC(dc) != 0);
    var bitmap_info: abi.BITMAPINFO = std.mem.zeroes(abi.BITMAPINFO);
    bitmap_info.bmiHeader.biSize = @sizeOf(abi.BITMAPINFOHEADER);
    bitmap_info.bmiHeader.biWidth = width;
    bitmap_info.bmiHeader.biHeight = -height;
    bitmap_info.bmiHeader.biPlanes = 1;
    bitmap_info.bmiHeader.biBitCount = 32;
    bitmap_info.bmiHeader.biCompression = abi.BI_RGB;
    var bits: abi.LPVOID = null;
    const bitmap = abi.CreateDIBSection(dc, &bitmap_info, abi.DIB_RGB_COLORS, &bits, null, 0) orelse return error.CaptureBitmap;
    defer require(abi.DeleteObject(bitmap) != 0);
    const previous = abi.SelectObject(dc, bitmap) orelse return error.CaptureBitmap;
    if (@intFromPtr(previous) == std.math.maxInt(usize)) return error.CaptureBitmap;
    defer require(abi.SelectObject(dc, previous) != null);
    // zig-audit: acknowledge ptr_cast
    // reason: The exact owned DIB admits width times height 32-bit pixels.
    const pixels: [*]const u8 = @ptrCast(bits orelse return error.CaptureBitmap);
    const row_bytes = @as(usize, expected.width_px) * 4;
    var mismatches: usize = 0;
    var corners: usize = 0;
    var top: u32 = expected.height_px;
    var bottom: u32 = 0;
    var left: u32 = expected.width_px;
    var right: u32 = 0;
    for (0..30) |_| {
        if ((try display.pump(64)).quit) return error.WindowClosed;
        const status = try surface.status();
        if (status.close_requested) return error.WindowClosed;
        const current = status.extent orelse return error.WindowGeometry;
        var current_origin: abi.POINT = .{ .x = 0, .y = 0 };
        if (current.width != expected.width_px or current.height != expected.height_px or
            abi.ClientToScreen(hwnd, &current_origin) == 0 or current_origin.x != origin.x or current_origin.y != origin.y) return error.WindowGeometry;
        if (abi.DwmFlush() < 0) return error.CompositorFlush;
        if (abi.BitBlt(dc, 0, 0, width, height, source, origin.x, origin.y, abi.SRCCOPY | abi.CAPTUREBLT) == 0 or abi.GdiFlush() == 0) return error.CapturePixels;
        mismatches = 0;
        corners = 0;
        top = expected.height_px;
        bottom = 0;
        left = expected.width_px;
        right = 0;
        for (0..expected.height_px) |y| {
            const actual = pixels[y * row_bytes ..][0..row_bytes];
            const reference = expected.pixels[y * expected.stride_bytes ..][0..row_bytes];
            for (0..expected.width_px) |x| {
                if (std.mem.eql(u8, actual[x * 4 ..][0..3], reference[x * 4 ..][0..3])) continue;
                mismatches += 1;
                left = @min(left, @as(u32, @intCast(x)));
                right = @max(right, @as(u32, @intCast(x)));
                top = @min(top, @as(u32, @intCast(y)));
                bottom = @max(bottom, @as(u32, @intCast(y)));
                if ((x < 16 or x + 16 >= expected.width_px) and (y < 16 or y + 16 >= expected.height_px)) corners += 1;
            }
        }
        if (mismatches == 0) {
            std.debug.print("Visible DWM {d}x{d}: {d} exact RGB pixels\n", .{ width, height, @as(usize, expected.width_px) * expected.height_px });
            return;
        }
        abi.Sleep(8);
    }
    std.debug.print("Visible DWM mismatch: {d}/{d} pixels; bounds ({d},{d})-({d},{d}), corner pixels {d}\n", .{
        mismatches, @as(usize, expected.width_px) * expected.height_px, left, top, right, bottom, corners,
    });
    return error.PixelMismatch;
}

fn prove(allocator: std.mem.Allocator, visible: bool) !void {
    const t = std.testing;
    const display = try window.Display.create(allocator, .{ .windows = 2, .max_side = 4096, .max_surface_bytes = 40 * 1024 * 1024, .max_mapped_bytes = 0 });
    defer display.destroy() catch |err| std.debug.panic("display retirement: {t}", .{err});
    const initial: window.Extent = .{ .width = 360, .height = 260 };
    const sibling_size: window.Extent = .{ .width = 160, .height = 96 };
    const surface = try window.Surface.createExternal(display, initial, "Wattle D3D12 Zoo");
    defer surface.destroy() catch |err| std.debug.panic("surface retirement: {t}", .{err});
    const sibling = try window.Surface.createExternal(display, sibling_size, "Wattle D3D12 sibling");
    defer sibling.destroy() catch |err| std.debug.panic("surface retirement: {t}", .{err});
    const retired = try surface.borrowPresentation();
    try surface.releasePresentation(retired);
    try t.expectError(error.StalePresentation, retired.hwnd(surface));
    const lease = try surface.borrowPresentation();
    try t.expectError(error.StalePresentation, surface.releasePresentation(retired));
    defer surface.releasePresentation(lease) catch |err| std.debug.panic("HWND lease retirement: {t}", .{err});
    const sibling_lease = try sibling.borrowPresentation();
    defer sibling.releasePresentation(sibling_lease) catch |err| std.debug.panic("HWND lease retirement: {t}", .{err});
    try t.expectError(error.PresentationBorrowed, surface.destroy());
    try t.expectError(error.PresentationBorrowed, surface.borrowPresentation());
    try t.expectError(error.WrongOwner, surface.releasePresentation(sibling_lease));
    try t.expectError(error.WrongOwner, lease.hwnd(sibling));
    try t.expectError(error.PresentationMode, surface.begin());
    try t.expectEqual(@as(usize, 0), try display.mappedBytes());

    const renderer = try gpu.Renderer.init(allocator, d3d12_scene.options(4));
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    var workload = try d3d12_scene.Scene.init(allocator, renderer, 1);
    defer workload.deinit();
    var reference_scene = try scene.Scene.init(allocator, scene.logical, scene.max_dose);
    defer reference_scene.deinit();
    const chain = try renderer.createSwapchain(try lease.hwnd(surface), .{ .width = initial.width, .height = initial.height });
    defer retireChain(chain);
    const other = try renderer.createSwapchain(try sibling_lease.hwnd(sibling), .{ .width = sibling_size.width, .height = sibling_size.height });
    defer retireChain(other);
    const foreground = abi.GetForegroundWindow();
    if (visible) try placeVisible(surface);

    const sizes = [_]window.Extent{ initial, .{ .width = if (visible) 720 else 900, .height = if (visible) 520 else 650 }, initial };
    const doses = [_]u32{ 64, 1024, scene.max_dose };
    const sprite = workload.sprite;
    const stream = workload.streams[0];
    const interval: u32 = if (visible) 1 else 0;
    for (sizes, doses, 0..) |size, dose, phase| {
        try surface.setExtent(size);
        try t.expectEqual(size, (try surface.status()).extent.?);
        const physical: render.Extent = .{ .width = size.width, .height = size.height };
        try chain.resize(physical, timeout_ms);
        try t.expectEqual(physical, chain.extent().?);
        try t.expectEqual(render.Extent{ .width = sibling_size.width, .height = sibling_size.height }, other.extent().?);
        try t.expectEqual(sprite, workload.sprite);
        try t.expectEqual(stream, workload.streams[0]);
        const viewport = try render.Viewport.fitExtent(physical, scene.logical);
        const stride = @as(usize, size.width) * 4 + 12;
        const expected = try allocator.alloc(u8, stride * size.height);
        defer allocator.free(expected);
        const actual = try allocator.alloc(u8, expected.len);
        defer allocator.free(actual);
        @memset(expected, 0xcd);
        @memset(actual, 0xcd);
        const config: render.Target.Options = .{ .width_px = size.width, .height_px = size.height, .stride_bytes = stride, .max_bytes = expected.len };
        const reference = try render.Target.init(expected, config);
        const destination = try render.Target.init(actual, config);
        const seed = 19;
        for (0..3) |iteration| {
            const step: u32 = @intCast(phase * 3 + iteration);
            try workload.prepare(viewport, seed, step, 0);
            const frame = try chain.begin(viewport, timeout_ms);
            var recording = true;
            errdefer if (recording) frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
            try workload.draw(frame, seed, step, dose, 0);
            // zig-audit: acknowledge discard
            // reason: The chain owns the exact submitted occurrence and its readback/Present lifecycle.
            _ = try frame.submit();
            recording = false;
            try reference_scene.draw(reference, seed, step, dose);
            try chain.captureReady(destination, timeout_ms);
            try t.expectEqualSlices(u8, expected, actual);
            try present(display, surface, lease, chain, interval);
            if (visible) try compareVisible(display, surface, reference);
        }
        // Ordinary flip without any readback or host wait before Present.
        const frame = try chain.begin(viewport, timeout_ms);
        var recording = true;
        errdefer if (recording) frame.abort() catch |err| std.debug.panic("frame retirement: {t}", .{err});
        try workload.draw(frame, seed, @intCast(phase * 3 + 2), dose, 0);
        // zig-audit: acknowledge discard
        // reason: The exact pending fence is retired by the chain on reuse or resize.
        _ = try frame.submit();
        recording = false;
        try present(display, surface, lease, chain, interval);

        const peer = try other.begin(null, timeout_ms);
        var peer_recording = true;
        errdefer if (peer_recording) peer.abort() catch |err| std.debug.panic("sibling frame retirement: {t}", .{err});
        try peer.clear(.{ .red = 23, .green = 99, .blue = 171 });
        // zig-audit: acknowledge discard
        // reason: The sibling owns its independent submission through its chain.
        _ = try peer.submit();
        peer_recording = false;
        try present(display, sibling, sibling_lease, other, 0);
        try t.expectEqual(@as(usize, 0), try display.mappedBytes());
        std.debug.print("Win32 DXGI {d}x{d} dose={d}: {d} exact pre-Present pixels, 4 flips, sibling flip, zero window DIB bytes; target={d} upload={d}\n", .{
            size.width, size.height, dose, size.width * size.height * 3, renderer.targetBytes(), renderer.frameBytes(),
        });
    }
    if (visible) try t.expectEqual(foreground, abi.GetForegroundWindow());
}

test "actual Win32 external presentation lease, full Zoo flip rotation and resize" {
    if (!selection.hardware_tests) return error.SkipZigTest;
    try prove(std.testing.allocator, false);
}

/// Run an explicitly selected bounded hidden or visible proof.
pub fn main(init: std.process.Init) !void {
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    if (args.len != 1) return error.InvalidOptions;
    if (std.mem.eql(u8, args[0], "--hidden")) return prove(init.gpa, false);
    if (std.mem.eql(u8, args[0], "--visible")) return prove(init.gpa, true);
    return error.InvalidOptions;
}
