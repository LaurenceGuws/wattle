//! Bounded shaping and renderer-local Alpha8 glyph resources. Font shaping
//! and natural rasterization remain exclusively in Wattle Text.
const std = @import("std");
const text = @import("wattle_text");
const render = @import("wattle_render");
const visual = @import("wattle_text_visual");
const display = @import("wattle_ui_display");

const font_bytes = @embedFile("NotoSans-Regular.ttf");
const scalar_capacity = 512;
const glyph_capacity = 1024;
/// Maximum admitted UTF-8 input to one text operation.
pub const max_text_bytes = 16 * 1024;
/// Maximum cached glyph occurrences, including empty masks.
pub const glyph_cache_capacity = 192;

const CachedGlyph = struct {
    face: u8,
    format: text.RasterFormat,
    id: u32,
    width: u16,
    height: u16,
    left: i16,
    top: i16,
    texture: ?render.Texture,
};

/// CPU painter retains its existing concrete API.
pub const Painter = PainterFor(render.Renderer, render.Canvas);

/// Specialize the same bounded shaping/cache owner for an exact renderer
/// and canvas contract. The owner must support synchronous logical texture
/// revocation; physical GPU retirement may be deferred by that owner.
pub fn PainterFor(comptime Owner: type, comptime DrawingCanvas: type) type {
    // A stable caller-serialized text owner. Destroy it before its renderer;
    // texture handles remain private. Drawing borrows a live managed canvas.
    // zig-audit: acknowledge opaque_type
    // reason: A stable non-copyable ownership boundary for font and renderer handles.
    return opaque {
        const PainterType = @This();
        /// Exact drawing canvas for this painter specialization.
        pub const Canvas = DrawingCanvas;
        /// Logical font size and physical raster density.
        pub const Options = struct {
            font_size: u16,
            scale: f32 = 1,
            /// Optional caller-selected primary font bytes; copied on init.
            primary: ?[]const u8 = null,
            /// Ordered optional fallback font bytes; copied on init.
            fallbacks: []const []const u8 = &.{},
        };

        fn state(self: *PainterType) *State {
            // zig-audit: acknowledge ptr_cast
            // reason: Painter denotes the exact stable State allocated by init.
            // zig-audit: acknowledge align_cast
            // reason: The originating State allocation provides alignment.
            return @ptrCast(@alignCast(self));
        }

        /// File-based recipe, with the same bounded size/scale policy.
        /// The Text owner opens the supplied paths; no memory-font copy
        /// or implicit discovery is performed by the painter.
        pub const PathOptions = struct {
            font_size: u16,
            scale: f32 = 1,
            primary: []const u8,
            fallbacks: []const []const u8 = &.{},
        };

        fn pixelSize(font_size: u16, scale: f32) !u16 {
            if (font_size == 0 or !std.math.isFinite(scale) or scale < 0.125 or scale > 8) return error.InvalidTextScale;
            const size = @max(1, @round(@as(f32, @floatFromInt(font_size)) * scale));
            if (size > std.math.maxInt(u16)) return error.InvalidTextScale;
            return @intFromFloat(size);
        }

        /// Open the embedded or selected memory font; no glyph uploads yet.
        pub fn init(allocator: std.mem.Allocator, renderer: *Owner, options: Options) !*PainterType {
            const size: text.Size = .{ .pixels = try pixelSize(options.font_size, options.scale) };
            const font = if (options.primary) |primary|
                try text.FontSet.initMemory(allocator, .{ .primary = primary, .fallbacks = options.fallbacks, .size = size })
            else
                try text.FontSet.initEmbedded(allocator, font_bytes, options.fallbacks, size);
            return finishInit(allocator, renderer, font, options.scale);
        }

        /// Open the caller-selected paths through Wattle Text. Paths
        /// need only survive construction; renderer lifetime is unchanged.
        pub fn initPath(allocator: std.mem.Allocator, renderer: *Owner, options: PathOptions) !*PainterType {
            const font = try text.FontSet.init(allocator, .{
                .primary = options.primary,
                .fallbacks = options.fallbacks,
                .size = .{ .pixels = try pixelSize(options.font_size, options.scale) },
            });
            return finishInit(allocator, renderer, font, options.scale);
        }

        fn finishInit(allocator: std.mem.Allocator, renderer: *Owner, font: *text.FontSet, scale: f32) !*PainterType {
            errdefer font.deinit();
            const shape_buffer = try text.ShapeBuffer.init(allocator, glyph_capacity);
            errdefer shape_buffer.deinit();
            const impl = try allocator.create(State);
            impl.* = .{
                .allocator = allocator,
                .renderer = renderer,
                .font = font,
                .shape_buffer = shape_buffer,
                .metrics = font.metrics(),
                .logical_scale = scale,
            };
            // zig-audit: acknowledge ptr_cast
            // reason: Hide the unique live State and its resource ownership.
            return @ptrCast(impl);
        }

        /// Retire cached textures before releasing font, shape and owner storage.
        pub fn deinit(self: *PainterType) void {
            const impl = self.state();
            impl.reset();
            if (impl.visual_shape_buffer) |buffer| buffer.deinit();
            impl.shape_buffer.deinit();
            impl.font.deinit();
            const allocator = impl.allocator;
            allocator.destroy(impl);
        }

        /// Retire glyph textures, retaining the current font and density.
        pub fn reset(self: *PainterType) void {
            self.state().reset();
        }

        /// Height of the configured font line in the same logical units as draw.
        /// Drawing places the font baseline relative to the supplied line top.
        pub fn lineHeight(self: *PainterType) f32 {
            const impl = self.state();
            return @as(f32, @floatFromInt(impl.metrics.line_height)) / impl.logical_scale;
        }

        /// Measure the shaped advance of the first 512 scalars of one line.
        pub fn width(self: *PainterType, bytes: []const u8) !f32 {
            return self.state().width(bytes);
        }

        /// Validate a canvas's live lease and renderer before composite drawing.
        pub fn validateCanvas(self: *PainterType, canvas: DrawingCanvas) !void {
            try self.state().validateCanvas(canvas);
        }

        /// Draw text at a local logical position through a live renderer canvas.
        /// Cold glyphs may allocate; a warm glyph does not upload or expand RGBA.
        pub fn draw(self: *PainterType, canvas: DrawingCanvas, bytes: []const u8, color: render.Rgb, x: f32, y: f32) !void {
            const impl = self.state();
            try impl.validateCanvas(canvas);
            try impl.draw(canvas, bytes, color, x, y, false);
        }

        /// Place each cached glyph on the destination pixel grid at its native size.
        /// Shaped advances and logical measurement are unchanged.
        pub fn drawPixelAligned(self: *PainterType, canvas: DrawingCanvas, bytes: []const u8, color: render.Rgb, x: f32, y: f32) !void {
            const impl = self.state();
            try impl.validateCanvas(canvas);
            try impl.draw(canvas, bytes, color, x, y, true);
        }

        /// Prepare a retained visual line with this exact font owner.
        /// Available with the visual-layout build selection.
        pub fn prepareVisual(self: *PainterType, storage: *visual.Storage, scratch: *visual.Scratch, bytes: []const u8, options: visual.Options) !visual.Line {
            const impl = self.state();
            // Preserve the small ordinary painter working set. A selected
            // larger visual line acquires its own bounded shaping buffer
            // only on first visual preparation, not on every label draw.
            const buffer = if (comptime visual.max_glyphs > glyph_capacity) blk: {
                if (impl.visual_shape_buffer == null)
                    impl.visual_shape_buffer = try text.ShapeBuffer.init(impl.allocator, visual.max_glyphs);
                break :blk impl.visual_shape_buffer.?;
            } else impl.shape_buffer;
            return storage.prepare(impl.font, buffer, scratch, bytes, options);
        }

        /// Retire optional large visual shaping scratch. Prepared line
        /// storage and cached glyph resources do not borrow this buffer.
        /// The next large preparation may admit a new one.
        pub fn releaseVisualScratch(self: *PainterType) void {
            const impl = self.state();
            if (impl.visual_shape_buffer) |buffer| buffer.deinit();
            impl.visual_shape_buffer = null;
        }

        /// Match a retained occurrence without reshaping.
        pub fn matchesVisual(self: *PainterType, value: visual.Line, bytes: []const u8, options: visual.Options) !bool {
            return value.matches(self.state().font, bytes, options);
        }

        /// Explicitly project unsupported graphemes for display only.
        pub fn projectMissing(self: *PainterType, bytes: []const u8, output: []u8, edges: []display.Edge) !display.Projection {
            return display.projectMissing(self.state().font, bytes, output, edges);
        }

        /// Convert a retained physical coordinate through this density.
        pub fn logicalPosition(self: *PainterType, value: visual.Unit) f32 {
            return unit(value) / self.state().logical_scale;
        }

        /// Reject a foreign or retired visual occurrence before drawing.
        pub fn validateVisual(self: *PainterType, value: visual.Line) !void {
            // zig-audit: acknowledge discard
            // reason: The exact drawing borrow is needed only to check identity.
            _ = try value.drawing(self.state().font);
        }

        /// Draw the exact retained glyphs and visual pen positions.
        pub fn drawVisual(self: *PainterType, canvas: DrawingCanvas, value: visual.Line, color: render.Rgb, x: f32, y: f32) !void {
            return self.drawVisualImpl(canvas, value, color, x, y, false);
        }

        /// Draw the same retained visual line using destination pixel-aligned masks.
        pub fn drawVisualPixelAligned(self: *PainterType, canvas: DrawingCanvas, value: visual.Line, color: render.Rgb, x: f32, y: f32) !void {
            return self.drawVisualImpl(canvas, value, color, x, y, true);
        }

        fn drawVisualImpl(self: *PainterType, canvas: DrawingCanvas, value: visual.Line, color: render.Rgb, x: f32, y: f32, comptime pixel_aligned: bool) !void {
            const impl = self.state();
            try impl.validateCanvas(canvas);
            const drawing = try value.drawing(impl.font);
            if (canvas.clip == null) return;
            try validatePosition(x, y);
            for (drawing.runs) |run| {
                try impl.drawRun(canvas, .{ .face_index = run.face_index, .glyphs = drawing.glyphs[run.glyph_first..run.glyph_after] }, color, x + self.logicalPosition(run.x), y, pixel_aligned);
            }
        }

        /// Wrap to caller-owned logical dimensions, preserving ancestor clipping.
        pub fn drawWrapped(self: *PainterType, canvas: DrawingCanvas, bytes: []const u8, color: render.Rgb, x: f32, y: f32, width_px: u16, height_px: u16) !void {
            const impl = self.state();
            try impl.validateCanvas(canvas);
            if (bytes.len > max_text_bytes) return error.TextTooLong;
            if (canvas.clip == null or bytes.len == 0 or width_px == 0 or height_px == 0) return;
            try validatePosition(x, y);
            const step = @as(f32, @floatFromInt(impl.metrics.line_height)) / impl.logical_scale;
            if (step <= 0) return error.FontLineHeightInvalid;
            var start: usize = 0;
            var line: usize = 0;
            while (start < bytes.len and @as(f32, @floatFromInt(line)) * step < @as(f32, @floatFromInt(height_px))) : (line += 1) {
                const result = try impl.nextLine(bytes, start, @floatFromInt(width_px));
                if (result.end > start) {
                    try impl.draw(canvas, bytes[start..result.end], color, x, y + @as(f32, @floatFromInt(line)) * step, false);
                }
                if (result.next <= start) return error.TextWrapDidNotAdvance;
                start = result.next;
            }
        }

        const State = struct {
            allocator: std.mem.Allocator,
            renderer: *Owner,
            font: *text.FontSet,
            shape_buffer: *text.ShapeBuffer,
            visual_shape_buffer: ?*text.ShapeBuffer = null,
            metrics: text.Metrics,
            logical_scale: f32,
            scalars: [scalar_capacity]u32 = undefined,
            clusters: [scalar_capacity]u32 = undefined,
            glyphs: [glyph_capacity]text.Glyph = undefined,
            cache: [glyph_cache_capacity]?CachedGlyph = undefined,
            cache_len: usize = 0,
            next_victim: usize = 0,

            fn validateCanvas(self: *const State, canvas: DrawingCanvas) !void {
                try canvas.validateOwner(self.renderer);
            }

            fn retire(self: *State, index: usize) void {
                if (self.cache[index]) |entry| {
                    if (entry.texture) |texture| {
                        // zig-audit: acknowledge catch_unreachable
                        // reason: The private cache owns this exact live handle; its renderer must outlive Painter.
                        self.renderer.destroyTexture(texture) catch unreachable;
                    }
                    self.cache[index] = null;
                }
            }

            fn reset(self: *State) void {
                for (0..self.cache_len) |index| self.retire(index);
                self.cache_len = 0;
                self.next_victim = 0;
            }

            fn draw(self: *State, canvas: DrawingCanvas, bytes: []const u8, color: render.Rgb, x: f32, y: f32, comptime pixel_aligned: bool) !void {
                if (bytes.len > max_text_bytes) return error.TextTooLong;
                if (canvas.clip == null or bytes.len == 0) return;
                try validatePosition(x, y);
                const run = try self.shape(bytes);
                try self.drawRun(canvas, run, color, x, y, pixel_aligned);
            }

            fn drawRun(self: *State, canvas: DrawingCanvas, run: text.Run, color: render.Rgb, x: f32, y: f32, comptime pixel_aligned: bool) !void {
                // The actual buffer mapping may differ from the nominal font scale
                // by a pixel after viewport rounding. Include the nested canvas origin.
                const sx = if (pixel_aligned) @as(f64, @floatFromInt(canvas.viewport.physical.width)) / @as(f64, @floatFromInt(canvas.viewport.logical.width)) else 1;
                const sy = if (pixel_aligned) @as(f64, @floatFromInt(canvas.viewport.physical.height)) / @as(f64, @floatFromInt(canvas.viewport.logical.height)) else 1;
                const ox: f64 = if (pixel_aligned) @floatFromInt(canvas.bounds.x) else 0;
                const oy: f64 = if (pixel_aligned) @floatFromInt(canvas.bounds.y) else 0;
                var pen_x: i64 = 0;
                var pen_y: i64 = 0;
                for (run.glyphs) |glyph| {
                    const cached = try self.cachedGlyph(run.face_index, glyph.id);
                    if (cached.texture) |texture| {
                        // Keep the established f32 pen geometry; the CPU canvas
                        // then projects the represented edges through its viewport.
                        const left = x + (unit(pen_x + glyph.x_offset) + @as(f32, @floatFromInt(cached.left))) / self.logical_scale;
                        const top = y + (@as(f32, @floatFromInt(self.metrics.baseline)) -
                            @as(f32, @floatFromInt(cached.top)) - unit(pen_y + glyph.y_offset)) / self.logical_scale;
                        const sampling: render.Sample = .{
                            .destination = if (pixel_aligned) .{
                                .x = @round((ox + left) * sx) / sx - ox,
                                .y = @round((oy + top) * sy) / sy - oy,
                                .width = @as(f64, @floatFromInt(cached.width)) / sx,
                                .height = @as(f64, @floatFromInt(cached.height)) / sy,
                            } else .{
                                .x = left,
                                .y = top,
                                .width = @as(f32, @floatFromInt(cached.width)) / self.logical_scale,
                                .height = @as(f32, @floatFromInt(cached.height)) / self.logical_scale,
                            },
                            .filter = if (pixel_aligned) .nearest else .linear,
                        };
                        switch (cached.format) {
                            .alpha8 => try canvas.drawTextureMask(texture, sampling, color),
                            .rgba8 => try canvas.drawTexture(texture, sampling),
                        }
                    }
                    pen_x += glyph.x_advance;
                    pen_y += glyph.y_advance;
                }
            }

            fn width(self: *State, bytes: []const u8) !f32 {
                if (bytes.len == 0) return 0;
                const run = try self.shape(bytes);
                var advance: i64 = 0;
                for (run.glyphs) |glyph| advance += glyph.x_advance;
                return @max(0, unit(advance) / self.logical_scale);
            }

            const Line = struct { end: usize, next: usize };

            fn nextLine(self: *State, input: []const u8, start: usize, limit: f32) !Line {
                const bytes = input[0..try lineEnd(input, start)];
                var cursor = start;
                var accepted = start;
                while (cursor < bytes.len) {
                    if (bytes[cursor] == '\n') return .{ .end = cursor, .next = cursor + 1 };
                    if (bytes[cursor] == '\r') return .{
                        .end = cursor,
                        .next = cursor + @as(usize, if (cursor + 1 < bytes.len and bytes[cursor + 1] == '\n') 2 else 1),
                    };
                    const word_start = cursor;
                    while (cursor < bytes.len and bytes[cursor] != ' ' and bytes[cursor] != '\t' and
                        bytes[cursor] != '\n' and bytes[cursor] != '\r')
                    {
                        cursor = try nextScalar(bytes, cursor);
                    }
                    const word_end = cursor;
                    while (cursor < bytes.len and (bytes[cursor] == ' ' or bytes[cursor] == '\t')) : (cursor += 1) {}
                    if (try self.width(bytes[start..word_end]) <= limit) {
                        accepted = cursor;
                        continue;
                    }
                    if (accepted > start) {
                        return .{ .end = std.mem.trimEnd(u8, bytes[start..accepted], " \t").len + start, .next = accepted };
                    }
                    // One long word must still make progress at UTF-8 scalar boundaries.
                    var end = word_start;
                    while (end < word_end) {
                        const next = try nextScalar(bytes, end);
                        if (end > start and try self.width(bytes[start..next]) > limit) break;
                        end = next;
                    }
                    return .{ .end = end, .next = end };
                }
                return .{ .end = std.mem.trimEnd(u8, bytes[start..cursor], " \t").len + start, .next = cursor };
            }

            fn shape(self: *State, bytes: []const u8) !text.Run {
                if (bytes.len > max_text_bytes) return error.TextTooLong;
                var offset: usize = 0;
                var count: usize = 0;
                // Bound shaping to 512 scalars even when a caller supplies a huge
                // label. The caller owns the visible clip and text lifetime.
                while (offset < bytes.len and count < scalar_capacity) {
                    const next = try nextScalar(bytes, offset);
                    var codepoint = try std.unicode.utf8Decode(bytes[offset..next]);
                    if (codepoint == '\t' or codepoint == '\n' or codepoint == '\r') codepoint = ' ';
                    self.scalars[count] = codepoint;
                    self.clusters[count] = @intCast(offset);
                    count += 1;
                    offset = next;
                }
                if (count == 0) return .{ .face_index = 0, .glyphs = &.{} };
                const input: text.Text = .{
                    .codepoints = self.scalars[0..count],
                    .clusters = self.clusters[0..count],
                };
                return self.font.shape(self.shape_buffer, input, &self.glyphs) catch |err| switch (err) {
                    error.MissingGlyph => blk: {
                        // The embedded primary font has finite coverage. Keep other
                        // text visible rather than discarding an entire mixed string.
                        for (self.scalars[0..count]) |*scalar| {
                            if (try self.font.faceFor(&.{scalar.*}) == null) scalar.* = '?';
                        }
                        break :blk try self.font.shape(self.shape_buffer, input, &self.glyphs);
                    },
                    else => return err,
                };
            }

            fn cachedGlyph(self: *State, face: u8, id: u32) !CachedGlyph {
                var empty: ?usize = null;
                for (self.cache[0..self.cache_len], 0..) |entry, index| {
                    if (entry) |item| {
                        if (item.face == face and item.id == id) return item;
                    } else if (empty == null) {
                        empty = index;
                    }
                }
                var glyph = try self.font.rasterizeGlyph(self.allocator, face, id);
                defer glyph.deinit();
                const raster = glyph.raster;
                const index = empty orelse if (self.cache_len < self.cache.len) self.cache_len else self.next_victim;
                if (empty == null and self.cache_len == self.cache.len) {
                    // Retire first: a renderer budget of exactly 192 glyph slots
                    // must support eviction. Failure leaves an empty, reusable slot.
                    self.retire(index);
                    self.next_victim = (index + 1) % self.cache.len;
                }
                const texture: ?render.Texture = if (raster.width != 0 and raster.height != 0) blk: {
                    const view = try render.PixelView.init(raster.pixels, .{
                        .extent = .{ .width = raster.width, .height = raster.height },
                        .stride_bytes = @as(usize, raster.width) * @as(usize, if (glyph.format == .rgba8) 4 else 1),
                        .max_bytes = raster.pixels.len,
                        .format = if (glyph.format == .rgba8) .rgba8 else .alpha8,
                    });
                    break :blk try self.renderer.createTexture(view);
                } else null;
                const result: CachedGlyph = .{
                    .face = face,
                    .format = glyph.format,
                    .id = id,
                    .width = raster.width,
                    .height = raster.height,
                    .left = raster.left,
                    .top = raster.top,
                    .texture = texture,
                };
                self.cache[index] = result;
                if (index == self.cache_len) self.cache_len += 1;
                return result;
            }
        };
    };
}

