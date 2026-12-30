//! Public CPU ownership proofs. No private target or resource bytes are borrowed.
const std = @import("std");
const render = @import("root.zig");
const testing = std.testing;
const endian = @import("builtin").cpu.arch.endian();
const limits: render.Limits = .{ .max_textures = 3, .max_texture_bytes = 32, .max_total_texture_bytes = 48 };
const ink: render.Rgb = .{ .red = 200, .green = 50, .blue = 100 };
const background: render.Rgb = .{ .red = 32, .green = 64, .blue = 96 };
const one: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .filter = .nearest };

fn mask(bytes: []const u8, width: u32, height: u32, stride: usize) !render.PixelView {
    return render.PixelView.init(bytes, .{
        .extent = .{ .width = width, .height = height },
        .stride_bytes = stride,
        .max_bytes = bytes.len,
        .format = .alpha8,
    });
}

fn rgba(bytes: []const u8, width: u32, height: u32, stride: usize) !render.PixelView {
    return render.PixelView.init(bytes, .{
        .extent = .{ .width = width, .height = height },
        .stride_bytes = stride,
        .max_bytes = bytes.len,
        .format = .rgba8,
    });
}

fn target(bytes: []u8, width: u32, height: u32, stride: usize) !render.Target {
    return render.Target.init(bytes, .{
        .width_px = width,
        .height_px = height,
        .stride_bytes = stride,
        .max_bytes = bytes.len,
    });
}

test "standalone Linux CPU renderer needs no libc" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .linux) try testing.expect(!builtin.link_libc);
}

test "only CPU is available and explicit unsupported backend is rejected before allocation" {
    try testing.expectEqualSlices(render.Backend, &.{.cpu}, render.availableBackends());
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.BackendUnavailable, render.Renderer.init(failing.allocator(), .{
        .backend = .vulkan,
        .limits = limits,
    }));
    try testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try testing.expect(!failing.has_induced_failure);
    for ([_]render.BackendChoice{ .auto, .cpu }) |backend| {
        const renderer = try render.Renderer.init(testing.allocator, .{ .backend = backend, .limits = limits });
        defer renderer.deinit();
        try testing.expectEqual(render.Backend.cpu, renderer.backend());
        try testing.expectEqual(render.Usage{ .textures = 0, .texture_bytes = 0 }, renderer.usage());
    }
}

test "retained uploads copy only pixels and partial updates preserve other texels" {
    const renderer = try render.Renderer.init(testing.allocator, .{ .limits = limits });
    defer renderer.deinit();
    var bytes = [_]u8{
        255, 0, 0,   255, 0,   255, 0,   255, 0x5a,
        0,   0, 255, 255, 255, 255, 255, 255, 0x5a,
    };
    const image = try renderer.createTexture(try rgba(&bytes, 2, 2, 9));
    @memset(&bytes, 0);
    try testing.expectEqual(render.Usage{ .textures = 1, .texture_bytes = 16 }, renderer.usage());
    var pixels: [22]u8 = @splat(0x5a);
    const destination = try target(&pixels, 2, 2, 11);
    const frame = try renderer.begin(destination, null);
    const canvas = try frame.canvas();
    const options: render.Sample = .{ .destination = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .filter = .nearest };
    try frame.clear(background);
    try canvas.drawTexture(image, options);
    const initial = [_]u32{ 0x00ff0000, 0x0000ff00, 0x000000ff, 0x00ffffff };
    for (initial, 0..) |word, index| {
        const offset = index / 2 * 11 + index % 2 * 4;
        try testing.expectEqual(word, std.mem.readInt(u32, pixels[offset..][0..4], endian));
    }
    var replacement = [_]u8{ 64, 128, 192, 255, 0x5a };
    try renderer.updateTexture(image, .{ .x = 1, .y = 0 }, try rgba(&replacement, 1, 1, 5));
    @memset(&replacement, 0);
    try canvas.drawTexture(image, options);
    const updated = [_]u32{ 0x00ff0000, 0x004080c0, 0x000000ff, 0x00ffffff };
    for (updated, 0..) |word, index| {
        const offset = index / 2 * 11 + index % 2 * 4;
        try testing.expectEqual(word, std.mem.readInt(u32, pixels[offset..][0..4], endian));
    }
    for (0..2) |row| try testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a }, pixels[row * 11 + 8 ..][0..3]);
    try renderer.destroyTexture(image);
    const before = pixels;
    try testing.expectError(error.StaleTexture, canvas.drawTexture(image, options));
    try testing.expectEqualSlices(u8, &before, &pixels);
    try frame.end();
    try testing.expectEqual(render.Usage{ .textures = 0, .texture_bytes = 0 }, renderer.usage());
}

