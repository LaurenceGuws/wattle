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
        .max_coordinates = 0,
        .max_tile_references = 32768,
        .max_frame_bytes = 2 * 1024 * 1024,
    },
};
fn sampleOptions() raster.Options {
    var configured = options;
    configured.limits.max_commands = 16;
    configured.limits.max_coordinates = 65536;
    configured.limits.max_tile_references = 131072;
    configured.limits.textures = .{ .max_textures = 5, .max_texture_bytes = 4096, .max_total_texture_bytes = 65536 };
    return configured;
}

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

fn compare(renderer: *raster.Renderer, id: raster.TargetId, extent: render.Extent, viewport: ?render.Viewport, sources: ?*const [4]render.PixelView) !void {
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
    if (sources) |views| try paintCpuSamples(canvas, views, canvas.viewport.logical);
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
    const sources = [_][]const u8{ @embedFile("draw.hlsl"), @embedFile("draw.vs.dxil"), @embedFile("draw.ps.dxil") };
    const digests = [_][]const u8{
        "96e1ed39da445597d7288400f8af4e6fe20c43448084b38c8526c37ec69a1a41",
        "8e1b73d389124b4316278733601431bace37d9c2f0821a2f68e5a0769ba46335",
        "15e563d7ba94bbef402716a7dffe798d3e3fe288a2f63222af0cf805117fa0b6",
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
    try compare(renderer, a, small, viewport, null);
    try compare(renderer, b, large, null, null);

    const repeated = try renderer.begin(a, null);
    try repeated.clear(background);
    try repeated.abort();
    try t.expectError(error.StaleFrame, repeated.canvas());
    const reused = try renderer.begin(a, null);
    try reused.clear(background);
    try paint(try reused.canvas(), small);
    try (try reused.submit()).wait(timeout_ms);
    try compare(renderer, a, small, null, null);
    try t.expect(renderer.targetBytes() >= @as(u64, large.width) * large.height * 4);
}

test "D3D12 adopts the exact hidden HWND backbuffer and restores PRESENT state" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const renderer = try raster.Renderer.init(std.testing.allocator, sampleOptions());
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
    var storage: [4][80]u8 = undefined;
    const views = try makeViews(&storage);
    var handles: [4]render.Texture = undefined;
    var created: usize = 0;
    defer for (handles[0..created]) |handle| {
        renderer.destroyTexture(handle) catch |err| std.debug.panic("texture retirement: {t}", .{err});
    };
    for (views, 0..) |view, index| {
        handles[index] = try renderer.createTexture(view);
        created += 1;
    }
    try (try recordSamples(renderer, id, &handles, small, null)).wait(timeout_ms);
    try compare(renderer, id, small, null, &views);
    // No ShowWindow or Present. Both references and the hidden HWND retire.
}

const SampleCase = struct {
    texture: usize,
    options: render.Sample,
    tint: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 },
};

fn samples(extent: render.Extent) [8]SampleCase {
    const width: f64 = @floatFromInt(extent.width);
    const height: f64 = @floatFromInt(extent.height);
    const full: render.FractionalRect = .{ .x = -2.25, .y = 1.5, .width = width * 0.72, .height = height * 0.81 };
    const overlap: render.FractionalRect = .{ .x = width * 0.25, .y = -1.25, .width = width * 0.83, .height = height * 0.68 };
    const crop: render.Rect = .{ .x = 1, .y = 1, .width = 3, .height = 2 };
    return .{
        .{ .texture = 0, .options = .{ .destination = full, .filter = .nearest, .opacity = 173 } },
        .{ .texture = 0, .options = .{ .source = crop, .destination = overlap, .filter = .linear } },
        .{ .texture = 1, .options = .{ .destination = overlap, .filter = .nearest, .opacity = 1 } },
        .{ .texture = 1, .options = .{ .source = crop, .destination = full, .filter = .linear, .opacity = 127 } },
        .{ .texture = 2, .options = .{ .destination = overlap, .filter = .nearest } },
        .{ .texture = 2, .options = .{ .source = crop, .destination = full, .filter = .linear, .opacity = 173 } },
        .{ .texture = 3, .options = .{ .destination = full, .filter = .nearest, .opacity = 127 }, .tint = ink },
        .{ .texture = 3, .options = .{ .source = crop, .destination = overlap, .filter = .linear }, .tint = second_ink },
    };
}

fn paintCpuSamples(canvas: render.Canvas, views: *const [4]render.PixelView, extent: render.Extent) !void {
    for (samples(extent)) |sample| {
        if (views[sample.texture].format == .alpha8)
            try canvas.drawMask(views[sample.texture], sample.options, sample.tint)
        else
            try canvas.drawImage(views[sample.texture], sample.options);
    }
}