fn validatePosition(x: f32, y: f32) !void {
    const limit: f32 = 1 << 24;
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or
        @abs(x) > limit or @abs(y) > limit) return error.InvalidGeometry;
}

// A wrapped line cannot consume scalars the shaper would silently omit.
// Include a following line separator (including CRLF) at the bound.
fn lineEnd(bytes: []const u8, start: usize) !usize {
    var end = start;
    for (0..scalar_capacity) |_| {
        if (end == bytes.len or bytes[end] == '\r' or bytes[end] == '\n') break;
        end = try nextScalar(bytes, end);
    }
    if (end < bytes.len and bytes[end] == '\r') {
        end += 1;
        if (end < bytes.len and bytes[end] == '\n') end += 1;
    } else if (end < bytes.len and bytes[end] == '\n') {
        end += 1;
    }
    return end;
}

fn unit(value: i64) f32 {
    return @as(f32, @floatFromInt(value)) / 64.0;
}

fn nextScalar(bytes: []const u8, offset: usize) !usize {
    const length = try std.unicode.utf8ByteSequenceLength(bytes[offset]);
    if (offset + length > bytes.len) return error.InvalidUtf8;
    // zig-audit: acknowledge discard
    // reason: Validate a complete scalar before returning its end; no decoded value is needed here.
    _ = try std.unicode.utf8Decode(bytes[offset .. offset + length]);
    return offset + length;
}

