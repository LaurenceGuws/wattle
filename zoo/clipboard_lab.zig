//! Interactive private clipboard consumer. Real Wattle Window, Platform,
//! UI, Render and Image APIs; no clipboard-manager privileges or conversion.
const std = @import("std");
const linux = std.os.linux;
const api = @import("window");
const Window = api.Window;
const platform = @import("wattle_platform");
const clipboard = platform.clipboard;
const primary = @import("selection-options").primary;
const Clipboard = if (primary) clipboard.PrimaryOwner(api) else clipboard.Owner(api);
const app_id = if (primary) "wattle-primary-lab" else "wattle-clipboard-lab";
const app_title = if (primary) "Wattle Primary Selection Lab" else "Wattle Clipboard Lab";
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const image = @import("wattle_image");
const payloads = @import("clipboard_payloads.zig");
const harness = @import("harness");
const Sha = std.crypto.hash.sha2.Sha256;
const logical: render.Extent = .{ .width = 1024, .height = 720 };
const max_read = 32 * 1024 * 1024;
const max_preview = 4 * 1024 * 1024;
const rows = 11;
const Color = render.Rgb;
const ink: Color = .{ .red = 230, .green = 236, .blue = 244 };
const quiet: Color = .{ .red = 148, .green = 164, .blue = 184 };
const accent: Color = .{ .red = 125, .green = 229, .blue = 196 };
const panel: Color = .{ .red = 28, .green = 39, .blue = 54 };

const Action = enum { publish, large, clear, paste, cancel, previous, next, quit };
const Button = struct { rect: render.Rect, action: Action, title: []const u8 };
const Hit = union(enum) { action: Action, row: usize };
const Press = struct {
    hit: Hit,
    offer: ?clipboard.OfferId,
    selected: ?usize,
    extent: Window.Extent,
    viewport: render.Viewport,
};
const Preview = enum { uninterpreted, text, raster };

fn previewKind(mime: []const u8) Preview {
    if (std.mem.eql(u8, mime, "image/png") or std.mem.eql(u8, mime, "image/jpeg")) return .raster;
    if (std.mem.startsWith(u8, mime, "text/") or std.mem.eql(u8, mime, "UTF8_STRING")) return .text;
    return .uninterpreted;
}
fn decodePreview(allocator: std.mem.Allocator, format: image.Format, encoded: []const u8) image.Error!image.Image {
    return image.decode(allocator, format, encoded, .{
        .max_encoded_bytes = max_preview,
        .max_side = 2048,
        .max_pixels = 4 * 1024 * 1024,
        .max_output_bytes = 16 * 1024 * 1024,
        .max_allocated_bytes = 32 * 1024 * 1024,
        .max_chunks = 32768,
    });
}

const buttons = [_]Button{
    .{ .rect = .{ .x = 24, .y = 126, .width = 264, .height = 42 }, .action = .publish, .title = "Publish all 11 formats" },
    .{ .rect = .{ .x = 24, .y = 178, .width = 264, .height = 42 }, .action = .large, .title = "Publish 16 MiB bundle" },
    .{ .rect = .{ .x = 24, .y = 230, .width = 264, .height = 42 }, .action = .clear, .title = "Clear selection" },
    .{ .rect = .{ .x = 24, .y = 300, .width = 264, .height = 42 }, .action = .paste, .title = "Read selected format" },
    .{ .rect = .{ .x = 24, .y = 352, .width = 264, .height = 42 }, .action = .cancel, .title = "Cancel active read" },
    .{ .rect = .{ .x = 314, .y = 466, .width = 126, .height = 32 }, .action = .previous, .title = "Previous page" },
    .{ .rect = .{ .x = 450, .y = 466, .width = 126, .height = 32 }, .action = .next, .title = "Next page" },
    .{ .rect = .{ .x = 24, .y = 458, .width = 264, .height = 40 }, .action = .quit, .title = "Close lab" },
};

fn rect(x: i32, y: i32, w: u32, h: u32) render.Rect {
    return .{ .x = x, .y = y, .width = w, .height = h };
}

fn inside(r: render.Rect, x: f64, y: f64) bool {
    return x >= @as(f64, @floatFromInt(r.x)) and y >= @as(f64, @floatFromInt(r.y)) and
        x < @as(f64, @floatFromInt(r.x)) + @as(f64, @floatFromInt(r.width)) and
        y < @as(f64, @floatFromInt(r.y)) + @as(f64, @floatFromInt(r.height));
}

fn rowRect(i: usize) render.Rect {
    return rect(314, 126 + @as(i32, @intCast(i * 30)), 686, 27);
}

// Never pass untrusted clipboard metadata/control bytes to text shaping
// without bounding and sanitizing the presentation. Exact MIME stays intact.
fn printable(out: []u8, bytes: []const u8) []const u8 {
    const n = @min(out.len, bytes.len);
    for (out[0..n], bytes[0..n]) |*ch, value| ch.* = if (value >= 32 and value < 127) value else '.';
    return out[0..n];
}