test "texture limits stale generations and wrong renderer are enforced" {
    const caps: render.Limits = .{ .max_textures = 2, .max_texture_bytes = 5, .max_total_texture_bytes = 6 };
    const first = try render.Renderer.init(testing.allocator, .{ .limits = caps });
    defer first.deinit();
    const second = try render.Renderer.init(testing.allocator, .{ .limits = caps });
    defer second.deinit();
    const data = [_]u8{ 255, 255, 255, 255, 255, 255 };
    const four = try mask(data[0..4], 4, 1, 4);
    const two = try mask(data[0..2], 2, 1, 2);
    const three = try mask(data[0..3], 3, 1, 3);
    const six = try mask(&data, 6, 1, 6);
    try testing.expectError(error.TextureBudget, first.createTexture(six));
    const a = try first.createTexture(four);
    try testing.expectError(error.TextureBudget, first.createTexture(three));
    const b = try first.createTexture(two);
    try testing.expectError(error.TextureLimit, first.createTexture(two));
    try testing.expectEqual(render.Usage{ .textures = 2, .texture_bytes = 6 }, first.usage());
    try testing.expectError(error.WrongOwner, second.destroyTexture(a));
    try testing.expectError(error.WrongOwner, second.updateTexture(a, .{ .x = 0, .y = 0 }, two));
    try first.destroyTexture(a);
    try testing.expectError(error.StaleTexture, first.destroyTexture(a));
    const c = try first.createTexture(three);
    try testing.expectEqual(a.slot, c.slot);
    try testing.expect(c.generation != a.generation);
    try testing.expectError(error.StaleTexture, first.updateTexture(a, .{ .x = 0, .y = 0 }, two));
    var forged = c;
    forged.slot = std.math.maxInt(u32);
    try testing.expectError(error.StaleTexture, first.destroyTexture(forged));
    forged = c;
    forged.generation = 0;
    try testing.expectError(error.StaleTexture, first.destroyTexture(forged));
    const other = try second.createTexture(two);
    var pixels: [4]u8 = @splat(0x5a);
    const frame = try first.begin(try target(&pixels, 1, 1, 4), null);
    const canvas = try frame.canvas();
    try testing.expectError(error.WrongOwner, canvas.drawTextureMask(other, one, ink));
    try testing.expectError(error.StaleTexture, canvas.drawTextureMask(a, one, ink));
    try testing.expectError(error.FormatMismatch, canvas.drawTexture(b, one));
    try testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a, 0x5a }, &pixels);
    try canvas.drawTextureMask(c, one, ink);
    try frame.end();
    try testing.expectEqual(@as(u32, 0x00c83264), std.mem.readInt(u32, &pixels, endian));
    try first.destroyTexture(c);
    try first.destroyTexture(b);
    try testing.expectEqual(render.Usage{ .textures = 0, .texture_bytes = 0 }, first.usage());
}