test "text owner shapes and paints actual glyph coverage" {
    const testing = std.testing;
    const renderer = try render.Renderer.init(testing.allocator, .{
        .limits = .{ .max_textures = glyph_cache_capacity, .max_texture_bytes = text.max_raster_bytes, .max_total_texture_bytes = 1024 * 1024 },
    });
    defer renderer.deinit();
    const painter = try Painter.init(testing.allocator, renderer, .{ .font_size = 16 });
    defer painter.deinit();
    try testing.expectEqual(@as(f32, 0), try painter.width(""));
    try testing.expect(try painter.width("hello") > 0);
    try testing.expect(try painter.width("λ漢字") > 0);
    try testing.expectError(error.Utf8ExpectedContinuation, painter.width(&.{ 0xc3, 'z' }));
    var pixels: [280 * 80 * 4]u8 = @splat(0);
    const target = try render.Target.init(&pixels, .{ .width_px = 280, .height_px = 80, .stride_bytes = 280 * 4, .max_bytes = pixels.len });
    const frame = try renderer.begin(target, null);
    const canvas = try frame.canvas();
    try painter.draw(canvas, "Howl Text λ", .{ .red = 235, .green = 100, .blue = 50 }, 12, 12);
    const usage = renderer.usage();
    try testing.expect(usage.textures > 0 and usage.texture_bytes > 0);
    var bright: usize = 0;
    for (0..280 * 80) |index| {
        const word = std.mem.readInt(u32, pixels[index * 4 ..][0..4], @import("builtin").cpu.arch.endian());
        if (word != 0) bright += 1;
    }
    try testing.expect(bright > 25);
    try painter.draw(canvas, "Howl Text λ", .{ .red = 20, .green = 200, .blue = 100 }, 12, 42);
    try testing.expectEqualDeep(usage, renderer.usage());
    painter.reset();
    try testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    try testing.expectEqual(@as(usize, 0), renderer.usage().texture_bytes);
    try frame.end();
    try testing.expectError(error.StaleFrame, painter.draw(canvas, "x", .{ .red = 1, .green = 2, .blue = 3 }, 0, 0));
}