fn recordSamples(renderer: *raster.Renderer, id: raster.TargetId, handles: *const [4]render.Texture, extent: render.Extent, viewport: ?render.Viewport) !raster.Submission {
    const frame = try renderer.begin(id, viewport);
    try frame.clear(background);
    const canvas = try frame.canvas();
    const logical = if (viewport) |mapping| mapping.logical else extent;
    try paint(canvas, logical);
    for (samples(logical)) |sample| {
        if (sample.texture == 3)
            try canvas.drawTextureMask(handles[sample.texture], sample.options, sample.tint)
        else
            try canvas.drawTexture(handles[sample.texture], sample.options);
    }
    return frame.submit();
}

fn makeViews(storage: *[4][80]u8) ![4]render.PixelView {
    @memset(storage, @splat(0xcd));
    const alpha = [_]u8{ 0, 1, 127, 128, 254, 255, 35, 239 };
    for (0..16) |index| {
        const row = index / 4;
        const column = index % 4;
        const red: u8 = @intCast((index * 43 + 17) % 256);
        const green: u8 = @intCast((index * 73 + 51) % 256);
        const blue: u8 = @intCast((index * 91 + 203) % 256);
        const coverage = alpha[index % alpha.len];
        const offset = row * 20 + column * 4;
        storage[0][offset..][0..4].* = .{ red, green, blue, coverage };
        storage[1][offset..][0..4].* = .{ blue, green, red, coverage };
        storage[2][offset..][0..4].* = .{ green, red, blue, coverage };
    }
    for (0..15) |index| storage[3][index / 5 * 7 + index % 5] = alpha[index % alpha.len];
    const extent: render.Extent = .{ .width = 4, .height = 4 };
    return .{
        try render.PixelView.init(&storage[0], .{ .extent = extent, .stride_bytes = 20, .max_bytes = 80, .format = .rgba8 }),
        try render.PixelView.init(&storage[1], .{ .extent = extent, .stride_bytes = 20, .max_bytes = 80, .format = .xrgb8888 }),
        try render.PixelView.init(&storage[2], .{ .extent = extent, .stride_bytes = 20, .max_bytes = 80, .format = .argb8888_premultiplied }),
        try render.PixelView.init(&storage[3], .{ .extent = .{ .width = 5, .height = 3 }, .stride_bytes = 7, .max_bytes = 80, .format = .alpha8 }),
    };
}

