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
        "aaf963b6a0f68952bcfc534e7db338376393e3231acb9e00e3a7e0ff9d49fba3",
        "8e1b73d389124b4316278733601431bace37d9c2f0821a2f68e5a0769ba46335",
        "f01eb2d56b3b763556dad664b9f7ec020263bcb8e50ccb985f29cf0949197010",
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
    try t.expectError(error.LoadRequired, first.submit());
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
    const refused = try renderer.begin(id, null);
    try std.testing.expectError(error.ImageUnavailable, refused.preserve());
    try refused.abort();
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
    try t.expectError(error.TileBudget, canvas.roundedRect(render.FractionalRect.fromRect(small.bounds()), .{ .radius = 4, .color = ink }));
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
    const patch = try renderer.begin(b, null);
    try patch.preserve();
    try (try patch.canvas()).fillRect(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, ink);
    try t.expectError(error.UploadBudget, patch.submit());
    try t.expectEqual(@as(u64, 0), renderer.preserveBytes());
    try patch.abort();
    const pixels = try t.allocator.alloc(u32, 4096 * 2048);
    defer t.allocator.free(pixels);
    const bytes = std.mem.sliceAsBytes(pixels);
    try renderer.capture(b, try render.Target.init(bytes, .{ .width_px = 4096, .height_px = 2048, .stride_bytes = 4096 * 4, .max_bytes = bytes.len }), timeout_ms);
    for (pixels) |pixel| try t.expectEqual(second_ink.word(), pixel);
}

// zig-audit: acknowledge anytype
// reason: Identical actual CPU and D3D12 rounded drawing contract.
fn roundedScene(canvas: anytype, index: usize) !void {
    try canvas.roundedRect(.{ .x = 1.25, .y = 3.5, .width = 44, .height = 26 }, .{ .radius = 13, .color = ink, .opacity = 128 });
    try canvas.roundedRect(.{ .x = 39, .y = 8, .width = 34, .height = 22 }, .{ .radius = 4, .stroke = 1.25, .color = second_ink, .opacity = 211 });
    try canvas.fillRect(.{ .x = 2, .y = 18, .width = 21, .height = 3 }, background);
    const clip = try canvas.child(.{ .x = 9, .y = 6, .width = 49, .height = 31 });
    try clip.roundedRect(.{ .x = -14.5, .y = -9.25, .width = 56.5, .height = 30.5 }, .{ .radius = 11, .corner_style = .continuous, .stroke = 2, .color = second_ink, .opacity = 97 });
    try clip.roundedRect(.{ .x = 18.375, .y = 17.25, .width = 28.5, .height = 24.75 }, .{ .radius = 5.5, .corner_style = .continuous, .color = background });
    try canvas.roundedRect(.{ .x = 45.5, .y = 33.5, .width = 21.25, .height = 11.5 }, .{ .radius = 300, .stroke = if (index % 2 == 0) 20 else 0.5, .color = ink });
    try canvas.roundedRect(.{ .x = -0.5, .y = 44, .width = 9.5, .height = 8.25 }, .{ .radius = 0, .color = ink });
    try canvas.roundedRect(.{ .x = 67, .y = 45, .width = 7, .height = 8 }, .{ .radius = 3, .color = ink, .opacity = 0 });
}