fn digest(bytes: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    Sha.hash(bytes, &hash, .{});
    return hash;
}

const Read = struct {
    id: clipboard.ReadId,
    mime: [clipboard.Inventory.max_bytes]u8 = undefined,
    mime_len: usize,
    hash: Sha = Sha.init(.{}),
    count: usize = 0,
    start: u64,
    drop: ?clipboard.DragId = null,
};

const Lab = struct {
    allocator: std.mem.Allocator,
    clip: *Clipboard,
    renderer: *render.Renderer,
    painter: ?*ui.Painter = null,
    painter_scale: f32 = 0,
    viewport: ?render.Viewport = null,
    drawn_logical: ?Window.Extent = null,
    drawn_physical: render.Extent = undefined,
    offer: ?clipboard.OfferId = null,
    inventory: clipboard.Inventory = .{},
    selected: ?usize = null,
    press: ?Press = null,
    page: usize = 0,
    focused: bool = false,
    inventory_limited: bool = false,
    // Private synthetic fixture policy only. No default drop consent.
    drop_mime: ?[]const u8 = null,
    drag_mime: ?[:0]const u8 = null,
    source_seen: ?clipboard.DragSourceView = null,
    drag_seen: ?clipboard.DragId = null,
    drag_accepted: bool = false,
    read: ?Read = null,
    preview: std.ArrayList(u8) = .empty,
    preview_overflow: bool = false,
    result_kind: Preview = .uninterpreted,
    decoded: ?image.Image = null,
    result_hash: ?[32]u8 = null,
    result_bytes: usize = 0,
    result_mime: [128]u8 = undefined,
    result_mime_len: usize = 0,
    status: [160]u8 = undefined,
    status_len: usize = 0,
    quit: bool = false,

    fn message(s: *Lab, value: []const u8) void {
        s.status_len = @min(s.status.len, value.len);
        @memcpy(s.status[0..s.status_len], value[0..s.status_len]);
    }

    fn resetPreview(s: *Lab) void {
        if (s.decoded) |*decoded| decoded.deinit();
        s.decoded = null;
        s.preview.deinit(s.allocator);
        s.preview = .empty;
        s.preview_overflow = false;
        s.result_hash = null;
        s.result_kind = .uninterpreted;
        s.result_bytes = 0;
        s.result_mime_len = 0;
    }

    fn retire(s: *Lab) void {
        if (s.read) |read| s.clip.cancel(read.id) catch |err| std.debug.panic("lab read retirement: {t}", .{err});
        for (0..s.clip.sendSlots()) |slot| {
            if (s.clip.sendInterest(slot) catch |err| std.debug.panic("lab send interest: {t}", .{err})) |interest|
                s.clip.cancelSend(interest.id) catch |err| std.debug.panic("lab send retirement: {t}", .{err});
        }
        s.resetPreview();
        if (s.painter) |painter| painter.deinit();
    }

    fn refresh(s: *Lab, surface: *Window.Surface) !void {
        var focused = true;
        var limited = false;
        const next = s.clip.selection() catch |err| switch (err) {
            error.NotFocused => blk: {
                focused = false;
                break :blk null;
            },
            error.MimeLimit => blk: {
                limited = true;
                break :blk null;
            },
            else => return err,
        };
        if (focused == s.focused and limited == s.inventory_limited and std.meta.eql(next, s.offer)) return;
        if (limited) {
            s.message("Clipboard MIME inventory exceeds admission limits");
        } else if (s.inventory_limited) {
            s.message("Choose an explicit format to read");
        }
        s.inventory_limited = limited;
        s.focused = focused;
        s.offer = next;
        s.inventory = .{};
        s.page = 0;
        s.selected = null;
        s.press = null;
        if (next) |id| try s.clip.inventory(id, &s.inventory);
        surface.invalidate();
        try harness.record("LAB inventory {d} {d}\n", .{ @intFromBool(focused), s.inventory.count });
        for (0..s.inventory.count) |index| {
            const mime = s.inventory.name(index).?;
            // A receipt exposes name identity, never arbitrary bytes.
            try harness.record("LAB mime {d} {s}\n", .{ index, std.fmt.bytesToHex(digest(mime), .lower) });
        }
    }

    // Explicit fixture opt-in permits one exact representation anywhere
    // in this test window. Platform neither chooses it nor reads on hover.
    fn refreshDrag(s: *Lab, surface: *Window.Surface) !void {
        if (comptime primary) return;
        const mime = s.drop_mime orelse return;
        const hover = s.clip.dragHover() catch |err| switch (err) {
            // The protocol owner already rejected the oversized offer.
            error.MimeLimit => null,
            else => return err,
        };
        if (hover) |view| {
            if (s.drag_seen == null or !std.meta.eql(s.drag_seen.?, view.id)) {
                s.drag_seen = view.id;
                s.drag_accepted = false;
                try harness.record("LAB drag-hover {d} {d} {d}\n", .{ view.id.offer, view.x_256, view.y_256 });
            }
            if (view.id.surface == surface.surface.stamp and view.copy_offered and !s.drag_accepted and s.read == null) {
                var inventory: clipboard.Inventory = .{};
                try s.clip.dragInventory(view.id, &inventory);
                for (0..inventory.count) |index| {
                    if (!std.mem.eql(u8, mime, inventory.name(index).?)) continue;
                    try s.clip.chooseDrag(view, mime);
                    s.drag_accepted = true;
                    s.message("Copy drag accepted; waiting for actual drop");
                    try harness.record("LAB drag-choice {s}\n", .{std.fmt.bytesToHex(digest(mime), .lower)});
                    surface.invalidate();
                    break;
                }
            }
        } else if (s.drag_seen != null) {
            s.drag_seen = null;
            s.drag_accepted = false;
            try harness.record("LAB drag-ended\n", .{});
        }
        if (try s.clip.pendingDrop()) |drop| {
            if (drop.phase == .awaiting_read) {
                if (s.read != null or drop.id.surface != surface.surface.stamp) {
                    try s.clip.discardDrop(drop.id);
                    return;
                }
                const now = try api.wait.nowNs();
                const id = try s.clip.receiveDrop(drop.id, now, .{ .max_bytes = max_read, .deadline_ns = now + 30 * std.time.ns_per_s, .idle_ns = 5 * std.time.ns_per_s });
                s.resetPreview();
                s.read = .{ .id = id, .mime_len = mime.len, .start = now, .drop = drop.id };
                @memcpy(s.read.?.mime[0..mime.len], mime);
                s.message("Reading explicitly admitted copy drop");
                try harness.record("LAB drop-read {d}\n", .{drop.id.offer});
                surface.invalidate();
            }
        }
    }

    fn refreshSource(s: *Lab, surface: *Window.Surface) !void {
        if (comptime primary) return;
        if (s.drag_mime == null) return;
        const view = (try s.clip.dragSource()) orelse return;
        if (std.meta.eql(s.source_seen, @as(?clipboard.DragSourceView, view))) return;
        s.source_seen = view;
        s.message(switch (view.phase) {
            .queued => "Copy source queued; waiting for compositor",
            .dropped => "Physical drop performed; awaiting finish",
            .finished => "Compositor confirmed copy finish",
            .cancelled => "Compositor cancelled drag",
            .aborted => "Local source cancelled",
            .connection_failed => "Connection failed; no success inferred",
        });
        try harness.record("LAB drag-source {d} {t} {t} {d} {d} {d}\n", .{
            view.id.source, view.phase, view.action, view.pending_sends, view.completed_sends, view.failed_sends,
        });
        surface.invalidate();
    }

    fn startFixtureDrag(s: *Lab, event: api.input.Event, mime: [:0]const u8) !void {
        const trigger = event.dragTrigger() orelse return error.NoDragTrigger;
        const allocated = if (std.mem.eql(u8, mime, "application/octet-stream"))
            try s.allocator.alloc(u8, payloads.large_size)
        else
            null;
        defer if (allocated) |bytes| s.allocator.free(bytes);
        if (allocated) |bytes| payloads.fillLarge(bytes);
        const data = allocated orelse "file:///synthetic/drag-one.txt\r\nfile:///synthetic/drag-two.png\r\n";
        const id = try s.clip.startDrag(trigger, &.{data}, &.{
            .{ .mime = mime, .blob = 0 },
            .{ .mime = "application/x-wattle-drag-alias", .blob = 0 },
        });
        try harness.record("LAB drag-start {d} {d}\n", .{ id.source, data.len });
    }

    fn paint(s: *Lab, frame: Window.Frame) !void {
        const target = try render.Target.init(std.mem.sliceAsBytes(frame.pixels), .{
            .width_px = frame.layout.extent.width,
            .height_px = frame.layout.extent.height,
            .stride_bytes = frame.layout.stride,
            .max_bytes = frame.layout.bytes,
        });
        const viewport = try render.Viewport.fit(target, logical);
        const scale = @as(f32, @floatFromInt(viewport.physical.width)) / @as(f32, @floatFromInt(logical.width));
        if (s.painter == null or scale != s.painter_scale) {
            if (s.painter) |painter| painter.deinit();
            s.painter = null;
            s.painter = try ui.Painter.init(s.allocator, s.renderer, .{ .font_size = 16, .scale = scale });
            s.painter_scale = scale;
        }
        const painter = s.painter.?;
        const draw = try s.renderer.begin(target, viewport);
        errdefer draw.abort() catch |err| std.debug.panic("lab frame retirement: {t}", .{err});
        try draw.clear(.{ .red = 13, .green = 20, .blue = 30 });
        const canvas = try draw.canvas();
        try canvas.fillRect(rect(0, 0, 1024, 83), panel);
        try painter.draw(canvas, if (primary) "WATTLE  /  PRIMARY SELECTION LAB" else "WATTLE  /  CLIPBOARD LAB", accent, 24, 15);
        if (s.drop_mime) |mime| {
            var label: [140]u8 = undefined;
            try painter.draw(canvas, try std.fmt.bufPrint(&label, "Private copy-drop target: {s}", .{mime}), quiet, 24, 42);
        } else if (s.drag_mime) |mime| {
            var label: [140]u8 = undefined;
            try painter.draw(canvas, try std.fmt.bufPrint(&label, "Private copy-drag source: {s}", .{mime}), quiet, 24, 42);
        } else try painter.draw(canvas, "Synthetic sources | Exact MIME bytes | No automatic reads", quiet, 24, 42);
        try painter.draw(canvas, "PUBLISH", ink, 24, 96);
        try painter.draw(canvas, if (s.focused) "CURRENT SELECTION  /  FOCUSED" else "CURRENT SELECTION  /  NOT FOCUSED", if (s.focused) accent else quiet, 314, 96);
        for (buttons) |button| {
            const enabled = switch (button.action) {
                .publish => if (s.drag_mime != null)
                    s.source_seen == null or (!s.source_seen.?.active() and s.source_seen.?.pending_sends == 0)
                else
                    s.focused,
                .large, .clear => s.focused,
                .paste => s.read == null and s.selected != null and s.focused,
                .cancel => s.read != null,
                .previous => s.page != 0,
                .next => (s.page + 1) * rows < s.inventory.count,
                .quit => true,
            };
            const child = try canvas.child(button.rect);
            try child.fill(if (enabled) panel else .{ .red = 22, .green = 29, .blue = 39 });
            try child.fillRect(rect(0, 0, 3, button.rect.height), if (enabled) accent else quiet);
            const title = if (button.action == .publish and s.drag_mime != null) "Drag synthetic payload" else button.title;
            try painter.draw(child, title, if (enabled) ink else quiet, 12, 8);
        }
        for (0..rows) |i| {
            const index = s.page * rows + i;
            const mime = s.inventory.name(index) orelse break;
            const child = try canvas.child(rowRect(i));
            try child.fill(if (index == s.selected) .{ .red = 36, .green = 77, .blue = 76 } else panel);
            var name: [100]u8 = undefined;
            try painter.draw(child, printable(&name, mime), ink, 10, 3);
        }
        var counts: [96]u8 = undefined;
        try painter.draw(canvas, try std.fmt.bufPrint(&counts, "{d} formats  |  Page {d}", .{ s.inventory.count, s.page + 1 }), quiet, 595, 473);
        try canvas.fillRect(rect(24, 516, 976, 180), panel);
        try painter.draw(canvas, s.status[0..s.status_len], accent, 40, 528);
        if (s.result_hash) |hash| {
            var summary: [180]u8 = undefined;
            try painter.draw(canvas, try std.fmt.bufPrint(&summary, "{s}  |  {d} bytes", .{ s.result_mime[0..s.result_mime_len], s.result_bytes }), ink, 40, 558);
            try painter.draw(canvas, &std.fmt.bytesToHex(hash, .lower), quiet, 40, 584);
            if (s.decoded) |decoded| {
                const view = try render.PixelView.init(decoded.pixels, .{ .extent = .{ .width = decoded.width, .height = decoded.height }, .stride_bytes = @as(usize, decoded.width) * 4, .max_bytes = decoded.pixels.len, .format = .rgba8 });
                const fitted = try render.Viewport.fitExtent(.{ .width = 180, .height = 76 }, view.extent);
                try canvas.drawImage(view, .{ .destination = .{ .x = @floatFromInt(40 + fitted.physical.x), .y = @floatFromInt(610 + fitted.physical.y), .width = @floatFromInt(fitted.physical.width), .height = @floatFromInt(fitted.physical.height) }, .filter = .nearest });
            } else if (s.result_kind == .text and s.preview.items.len != 0) {
                var preview: [160]u8 = undefined;
                try painter.drawWrapped(canvas, printable(&preview, s.preview.items), ink, 40, 614, 930, 64);
            } else {
                try painter.draw(canvas, if (s.result_kind == .raster) "Raster preview unavailable or outside decode limits" else "Opaque bytes; no content interpretation", quiet, 40, 614);
            }
        } else if (s.read) |read| {
            var progress: [80]u8 = undefined;
            try painter.draw(canvas, try std.fmt.bufPrint(&progress, "{d} bytes received (not complete)", .{read.count}), quiet, 40, 558);
        }
        try draw.end();
        s.viewport = viewport;
        s.drawn_logical = frame.logical;
        s.drawn_physical = .{ .width = frame.layout.extent.width, .height = frame.layout.extent.height };
    }

    fn activate(s: *Lab, action: Action, event: api.input.Event) !void {
        switch (action) {
            .publish, .large => {
                const trigger = event.dataTrigger() orelse return error.NoTrigger;
                const allocated = if (action == .large) try s.allocator.alloc(u8, payloads.large_size) else null;
                defer if (allocated) |bytes| s.allocator.free(bytes);
                if (allocated) |bytes| payloads.fillLarge(bytes);
                const blobs = payloads.bundle("Wattle", allocated orelse &[_]u8{ 0, 255, 128, 1 });
                try s.clip.publish(trigger, &blobs, &payloads.representations);
                s.message("Publication queued; compositor acceptance is independent");
                try harness.record("LAB publish {d} {d}\n", .{ @intFromBool(action == .large), s.clip.retainedBytes() });
            },
            .clear => {
                try s.clip.clear(event.dataTrigger() orelse return error.NoTrigger);
                s.message("Clear queued");
                try harness.record("LAB clear\n", .{});
            },
            .paste => {
                if (s.read != null) return error.ReadsLive;
                const offer = s.offer orelse return error.NoSelection;
                const index = s.selected orelse return error.MimeNotSelected;
                const mime = s.inventory.name(index) orelse return error.MimeUnavailable;
                const now = try api.wait.nowNs();
                const id = try s.clip.receive(offer, mime, now, .{ .max_bytes = max_read, .deadline_ns = now + 30 * std.time.ns_per_s, .idle_ns = 5 * std.time.ns_per_s });
                s.resetPreview();
                s.read = .{ .id = id, .mime_len = mime.len, .start = now };
                @memcpy(s.read.?.mime[0..mime.len], mime);
                s.message("Reading exact selected MIME ...");
            },
            .cancel => if (s.read) |read| {
                if (read.drop) |drop| {
                    try s.clip.discardDrop(drop);
                } else try s.clip.cancel(read.id);
                s.read = null;
                s.resetPreview();
                s.message("Read cancelled");
            },
            .previous => if (s.page > 0) {
                s.page -= 1;
                s.selected = null;
            },
            .next => if ((s.page + 1) * rows < s.inventory.count) {
                s.page += 1;
                s.selected = null;
            },
            .quit => s.quit = true,
        }
    }

    fn hit(s: *const Lab, surface: *Window.Surface, point: api.input.Point) ?Hit {
        const viewport = s.viewport orelse return null;
        const current = surface.logical orelse return null;
        if (!std.meta.eql(current, s.drawn_logical.?)) return null;
        const x = (point.x.toDouble() * @as(f64, @floatFromInt(s.drawn_physical.width)) / @as(f64, @floatFromInt(current.width)) -
            @as(f64, @floatFromInt(viewport.physical.x))) * 1024 / @as(f64, @floatFromInt(viewport.physical.width));
        const y = (point.y.toDouble() * @as(f64, @floatFromInt(s.drawn_physical.height)) / @as(f64, @floatFromInt(current.height)) -
            @as(f64, @floatFromInt(viewport.physical.y))) * 720 / @as(f64, @floatFromInt(viewport.physical.height));
        for (buttons) |entry| if (inside(entry.rect, x, y)) return .{ .action = entry.action };
        for (0..rows) |i| {
            const index = s.page * rows + i;
            if (index < s.inventory.count and inside(rowRect(i), x, y)) return .{ .row = index };
        }
        return null;
    }

    fn input(s: *Lab, surface: *Window.Surface, event: api.input.Event) !void {
        switch (event.value) {
            .key => |key| if (key.pressed and key.symbol == api.keysyms.XKB_KEY_Escape) {
                s.quit = true;
            },
            .keyboard_leave, .pointer_leave => s.press = null,
            .button => |button| {
                if (button.code != 272) return;
                const target = s.hit(surface, button.at);
                if (button.pressed) {
                    if (comptime !primary) {
                        if (s.drag_mime) |mime| {
                            if (target != null and target.? == .action and target.?.action == .publish) {
                                s.press = null;
                                s.startFixtureDrag(event, mime) catch |err| {
                                    s.message(@errorName(err));
                                    try harness.record("LAB drag-refused {t}\n", .{err});
                                };
                                surface.invalidate();
                                return;
                            }
                        }
                    }
                    s.press = if (target) |h| .{
                        .hit = h,
                        .offer = s.offer,
                        .selected = s.selected,
                        .extent = s.drawn_logical.?,
                        .viewport = s.viewport.?,
                    } else null;
                    return;
                }
                const press = s.press orelse return;
                s.press = null;
                if (target == null or !std.meta.eql(target.?, press.hit) or
                    !std.meta.eql(s.drawn_logical.?, press.extent) or !std.meta.eql(s.viewport.?, press.viewport)) return;
                switch (press.hit) {
                    .action => |action| {
                        if (action == .paste and (!std.meta.eql(press.offer, s.offer) or press.selected != s.selected)) return;
                        s.activate(action, event) catch |err| {
                            s.message(@errorName(err));
                            try harness.record("LAB refused {t}\n", .{err});
                        };
                    },
                    .row => |index| {
                        if (!std.meta.eql(press.offer, s.offer)) return;
                        s.selected = index;
                        try harness.record("LAB selected {d}\n", .{index});
                    },
                }
                surface.invalidate();
            },
            else => {},
        }
    }

    fn serviceRead(s: *Lab, surface: *Window.Surface, id: clipboard.ReadId, now: u64, ready: bool) !void {
        const read = if (s.read) |*value| value else return;
        if (!std.meta.eql(read.id, id)) return;
        var chunk: [65536]u8 = undefined;
        const progress = s.clip.step(id, now, ready, &chunk) catch |err| {
            s.clip.cancel(id) catch |cancel_err| switch (cancel_err) {
                error.StaleRead => {},
                else => return cancel_err,
            };
            const drop = read.drop;
            s.read = null;
            if (drop) |id_drop| try s.clip.discardDrop(id_drop);
            s.resetPreview();
            s.message(@errorName(err));
            surface.invalidate();
            try harness.record("LAB read-error {t}\n", .{err});
            return;
        };
        switch (progress) {
            .bytes => |n| {
                read.hash.update(chunk[0..n]);
                read.count += n;
                const kind = previewKind(read.mime[0..read.mime_len]);
                const limit: usize = switch (kind) {
                    .uninterpreted => 0,
                    .text => 512,
                    .raster => max_preview,
                };
                if (kind != .uninterpreted and !s.preview_overflow) {
                    const keep = @min(n, limit - s.preview.items.len);
                    if (keep != n and kind == .raster) {
                        s.preview.deinit(s.allocator);
                        s.preview = .empty;
                        s.preview_overflow = true;
                    } else {
                        const needed = s.preview.items.len + keep;
                        if (needed > s.preview.capacity) {
                            const cap = @min(limit, @max(needed, s.preview.capacity +| s.preview.capacity / 2 +| 4096));
                            s.preview.ensureTotalCapacityPrecise(s.allocator, cap) catch {
                                // Preview is diagnostic; allocation failure
                                // must not discard the independent byte hash.
                                s.preview.deinit(s.allocator);
                                s.preview = .empty;
                                s.preview_overflow = true;
                            };
                        }
                        if (!s.preview_overflow) s.preview.appendSliceAssumeCapacity(chunk[0..keep]);
                        if (keep != n) s.preview_overflow = true;
                    }
                }
            },
            .complete => {
                var hash: [32]u8 = undefined;
                read.hash.final(&hash);
                s.result_hash = hash;
                s.result_bytes = read.count;
                const mime = read.mime[0..read.mime_len];
                s.result_kind = previewKind(mime);
                s.result_mime_len = printable(&s.result_mime, mime).len;
                s.message("Transfer complete: EOF; SHA-256 calculated");
                const format: ?image.Format = if (std.mem.eql(u8, mime, "image/png")) .png else if (std.mem.eql(u8, mime, "image/jpeg")) .jpeg else null;
                if (!s.preview_overflow) if (format) |f| {
                    s.decoded = decodePreview(s.allocator, f, s.preview.items) catch |err| blk: {
                        s.message(@errorName(err));
                        break :blk null;
                    };
                    s.preview.deinit(s.allocator);
                    s.preview = .empty;
                };
                const mime_hash = digest(mime);
                const count = read.count;
                const latency = now -| read.start;
                const drop = read.drop;
                s.read = null;
                if (drop) |id_drop| {
                    // The fixture consumes opaque bytes by hashing them;
                    // the live independent source must confirm completion.
                    try s.clip.finishDrop(id_drop);
                    try harness.record("LAB drop-finished {d} {s}\n", .{ count, std.fmt.bytesToHex(hash, .lower) });
                }
                try harness.record("LAB received {s} {d} {s} {d} {d}\n", .{ std.fmt.bytesToHex(mime_hash, .lower), count, std.fmt.bytesToHex(hash, .lower), latency, @intFromBool(s.decoded != null) });
                surface.invalidate();
            },
            .idle, .blocked, .interrupted => {},
        }
    }
};