test "text clipping and exact owner admission precede glyph creation" {
    const limits: render.Limits = .{ .max_textures = 192, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 };
    const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = limits });
    defer renderer.deinit();
    const other = try render.Renderer.init(std.testing.allocator, .{ .limits = limits });
    defer other.deinit();
    const painter = try Painter.init(std.testing.allocator, renderer, .{ .font_size = 16 });
    defer painter.deinit();
    var pixels: [120 * 60 * 4]u8 = @splat(0);
    const target = try render.Target.init(&pixels, .{ .width_px = 120, .height_px = 60, .stride_bytes = 120 * 4, .max_bytes = pixels.len });
    const white: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const foreign_frame = try other.begin(target, null);
    try std.testing.expectError(error.WrongOwner, painter.draw(try foreign_frame.canvas(), "M", white, 0, 0));
    try foreign_frame.end();
    try std.testing.expectError(error.FrameRequired, painter.draw(try render.Canvas.root(target), "M", white, 0, 0));
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    const frame = try renderer.begin(target, null);
    const root = try frame.canvas();
    const parent = try root.child(.{ .x = 12, .y = 12, .width = 16, .height = 16 });
    const pane = try parent.child(.{ .x = -4, .y = -2, .width = 80, .height = 20 });
    const invisible = try root.child(.{ .x = 121, .y = 0, .width = 10, .height = 10 });
    try painter.draw(invisible, &.{ 0xc3, 'z' }, white, 0, 0);
    try std.testing.expectError(error.Utf8ExpectedContinuation, painter.draw(pane, &.{ 0xc3, 'z' }, white, 0, 0));
    try std.testing.expectError(error.InvalidGeometry, painter.draw(pane, "M", white, std.math.nan(f32), 0));
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    try painter.draw(pane, "MMMMMMMMMMMMMM", white, 0, 0);
    var visible: usize = 0;
    for (0..60) |y| for (0..120) |x| {
        if (std.mem.readInt(u32, pixels[(y * 120 + x) * 4 ..][0..4], @import("builtin").cpu.arch.endian()) == 0) continue;
        try std.testing.expect(x >= 12 and x < 28 and y >= 12 and y < 28);
        visible += 1;
    };
    try std.testing.expect(visible > 0);
    try frame.end();
}