test "invalid subregion update preserves retained resource and counters" {
    const renderer = try render.Renderer.init(testing.allocator, .{ .limits = limits });
    defer renderer.deinit();
    const bytes = [_]u8{ 255, 0, 0, 255, 0, 0 };
    const image = try renderer.createTexture(try mask(&bytes, 2, 2, 3));
    const replacement = [_]u8{ 0, 0, 0, 0 };
    const alpha = try mask(&replacement, 2, 2, 2);
    const color = try rgba(&replacement, 1, 1, 4);
    try testing.expectError(error.FormatMismatch, renderer.updateTexture(image, .{ .x = 0, .y = 0 }, color));
    try testing.expectError(error.InvalidSourceRegion, renderer.updateTexture(image, .{ .x = 1, .y = 0 }, alpha));
    try testing.expectError(error.InvalidSourceRegion, renderer.updateTexture(image, .{ .x = 0, .y = std.math.maxInt(u32) }, alpha));
    var invalid = alpha;
    invalid.max_bytes = 0;
    try testing.expectError(error.SourceTooLarge, renderer.updateTexture(image, .{ .x = 0, .y = 0 }, invalid));
    try testing.expectEqual(render.Usage{ .textures = 1, .texture_bytes = 4 }, renderer.usage());
    var pixels: [16]u8 = @splat(0);
    const frame = try renderer.begin(try target(&pixels, 2, 2, 8), null);
    const canvas = try frame.canvas();
    try canvas.drawTextureMask(image, .{ .destination = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .filter = .nearest }, ink);
    const expected = [_]u32{ 0x00c83264, 0, 0x00c83264, 0 };
    for (expected, 0..) |word, index| try testing.expectEqual(word, std.mem.readInt(u32, pixels[index * 4 ..][0..4], endian));
    try frame.end();
}

test "frame copies and child canvases revoke together before next target admission" {
    const renderer = try render.Renderer.init(testing.allocator, .{ .limits = limits });
    defer renderer.deinit();
    const other = try render.Renderer.init(testing.allocator, .{ .limits = limits });
    defer other.deinit();
    const texture = try renderer.createTexture(try mask(&.{255}, 1, 1, 1));
    var first: [32]u8 = @splat(0x5a);
    var second: [32]u8 = @splat(0x5a);
    const first_target = try target(&first, 4, 2, 16);
    const second_target = try target(&second, 4, 2, 16);
    var malformed = first_target;
    malformed.stride_bytes = 1;
    try testing.expectError(error.InvalidStride, renderer.begin(malformed, null));
    const viewport: render.Viewport = .{ .logical = .{ .width = 2, .height = 2 }, .physical = .{ .x = 1, .y = 0, .width = 2, .height = 2 } };
    const frame = try renderer.begin(first_target, viewport);
    const copy = frame;
    const canvas = try frame.canvas();
    const child = try canvas.child(.{ .x = 1, .y = 0, .width = 1, .height = 2 });
    try testing.expectError(error.FrameActive, renderer.begin(second_target, null));
    var wrong = frame;
    wrong.owner = other;
    try testing.expectError(error.WrongOwner, wrong.end());
    try frame.clear(background);
    try child.fill(ink);
    try testing.expectEqual(@as(u32, 0x00204060), std.mem.readInt(u32, first[0..4], endian));
    try testing.expectEqual(@as(u32, 0x00c83264), std.mem.readInt(u32, first[8..12], endian));
    var forged = child;
    forged.viewport.physical.x = 0;
    try testing.expectError(error.InvalidGeometry, forged.fill(ink));
    try copy.end();
    const first_before = first;
    try testing.expectError(error.StaleFrame, frame.end());
    try testing.expectError(error.StaleFrame, frame.clear(ink));
    try testing.expectError(error.StaleFrame, frame.canvas());
    try testing.expectError(error.StaleFrame, child.fill(background));
    try testing.expectError(error.StaleFrame, child.child(.{ .x = 0, .y = 0, .width = 1, .height = 1 }));
    const next = try renderer.begin(second_target, null);
    try testing.expectError(error.StaleFrame, frame.abort());
    try testing.expectError(error.StaleFrame, canvas.drawTextureMask(texture, one, ink));
    try testing.expectError(error.FrameRequired, (try render.Canvas.root(second_target)).drawTextureMask(texture, one, ink));
    try testing.expectEqualSlices(u8, &first_before, &first);
    for (second) |byte| try testing.expectEqual(@as(u8, 0x5a), byte);
    try next.clear(ink);
    const second_before = second;
    try next.abort();
    try testing.expectEqualSlices(u8, &second_before, &second);
    try testing.expectError(error.StaleFrame, next.end());
}