fn run(init: std.process.Init, allocator: std.mem.Allocator, seconds: u64, drop_mime: ?[]const u8, drag_mime: ?[:0]const u8) !void {
    var domain = api.Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("lab domain retirement: {t}", .{err});
    const d = try Window.Display.open(allocator, &domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 3,
        .max_side = 8192,
        .max_buffer_bytes = 64 * 1024 * 1024,
        .mapped_bytes = 192 * 1024 * 1024,
        .seat_name = "seat0",
        .clipboard = !primary,
        .primary_selection = primary,
    });
    defer d.destroy() catch |err| std.debug.panic("lab display retirement: {t}", .{err});
    const ready = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
    while (!d.ready() or d.input.selected == null) {
        var token = try d.interest();
        var fds = [_]linux.pollfd{token.poll};
        switch (try api.wait.until(&fds, ready)) {
            .timeout => return error.DiscoveryTimeout,
            .interrupted => try d.cancel(token),
            .ready => {
                token.poll.revents = fds[0].revents;
                try d.advance(token);
            },
        }
    }
    const clip = try Clipboard.open(allocator, d, .{
        .readers = 1,
        .committed_bytes = max_read,
        .accept_drops = drop_mime != null,
        .start_drags = drag_mime != null,
        .publication = .{ .writers = 8, .sources = 6, .retained_bytes = 64 * 1024 * 1024, .total_ns = 30 * std.time.ns_per_s, .idle_ns = 5 * std.time.ns_per_s },
    });
    defer switch (clip.close() catch |err| std.debug.panic("lab clipboard retirement: {t}", .{err})) {
        .retired, .connection_failed => {},
    };
    const surface = try Window.Surface.create(d, .{ .width = logical.width, .height = logical.height }, .{ .toplevel = .{ .title = app_title, .app_id = app_id } });
    defer surface.destroy() catch |err| std.debug.panic("lab surface retirement: {t}", .{err});
    const renderer = try render.Renderer.init(allocator, .{ .limits = .{ .max_textures = ui.glyph_cache_capacity, .max_texture_bytes = 1024 * 1024, .max_total_texture_bytes = 8 * 1024 * 1024 } });
    defer renderer.deinit();
    var lab: Lab = .{ .allocator = allocator, .clip = clip, .renderer = renderer, .drop_mime = drop_mime, .drag_mime = drag_mime };
    defer lab.retire();
    lab.message("Choose a synthetic publication or explicitly read one MIME");
    const end = (try api.wait.nowNs()) + seconds * std.time.ns_per_s;
    var announced = false;
    var observed_frames: u64 = 0;
    while (!lab.quit and !surface.closed) {
        try lab.refresh(surface);
        try lab.refreshDrag(surface);
        try lab.refreshSource(surface);
        while (d.input.popFor(surface.surface)) |fact| try lab.input(surface, fact);
        if (lab.quit) break;
        if (surface.dirty and surface.canDraw()) {
            switch (try surface.draw(&lab, Lab.paint)) {
                .presented => {},
                .closed => break,
                .not_configured, .clean, .frame_pending, .buffers_busy, .budget_busy => {},
            }
        }
        // A queued attach is not proof of a visible, input-ready window.
        // Report only after the actual callback and focused redraw settle.
        if (surface.frames != observed_frames and surface.callback == null and !surface.dirty) {
            observed_frames = surface.frames;
            try harness.record("LAB settled {d} {d} {d}\n", .{ observed_frames, @intFromBool(lab.focused), lab.inventory.count });
            if (!announced and lab.focused) {
                announced = true;
                try harness.record("LAB ready\n", .{});
            }
        }
        var token = try d.interest();
        var fds: [10]linux.pollfd = @splat(.{ .fd = -1, .events = 0, .revents = 0 });
        fds[0] = token.poll;
        var deadline = end;
        const reading = if (lab.read) |read| try clip.interest(read.id) else null;
        if (reading) |interest| {
            fds[1] = interest.poll;
            deadline = @min(deadline, interest.deadline_ns);
        }
        var sends: [8]?clipboard.SendInterest = @splat(null);
        for (0..clip.sendSlots()) |slot| {
            sends[slot] = try clip.sendInterest(slot);
            if (sends[slot]) |interest| {
                fds[slot + 2] = interest.poll;
                deadline = @min(deadline, interest.deadline_ns);
            }
        }
        const result = try api.wait.until(&fds, deadline);
        if (result == .ready) {
            token.poll.revents = fds[0].revents;
            try d.advance(token);
        } else {
            try d.cancel(token);
        }
        const now = try api.wait.nowNs();
        if (now >= end) break;
        if (result == .interrupted) continue;
        if (reading) |interest| try lab.serviceRead(surface, interest.id, now, fds[1].revents != 0);
        for (sends, 0..) |entry, slot| if (entry) |interest| {
            const progress = clip.stepSend(interest.id, now, fds[slot + 2].revents != 0) catch |err| {
                try harness.record("LAB send-error {t}\n", .{err});
                continue;
            };
            if (progress == .complete) try harness.record("LAB sent {d}\n", .{interest.id.serial});
        };
    }
    try harness.record("LAB closing {d} {d}\n", .{ surface.presents, clip.refusedSends() });
}