test "wrapping advances at scalar boundaries without dropping the shaping cap tail" {
    const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = .{ .max_textures = 192, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 } });
    defer renderer.deinit();
    const painter = try Painter.init(std.testing.allocator, renderer, .{ .font_size = 16 });
    defer painter.deinit();
    const impl = painter.state();
    const joined = "hello wide world λλ";
    const first = try impl.nextLine(joined, 0, try painter.width("hello wide"));
    try std.testing.expectEqualStrings("hello wide", joined[0..first.end]);
    const next = try impl.nextLine(joined, first.next, 500);
    try std.testing.expectEqualStrings("world λλ", joined[first.next..next.end]);
    const oversized = "λ漢字";
    const cropped = try impl.nextLine(oversized, 0, 1);
    try std.testing.expectEqualStrings("λ", oversized[0..cropped.end]);
    const crlf = "first\r\nsecond";
    const line = try impl.nextLine(crlf, 0, 500);
    try std.testing.expectEqualStrings("first", crlf[0..line.end]);
    try std.testing.expectEqual(@as(usize, 7), line.next);
    const long: [700]u8 = @splat('W');
    const cap = try impl.nextLine(&long, 0, 65535);
    try std.testing.expectEqual(@as(usize, 512), cap.end);
    try std.testing.expectEqual(@as(usize, 512), cap.next);
    const tail = try impl.nextLine(&long, cap.next, 65535);
    try std.testing.expectEqual(long.len, tail.end);
    try std.testing.expectEqual(long.len, tail.next);
    var bytes: [max_text_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.TextTooLong, painter.width(&bytes));
}