test "D3D12 shared retained texture arena, exact encoded alpha and independent range retirement" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const t = std.testing;
    const renderer = try raster.Renderer.init(t.allocator, sampleOptions());
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    try t.expectEqual(@as(u64, 0), renderer.textureBytes());
    var storage: [4][80]u8 = undefined;
    const views = try makeViews(&storage);
    var handles: [4]render.Texture = undefined;
    var created: usize = 0;
    defer for (handles[0..created]) |handle| {
        renderer.destroyTexture(handle) catch |err| std.debug.panic("texture retirement: {t}", .{err});
    };
    for (views, 0..) |view, index| {
        handles[index] = try renderer.createTexture(view);
        created += 1;
    }
    try t.expectEqual(@as(u64, 65536), renderer.textureBytes());
    try t.expectEqual(@as(u32, 4), renderer.usage().textures);
    try t.expectEqual(@as(usize, 207), renderer.usage().texture_bytes);
    try t.expectError(error.FormatMismatch, renderer.updateTexture(handles[0], .{ .x = 0, .y = 0 }, views[1]));
    try t.expectError(error.InvalidSourceRegion, renderer.updateTexture(handles[0], .{ .x = 1, .y = 0 }, views[0]));

    const a = try renderer.createTarget(small);
    defer renderer.destroyTarget(a) catch |err| std.debug.panic("target retirement: {t}", .{err});
    const b = try renderer.createTarget(large);
    defer renderer.destroyTarget(b) catch |err| std.debug.panic("target retirement: {t}", .{err});
    try t.expectEqual(@as(u64, 0), renderer.frameBytes());
    const presentation = renderer.presentationHandles();
    var gate_ptr: [*c]abi.ID3D12Fence = null;
    // zig-audit: acknowledge ptr_cast
    // reason: The exact test fence IID identifies the returned interface.
    try t.expect(presentation.device.lpVtbl.*.CreateFence.?(presentation.device, 0, abi.D3D12_FENCE_FLAG_NONE, &abi.IID_ID3D12Fence, @ptrCast(&gate_ptr)) >= 0);
    const gate: *abi.ID3D12Fence = gate_ptr orelse return error.FenceCreation;
    // zig-audit: acknowledge discard
    // reason: Release the proof's independent fence reference.
    defer _ = gate.lpVtbl.*.Release.?(gate);
    try t.expect(presentation.queue.lpVtbl.*.Wait.?(presentation.queue, gate, 1) >= 0);
    var gated = true;
    // zig-audit: acknowledge panic
    // reason: Release the explicitly admitted queue gate even on proof failure.
    defer if (gated and gate.lpVtbl.*.Signal.?(gate, 1) < 0) @panic("Test fence release");

    const viewport: render.Viewport = .{ .logical = .{ .width = 23, .height = 17 }, .physical = .{ .x = 1, .y = 2, .width = 33, .height = 19 } };
    const first = try recordSamples(renderer, a, &handles, small, viewport);
    const second = try recordSamples(renderer, b, &handles, large, null);
    try t.expectError(error.TextureBusy, renderer.updateTexture(handles[0], .{ .x = 0, .y = 0 }, views[0]));
    const revoked = handles[3];
    try renderer.destroyTexture(revoked);
    try t.expectEqual(@as(u32, 4), renderer.usage().textures);
    try t.expectError(error.StaleTexture, renderer.destroyTexture(revoked));
    try t.expectError(error.FenceTimeout, first.wait(0));
    // A disjoint new span may be admitted while existing reads are held.
    const extra = try renderer.createTexture(views[0]);
    try t.expectError(error.TextureLimit, renderer.createTexture(views[0]));
    try renderer.destroyTexture(extra);
    try t.expect(gate.lpVtbl.*.Signal.?(gate, 1) >= 0);
    gated = false;
    try second.wait(timeout_ms);
    try t.expectError(error.TargetBusy, renderer.begin(a, null));
    try first.wait(timeout_ms);
    try t.expectEqual(@as(u32, 3), renderer.usage().textures);
    handles[3] = try renderer.createTexture(views[3]);
    try t.expect(handles[3].generation != revoked.generation);
    try compare(renderer, a, small, viewport, &views);
    try compare(renderer, b, large, null, &views);

    const patch = [_]u8{ 17, 201, 74, 113, 99, 3, 231, 255 };
    const subregion = try render.PixelView.init(&patch, .{ .extent = .{ .width = 2, .height = 1 }, .stride_bytes = 8, .max_bytes = 8, .format = .rgba8 });
    try renderer.updateTexture(handles[0], .{ .x = 1, .y = 1 }, subregion);
    @memcpy(storage[0][24..32], &patch);
    try (try recordSamples(renderer, a, &handles, small, null)).wait(timeout_ms);
    try compare(renderer, a, small, null, &views);
    try randomizedSamples(renderer, a, &handles, &views);
    for (handles) |handle| try renderer.destroyTexture(handle);
    created = 0;
    try t.expectEqual(@as(u64, 0), renderer.textureBytes());
    const reused = try renderer.createTexture(views[0]);
    defer renderer.destroyTexture(reused) catch |err| std.debug.panic("texture retirement: {t}", .{err});
    try t.expectEqual(handles[0].slot, reused.slot);
    try t.expect(handles[0].generation != reused.generation);
    const frame = try renderer.begin(a, null);
    try frame.clear(background);
    try t.expectError(error.StaleTexture, (try frame.canvas()).drawTexture(handles[0], samples(small)[0].options));
    try frame.abort();
}

fn randomFraction(random: std.Random, min: i32, max: i32) f64 {
    return @as(f64, @floatFromInt(random.intRangeAtMost(i32, min, max))) / 4.0;
}

fn randomizedSamples(renderer: *raster.Renderer, id: raster.TargetId, handles: *const [4]render.Texture, views: *const [4]render.PixelView) !void {
    var prng = std.Random.DefaultPrng.init(0x44334431325f5041);
    const random = prng.random();
    const stride = small.width * 4 + 12;
    var expected: [stride * small.height]u8 = undefined;
    var actual: [stride * small.height]u8 = undefined;
    const config: render.Target.Options = .{ .width_px = small.width, .height_px = small.height, .stride_bytes = stride, .max_bytes = expected.len };
    const viewport: render.Viewport = .{ .logical = .{ .width = 47, .height = 29 }, .physical = .{ .x = 1, .y = 2, .width = 35, .height = 19 } };
    const opacity = [_]u8{ 0, 1, 127, 128, 254, 255 };
    for (0..32) |_| {
        @memset(&expected, 0xcd);
        @memset(&actual, 0xcd);
        const color: render.Rgb = .{ .red = random.int(u8), .green = random.int(u8), .blue = random.int(u8) };
        const cpu = try render.Target.init(&expected, config);
        try cpu.clear(color);
        const reference = try render.Canvas.rootMapped(cpu, viewport);
        const frame = try renderer.begin(id, viewport);
        try frame.clear(color);
        const canvas = try frame.canvas();
        const bounds: render.Rect = .{ .x = 3, .y = -2, .width = 40, .height = 27 };
        const cpu_child = try reference.child(bounds);
        const gpu_child = try canvas.child(bounds);
        for (0..12) |index| {
            const slot = index % handles.len;
            const view = views[slot];
            const x = random.uintLessThan(u32, view.extent.width);
            const y = random.uintLessThan(u32, view.extent.height);
            const sample: render.Sample = .{
                .source = .{
                    .x = @intCast(x),
                    .y = @intCast(y),
                    .width = random.intRangeAtMost(u32, 1, view.extent.width - x),
                    .height = random.intRangeAtMost(u32, 1, view.extent.height - y),
                },
                .destination = .{
                    .x = randomFraction(random, -23, 156),
                    .y = randomFraction(random, -17, 99),
                    .width = randomFraction(random, 1, 112),
                    .height = randomFraction(random, 1, 96),
                },
                .filter = if (random.boolean()) .nearest else .linear,
                .opacity = opacity[random.uintLessThan(usize, opacity.len)],
            };
            const tint: render.Rgb = .{ .red = random.int(u8), .green = random.int(u8), .blue = random.int(u8) };
            if (slot == 3) {
                try cpu_child.drawMask(view, sample, tint);
                try gpu_child.drawTextureMask(handles[slot], sample, tint);
            } else {
                try cpu_child.drawImage(view, sample);
                try gpu_child.drawTexture(handles[slot], sample);
            }
        }
        try (try frame.submit()).wait(timeout_ms);
        try renderer.capture(id, try render.Target.init(&actual, config), timeout_ms);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
    }
    std.debug.print("D3D12 32 deterministic hostile fractional/crop/alpha frames exact\n", .{});
}