/// Explicit private canary, finite lifetime. No physical clipboard fallback.
pub fn main(init: std.process.Init) !void {
    var args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    // Explicit alternative fixture admission, not a fallback to the host.
    if (args.len != 0 and std.mem.eql(u8, args[0], "--kwin-seat")) {
        try @import("private_fixture").requireNamed(init.environ_map, "wayland-seat");
        args = args[1..];
    } else {
        try @import("private_fixture").requirePrivate(init.environ_map);
    }
    var drop_mime: ?[]const u8 = null;
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--drop-mime")) {
        if (primary or args[1].len == 0 or args[1].len > 96 or std.mem.indexOfScalar(u8, args[1], 0) != null)
            return error.InvalidArguments;
        for (args[1]) |ch| if (ch < 32 or ch >= 127) return error.InvalidArguments;
        drop_mime = args[1];
        args = args[2..];
    }
    var drag_mime: ?[:0]const u8 = null;
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--drag-mime")) {
        if (primary or drop_mime != null or
            (!std.mem.eql(u8, args[1], "text/uri-list") and !std.mem.eql(u8, args[1], "application/octet-stream")))
            return error.InvalidArguments;
        drag_mime = args[1];
        args = args[2..];
    }
    const seconds = if (args.len == 0) 300 else if (args.len == 1) try std.fmt.parseInt(u64, args[0], 10) else return error.InvalidArguments;
    if (seconds == 0 or seconds > 900) return error.InvalidArguments;
    var tracker: harness.Tracker = .{ .backing = init.gpa };
    try run(init, tracker.allocator(), seconds, drop_mime, drag_mime);
    try harness.record("LAB retired {d} {d} {d} {d}\n", .{ tracker.live, tracker.peak, tracker.allocations, tracker.frees });
    if (tracker.live != 0 or tracker.allocations != tracker.frees) return error.OwnershipLeak;
}