test "cache eviction remains bounded and failed upload leaves reusable storage" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const renderer = try render.Renderer.init(failing.allocator(), .{
        .limits = .{ .max_textures = glyph_cache_capacity, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 },
    });
    defer renderer.deinit();
    const painter = try Painter.init(std.testing.allocator, renderer, .{ .font_size = 16 });
    defer painter.deinit();
    const impl = painter.state();
    var ids: [glyph_cache_capacity + 1]u32 = undefined;
    var count: usize = 0;
    for (33..0x800) |scalar| {
        const id = impl.font.glyphForCodepoint(0, @intCast(scalar)) catch |err| switch (err) {
            error.MissingGlyph => continue,
            else => return err,
        };
        if (std.mem.indexOfScalar(u32, ids[0..count], id) != null) continue;
        var raster = try impl.font.rasterize(std.testing.allocator, 0, id);
        defer raster.deinit();
        if (raster.width == 0 or raster.height == 0) continue;
        ids[count] = id;
        count += 1;
        if (count == ids.len) break;
    }
    try std.testing.expectEqual(ids.len, count);
    for (ids[0..glyph_cache_capacity]) |id| {
        const entry = try impl.cachedGlyph(0, id);
        try std.testing.expect(entry.texture != null);
    }
    try std.testing.expectEqual(@as(u32, glyph_cache_capacity), renderer.usage().textures);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, impl.cachedGlyph(0, ids[glyph_cache_capacity]));
    try std.testing.expectEqual(@as(u32, glyph_cache_capacity - 1), renderer.usage().textures);
    failing.fail_index = std.math.maxInt(usize);
    const entry = try impl.cachedGlyph(0, ids[glyph_cache_capacity]);
    try std.testing.expect(entry.texture != null);
    try std.testing.expectEqual(@as(u32, glyph_cache_capacity), renderer.usage().textures);
    painter.reset();
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    try std.testing.expectEqual(@as(usize, 0), renderer.usage().texture_bytes);
}