test "D3D12 bounded tile and coordinate admission, atomic mask batch and upload refusal" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const t = std.testing;
    var bounded = options;
    bounded.limits.max_commands = 4;
    bounded.limits.max_coordinates = 2;
    bounded.limits.max_tile_references = 1;
    bounded.limits.max_frame_bytes = 65536;
    bounded.limits.textures = .{ .max_textures = 1, .max_texture_bytes = 64, .max_total_texture_bytes = 65536 };
    const renderer = try raster.Renderer.init(t.allocator, bounded);
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    const a = try renderer.createTarget(small);
    defer renderer.destroyTarget(a) catch |err| std.debug.panic("target retirement: {t}", .{err});
    const mask_bytes = [_]u8{ 255, 127, 1, 0 };
    const view = try render.PixelView.init(&mask_bytes, .{ .extent = .{ .width = 2, .height = 2 }, .stride_bytes = 2, .max_bytes = 4, .format = .alpha8 });
    const frame = try renderer.begin(a, null);
    try frame.clear(background);
    const texture = try renderer.createTexture(view);
    var texture_live = true;
    defer if (texture_live) renderer.destroyTexture(texture) catch |err| std.debug.panic("texture retirement: {t}", .{err});
    const canvas = try frame.canvas();
    try t.expectError(error.TileBudget, canvas.fill(ink));
    const masks = [_]raster.Canvas.Mask{
        .{ .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .x = 4, .y = 5, .tint = ink },
        .{ .source = .{ .x = 1, .y = 0, .width = 1, .height = 1 }, .x = 6, .y = 7, .tint = ink },
    };
    try t.expectError(error.MappingBudget, canvas.drawTextureMasks(texture, &masks));
    try canvas.drawTextureMasks(texture, masks[1..]);
    try renderer.destroyTexture(texture);
    texture_live = false;
    try t.expectEqual(@as(u32, 1), renderer.usage().textures);
    try t.expectError(error.StaleTexture, canvas.drawTextureMasks(texture, masks[1..]));
    try (try frame.submit()).wait(timeout_ms);
    try t.expectEqual(@as(u64, 0), renderer.textureBytes());
    const stride = small.width * 4;
    var expected: [stride * small.height]u8 = undefined;
    var actual: [stride * small.height]u8 = undefined;
    const config: render.Target.Options = .{ .width_px = small.width, .height_px = small.height, .stride_bytes = stride, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, config);
    try cpu.clear(background);
    try (try render.Canvas.root(cpu)).drawMask(view, .{ .source = masks[1].source, .destination = .{ .x = 6, .y = 7, .width = 1, .height = 1 }, .filter = .nearest }, ink);
    try renderer.capture(a, try render.Target.init(&actual, config), timeout_ms);
    try t.expectEqualSlices(u8, &expected, &actual);

    // A large target's tile headers alone exceed this frame-upload budget.
    const b = try renderer.createTarget(.{ .width = 4096, .height = 2048 });
    defer renderer.destroyTarget(b) catch |err| std.debug.panic("target retirement: {t}", .{err});
    const oversized = try renderer.begin(b, null);
    try oversized.clear(background);
    try (try oversized.canvas()).fillRect(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, ink);
    try t.expectError(error.UploadBudget, oversized.submit());
    try oversized.clear(second_ink);
    try (try oversized.submit()).wait(timeout_ms);
}