test "fixed logical actions and rows are distinct and half-open" {
    for (buttons, 0..) |button, index| {
        const x: f64 = @floatFromInt(button.rect.x);
        const y: f64 = @floatFromInt(button.rect.y);
        try std.testing.expect(inside(button.rect, x, y));
        try std.testing.expect(!inside(button.rect, x + @as(f64, @floatFromInt(button.rect.width)), y));
        for (buttons[0..index]) |other| try std.testing.expect(!inside(other.rect, x, y));
    }
    for (0..rows) |i| {
        const row = rowRect(i);
        try std.testing.expect(row.y >= 126 and row.y + @as(i32, @intCast(row.height)) <= 466);
    }
    var out: [3]u8 = undefined;
    try std.testing.expectEqualStrings("a..", printable(&out, "a\x00\xffextra"));
}

test "named private clipboard fixture admission" {
    const fixture = @import("private_fixture");
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.PrivateFixtureRequired, fixture.requirePrivate(&env));
    try env.put("XDG_RUNTIME_DIR", "/owned/private-seat");
    try env.put("WATTLE_SIM_RUNTIME", "/owned/private-seat");
    try env.put("WAYLAND_DISPLAY", "wayland-0");
    try fixture.requirePrivate(&env);
    try std.testing.expectError(error.PrivateFixtureRequired, fixture.requireNamed(&env, "wayland-seat"));
    try env.put("WAYLAND_DISPLAY", "wayland-seat");
    try fixture.requireNamed(&env, "wayland-seat");
    try std.testing.expectError(error.PrivateFixtureRequired, fixture.requirePrivate(&env));
    try env.put("WATTLE_SIM_RUNTIME", "/different/private-seat");
    try std.testing.expectError(error.PrivateFixtureRequired, fixture.requireNamed(&env, "wayland-seat"));
    try env.put("WATTLE_SIM_RUNTIME", "relative");
    try env.put("XDG_RUNTIME_DIR", "relative");
    try std.testing.expectError(error.PrivateFixtureRequired, fixture.requireNamed(&env, "wayland-seat"));
    try env.put("WAYLAND_SOCKET", "0");
    try std.testing.expectError(error.InheritedSocketRefused, fixture.requireNamed(&env, "wayland-seat"));
    try std.testing.expectError(error.InheritedSocketRefused, fixture.requirePrivate(&env));
}

test "raster previews decode the lab's published images within the same bounds" {
    const t = std.testing;
    const blobs = payloads.bundle("", "");
    for ([_]image.Format{ .png, .jpeg }, [_]usize{ 3, 4 }) |format, index| {
        var decoded = try decodePreview(t.allocator, format, blobs[index]);
        defer decoded.deinit();
        try t.expectEqual(@as(u32, 3), decoded.width);
        try t.expectEqual(@as(u32, 2), decoded.height);
        try t.expectEqual(@as(usize, 24), decoded.pixels.len);
        for (0..6) |pixel| try t.expectEqual(@as(u8, 255), decoded.pixels[pixel * 4 + 3]);
        try t.expectError(error.InvalidImage, decodePreview(t.allocator, format, blobs[index][0..4]));
    }
}