fn allocationProof(allocator: std.mem.Allocator) !void {
    const renderer = try render.Renderer.init(allocator, .{
        .limits = .{ .max_textures = glyph_cache_capacity, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 },
    });
    defer renderer.deinit();
    const painter = try Painter.init(allocator, renderer, .{ .font_size = 16 });
    defer painter.deinit();
    var pixels: [64 * 32 * 4]u8 = @splat(0);
    const target = try render.Target.init(&pixels, .{ .width_px = 64, .height_px = 32, .stride_bytes = 64 * 4, .max_bytes = pixels.len });
    const frame = try renderer.begin(target, null);
    errdefer frame.abort() catch |err| std.log.err("fixture frame abort failed: {t}", .{err});
    try painter.draw(try frame.canvas(), "Wλ", .{ .red = 255, .green = 255, .blue = 255 }, 0, 0);
    try frame.end();
}

test "all Zig-owned text construction and upload allocation failures unwind" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProof, .{});
}

test "bundled primary avoids a runtime font copy and preserves painter pixels" {
    const a = std.testing.allocator;
    const renderer = try render.Renderer.init(a, .{
        .limits = .{ .max_textures = glyph_cache_capacity, .max_texture_bytes = 65536, .max_total_texture_bytes = 1024 * 1024 },
    });
    defer renderer.deinit();
    var embedded_alloc = std.testing.FailingAllocator.init(a, .{});
    var copied_alloc = std.testing.FailingAllocator.init(a, .{});
    const embedded = try Painter.init(embedded_alloc.allocator(), renderer, .{ .font_size = 16, .scale = 1.5 });
    defer embedded.deinit();
    const copied = try Painter.init(copied_alloc.allocator(), renderer, .{ .font_size = 16, .scale = 1.5, .primary = font_bytes });
    defer copied.deinit();
    try std.testing.expectEqual(font_bytes.len, copied_alloc.allocated_bytes - embedded_alloc.allocated_bytes);
    try std.testing.expectEqual(try embedded.width("Wλ"), try copied.width("Wλ"));
    var pixels: [2][64 * 32 * 4]u8 = @splat(@splat(0));
    for ([_]*Painter{ embedded, copied }, &pixels) |painter, *buffer| {
        const target = try render.Target.init(buffer, .{ .width_px = 64, .height_px = 32, .stride_bytes = 64 * 4, .max_bytes = buffer.len });
        const frame = try renderer.begin(target, null);
        errdefer frame.abort() catch |err| std.log.err("fixture frame abort failed: {t}", .{err});
        try painter.draw(try frame.canvas(), "Wλ", .{ .red = 255, .green = 255, .blue = 255 }, 0, 0);
        try frame.end();
    }
    try std.testing.expect(!std.mem.allEqual(u8, &pixels[0], 0));
    try std.testing.expectEqualSlices(u8, &pixels[0], &pixels[1]);
}

test "retained glyph draw matches the original borrowed Howl Text mask at fractional density" {
    const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = .{
        .max_textures = glyph_cache_capacity,
        .max_texture_bytes = 65536,
        .max_total_texture_bytes = 1024 * 1024,
    } });
    defer renderer.deinit();
    const painter = try Painter.init(std.testing.allocator, renderer, .{ .font_size = 16, .scale = 1.25 });
    defer painter.deinit();
    const impl = painter.state();
    try std.testing.expectApproxEqAbs(
        @as(f32, @floatFromInt(impl.font.metrics().line_height)),
        painter.lineHeight() * 1.25,
        0.0001,
    );
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    const run = try impl.shape("W");
    try std.testing.expectEqual(@as(usize, 1), run.glyphs.len);
    const glyph = run.glyphs[0];
    var raster = try impl.font.rasterize(std.testing.allocator, run.face_index, glyph.id);
    defer raster.deinit();
    const view = try render.PixelView.init(raster.pixels, .{ .extent = .{ .width = raster.width, .height = raster.height }, .stride_bytes = raster.width, .max_bytes = raster.pixels.len, .format = .alpha8 });
    const pitch = 100 * 4 + 1;
    var actual: [pitch * 50]u8 = @splat(0x5a);
    var expected = actual;
    const options: render.Target.Options = .{ .width_px = 100, .height_px = 50, .stride_bytes = pitch, .max_bytes = actual.len };
    const a = try render.Target.init(&actual, options);
    const e = try render.Target.init(&expected, options);
    const viewport = try render.Viewport.fit(a, .{ .width = 80, .height = 40 });
    const frame = try renderer.begin(a, viewport);
    const color: render.Rgb = .{ .red = 123, .green = 87, .blue = 234 };
    const pane: render.Rect = .{ .x = 4, .y = 2, .width = 24, .height = 25 };
    const background: render.Rgb = .{ .red = 17, .green = 29, .blue = 41 };
    try frame.clear(background);
    try painter.draw(try (try frame.canvas()).child(pane), "W", color, 0.25, 0.5);
    try frame.end();
    try e.clear(background);
    const destination: render.FractionalRect = .{
        .x = @as(f32, 0.25) + (unit(glyph.x_offset) + @as(f32, @floatFromInt(raster.left))) / 1.25,
        .y = @as(f32, 0.5) + (@as(f32, @floatFromInt(impl.metrics.baseline)) - @as(f32, @floatFromInt(raster.top)) - unit(glyph.y_offset)) / 1.25,
        .width = @as(f32, @floatFromInt(raster.width)) / 1.25,
        .height = @as(f32, @floatFromInt(raster.height)) / 1.25,
    };
    try (try (try render.Canvas.rootMapped(e, viewport)).child(pane)).drawMask(view, .{ .destination = destination, .filter = .linear }, color);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try std.testing.expectEqual(raster.pixels.len, renderer.usage().texture_bytes);
}