test "D3D12 analytic rounded coverage at six densities and maximum clipped radius" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const t = std.testing;
    var configured = options;
    configured.limits.max_commands = 16;
    const renderer = try raster.Renderer.init(t.allocator, configured);
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    const extent: render.Extent = .{ .width = 162, .height = 118 };
    const id = try renderer.createTarget(extent);
    defer renderer.destroyTarget(id) catch |err| std.debug.panic("target retirement: {t}", .{err});
    const stride = extent.width * 4 + 12;
    var expected: [stride * extent.height]u8 = @splat(0xcd);
    var actual: [expected.len]u8 = @splat(0xcd);
    const config: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = stride, .max_bytes = expected.len };
    const cpu = try render.Target.init(&expected, config);
    const destination = try render.Target.init(&actual, config);
    for ([_]u32{ 120, 150, 180, 192, 210, 240 }, 0..) |density, index| {
        const viewport: render.Viewport = .{ .logical = .{ .width = 76, .height = 54 }, .physical = .{ .x = 3, .y = 2, .width = (76 * density + 60) / 120, .height = (54 * density + 60) / 120 } };
        try cpu.clear(background);
        try roundedScene(try render.Canvas.rootMapped(cpu, viewport), index);
        const frame = try renderer.begin(id, viewport);
        try frame.clear(background);
        try roundedScene(try frame.canvas(), index);
        try (try frame.submit()).wait(timeout_ms);
        try renderer.capture(id, destination, timeout_ms);
        try t.expectEqualSlices(u8, &expected, &actual);
    }
    // Exercise the maximum admitted physical radii near their diagonal
    // boundaries, including 60-bit products and signed clipped geometry.
    for ([_]render.CornerStyle{ .circular, .continuous }) |corner_style| {
        const rect: render.FractionalRect = .{ .x = if (corner_style == .circular) -600 else -287, .y = if (corner_style == .circular) -600 else -287, .width = 4096, .height = 4096 };
        const style: render.RoundedPaint = .{ .radius = 2048, .stroke = 1, .color = ink, .opacity = 177, .corner_style = corner_style };
        try cpu.clear(background);
        try (try render.Canvas.root(cpu)).roundedRect(rect, style);
        const frame = try renderer.begin(id, null);
        try frame.clear(background);
        try (try frame.canvas()).roundedRect(rect, style);
        try (try frame.submit()).wait(timeout_ms);
        try renderer.capture(id, destination, timeout_ms);
        try t.expectEqualSlices(u8, &expected, &actual);
    }
    try t.expectEqual(@as(u64, 0), renderer.textureBytes());
    try t.expectEqual(@as(u64, 0), renderer.preserveBytes());
    std.debug.print("D3D12 rounded six densities and maximum radius: {d} exact pixels\n", .{extent.width * extent.height * 8});
}