fn allocationProof(allocator: std.mem.Allocator) !void {
    const renderer = try render.Renderer.init(allocator, .{ .limits = limits });
    defer renderer.deinit();
    const first = try renderer.createTexture(try mask(&.{255}, 1, 1, 1));
    const second = try renderer.createTexture(try rgba(&.{ 1, 2, 3, 255 }, 1, 1, 4));
    var pixels: [4]u8 = @splat(0);
    const frame = try renderer.begin(try target(&pixels, 1, 1, 4), null);
    try (try frame.canvas()).drawTexture(second, one);
    try renderer.destroyTexture(first);
    try frame.end();
}

test "all allocation failure positions clean up without leaked retained storage" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationProof, .{});
}

test "failed upload is transactional and drawing and updating allocate nothing" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const renderer = try render.Renderer.init(failing.allocator(), .{ .limits = limits });
    defer renderer.deinit();
    const source = try mask(&.{255}, 1, 1, 1);
    const texture = try renderer.createTexture(source);
    const before = renderer.usage();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, renderer.createTexture(source));
    try testing.expectEqual(before, renderer.usage());
    const allocation_index = failing.alloc_index;
    var pixels: [4]u8 = @splat(0);
    const frame = try renderer.begin(try target(&pixels, 1, 1, 4), null);
    const canvas = try frame.canvas();
    try renderer.updateTexture(texture, .{ .x = 0, .y = 0 }, source);
    try canvas.drawTextureMask(texture, one, ink);
    try testing.expectEqual(@as(u32, 0x00c83264), std.mem.readInt(u32, &pixels, endian));
    try frame.end();
    try testing.expectEqual(allocation_index, failing.alloc_index);
    try renderer.destroyTexture(texture);
    try testing.expectEqual(render.Usage{ .textures = 0, .texture_bytes = 0 }, renderer.usage());
}

test "owner occurrence distinguishes texture handles across allocation address reuse" {
    var storage: [4096]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&storage);
    const first = try render.Renderer.init(arena.allocator(), .{ .limits = limits });
    const stale = try first.createTexture(try mask(&.{255}, 1, 1, 1));
    const address = @intFromPtr(first);
    first.deinit();
    arena.reset();
    const replacement = try render.Renderer.init(arena.allocator(), .{ .limits = limits });
    defer replacement.deinit();
    try testing.expectEqual(address, @intFromPtr(replacement));
    const current = try replacement.createTexture(try mask(&.{255}, 1, 1, 1));
    try testing.expectEqual(stale.slot, current.slot);
    try testing.expectEqual(stale.generation, current.generation);
    try testing.expect(stale.owner_identity != current.owner_identity);
    try testing.expectError(error.WrongOwner, replacement.destroyTexture(stale));
    try replacement.destroyTexture(current);
}

test "deinit releases resources and active borrow without changing target bytes" {
    const renderer = try render.Renderer.init(testing.allocator, .{ .limits = limits });
    const texture = try renderer.createTexture(try mask(&.{255}, 1, 1, 1));
    var pixels: [4]u8 = @splat(0);
    const frame = try renderer.begin(try target(&pixels, 1, 1, 4), null);
    try (try frame.canvas()).drawTextureMask(texture, one, ink);
    const before = pixels;
    renderer.deinit();
    try testing.expectEqualSlices(u8, &before, &pixels);
}
