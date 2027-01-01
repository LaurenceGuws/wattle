//! Native GPU and hidden swapchain ownership proofs. No visible window or
//! presentation is required, but DXGI requires a logged-in Windows session.
const std = @import("std");
const render = @import("wattle_render");
const abi = @import("d3d12_abi");
const raster = @import("wattle_render_d3d12");
const selected = @import("d3d12_selection");

const options: raster.Options = .{
    .adapter_index = 0,
    .limits = .{
        .max_targets = 2,
        .max_side = 4096,
        .max_target_bytes = 40 * 1024 * 1024,
        .max_total_target_bytes = 48 * 1024 * 1024,
        .max_readback_bytes = 40 * 1024 * 1024,
        .max_commands = 3,
    },
};
const background: render.Rgb = .{ .red = 23, .green = 117, .blue = 211 };
const ink: render.Rgb = .{ .red = 239, .green = 41, .blue = 7 };
const second_ink: render.Rgb = .{ .red = 3, .green = 189, .blue = 99 };
const timeout_ms = 5000;
const small: render.Extent = .{ .width = 37, .height = 23 };
const large: render.Extent = .{ .width = 3840, .height = 2160 };

// zig-audit: acknowledge anytype
// reason: The identical workload executes through CPU and D3D12 canvases.
fn paint(canvas: anytype, extent: render.Extent) !void {
    try canvas.fillRect(.{ .x = -3, .y = 1, .width = extent.width / 2, .height = extent.height / 2 }, ink);
    const child = try canvas.child(.{ .x = 3, .y = 4, .width = extent.width / 2, .height = extent.height / 2 });
    try child.fillFractionalRect(.{ .x = -1.5, .y = 2.25, .width = @floatFromInt(extent.width), .height = 7.5 }, second_ink);
    try canvas.fillFractionalRect(.{ .x = 11.5, .y = -1.25, .width = 13.25, .height = 16.75 }, ink);
}

fn compare(renderer: *raster.Renderer, id: raster.TargetId, extent: render.Extent, viewport: ?render.Viewport) !void {
    const stride = @as(usize, extent.width) * 4 + 12;
    const length = stride * extent.height;
    const allocator = std.testing.allocator;
    const expected = try allocator.alloc(u8, length);
    defer allocator.free(expected);
    const actual = try allocator.alloc(u8, length);
    defer allocator.free(actual);
    @memset(expected, 0x9a);
    @memset(actual, 0x9a);
    const config: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = stride, .max_bytes = length };
    const cpu = try render.Target.init(expected, config);
    try cpu.clear(background);
    const canvas = if (viewport) |mapping| try render.Canvas.rootMapped(cpu, mapping) else try render.Canvas.root(cpu);
    try paint(canvas, canvas.viewport.logical);
    const destination = try render.Target.init(actual, config);
    renderer.capture(id, destination, 0) catch |err| switch (err) {
        error.FenceTimeout => {
            for (actual) |byte| try std.testing.expectEqual(@as(u8, 0x9a), byte);
            try renderer.capture(id, destination, timeout_ms);
        },
        else => return err,
    };
    try std.testing.expectEqualSlices(u8, expected, actual);
    std.debug.print("D3D12 exact {d}x{d} XRGB and padding\n", .{ extent.width, extent.height });
}

test "D3D12 shader source and checked-in DXIL identities" {
    const sources = [_][]const u8{ @embedFile("fill.hlsl"), @embedFile("fill.vs.dxil"), @embedFile("fill.ps.dxil") };
    const digests = [_][]const u8{
        "f2ea4c56bba35401132a1c3644dd561720b6df97c5052898f9db3e7a133a61e2",
        "8e1b73d389124b4316278733601431bace37d9c2f0821a2f68e5a0769ba46335",
        "41fdc1eaabaae788d504cff95b86807ad34ae5b2c39793738636c19427b02ea6",
    };
    for (sources, digests) |source, expected| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        try std.testing.expectEqualStrings(expected, &std.fmt.bytesToHex(digest, .lower));
    }
}