test "D3D12 independent preserved targets with overlapping rounded samples and exact retirement" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const t = std.testing;
    const renderer = try raster.Renderer.init(t.allocator, sampleOptions());
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    const a = try renderer.createTarget(small);
    defer renderer.destroyTarget(a) catch |err| std.debug.panic("target retirement: {t}", .{err});
    const b = try renderer.createTarget(small);
    defer renderer.destroyTarget(b) catch |err| std.debug.panic("target retirement: {t}", .{err});
    const stride = small.width * 4 + 12;
    var expected: [2][stride * small.height]u8 = @splat(@splat(0xcd));
    var actual: [stride * small.height]u8 = @splat(0xcd);
    const config: render.Target.Options = .{ .width_px = small.width, .height_px = small.height, .stride_bytes = stride, .max_bytes = actual.len };
    const destination = try render.Target.init(&actual, config);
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

    const viewport: render.Viewport = .{ .logical = .{ .width = 23, .height = 17 }, .physical = .{ .x = 1, .y = 2, .width = 33, .height = 19 } };
    const ids = [_]raster.TargetId{ a, b };
    for (ids, 0..) |id, index| {
        const frame = try renderer.begin(id, viewport);
        try t.expectError(error.ImageUnavailable, frame.preserve());
        const color = if (index == 0) background else second_ink;
        try frame.clear(color);
        try paint(try frame.canvas(), viewport.logical);
        try (try frame.submit()).wait(timeout_ms);
        const cpu = try render.Target.init(&expected[index], config);
        try cpu.clear(color);
        try paint(try render.Canvas.rootMapped(cpu, viewport), viewport.logical);
    }

    const empty = try renderer.begin(a, null);
    try empty.preserve();
    const empty_receipt = try empty.submit();
    try t.expectEqual(@as(u64, 0), renderer.preserveBytes());
    try t.expectError(error.TargetBusy, renderer.begin(a, null));
    try empty_receipt.wait(timeout_ms);
    try renderer.capture(a, destination, timeout_ms);
    try t.expectEqualSlices(u8, &expected[0], &actual);

    var receipts: [2]raster.Submission = undefined;
    for (ids, 0..) |id, index| {
        const frame = try renderer.begin(id, viewport);
        try frame.clear(ink);
        try (try frame.canvas()).fill(ink);
        try frame.preserve(); // resets the rejected clear and its draw.
        const canvas = try frame.canvas();
        const reference = try render.Canvas.rootMapped(try render.Target.init(&expected[index], config), viewport);
        const rect: render.FractionalRect = .{ .x = 4.25, .y = 3.5, .width = 13, .height = 9.5 };
        const style: render.RoundedPaint = .{ .radius = 4.5, .stroke = 1.5, .corner_style = .continuous, .color = second_ink, .opacity = 123 };
        try t.expectError(error.InvalidGeometry, canvas.roundedRect(rect, .{ .radius = std.math.nan(f64), .color = ink }));
        try canvas.roundedRect(rect, style);
        try reference.roundedRect(rect, style);
        for (views, handles, 0..) |view, handle, format_index| {
            const sample: render.Sample = .{
                .destination = .{ .x = 3.25 + @as(f64, @floatFromInt(format_index)), .y = 4.25, .width = 12.5, .height = 9.5 },
                .filter = if (index == 0) .nearest else .linear,
                .opacity = 173,
                .rounded_clip = .{ .bounds = .{ .x = 7, .y = 6, .width = 20, .height = 13 }, .radius = 6, .corner_style = if (format_index % 2 == 0) .circular else .continuous },
            };
            if (view.format == .alpha8) {
                try canvas.drawTextureMask(handle, sample, ink);
                try reference.drawMask(view, sample, ink);
            } else {
                try canvas.drawTexture(handle, sample);
                try reference.drawImage(view, sample);
            }
        }
        receipts[index] = try frame.submit();
        try t.expectEqual(@as(u64, 65536) * (index + 1), renderer.preserveBytes());
        try t.expectError(error.TargetBusy, renderer.begin(id, null));
    }
    try receipts[1].wait(timeout_ms);
    try t.expectEqual(@as(u64, 65536), renderer.preserveBytes());
    try receipts[0].wait(timeout_ms);
    try t.expectEqual(@as(u64, 0), renderer.preserveBytes());
    for (ids, 0..) |id, index| {
        try renderer.capture(id, destination, timeout_ms);
        try t.expectEqualSlices(u8, &expected[index], &actual);
    }
    const aborted = try renderer.begin(a, null);
    try aborted.preserve();
    try (try aborted.canvas()).fill(background);
    try aborted.abort();
    try t.expectError(error.StaleFrame, aborted.preserve());
    try renderer.capture(a, destination, timeout_ms);
    try t.expectEqualSlices(u8, &expected[0], &actual);
    std.debug.print("D3D12 overlapping preserved targets: exact pixels, two 64 KiB copies retired\n", .{});
}

fn retireChainProof(chain: *raster.Swapchain) void {
    chain.discardReady(timeout_ms) catch |err| switch (err) {
        error.PresentRequired, error.DeviceLost => {},
        else => std.debug.panic("discarded swapchain frame retirement: {t}", .{err}),
    };
    chain.destroy(timeout_ms) catch |err| std.debug.panic("swapchain retirement: {t}", .{err});
}

fn presentHidden(chain: *raster.Swapchain) !void {
    for (0..120) |_| {
        switch (try chain.present(0)) {
            .presented => return,
            .busy => abi.Sleep(1),
            .status => |status| {
                std.debug.print("Unexpected DXGI status {x}\n", .{@as(u32, @bitCast(status))});
                return error.PresentationFailed;
            },
        }
    }
    return error.PresentTimeout;
}