test "invalid font size and density fail before acquiring resources or allocations" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = .{ .max_textures = 1, .max_texture_bytes = 65536, .max_total_texture_bytes = 65536 } });
    defer renderer.deinit();
    const options = [_]Painter.Options{
        .{ .font_size = 0 },
        .{ .font_size = 16, .scale = 0 },
        .{ .font_size = 16, .scale = 0.01 },
        .{ .font_size = 16, .scale = 9 },
        .{ .font_size = 16, .scale = std.math.nan(f32) },
        .{ .font_size = 16, .scale = std.math.inf(f32) },
        .{ .font_size = 65535, .scale = 2 },
    };
    for (options) |option| try std.testing.expectError(error.InvalidTextScale, Painter.init(failing.allocator(), renderer, option));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "renderer budget refusal leaves the painter and its existing glyph usable" {
    const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = .{ .max_textures = 1, .max_texture_bytes = 65536, .max_total_texture_bytes = 65536 } });
    defer renderer.deinit();
    const painter = try Painter.init(std.testing.allocator, renderer, .{ .font_size = 16 });
    defer painter.deinit();
    var pixels: [64 * 32 * 4]u8 = @splat(0);
    const target = try render.Target.init(&pixels, .{ .width_px = 64, .height_px = 32, .stride_bytes = 64 * 4, .max_bytes = pixels.len });
    const frame = try renderer.begin(target, null);
    const canvas = try frame.canvas();
    const ink: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    try painter.draw(canvas, "W", ink, 0, 0);
    const usage = renderer.usage();
    try std.testing.expectError(error.TextureLimit, painter.draw(canvas, "M", ink, 0, 0));
    try std.testing.expectEqualDeep(usage, renderer.usage());
    try painter.draw(canvas, "W", ink, 10, 0);
    painter.reset();
    try painter.draw(canvas, "M", ink, 0, 0);
    try frame.end();
}

test "pixel-aligned labels preserve the native glyph raster at different canvas phases" {
    const t = std.testing;
    const renderer = try render.Renderer.init(t.allocator, .{
        .limits = .{ .max_textures = 4, .max_texture_bytes = 8192, .max_total_texture_bytes = 8192 },
    });
    defer renderer.deinit();
    for ([_]f32{ 1, 1.5 }) |scale| {
        const painter = try Painter.init(t.allocator, renderer, .{ .font_size = 14, .scale = scale });
        defer painter.deinit();
        const impl = painter.state();
        const run = try impl.shape("H");
        var raster = try impl.font.rasterize(t.allocator, run.face_index, run.glyphs[0].id);
        defer raster.deinit();
        var pixels: [97 * 61 * 4]u8 = undefined;
        const physical: render.Extent = if (scale == 1) .{ .width = 64, .height = 40 } else .{ .width = 96, .height = 61 };
        const target = try render.Target.init(&pixels, .{ .width_px = physical.width, .height_px = physical.height, .stride_bytes = 97 * 4, .max_bytes = pixels.len });
        const viewport = try render.Viewport.fit(target, .{ .width = 64, .height = 40 });
        for ([_]i32{ 4, 5 }) |x| {
            const frame = try renderer.begin(target, viewport);
            try frame.clear(.{ .red = 0, .green = 0, .blue = 0 });
            const canvas = try (try frame.canvas()).child(.{ .x = x, .y = 3, .width = 40, .height = 34 });
            const left = (40 - try painter.width("H")) / 2;
            const top = (34 - painter.lineHeight()) / 2;
            try painter.drawPixelAligned(canvas, "H", .{ .red = 255, .green = 255, .blue = 255 }, left, top);
            try frame.end();

            var ink: [32 * 32]u8 = @splat(0);
            var first_x: usize = physical.width;
            var first_y: usize = physical.height;
            for (0..physical.height) |y| {
                for (0..physical.width) |col| {
                    if (pixels[(y * 97 + col) * 4] == 0) continue;
                    first_x = @min(first_x, col);
                    first_y = @min(first_y, y);
                }
            }
            try t.expect(first_x < physical.width and first_y < physical.height);
            const len = @as(usize, raster.width) * raster.height;
            for (0..raster.height) |row| {
                for (0..raster.width) |col| {
                    ink[row * raster.width + col] = pixels[((first_y + row) * 97 + first_x + col) * 4];
                }
            }
            try t.expectEqualSlices(u8, raster.pixels, ink[0..len]);
        }
    }
}