test "D3D12 exact independent target leases, budgets and CPU geometry" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const t = std.testing;
    const renderer = try raster.Renderer.init(t.allocator, options);
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    try t.expectError(error.InvalidExtent, renderer.createTarget(.{ .width = 4097, .height = 1 }));
    try t.expectError(error.TargetBudget, renderer.createTarget(.{ .width = 4096, .height = 4096 }));
    const a = try renderer.createTarget(small);
    defer renderer.destroyTarget(a) catch |err| std.debug.panic("target retirement: {t}", .{err});
    const b = try renderer.createTarget(large);
    defer renderer.destroyTarget(b) catch |err| std.debug.panic("target retirement: {t}", .{err});
    try t.expectError(error.TargetLimit, renderer.createTarget(small));
    try t.expectError(error.TargetsLive, renderer.deinit());
    var foreign = a;
    foreign.occurrence.owner_identity += 1;
    try t.expectError(error.WrongOwner, renderer.begin(foreign, null));

    const viewport: render.Viewport = .{ .logical = .{ .width = 23, .height = 17 }, .physical = .{ .x = 1, .y = 2, .width = 33, .height = 19 } };
    const first = try renderer.begin(a, viewport);
    try t.expectError(error.FrameActive, renderer.begin(b, null));
    try t.expectError(error.ClearRequired, first.submit());
    try first.clear(background);
    try paint(try first.canvas(), viewport.logical);
    try t.expectError(error.CommandBudget, (try first.canvas()).fill(ink));
    const submitted_a = try first.submit();
    try t.expectError(error.StaleFrame, first.abort());
    try t.expectError(error.TargetBusy, renderer.begin(a, null));

    const second = try renderer.begin(b, null);
    try second.clear(background);
    try paint(try second.canvas(), large);
    const submitted_b = try second.submit();
    try t.expectError(error.TargetBusy, renderer.destroyTarget(b));
    var wrong = submitted_a;
    wrong.serial = submitted_b.serial;
    try t.expectError(error.WrongSubmission, wrong.wait(timeout_ms));
    submitted_b.wait(0) catch |err| switch (err) {
        error.FenceTimeout => try submitted_b.wait(timeout_ms),
        else => return err,
    };
    try t.expectError(error.TargetBusy, renderer.begin(a, null));
    try submitted_a.wait(timeout_ms);
    try t.expectError(error.WrongSubmission, submitted_a.wait(timeout_ms));
    try compare(renderer, a, small, viewport);
    try compare(renderer, b, large, null);

    const repeated = try renderer.begin(a, null);
    try repeated.clear(background);
    try repeated.abort();
    try t.expectError(error.StaleFrame, repeated.canvas());
    const reused = try renderer.begin(a, null);
    try reused.clear(background);
    try paint(try reused.canvas(), small);
    try (try reused.submit()).wait(timeout_ms);
    try compare(renderer, a, small, null);
    try t.expect(renderer.targetBytes() >= @as(u64, large.width) * large.height * 4);
}

test "D3D12 adopts the exact hidden HWND backbuffer and restores PRESENT state" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const renderer = try raster.Renderer.init(std.testing.allocator, options);
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    const presentation = renderer.presentationHandles();
    const instance = abi.GetModuleHandleW(null) orelse return error.ModuleHandle;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("Wattle.D3D12.TargetProof");
    const class: abi.WNDCLASSW = .{ .lpfnWndProc = abi.DefWindowProcW, .hInstance = instance, .lpszClassName = name };
    if (abi.RegisterClassW(&class) == 0) return error.WindowClass;
    // zig-audit: acknowledge panic
    // reason: The proof must retire the exact owned window class.
    defer if (abi.UnregisterClassW(name, instance) == 0) @panic("Window class retirement");
    const hwnd = abi.CreateWindowExW(0, name, name, abi.WS_OVERLAPPEDWINDOW, 0, 0, 37, 23, null, null, instance, null) orelse return error.WindowCreation;
    // zig-audit: acknowledge panic
    // reason: The proof must retire its own hidden HWND.
    defer if (abi.DestroyWindow(hwnd) == 0) @panic("Hidden HWND retirement");
    const desc: abi.DXGI_SWAP_CHAIN_DESC1 = .{
        .Width = small.width,
        .Height = small.height,
        .Format = abi.DXGI_FORMAT_R8G8B8A8_UNORM,
        .SampleDesc = .{ .Count = 1 },
        .BufferUsage = abi.DXGI_USAGE_RENDER_TARGET_OUTPUT,
        .BufferCount = 2,
        .Scaling = abi.DXGI_SCALING_STRETCH,
        .SwapEffect = abi.DXGI_SWAP_EFFECT_FLIP_DISCARD,
    };
    var chain_ptr: [*c]abi.IDXGISwapChain1 = null;
    // zig-audit: acknowledge ptr_cast
    // reason: IDXGIFactory accepts the direct queue's inherited IUnknown interface.
    try std.testing.expect(presentation.factory.lpVtbl.*.CreateSwapChainForHwnd.?(presentation.factory, @ptrCast(presentation.queue), hwnd, &desc, null, null, &chain_ptr) >= 0);
    const chain: *abi.IDXGISwapChain1 = chain_ptr orelse return error.SwapchainCreation;
    // zig-audit: acknowledge discard
    // reason: Release the exact owned swapchain reference.
    defer _ = chain.lpVtbl.*.Release.?(chain);
    var resource_ptr: [*c]abi.ID3D12Resource = null;
    // zig-audit: acknowledge ptr_cast
    // reason: The exact IID identifies the returned backbuffer interface.
    try std.testing.expect(chain.lpVtbl.*.GetBuffer.?(chain, 0, &abi.IID_ID3D12Resource, @ptrCast(&resource_ptr)) >= 0);
    const resource: *abi.ID3D12Resource = resource_ptr orelse return error.MissingBackbuffer;
    // zig-audit: acknowledge discard
    // reason: The caller retains its own GetBuffer reference.
    defer _ = resource.lpVtbl.*.Release.?(resource);
    const id = try renderer.adoptTarget(small, resource);
    try std.testing.expectError(error.AliasedStorage, renderer.adoptTarget(small, resource));
    defer renderer.destroyTarget(id) catch |err| std.debug.panic("backbuffer retirement: {t}", .{err});
    const frame = try renderer.begin(id, null);
    try frame.clear(background);
    try paint(try frame.canvas(), small);
    try (try frame.submit()).wait(timeout_ms);
    try compare(renderer, id, small, null);
    // No ShowWindow or Present. Both references and the hidden HWND retire.
}