fn compareReady(chain: *raster.Swapchain, extent: render.Extent) !void {
    const stride = @as(usize, extent.width) * 4 + 12;
    const length = stride * extent.height;
    const allocator = std.testing.allocator;
    const expected = try allocator.alloc(u8, length);
    defer allocator.free(expected);
    const actual = try allocator.alloc(u8, length);
    defer allocator.free(actual);
    @memset(expected, 0xcd);
    @memset(actual, 0xcd);
    const config: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = stride, .max_bytes = length };
    const cpu = try render.Target.init(expected, config);
    try cpu.clear(background);
    try paint(try render.Canvas.root(cpu), extent);
    try chain.captureReady(try render.Target.init(actual, config), timeout_ms);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

fn recordChain(chain: *raster.Swapchain, extent: render.Extent) !raster.Submission {
    const frame = try chain.begin(null, timeout_ms);
    errdefer frame.abort() catch |err| std.debug.panic("Swapchain frame retirement: {t}", .{err});
    try frame.clear(background);
    try paint(try frame.canvas(), extent);
    return frame.submit();
}

test "D3D12 real flip rotation, independent chains and retryable post-Present resize" {
    if (!selected.hardware_tests) return error.SkipZigTest;
    const t = std.testing;
    var configured = options;
    configured.limits.max_targets = 4;
    const renderer = try raster.Renderer.init(t.allocator, configured);
    defer renderer.deinit() catch |err| std.debug.panic("renderer retirement: {t}", .{err});
    const instance = abi.GetModuleHandleW(null) orelse return error.ModuleHandle;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("Wattle.D3D12.FlipProof");
    const class: abi.WNDCLASSW = .{ .lpfnWndProc = abi.DefWindowProcW, .hInstance = instance, .lpszClassName = name };
    if (abi.RegisterClassW(&class) == 0) return error.WindowClass;
    // zig-audit: acknowledge panic
    // reason: Both exact hidden HWNDs retire before their class.
    defer if (abi.UnregisterClassW(name, instance) == 0) @panic("Window class retirement");
    const hwnd_a = abi.CreateWindowExW(0, name, name, abi.WS_POPUP, 0, 0, @intCast(small.width), @intCast(small.height), null, null, instance, null) orelse return error.WindowCreation;
    // zig-audit: acknowledge panic
    // reason: The proof retires its unique hidden HWND.
    defer if (abi.DestroyWindow(hwnd_a) == 0) @panic("Hidden HWND retirement");
    const hwnd_b = abi.CreateWindowExW(0, name, name, abi.WS_POPUP, 0, 0, @intCast(small.width), @intCast(small.height), null, null, instance, null) orelse return error.WindowCreation;
    // zig-audit: acknowledge panic
    // reason: The proof retires its second unique hidden HWND.
    defer if (abi.DestroyWindow(hwnd_b) == 0) @panic("Hidden HWND retirement");
    {
        // Logical pixel bytes fit, but the exact driver target allocation
        // cannot fit either slot. Refusal leaves no admitted pair or chain.
        var limited = options;
        limited.limits.max_target_bytes = 4096;
        limited.limits.max_total_target_bytes = 8192;
        const tight = try raster.Renderer.init(t.allocator, limited);
        defer tight.deinit() catch |err| std.debug.panic("tight renderer retirement: {t}", .{err});
        // zig-audit: acknowledge ptr_cast
        // reason: The borrowed SDK HWND has the standard HWND identity.
        try t.expectError(error.TargetBudget, tight.createSwapchain(@ptrCast(hwnd_a), small));
        try t.expectEqual(@as(u64, 0), tight.targetBytes());
    }
    // zig-audit: acknowledge ptr_cast
    // reason: The borrowed SDK HWND has the standard HWND identity.
    const a = try renderer.createSwapchain(@ptrCast(hwnd_a), small);
    defer retireChainProof(a);
    // zig-audit: acknowledge ptr_cast
    // reason: The borrowed SDK HWND has the standard HWND identity.
    const b = try renderer.createSwapchain(@ptrCast(hwnd_b), small);
    defer retireChainProof(b);
    try t.expectError(error.SwapchainsLive, renderer.deinit());
    try t.expectError(error.TargetLimit, renderer.createTarget(small));
    try t.expectError(error.PresentRequired, a.present(0));
    const aborted = try a.begin(null, timeout_ms);
    try aborted.abort();
    try t.expectError(error.PresentRequired, a.present(0));
    const initial_a = try a.currentIndex();
    const initial_b = try b.currentIndex();
    const first = try recordChain(a, small);
    try t.expectError(error.PresentPending, a.begin(null, timeout_ms));
    try t.expectError(error.PresentPending, a.resize(small, timeout_ms));
    try t.expectError(error.WrongOwner, renderer.destroyTarget(first.id));
    try t.expectError(error.WrongOwner, renderer.begin(first.id, null));
    try t.expectError(error.InvalidPresentInterval, a.present(5));
    const sibling = try recordChain(b, small);
    try compareReady(a, small);
    try presentHidden(a);
    try t.expectError(error.PresentRequired, a.present(0));
    try t.expect(try a.currentIndex() != initial_a);
    try t.expectEqual(initial_b, try b.currentIndex());
    try presentHidden(b);
    try t.expect(try b.currentIndex() != initial_b);
    try t.expectError(error.WrongSubmission, first.wait(timeout_ms));

    // Present without a diagnostic readback or a CPU wait before Present.
    const second = try recordChain(a, small);
    try presentHidden(a);
    try t.expectEqual(initial_a, try a.currentIndex());
    const cancelled = try recordChain(a, small);
    try a.discardReady(timeout_ms);
    try t.expectError(error.WrongSubmission, cancelled.wait(timeout_ms));
    try t.expectEqual(initial_a, try a.currentIndex());

    // A post-Present queue point must survive an actual timeout. Inject
    // one private gate after the last present, then release it and retry.
    const handles = renderer.presentationHandles();
    var gate_ptr: [*c]abi.ID3D12Fence = null;
    // zig-audit: acknowledge ptr_cast
    // reason: The exact IID identifies the private test gate.
    try t.expect(handles.device.lpVtbl.*.CreateFence.?(handles.device, 0, abi.D3D12_FENCE_FLAG_NONE, &abi.IID_ID3D12Fence, @ptrCast(&gate_ptr)) >= 0);
    const gate: *abi.ID3D12Fence = gate_ptr orelse return error.FenceCreation;
    // zig-audit: acknowledge discard
    // reason: Retire the exact private test fence reference.
    defer _ = gate.lpVtbl.*.Release.?(gate);
    try t.expect(handles.queue.lpVtbl.*.Wait.?(handles.queue, gate, 1) >= 0);
    var gated = true;
    // zig-audit: acknowledge panic
    // reason: Release the admitted private GPU gate on every exit.
    defer if (gated and gate.lpVtbl.*.Signal.?(gate, 1) < 0) @panic("Test gate retirement");
    const resized: render.Extent = .{ .width = 101, .height = 73 };
    try t.expectError(error.TargetBudget, a.resize(.{ .width = 4096, .height = 4096 }, 0));
    try t.expectEqual(small, a.extent().?);
    try t.expectError(error.FenceTimeout, a.resize(resized, 0));
    try t.expectError(error.DrainPending, a.begin(null, 0));
    try t.expectEqual(small, a.extent().?);
    try t.expect(gate.lpVtbl.*.Signal.?(gate, 1) >= 0);
    gated = false;
    try a.resize(resized, timeout_ms);
    try t.expectEqual(resized, a.extent().?);
    try t.expectEqual(small, b.extent().?);
    try t.expectError(error.StaleTexture, second.wait(timeout_ms));
    // The sibling retains its own exact receipt across the queue drain.
    try sibling.wait(timeout_ms);
    const after = try recordChain(a, resized);
    try compareReady(a, resized);
    try presentHidden(a);
    try t.expectError(error.WrongSubmission, after.wait(timeout_ms));
    try a.resize(resized, timeout_ms);
    const sibling_again = try recordChain(b, small);
    try compareReady(b, small);
    try presentHidden(b);
    try t.expectError(error.WrongSubmission, sibling_again.wait(timeout_ms));
    std.debug.print("D3D12 actual hidden flip chains: independent rotation, post-Present timeout/retry and {d}x{d} replacement exact\n", .{ resized.width, resized.height });
}
