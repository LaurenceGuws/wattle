//! Proves selected text capability with deterministic licensed fonts.

const std = @import("std");
const text = @import("wattle_text");
const fonts = @import("test_fonts");

test "public font operations retain exact error sets" {
    const init: *const fn (
        std.mem.Allocator,
        text.Config,
    ) text.InitError!*text.FontSet = &text.FontSet.init;
    const shape: *const fn (
        *text.FontSet,
        *text.ShapeBuffer,
        text.Text,
        []text.Glyph,
    ) text.ShapeError!text.Run = &text.FontSet.shape;
    const rasterize: *const fn (
        *text.FontSet,
        std.mem.Allocator,
        u8,
        u32,
    ) text.RasterError!text.Raster = &text.FontSet.rasterize;
    const init_memory: *const fn (
        std.mem.Allocator,
        text.MemoryConfig,
    ) text.InitError!*text.FontSet = &text.FontSet.initMemory;
    try std.testing.expect(init_memory == &text.FontSet.initMemory);
    try std.testing.expect(init == &text.FontSet.init);
    try std.testing.expect(shape == &text.FontSet.shape);
    try std.testing.expect(rasterize == &text.FontSet.rasterize);
}

test "font set shapes primary and ordered whole-sequence fallback" {
    const fallbacks = [_][]const u8{fonts.symbol_font};
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &fallbacks,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();

    const ascii = [_]u32{ 'f', 'i' };
    const clusters = [_]u32{ 3, 3 };
    var primary = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &ascii,
        .clusters = &clusters,
    });
    defer primary.deinit();
    try std.testing.expectEqual(@as(u8, 0), primary.face_index);
    try std.testing.expect(primary.glyphs.len > 0);
    try std.testing.expectEqual(@as(u32, 3), primary.glyphs[0].cluster);

    const symbol = [_]u32{0xe0b0};
    const symbol_cluster = [_]u32{9};
    var fallback = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &symbol,
        .clusters = &symbol_cluster,
    });
    defer fallback.deinit();
    try std.testing.expectEqual(@as(u8, 1), fallback.face_index);
    try std.testing.expectEqual(@as(?u8, 0), try set.faceFor(&ascii));
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&symbol));
    try std.testing.expectEqual(@as(?u8, null), try set.faceFor(&.{0x10ffff}));
    try std.testing.expectError(error.InvalidText, set.faceFor(&.{0xd800}));

    // Only the fallback carries the explicit zero + VS1 cmap mapping.
    const variation = [_]u32{ '0', 0xfe00 };
    const variation_clusters = [_]u32{ 10, 10 };
    var variation_fallback = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &variation,
        .clusters = &variation_clusters,
    });
    defer variation_fallback.deinit();
    try std.testing.expectEqual(@as(u8, 1), variation_fallback.face_index);
    try std.testing.expect(variation_fallback.glyphs.len > 0);
    for (variation_fallback.glyphs) |glyph| try std.testing.expect(glyph.id != 0);
}

test "on-demand fallback preserves selected face indices and releases rejected candidates" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();

    const symbol = [_]u32{0xe0b0};
    try std.testing.expectEqual(@as(?u8, 0), try set.faceFor(&.{'a'}));
    try std.testing.expectEqual(@as(?u8, null), try set.faceFor(&symbol));
    try std.testing.expectError(error.InvalidConfig, set.appendFallback(.{ .path = "" }, &symbol));
    try std.testing.expectError(error.InvalidText, set.appendFallback(.{ .path = fonts.symbol_font }, &.{0xd800}));
    try std.testing.expectError(error.FontOpen, set.appendFallback(.{ .path = "/font-does-not-exist-for-howl-u29" }, &symbol));
    try std.testing.expect(!try set.appendFallback(.{ .path = fonts.symbol_font }, &.{0x10ffff}));
    try std.testing.expectEqual(@as(?u8, null), try set.faceFor(&symbol));

    try std.testing.expect(try set.appendFallback(.{ .path = fonts.symbol_font }, &symbol));
    try std.testing.expect(!try set.appendFallback(.{ .path = fonts.symbol_font }, &symbol));
    try std.testing.expectEqual(@as(?u8, 0), try set.faceFor(&.{'a'}));
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&symbol));
    var run = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &symbol,
        .clusters = &.{0},
    });
    defer run.deinit();
    try std.testing.expectEqual(@as(u8, 1), run.face_index);
    try std.testing.expectError(error.FontOpen, set.appendFallback(.{ .path = fonts.symbol_font, .collection_index = 123456 }, &symbol));
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&symbol));
}

test "on-demand discovery cannot displace configured variation coverage" {
    const a = std.testing.allocator;
    const font = try text.FontSet.init(a, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.colour_font},
        .size = .{ .pixels = 20 },
    });
    defer font.deinit();

    const text_smiley = [_]u32{ 0x263a, 0xfe0e };
    const exact_variant = [_]u32{ '0', 0xfe00 };
    const missing = [_]u32{0xe0b0};
    try std.testing.expectEqual(@as(?u8, null), try font.faceFor(&missing));
    for (0..2) |stage| {
        // The discovered symbol font would outrank configured nominal
        // coverage if all faces participated in a single selection pass.
        try std.testing.expectEqual(@as(?u8, 1), try font.faceFor(&text_smiley));
        try std.testing.expectEqual(@as(?u8, 0), try font.faceFor(&exact_variant));
        for ([_]bool{ false, true }) |single_glyph| {
            var smiley = try shapeOwned(font, a, .{ .codepoints = &text_smiley, .clusters = &.{ 0, 0 }, .single_glyph = single_glyph });
            defer smiley.deinit();
            try std.testing.expectEqual(@as(u8, 1), smiley.face_index);
            var raster = try font.rasterizeGlyph(a, smiley.face_index, smiley.glyphs[0].id);
            defer raster.deinit();
            try std.testing.expectEqual(text.RasterFormat.rgba8, raster.format);

            var variant = try shapeOwned(font, a, .{ .codepoints = &exact_variant, .clusters = &.{ 0, 0 }, .single_glyph = single_glyph });
            defer variant.deinit();
            try std.testing.expectEqual(@as(u8, 0), variant.face_index);
        }
        if (stage == 0) {
            try std.testing.expect(try font.appendFallback(.{ .path = fonts.symbol_font }, &missing));
            try std.testing.expectEqual(@as(?u8, 2), try font.faceFor(&missing));
        }
    }
}

test "on-demand fallback respects the same finite configured face bound" {
    const fallbacks: [text.max_fallbacks][]const u8 = @splat(fonts.symbol_font);
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &fallbacks,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();
    try std.testing.expect(!try set.appendFallback(.{ .path = fonts.symbol_font }, &.{0xe0b0}));
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&.{0xe0b0}));
}

test "OpenType shaping preserves caller clusters and applies substitutions" {
    const fira = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.normal_ligature_font,
        .size = .{ .pixels = 32 },
    });
    defer fira.deinit();
    const codepoints = [_]u32{ '-', '>' };
    const clusters = [_]u32{ 17, 23 };
    var shaped = try shapeOwned(fira, std.testing.allocator, .{
        .codepoints = &codepoints,
        .clusters = &clusters,
    });
    defer shaped.deinit();
    try std.testing.expect(shaped.glyphs.len > 0);
    var substituted = false;
    for (shaped.glyphs) |glyph| {
        const scalar: u21 = switch (glyph.cluster) {
            17 => '-',
            23 => '>',
            else => return error.TestUnexpectedResult,
        };
        if (glyph.id != try fira.glyphForCodepoint(shaped.face_index, scalar))
            substituted = true;
    }
    try std.testing.expect(substituted);
}

test "font configuration validates every path before allocation or library access" {
    var overflow: [text.max_fallbacks + 1][]const u8 = undefined;
    @memset(&overflow, fonts.symbol_font);
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{
            .primary = fonts.primary_font,
            .fallbacks = &overflow,
            .size = .{ .pixels = 16 },
        },
    ));
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{ .primary = fonts.primary_font, .size = .{ .pixels = 0 } },
    ));
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{ .primary = "", .size = .{ .pixels = 16 } },
    ));
    const empty_fallback = [_][]const u8{""};
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{
            .primary = fonts.primary_font,
            .fallbacks = &empty_fallback,
            .size = .{ .pixels = 16 },
        },
    ));

    var too_long: [text.max_font_path_bytes + 1]u8 = undefined;
    @memset(&too_long, 'x');
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{ .primary = &too_long, .size = .{ .pixels = 16 } },
    ));
    const long_fallback = [_][]const u8{&too_long};
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{
            .primary = fonts.primary_font,
            .fallbacks = &long_fallback,
            .size = .{ .pixels = 16 },
        },
    ));
    var boundary: [text.max_font_path_bytes]u8 = undefined;
    @memset(&boundary, 'x');
    try std.testing.expectError(error.FontOpen, text.FontSet.init(
        std.testing.allocator,
        .{ .primary = &boundary, .size = .{ .pixels = 16 } },
    ));
    const boundary_fallback = [_][]const u8{&boundary};
    try std.testing.expectError(error.FontOpen, text.FontSet.init(
        std.testing.allocator,
        .{
            .primary = fonts.primary_font,
            .fallbacks = &boundary_fallback,
            .size = .{ .pixels = 16 },
        },
    ));

    var embedded_nul: [text.max_font_path_bytes]u8 = undefined;
    const ambiguous = try std.fmt.bufPrint(
        &embedded_nul,
        "{s}{c}ignored",
        .{ fonts.primary_font, @as(u8, 0) },
    );
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{ .primary = ambiguous, .size = .{ .pixels = 16 } },
    ));
    const ambiguous_fallback = [_][]const u8{ambiguous};
    try std.testing.expectError(error.InvalidConfig, text.FontSet.init(
        std.testing.failing_allocator,
        .{
            .primary = fonts.primary_font,
            .fallbacks = &ambiguous_fallback,
            .size = .{ .pixels = 16 },
        },
    ));
}

test "failed fallback loading cleans the transaction before successful reuse" {
    const invalid = [_][]const u8{"/definitely/not/a/font.ttf"};
    try std.testing.expectError(error.FontOpen, text.FontSet.init(
        std.testing.allocator,
        .{
            .primary = fonts.primary_font,
            .fallbacks = &invalid,
            .size = .{ .pixels = 16 },
        },
    ));
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 16 },
    });
    set.deinit();
}

test "shape rejects malformed and over-bound input before HarfBuzz" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 16 },
    });
    defer set.deinit();
    const codepoints = [_]u32{'A'};
    try std.testing.expectError(error.InvalidText, shapeOwned(
        set,
        std.testing.allocator,
        .{ .codepoints = &codepoints, .clusters = &.{} },
    ));
    const invalid = [_]u32{0xd800};
    const cluster = [_]u32{0};
    try std.testing.expectError(error.InvalidText, shapeOwned(
        set,
        std.testing.allocator,
        .{ .codepoints = &invalid, .clusters = &cluster },
    ));
}

test "font set reports missing glyph and remains reusable" {
    const fallbacks = [_][]const u8{fonts.symbol_font};
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &fallbacks,
        .size = .{ .pixels = 16 },
    });
    defer set.deinit();
    const missing = [_]u32{0x10ffff};
    const cluster = [_]u32{0};
    try std.testing.expectError(error.MissingGlyph, shapeOwned(set, std.testing.allocator, .{
        .codepoints = &missing,
        .clusters = &cluster,
    }));

    const missing_variation = [_]u32{ 0x10ffff, 0xfe0f };
    const variation_clusters = [_]u32{ 1, 1 };
    try std.testing.expectError(error.MissingGlyph, shapeOwned(set, std.testing.allocator, .{
        .codepoints = &missing_variation,
        .clusters = &variation_clusters,
    }));
    const lone_selector = [_]u32{0xfe00};
    try std.testing.expectError(error.MissingGlyph, shapeOwned(set, std.testing.allocator, .{
        .codepoints = &lone_selector,
        .clusters = &cluster,
    }));

    const valid = [_]u32{'A'};
    var run = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &valid,
        .clusters = &cluster,
    });
    defer run.deinit();
    try std.testing.expect(run.glyphs.len == 1);
}

test "font set raster owns a bounded alpha mask" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();
    const cp = [_]u32{'A'};
    const cluster = [_]u32{0};
    var run = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &cp,
        .clusters = &cluster,
    });
    defer run.deinit();
    try std.testing.expectError(error.InvalidRaster, set.rasterize(
        std.testing.allocator,
        text.max_fallbacks + 1,
        run.glyphs[0].id,
    ));
    try std.testing.expectError(error.InvalidRaster, set.rasterize(
        std.testing.allocator,
        run.face_index,
        0,
    ));
    var raster = try set.rasterize(
        std.testing.allocator,
        run.face_index,
        run.glyphs[0].id,
    );
    defer raster.deinit();
    try std.testing.expectEqual(
        @as(usize, raster.width) * raster.height,
        raster.pixels.len,
    );
    try std.testing.expect(raster.pixels.len <= text.max_raster_bytes);
    var has_partial_alpha = false;
    for (raster.pixels) |alpha| {
        if (alpha > 0 and alpha < 255) {
            has_partial_alpha = true;
            break;
        }
    }
    try std.testing.expect(has_partial_alpha);
}

test "font metrics use font line metrics and bitmap fonts use bounded fallbacks" {
    const scalable = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 18 },
    });
    defer scalable.deinit();
    try std.testing.expectEqual(@as(u16, 25), scalable.metrics().line_height);
    try std.testing.expectEqual(@as(u16, 20), scalable.metrics().baseline);
    try std.testing.expectEqual(@as(u16, 22), scalable.metrics().underline_y);
    try std.testing.expectEqual(@as(u16, 1), scalable.metrics().underline_height);
    try std.testing.expectEqual(@as(u16, 14), scalable.metrics().strike_y);
    try std.testing.expectEqual(@as(u16, 1), scalable.metrics().strike_height);
    try expectMetricsValid(scalable.metrics());

    var ascii_codepoint: u32 = 32;
    while (ascii_codepoint < 127) : (ascii_codepoint += 1) {
        var run = try shapeOwned(scalable, std.testing.allocator, .{
            .codepoints = &.{ascii_codepoint},
            .clusters = &.{0},
        });
        defer run.deinit();
        try std.testing.expect(run.glyphs.len > 0);
        for (run.glyphs) |glyph|
            try std.testing.expect(
                ceilPositive26Dot6(glyph.x_advance) <=
                    scalable.metrics().advance_width,
            );
    }

    var underscore_run = try shapeOwned(scalable, std.testing.allocator, .{
        .codepoints = &.{'_'},
        .clusters = &.{0},
    });
    defer underscore_run.deinit();
    var underscore = try scalable.rasterize(
        std.testing.allocator,
        underscore_run.face_index,
        underscore_run.glyphs[0].id,
    );
    defer underscore.deinit();
    const underscore_top =
        @as(i32, scalable.metrics().baseline) - underscore.top;
    try std.testing.expect(underscore_top >= 0);
    try std.testing.expect(
        underscore_top + underscore.height <= scalable.metrics().line_height,
    );

    const bitmap = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.mono_font,
        .size = .{ .pixels = 16 },
    });
    defer bitmap.deinit();
    try std.testing.expectEqual(@as(u16, 8), bitmap.metrics().advance_width);
    try std.testing.expectEqual(@as(u16, 16), bitmap.metrics().line_height);
    try std.testing.expectEqual(@as(u16, 13), bitmap.metrics().baseline);
    try std.testing.expectEqual(@as(u16, 14), bitmap.metrics().underline_y);
    try std.testing.expectEqual(@as(u16, 1), bitmap.metrics().underline_height);
    try std.testing.expectEqual(@as(u16, 8), bitmap.metrics().strike_y);
    try std.testing.expectEqual(@as(u16, 1), bitmap.metrics().strike_height);
    try expectMetricsValid(bitmap.metrics());

    const codepoint = [_]u32{'A'};
    const cluster = [_]u32{0};
    var run = try shapeOwned(bitmap, std.testing.allocator, .{
        .codepoints = &codepoint,
        .clusters = &cluster,
    });
    defer run.deinit();
    var raster = try bitmap.rasterize(
        std.testing.allocator,
        run.face_index,
        run.glyphs[0].id,
    );
    defer raster.deinit();
    try std.testing.expectEqual(@as(u16, 8), raster.width);
    try std.testing.expectEqual(@as(u16, 16), raster.height);
    try std.testing.expect(std.mem.indexOfScalar(u8, raster.pixels, 255) != null);
    for (raster.pixels) |alpha| try std.testing.expect(alpha == 0 or alpha == 255);
}

test "monospace glyph origins follow one ordinary ASCII advance" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.symbol_font,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();
    try std.testing.expectEqual(@as(u16, 9), set.metrics().advance_width);

    const prompt = "bash-5.3$";
    var previous_origin: ?u32 = null;
    for (prompt, 0..) |byte, column| {
        const codepoints = [_]u32{byte};
        const clusters = [_]u32{0};
        var run = try shapeOwned(set, std.testing.allocator, .{
            .codepoints = &codepoints,
            .clusters = &clusters,
        });
        defer run.deinit();
        try std.testing.expectEqual(@as(usize, 1), run.glyphs.len);
        try std.testing.expectEqual(
            set.metrics().advance_width,
            ceilPositive26Dot6(run.glyphs[0].x_advance),
        );

        const origin: u32 = @as(u32, @intCast(column)) *
            set.metrics().advance_width;
        if (previous_origin) |previous|
            try std.testing.expectEqual(
                @as(u32, set.metrics().advance_width),
                origin - previous,
            );
        previous_origin = origin;
    }
}

test "metric extraction is stable across owner reuse" {
    const first = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 18 },
    });
    const expected = first.metrics();
    first.deinit();

    const reused = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 18 },
    });
    defer reused.deinit();
    try std.testing.expectEqualDeep(expected, reused.metrics());
}

test "empty FreeType glyph produces an owned empty raster" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();
    const codepoint = [_]u32{' '};
    const cluster = [_]u32{0};
    var run = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &codepoint,
        .clusters = &cluster,
    });
    defer run.deinit();
    var raster = try set.rasterize(
        std.testing.allocator,
        run.face_index,
        run.glyphs[0].id,
    );
    defer raster.deinit();
    try std.testing.expectEqual(@as(usize, 0), raster.pixels.len);
}

fn expectMetricsValid(metrics: text.Metrics) !void {
    try std.testing.expect(metrics.advance_width > 0);
    try std.testing.expect(metrics.line_height > 0);
    try std.testing.expect(metrics.baseline < metrics.line_height);
    try std.testing.expect(metrics.underline_height > 0);
    try std.testing.expect(
        @as(u32, metrics.underline_y) + metrics.underline_height <=
            metrics.line_height,
    );
    try std.testing.expect(metrics.strike_height > 0);
    try std.testing.expect(
        @as(u32, metrics.strike_y) + metrics.strike_height <=
            metrics.line_height,
    );
}

fn ceilPositive26Dot6(value: i32) u16 {
    std.debug.assert(value > 0);
    return @intCast(@divTrunc(value + 63, 64));
}

test "font initialization releases every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        initFontSet,
        .{},
    );
}

fn initFontSet(allocator: std.mem.Allocator) !void {
    const fallbacks = [_][]const u8{fonts.symbol_font};
    const set = try text.FontSet.init(allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &fallbacks,
        .size = .{ .pixels = 16 },
    });
    set.deinit();
}

test "caller glyph capacity is exact and leaves short storage unchanged" {
    try std.testing.expectError(error.InvalidCapacity, text.ShapeBuffer.init(std.testing.failing_allocator, 0));
    try std.testing.expectError(
        error.InvalidCapacity,
        text.ShapeBuffer.init(std.testing.failing_allocator, text.max_glyphs + 1),
    );
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 16 },
    });
    defer set.deinit();
    const shaper = try text.ShapeBuffer.init(std.testing.allocator, text.max_glyphs);
    defer shaper.deinit();
    const sentinel = text.Glyph{
        .id = 0xaaaaaaaa,
        .cluster = 0xbbbbbbbb,
        .x_advance = -1,
        .y_advance = -2,
        .x_offset = -3,
        .y_offset = -4,
    };
    var output = [_]text.Glyph{sentinel};
    const short_shaper = try text.ShapeBuffer.init(std.testing.allocator, 1);
    defer short_shaper.deinit();
    try std.testing.expectError(error.InsufficientShapeBuffer, set.shape(short_shaper, .{
        .codepoints = &.{ 'A', 'B' },
        .clusters = &.{ 0, 1 },
    }, &output));
    try std.testing.expectEqual(sentinel, output[0]);
    try std.testing.expectError(error.InsufficientGlyphs, set.shape(shaper, .{
        .codepoints = &.{ 'A', 'B' },
        .clusters = &.{ 0, 1 },
    }, &output));
    try std.testing.expectEqual(sentinel, output[0]);
    var complete: [2]text.Glyph = undefined;
    const run = try set.shape(shaper, .{
        .codepoints = &.{ 'A', 'B' },
        .clusters = &.{ 0, 1 },
    }, &complete);
    try std.testing.expectEqual(@as(usize, 2), run.glyphs.len);
    try std.testing.expectEqual(@intFromPtr(complete[0..].ptr), @intFromPtr(run.glyphs.ptr));
}

test "raster allocation failures preserve reusable FreeType faces" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 16 },
    });
    defer set.deinit();

    const codepoint = [_]u32{'A'};
    const cluster = [_]u32{0};
    var run = try shapeOwned(set, std.testing.allocator, .{
        .codepoints = &codepoint,
        .clusters = &cluster,
    });
    defer run.deinit();
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        rasterAllocation,
        .{ set, run.glyphs[0].id },
    );
    var raster = try set.rasterize(
        std.testing.allocator,
        0,
        run.glyphs[0].id,
    );
    raster.deinit();

    const symbols = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.symbol_font,
        .size = .{ .pixels = 18 },
    });
    defer symbols.deinit();
    var icon = try shapeOwned(symbols, std.testing.allocator, .{
        .codepoints = &.{0xf303},
        .clusters = &.{0},
    });
    defer icon.deinit();
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        rasterAllocation,
        .{ symbols, icon.glyphs[0].id },
    );
    var reused = try symbols.rasterize(
        std.testing.allocator,
        icon.face_index,
        icon.glyphs[0].id,
    );
    reused.deinit();
}

const OwnedRun = struct {
    allocator: std.mem.Allocator,
    storage: []text.Glyph,
    shaper: *text.ShapeBuffer,
    face_index: u8,
    glyphs: []const text.Glyph,

    fn deinit(self: *OwnedRun) void {
        self.shaper.deinit();
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

fn shapeOwned(
    set: *text.FontSet,
    allocator: std.mem.Allocator,
    value: text.Text,
) (text.ShapeError || text.ShapeBufferInitError || error{OutOfMemory})!OwnedRun {
    const storage = allocator.alloc(text.Glyph, text.max_glyphs) catch
        return error.OutOfMemory;
    errdefer allocator.free(storage);
    const shaper = try text.ShapeBuffer.init(allocator, text.max_glyphs);
    errdefer shaper.deinit();
    const run = try set.shape(shaper, value, storage);
    return .{
        .allocator = allocator,
        .storage = storage,
        .shaper = shaper,
        .face_index = run.face_index,
        .glyphs = run.glyphs,
    };
}

fn rasterAllocation(
    allocator: std.mem.Allocator,
    set: *text.FontSet,
    glyph_id: u32,
) !void {
    var raster = try set.rasterize(allocator, 0, glyph_id);
    raster.deinit();
}

fn loadMemoryFixture(allocator: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, fonts.primary_font, allocator, .limited(text.max_font_bytes));
}

fn memoryConstruction(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const set = try text.FontSet.initMemory(allocator, .{ .primary = bytes, .size = .{ .pixels = 20 } });
    defer set.deinit();
    try std.testing.expect(set.metrics().line_height > 0);
}

const embedded_primary = @embedFile("embedded_primary_font");

fn embeddedConstruction(allocator: std.mem.Allocator, fallback: []const u8) !void {
    const set = try text.FontSet.initEmbedded(allocator, embedded_primary, &.{fallback}, .{ .pixels = 18 });
    defer set.deinit();
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&.{ '0', 0xfe00 }));
}

test "embedded primary shares bytes across sizes and owns mutable fallback input" {
    const a = std.testing.allocator;
    const fallback = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, fonts.symbol_font, a, .limited(text.max_font_bytes));
    defer a.free(fallback);
    var copied_alloc = std.testing.FailingAllocator.init(a, .{});
    var embedded_alloc = std.testing.FailingAllocator.init(a, .{});
    {
        const owned = try text.FontSet.initMemory(copied_alloc.allocator(), .{
            .primary = embedded_primary,
            .fallbacks = &.{fallback},
            .size = .{ .pixels = 18 },
        });
        defer owned.deinit();
        const embedded = try text.FontSet.initEmbedded(embedded_alloc.allocator(), embedded_primary, &.{fallback}, .{ .pixels = 18 });
        defer embedded.deinit();
        try std.testing.expectEqual(embedded_primary.len, copied_alloc.allocated_bytes - embedded_alloc.allocated_bytes);
        try std.testing.expectEqual(@as(usize, 1), copied_alloc.allocations - embedded_alloc.allocations);
        {
            const larger = try text.FontSet.initEmbedded(a, embedded_primary, &.{fallback}, .{ .pixels = 30 });
            defer larger.deinit();
            try std.testing.expect(larger.metrics().line_height > embedded.metrics().line_height);
            try std.testing.expectEqualDeep(owned.metrics(), embedded.metrics());
        }
        @memset(fallback, 0x5a);
        const shaper = try text.ShapeBuffer.init(a, 16);
        defer shaper.deinit();
        const sequences = [_]text.Text{
            .{ .codepoints = &.{ 'f', 'i' }, .clusters = &.{ 3, 3 } },
            .{ .codepoints = &.{ '0', 0xfe00 }, .clusters = &.{ 9, 9 } },
        };
        for (sequences, 0..) |input, face| {
            var left: [16]text.Glyph = undefined;
            var right: [16]text.Glyph = undefined;
            const lhs = try owned.shape(shaper, input, &left);
            const rhs = try embedded.shape(shaper, input, &right);
            try std.testing.expectEqual(@as(u8, @intCast(face)), rhs.face_index);
            try std.testing.expectEqual(lhs.face_index, rhs.face_index);
            try std.testing.expectEqualDeep(lhs.glyphs, rhs.glyphs);
            for (lhs.glyphs) |glyph| {
                var x = try owned.rasterize(a, lhs.face_index, glyph.id);
                defer x.deinit();
                var y = try embedded.rasterize(a, rhs.face_index, glyph.id);
                defer y.deinit();
                try std.testing.expectEqual(x.width, y.width);
                try std.testing.expectEqual(x.height, y.height);
                try std.testing.expectEqual(x.left, y.left);
                try std.testing.expectEqual(x.top, y.top);
                try std.testing.expectEqualSlices(u8, x.pixels, y.pixels);
            }
        }
    }
    try std.testing.expectEqual(copied_alloc.allocated_bytes, copied_alloc.freed_bytes);
    try std.testing.expectEqual(embedded_alloc.allocated_bytes, embedded_alloc.freed_bytes);
}

test "embedded configuration and partial face failures unwind" {
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initEmbedded(std.testing.failing_allocator, "", &.{}, .{ .pixels = 18 }));
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initEmbedded(std.testing.failing_allocator, embedded_primary, &.{""}, .{ .pixels = 18 }));
    try std.testing.expectError(error.FontOpen, text.FontSet.initEmbedded(std.testing.allocator, embedded_primary, &.{"bad font"}, .{ .pixels = 18 }));
    const fallback = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, fonts.symbol_font, std.testing.allocator, .limited(text.max_font_bytes));
    defer std.testing.allocator.free(fallback);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, embeddedConstruction, .{fallback});
}

test "memory fonts preserve path metrics and survive caller overwrite" {
    const original = try loadMemoryFixture(std.testing.allocator);
    defer std.testing.allocator.free(original);
    const memory = try text.FontSet.initMemory(std.testing.allocator, .{ .primary = original, .size = .{ .pixels = 20 } });
    defer memory.deinit();
    @memset(original, 0xa5);
    const path = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.primary_font, .size = .{ .pixels = 20 } });
    defer path.deinit();
    try std.testing.expectEqualDeep(path.metrics(), memory.metrics());
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 32);
    defer buffer.deinit();
    var lhs: [32]text.Glyph = undefined;
    var rhs: [32]text.Glyph = undefined;
    const input: text.Text = .{ .codepoints = &.{ 'f', 'i', ' ', 'e', 0x301, ' ', 0x3bb }, .clusters = &.{ 0, 1, 2, 3, 3, 4, 5 } };
    const a = try path.shape(buffer, input, &lhs);
    const b = try memory.shape(buffer, input, &rhs);
    try std.testing.expectEqualDeep(a.glyphs, b.glyphs);
    for (a.glyphs) |glyph| {
        var ar = try path.rasterize(std.testing.allocator, a.face_index, glyph.id);
        defer ar.deinit();
        var br = try memory.rasterize(std.testing.allocator, b.face_index, glyph.id);
        defer br.deinit();
        try std.testing.expectEqual(ar.width, br.width);
        try std.testing.expectEqual(ar.height, br.height);
        try std.testing.expectEqual(ar.left, br.left);
        try std.testing.expectEqual(ar.top, br.top);
        try std.testing.expectEqualSlices(u8, ar.pixels, br.pixels);
    }
}

test "memory font construction rejects invalid data and unwinds allocation failures" {
    const bytes = try loadMemoryFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, memoryConstruction, .{bytes});
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initMemory(std.testing.failing_allocator, .{ .primary = "", .size = .{ .pixels = 20 } }));
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initMemory(std.testing.failing_allocator, .{ .primary = bytes, .size = .{ .pixels = 0 } }));
    var overflow: [text.max_fallbacks + 1][]const u8 = @splat(bytes);
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initMemory(std.testing.failing_allocator, .{ .primary = bytes, .fallbacks = &overflow, .size = .{ .pixels = 20 } }));
    try std.testing.expectError(error.FontOpen, text.FontSet.initMemory(std.testing.allocator, .{ .primary = "not a font", .size = .{ .pixels = 20 } }));
    const bad_fallback = [_][]const u8{"not a fallback font"};
    try std.testing.expectError(error.FontOpen, text.FontSet.initMemory(std.testing.allocator, .{ .primary = bytes, .fallbacks = &bad_fallback, .size = .{ .pixels = 20 } }));
}

fn memoryFallbackConstruction(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const set = try text.FontSet.initMemory(allocator, .{
        .primary = bytes,
        .fallbacks = &.{ bytes, bytes },
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    try std.testing.expect(set.metrics().advance_width > 0);
}

test "memory font fallback allocation failure unwinds already opened faces" {
    const bytes = try loadMemoryFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, memoryFallbackConstruction, .{bytes});
}

test "memory font byte ceilings reject before copy or library access" {
    // These bytes need not be initialized: the complete config is rejected by
    // lengths before either copying the data or passing it to FreeType.
    const oversized = try std.testing.allocator.alloc(u8, text.max_font_bytes + 1);
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initMemory(std.testing.failing_allocator, .{
        .primary = oversized,
        .size = .{ .pixels = 20 },
    }));
    const at_limit = oversized[0..text.max_font_bytes];
    // Exact per-font and aggregate ceilings are admitted by validation. The
    // deliberately failing allocator then stops before any byte is read.
    try std.testing.expectError(error.OutOfMemory, text.FontSet.initMemory(std.testing.failing_allocator, .{
        .primary = at_limit,
        .fallbacks = &.{at_limit},
        .size = .{ .pixels = 20 },
    }));
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initMemory(std.testing.failing_allocator, .{
        .primary = at_limit,
        .fallbacks = &.{ at_limit, oversized[0..1] },
        .size = .{ .pixels = 20 },
    }));
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initMemory(std.testing.failing_allocator, .{
        .primary = at_limit,
        .fallbacks = &.{ at_limit, at_limit },
        .size = .{ .pixels = 20 },
    }));
    try std.testing.expectError(error.InvalidConfig, text.FontSet.initMemory(std.testing.failing_allocator, .{
        .primary = "bounded",
        .fallbacks = &.{""},
        .size = .{ .pixels = 20 },
    }));
}

test "memory fallback owns its bytes and preserves variation glyphs and masks" {
    const primary = try loadMemoryFixture(std.testing.allocator);
    defer std.testing.allocator.free(primary);
    const fallback = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        fonts.symbol_font,
        std.testing.allocator,
        .limited(text.max_font_bytes),
    );
    defer std.testing.allocator.free(fallback);
    const memory = try text.FontSet.initMemory(std.testing.allocator, .{
        .primary = primary,
        .fallbacks = &.{fallback},
        .size = .{ .pixels = 18 },
    });
    defer memory.deinit();
    @memset(primary, 0xa5);
    @memset(fallback, 0x5a);
    const path = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.symbol_font},
        .size = .{ .pixels = 18 },
    });
    defer path.deinit();
    try std.testing.expectEqualDeep(path.metrics(), memory.metrics());
    const shaper = try text.ShapeBuffer.init(std.testing.allocator, 8);
    defer shaper.deinit();
    const input: text.Text = .{ .codepoints = &.{ '0', 0xfe00 }, .clusters = &.{ 41, 41 } };
    var left: [8]text.Glyph = undefined;
    var right: [8]text.Glyph = undefined;
    const path_run = try path.shape(shaper, input, &left);
    const memory_run = try memory.shape(shaper, input, &right);
    try std.testing.expectEqual(@as(u8, 1), path_run.face_index);
    try std.testing.expectEqual(path_run.face_index, memory_run.face_index);
    try std.testing.expectEqualDeep(path_run.glyphs, memory_run.glyphs);
    for (path_run.glyphs) |glyph| {
        var lhs = try path.rasterize(std.testing.allocator, path_run.face_index, glyph.id);
        defer lhs.deinit();
        var rhs = try memory.rasterize(std.testing.allocator, memory_run.face_index, glyph.id);
        defer rhs.deinit();
        try std.testing.expectEqual(lhs.width, rhs.width);
        try std.testing.expectEqual(lhs.height, rhs.height);
        try std.testing.expectEqual(lhs.left, rhs.left);
        try std.testing.expectEqual(lhs.top, rhs.top);
        try std.testing.expectEqualSlices(u8, lhs.pixels, rhs.pixels);
    }
}

test "intrinsic colour is straight RGBA while the alpha API keeps its contract" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.colour_font},
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const face = (try set.faceFor(&.{0x1f600})).?;
    try std.testing.expectEqual(@as(u8, 1), face);
    // ZWJ is a shaping instruction, not a requirement for a visible cmap glyph.
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&.{ 0x1f600, 0x200d, 0x1f600 }));
    try std.testing.expectEqual(@as(?u8, null), try set.faceFor(&.{0x200d}));
    const id = try set.glyphForCodepoint(face, 0x1f600);
    var color = try set.rasterizeGlyph(std.testing.allocator, face, id);
    defer color.deinit();
    try std.testing.expectEqual(text.RasterFormat.rgba8, color.format);
    const raster = color.raster;
    try std.testing.expectEqual(@as(usize, raster.width) * raster.height * 4, raster.pixels.len);
    var red = false;
    var translucent_blue = false;
    for (0..@as(usize, raster.width) * raster.height) |pixel| {
        const rgba = raster.pixels[pixel * 4 ..][0..4];
        red = red or (rgba[0] > 240 and rgba[1] == 0 and rgba[2] == 0 and rgba[3] > 240);
        translucent_blue = translucent_blue or (rgba[0] == 0 and rgba[1] == 0 and rgba[2] > 240 and rgba[3] >= 120 and rgba[3] <= 136);
    }
    try std.testing.expect(red and translucent_blue);
    var alpha = try set.rasterize(std.testing.allocator, face, id);
    defer alpha.deinit();
    try std.testing.expectEqual(@as(usize, alpha.width) * alpha.height, alpha.pixels.len);
    const ordinary = try set.glyphForCodepoint(0, 'M');
    var produced = try set.rasterizeGlyph(std.testing.allocator, 0, ordinary);
    defer produced.deinit();
    var original = try set.rasterize(std.testing.allocator, 0, ordinary);
    defer original.deinit();
    try std.testing.expectEqual(text.RasterFormat.alpha8, produced.format);
    try std.testing.expectEqualSlices(u8, original.pixels, produced.raster.pixels);
}

test "fixed bitmap fallback scales shaping and raster to requested pixels" {
    const path_fonts = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.mono_font},
        .size = .{ .pixels = 8 },
    });
    defer path_fonts.deinit();
    const small = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.mono_font},
        .size = .{ .pixels = 4 },
    });
    defer small.deinit();
    const cp: u21 = 0x41;
    const id = try path_fonts.glyphForCodepoint(1, cp);
    var before = try path_fonts.rasterize(std.testing.allocator, 1, id);
    defer before.deinit();
    var after = try small.rasterize(std.testing.allocator, 1, id);
    defer after.deinit();
    try std.testing.expect(after.width < before.width and after.height < before.height);
    try std.testing.expectEqual((@as(u32, before.width) + 1) / 2, after.width);
}

test "outline fitting preserves complete symbol and restores shaping size on success and allocation failure" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.colour_font},
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const id = try set.glyphForCodepoint(1, 0x25b2);
    var natural = try set.rasterize(std.testing.allocator, 1, id);
    defer natural.deinit();
    const width: u16 = 9;
    try std.testing.expect(natural.width > width + 2);
    const metrics = set.metrics();
    var before = try shapeOwned(set, std.testing.allocator, .{ .codepoints = &.{0x25b2}, .clusters = &.{0} });
    defer before.deinit();
    var fitted = try set.rasterizeGlyphFitted(std.testing.allocator, 1, id, width, 2);
    defer fitted.deinit();
    try std.testing.expectEqual(text.RasterFormat.alpha8, fitted.format);
    try std.testing.expect(fitted.raster.width <= width);
    try std.testing.expect(fitted.raster.height < natural.height);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fitAllocation, .{ set, id });
    var after = try shapeOwned(set, std.testing.allocator, .{ .codepoints = &.{0x25b2}, .clusters = &.{0} });
    defer after.deinit();
    try std.testing.expectEqual(metrics, set.metrics());
    try std.testing.expectEqualSlices(text.Glyph, before.glyphs, after.glyphs);
    var restored = try set.rasterize(std.testing.allocator, 1, id);
    defer restored.deinit();
    try std.testing.expectEqual(natural.width, restored.width);
    try std.testing.expectEqual(natural.height, restored.height);
    try std.testing.expectEqual(natural.left, restored.left);
    try std.testing.expectEqual(natural.top, restored.top);
    try std.testing.expectEqualSlices(u8, natural.pixels, restored.pixels);
}

fn fitAllocation(allocator: std.mem.Allocator, set: *text.FontSet, id: u32) !void {
    var raster = try set.rasterizeGlyphFitted(allocator, 1, id, 9, 2);
    defer raster.deinit();
}

test "unsupported variants retain a supported base after exact fallback selection" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.symbol_font},
        .size = .{ .pixels = 16 },
    });
    defer set.deinit();
    // An explicit variation in a later face outranks nominal primary coverage.
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&.{ '0', 0xfe00 }));
    for ([_]u32{ 0xfe0e, 0xfe0f, 0xe0100, 0xe01ef }) |selector| {
        const sequence = [_]u32{ '0', selector };
        try std.testing.expectEqual(@as(?u8, 0), try set.faceFor(&sequence));
        var nominal = try shapeOwned(set, std.testing.allocator, .{
            .codepoints = &.{'0'},
            .clusters = &.{71},
        });
        defer nominal.deinit();
        var variant = try shapeOwned(set, std.testing.allocator, .{
            .codepoints = &sequence,
            .clusters = &.{ 71, 71 },
        });
        defer variant.deinit();
        try std.testing.expectEqual(@as(u8, 0), variant.face_index);
        try std.testing.expect(variant.glyphs.len != 0);
        try std.testing.expectEqual(nominal.glyphs[0].id, variant.glyphs[0].id);
        var nominal_advance: i64 = 0;
        for (nominal.glyphs) |glyph| nominal_advance += glyph.x_advance;
        var variant_advance: i64 = 0;
        for (variant.glyphs) |glyph| {
            try std.testing.expectEqual(@as(u32, 71), glyph.cluster);
            variant_advance += glyph.x_advance;
        }
        try std.testing.expectEqual(nominal_advance, variant_advance);
    }
    try std.testing.expectEqual(@as(?u8, null), try set.faceFor(&.{ 0x10ffff, 0xfe0f }));
}

test "single glyph shaping searches configured faces and preserves caller storage on absence" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{ fonts.decomposed_colour_font, fonts.colour_font },
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 24);
    defer buffer.deinit();
    const sequence = [_]u32{ 0x1f469, 0x200d, 0x1f4bb };
    const clusters = [_]u32{ 71, 71, 71 };
    var storage: [24]text.Glyph = undefined;
    const ordinary = try set.shape(buffer, .{ .codepoints = &sequence, .clusters = &clusters }, &storage);
    try std.testing.expectEqual(@as(u8, 1), ordinary.face_index);
    try std.testing.expect(ordinary.glyphs.len > 1);
    const ordinary_count = ordinary.glyphs.len;
    const joined = try set.shape(buffer, .{ .codepoints = &sequence, .clusters = &clusters, .single_glyph = true }, &storage);
    try std.testing.expectEqual(@as(u8, 2), joined.face_index);
    try std.testing.expectEqual(@as(usize, 1), joined.glyphs.len);
    try std.testing.expectEqual(@as(u32, 71), joined.glyphs[0].cluster);
    const joined_id = joined.glyphs[0].id;
    var raster = try set.rasterizeGlyph(std.testing.allocator, joined.face_index, joined_id);
    defer raster.deinit();
    try std.testing.expectEqual(text.RasterFormat.rgba8, raster.format);

    const sentinel: text.Glyph = .{ .id = 0xaabbccdd, .cluster = 9, .x_advance = -1, .y_advance = -2, .x_offset = -3, .y_offset = -4 };
    @memset(&storage, sentinel);
    try std.testing.expectError(error.MissingGlyph, set.shape(buffer, .{
        .codepoints = &.{ 0x1f469, 0x200d, 0x1f527 },
        .clusters = &clusters,
        .single_glyph = true,
    }, &storage));
    for (storage) |glyph| try std.testing.expectEqualDeep(sentinel, glyph);
    try std.testing.expectError(error.InsufficientGlyphs, set.shape(buffer, .{
        .codepoints = &sequence,
        .clusters = &clusters,
        .single_glyph = true,
    }, storage[0..0]));
    for (storage) |glyph| try std.testing.expectEqualDeep(sentinel, glyph);
    // The single-glyph search must not leak buffer flags to ordinary shaping.
    const after = try set.shape(buffer, .{ .codepoints = &sequence, .clusters = &clusters }, &storage);
    try std.testing.expectEqual(@as(u8, 1), after.face_index);
    try std.testing.expectEqual(ordinary_count, after.glyphs.len);
}

test "detailed horizontal shaping preserves ordinary glyphs and exact scalar spans" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.caret_font,
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 32);
    defer buffer.deinit();
    var glyphs: [16]text.Glyph = undefined;
    var ordinary_glyphs: [16]text.Glyph = undefined;
    var spans: [16]text.ClusterSpan = undefined;
    // Labels are deliberately repeated and unordered: source intervals
    // refer to scalar indexes rather than inventing boundaries from labels.
    const input: text.Text = .{ .codepoints = &.{ 'f', 'f', 'i', ' ', 'e', 0x301 }, .clusters = &.{ 71, 2, 2, 9, 71, 9 } };
    const ordinary = try set.shape(buffer, input, &ordinary_glyphs);
    const result = try set.shapeDetailed(buffer, input, null, &glyphs, &spans);
    try std.testing.expectEqual(.left_to_right, result.direction);
    try std.testing.expectEqual(ordinary.face_index, result.run.face_index);
    try std.testing.expectEqualSlices(text.Glyph, ordinary.glyphs, result.run.glyphs);
    try std.testing.expectEqual(@as(usize, 3), result.run.glyphs.len);
    try std.testing.expectEqualSlices(text.ClusterSpan, &.{
        .{ .scalar_start = 0, .scalar_after = 3, .glyph_start = 0, .glyph_after = 1 },
        .{ .scalar_start = 3, .scalar_after = 4, .glyph_start = 1, .glyph_after = 2 },
        .{ .scalar_start = 4, .scalar_after = 6, .glyph_start = 2, .glyph_after = 3 },
    }, result.spans);
    try std.testing.expectEqual(@as(u32, 71), result.run.glyphs[0].cluster);
    const rtl_input: text.Text = .{ .codepoints = &.{ 0x5d0, 0x5d1, ' ', 0x5d1 }, .clusters = &.{ 0, 2, 4, 5 } };
    const rtl = try set.shapeDetailed(buffer, rtl_input, null, &glyphs, &spans);
    try std.testing.expectEqual(.right_to_left, rtl.direction);
    try std.testing.expectEqual(@as(usize, 3), rtl.run.glyphs.len);
    try std.testing.expectEqualSlices(text.ClusterSpan, &.{
        .{ .scalar_start = 3, .scalar_after = 4, .glyph_start = 0, .glyph_after = 1 },
        .{ .scalar_start = 2, .scalar_after = 3, .glyph_start = 1, .glyph_after = 2 },
        .{ .scalar_start = 0, .scalar_after = 2, .glyph_start = 2, .glyph_after = 3 },
    }, rtl.spans);
    const forced = try set.shapeDetailed(buffer, .{ .codepoints = &.{'e'}, .clusters = &.{0} }, .right_to_left, &glyphs, &spans);
    try std.testing.expectEqual(.right_to_left, forced.direction);
    const single = try set.shapeDetailed(buffer, .{ .codepoints = &.{'e'}, .clusters = &.{0} }, null, &glyphs, &spans);
    try std.testing.expectEqual(.left_to_right, single.direction);
    const after = try set.shape(buffer, input, &glyphs);
    try std.testing.expectEqualSlices(text.Glyph, ordinary.glyphs, after.glyphs);
}

test "font ligature carets are exact unequal GDEF positions and absence is explicit" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.caret_font,
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 16);
    defer buffer.deinit();
    var glyphs: [8]text.Glyph = undefined;
    var positions: [4]i32 = @splat(-123456);
    const run = try set.shape(buffer, .{ .codepoints = &.{ 'f', 'f', 'i' }, .clusters = &.{ 0, 1, 2 } }, &glyphs);
    try std.testing.expectEqual(@as(usize, 1), run.glyphs.len);
    const ffi = run.glyphs[0].id;
    const carets = try set.ligatureCarets(0, ffi, .left_to_right, &positions);
    // At 20px and 1000 units/em: 210*1280/1000 and 730*1280/1000,
    // rounded by the actual HarfBuzz scale, not evenly spaced advances.
    try std.testing.expectEqualSlices(i32, &.{ 269, 934 }, carets);
    try std.testing.expectEqual(@as(i32, -123456), positions[2]);
    const before = positions;
    try std.testing.expectError(error.InsufficientCarets, set.ligatureCarets(0, ffi, .left_to_right, positions[0..1]));
    try std.testing.expectError(error.InvalidFace, set.ligatureCarets(1, ffi, .left_to_right, &positions));
    try std.testing.expectError(error.InvalidGlyphIdentity, set.ligatureCarets(0, 0, .left_to_right, &positions));
    try std.testing.expectError(error.InvalidGlyphIdentity, set.ligatureCarets(0, 0xffffffff, .left_to_right, &positions));
    try std.testing.expectEqual(before, positions);
    const no_table = try set.shape(buffer, .{ .codepoints = &.{ 'f', 'i' }, .clusters = &.{ 0, 1 } }, &glyphs);
    try std.testing.expectEqual(@as(usize, 1), no_table.glyphs.len);
    try std.testing.expectEqual(@as(usize, 0), (try set.ligatureCarets(0, no_table.glyphs[0].id, .left_to_right, &positions)).len);
    try std.testing.expectEqual(before, positions);
    const rtl = try set.shape(buffer, .{ .codepoints = &.{ 0x5d0, 0x5d1 }, .clusters = &.{ 0, 2 } }, &glyphs);
    try std.testing.expectEqual(@as(usize, 1), rtl.glyphs.len);
    try std.testing.expectEqualSlices(i32, &.{410}, try set.ligatureCarets(0, rtl.glyphs[0].id, .right_to_left, &positions));
}

test "detailed shape admission preserves both caller arrays on refusal" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.caret_font,
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 8);
    defer buffer.deinit();
    const glyph: text.Glyph = .{ .id = 7, .cluster = 8, .x_advance = -9, .y_advance = -10, .x_offset = -11, .y_offset = -12 };
    const span: text.ClusterSpan = .{ .scalar_start = 80, .scalar_after = 81, .glyph_start = 90, .glyph_after = 91 };
    var glyphs: [8]text.Glyph = @splat(glyph);
    var spans: [8]text.ClusterSpan = @splat(span);
    const input: text.Text = .{ .codepoints = &.{ 'e', ' ', 'f' }, .clusters = &.{ 0, 1, 2 } };
    try std.testing.expectError(error.InsufficientClusters, set.shapeDetailed(buffer, input, null, &glyphs, spans[0..2]));
    try std.testing.expectError(error.InsufficientGlyphs, set.shapeDetailed(buffer, input, null, glyphs[0..2], &spans));
    try std.testing.expectError(error.InvalidText, set.shapeDetailed(buffer, .{ .codepoints = &.{0xd800}, .clusters = &.{0} }, null, &glyphs, &spans));
    try std.testing.expectError(error.MissingGlyph, set.shapeDetailed(buffer, .{ .codepoints = &.{0x10ffff}, .clusters = &.{0} }, null, &glyphs, &spans));
    try std.testing.expectEqual(@as([8]text.Glyph, @splat(glyph)), glyphs);
    try std.testing.expectEqual(@as([8]text.ClusterSpan, @splat(span)), spans);
    const result = try set.shapeDetailed(buffer, input, null, &glyphs, &spans);
    try std.testing.expectEqual(@as(usize, 3), result.spans.len);
    try std.testing.expectEqual(span, spans[3]);
    try std.testing.expectEqual(glyph, glyphs[3]);
}

test "detailed shape refuses aliased output before writing either array" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.caret_font,
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 8);
    defer buffer.deinit();
    var glyphs: [8]text.Glyph = @splat(.{ .id = 7, .cluster = 8, .x_advance = -9, .y_advance = -10, .x_offset = -11, .y_offset = -12 });
    const prior = glyphs;
    const bytes = std.mem.sliceAsBytes(&glyphs);
    // The struct fields have u32 alignment. Two views intentionally
    // name the same bytes; the API must reject before using either.
    const spans = std.mem.bytesAsSlice(text.ClusterSpan, bytes);
    try std.testing.expectError(error.AliasedStorage, set.shapeDetailed(buffer, .{
        .codepoints = &.{'e'},
        .clusters = &.{0},
    }, null, &glyphs, spans));
    try std.testing.expectEqual(prior, glyphs);
}

test "detailed shaping retains ordered fallback and one-glyph selection" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{ fonts.decomposed_colour_font, fonts.colour_font },
        .size = .{ .pixels = 20 },
    });
    defer set.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 16);
    defer buffer.deinit();
    var glyphs: [16]text.Glyph = undefined;
    var spans: [16]text.ClusterSpan = undefined;
    const input: text.Text = .{ .codepoints = &.{ 0x1f469, 0x200d, 0x1f4bb }, .clusters = &.{ 5, 5, 5 }, .single_glyph = true };
    const result = try set.shapeDetailed(buffer, input, null, &glyphs, &spans);
    try std.testing.expectEqual(@as(u8, 2), result.run.face_index);
    try std.testing.expectEqual(@as(usize, 1), result.run.glyphs.len);
    try std.testing.expectEqualSlices(text.ClusterSpan, &.{
        .{ .scalar_start = 0, .scalar_after = 3, .glyph_start = 0, .glyph_after = 1 },
    }, result.spans);
}

test "contextual shaping preserves item-relative spans and caller source identities" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 16);
    defer buffer.deinit();
    const input: text.Text = .{ .codepoints = &.{ 'e', ' ', 'f', 'f', 'i', ' ', 'e' }, .clusters = &.{ 111, 37, 42, 9, 7, 19, 3 } };
    var glyphs: [16]text.Glyph = undefined;
    var spans: [16]text.ClusterSpan = undefined;
    const result = try font.shapeItem(buffer, input, .{ .start = 2, .end = 5, .face_index = 0, .script = "Latn".*, .direction = .left_to_right }, &glyphs, &spans);
    try std.testing.expectEqual(@as(usize, 1), result.run.glyphs.len);
    try std.testing.expectEqual(@as(u32, 42), result.run.glyphs[0].cluster);
    try std.testing.expectEqualSlices(text.ClusterSpan, &.{.{ .scalar_start = 0, .scalar_after = 3, .glyph_start = 0, .glyph_after = 1 }}, result.spans);
    try std.testing.expectEqual(@as(i32, 1536), result.run.glyphs[0].x_advance);
    const rtl_input: text.Text = .{ .codepoints = &.{ 'e', ' ', 0x5d0, 0x5d1, ' ', 'e' }, .clusters = &.{ 91, 81, 71, 61, 51, 41 } };
    const rtl = try font.shapeItem(buffer, rtl_input, .{ .start = 2, .end = 4, .face_index = 0, .script = "Hebr".*, .direction = .right_to_left }, &glyphs, &spans);
    try std.testing.expectEqual(.right_to_left, rtl.direction);
    try std.testing.expectEqual(@as(usize, 1), rtl.run.glyphs.len);
    try std.testing.expectEqual(@as(u32, 71), rtl.run.glyphs[0].cluster);
    try std.testing.expectEqualSlices(text.ClusterSpan, &.{.{ .scalar_start = 0, .scalar_after = 2, .glyph_start = 0, .glyph_after = 1 }}, rtl.spans);
    // A following ordinary shape must not inherit explicit script or
    // direction, paragraph context, language or buffer flags.
    const ordinary = try font.shape(buffer, .{ .codepoints = &.{ 'f', 'f', 'i' }, .clusters = &.{ 0, 1, 2 } }, &glyphs);
    try std.testing.expectEqual(@as(usize, 1), ordinary.glyphs.len);
    try std.testing.expectEqual(@as(i32, 1536), ordinary.glyphs[0].x_advance);
}

test "explicit item refusal is atomic and never silently changes selected face" {
    const font = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.caret_font, .fallbacks = &.{fonts.primary_font}, .size = .{ .pixels = 20 } });
    defer font.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 8);
    defer buffer.deinit();
    const sentinel: text.Glyph = .{ .id = 1, .cluster = 2, .x_advance = 3, .y_advance = 4, .x_offset = 5, .y_offset = 6 };
    const marker: text.ClusterSpan = .{ .scalar_start = 7, .scalar_after = 8, .glyph_start = 9, .glyph_after = 10 };
    var glyphs: [8]text.Glyph = @splat(sentinel);
    var spans: [8]text.ClusterSpan = @splat(marker);
    const input: text.Text = .{ .codepoints = &.{ 'e', 0x3bb, 'e' }, .clusters = &.{ 0, 1, 3 } };
    var item: text.Item = .{ .start = 1, .end = 2, .face_index = 0, .script = "Grek".*, .direction = .left_to_right };
    try std.testing.expectError(error.MissingGlyph, font.shapeItem(buffer, input, item, &glyphs, &spans));
    item.face_index = 2;
    try std.testing.expectError(error.InvalidFace, font.shapeItem(buffer, input, item, &glyphs, &spans));
    item.face_index = 1;
    item.script = "1234".*;
    try std.testing.expectError(error.InvalidScript, font.shapeItem(buffer, input, item, &glyphs, &spans));
    item.script = "Grek".*;
    item.end = 4;
    try std.testing.expectError(error.InvalidItem, font.shapeItem(buffer, input, item, &glyphs, &spans));
    item.end = 2;
    try std.testing.expectError(error.InsufficientGlyphs, font.shapeItem(buffer, input, item, glyphs[0..0], &spans));
    try std.testing.expectError(error.InsufficientClusters, font.shapeItem(buffer, input, item, &glyphs, spans[0..0]));
    const invalid: text.Text = .{ .codepoints = &.{ 0xd800, 0x3bb, 'e' }, .clusters = input.clusters };
    try std.testing.expectError(error.InvalidText, font.shapeItem(buffer, invalid, item, &glyphs, &spans));
    try std.testing.expectEqual(@as([8]text.Glyph, @splat(sentinel)), glyphs);
    try std.testing.expectEqual(@as([8]text.ClusterSpan, @splat(marker)), spans);
    const good = try font.shapeItem(buffer, input, item, &glyphs, &spans);
    try std.testing.expectEqual(@as(u8, 1), good.run.face_index);
    try std.testing.expectEqual(@as(u32, 1), good.run.glyphs[0].cluster);
}

test "explicit contextual item shaping preserves Arabic joining across distinct fallback faces" {
    const full = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.item_full_font, .size = .{ .pixels = 20 } });
    defer full.deinit();
    const split = try text.FontSet.init(std.testing.allocator, .{ .primary = fonts.item_beh_font, .fallbacks = &.{fonts.item_teh_font}, .size = .{ .pixels = 20 } });
    defer split.deinit();
    const buffer = try text.ShapeBuffer.init(std.testing.allocator, 16);
    defer buffer.deinit();
    const cp = [_]u32{ 0x628, 0x62a, 0x628 };
    const labels = [_]u32{ 11, 22, 33 };
    const input: text.Text = .{ .codepoints = &cp, .clusters = &labels };
    var whole_glyphs: [16]text.Glyph = undefined;
    var whole_spans: [16]text.ClusterSpan = undefined;
    const whole = try full.shapeItem(buffer, input, .{ .start = 0, .end = 3, .face_index = 0, .script = "Arab".*, .direction = .right_to_left }, &whole_glyphs, &whole_spans);
    try std.testing.expectEqual(@as(usize, 3), whole.run.glyphs.len);
    try std.testing.expectEqual(@as(?u8, null), try split.faceFor(&cp));
    var glyphs: [8]text.Glyph = undefined;
    var spans: [8]text.ClusterSpan = undefined;
    for (0..cp.len) |index| {
        const face = (try split.faceFor(cp[index..][0..1])).?;
        try std.testing.expectEqual(@as(u8, @intCast(index % 2)), face);
        const item: text.Item = .{ .start = @intCast(index), .end = @intCast(index + 1), .face_index = face, .script = "Arab".*, .direction = .right_to_left };
        const joined = try split.shapeItem(buffer, input, item, &glyphs, &spans);
        try std.testing.expectEqual(@as(usize, 1), joined.run.glyphs.len);
        const actual = joined.run.glyphs[0];
        // All three original fixtures have identical glyph order,
        // outlines and metrics; only cmap coverage differs.
        try std.testing.expectEqual(whole.run.glyphs[cp.len - 1 - index], actual);
        try std.testing.expectEqualSlices(text.ClusterSpan, &.{.{ .scalar_start = 0, .scalar_after = 1, .glyph_start = 0, .glyph_after = 1 }}, joined.spans);
        const isolated = try split.shapeItem(buffer, .{ .codepoints = cp[index..][0..1], .clusters = labels[index..][0..1] }, .{
            .start = 0,
            .end = 1,
            .face_index = face,
            .script = "Arab".*,
            .direction = .right_to_left,
        }, &glyphs, &spans);
        try std.testing.expect(actual.id != isolated.run.glyphs[0].id);
        std.debug.print("ITEM_JOIN logical={d} face={d} joined={d} isolated={d}\n", .{ index, face, actual.id, isolated.run.glyphs[0].id });
    }
}

test "explicit face coverage distinguishes exact nominal and absent variants" {
    const set = try text.FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.symbol_font},
        .size = .{ .pixels = 16 },
    });
    defer set.deinit();
    try std.testing.expectEqual(.exact, try set.faceCoverage(0, &.{'0'}));
    try std.testing.expectEqual(.nominal_variant, try set.faceCoverage(0, &.{ '0', 0xfe00 }));
    try std.testing.expectEqual(.exact, try set.faceCoverage(1, &.{ '0', 0xfe00 }));
    try std.testing.expectEqual(.absent, try set.faceCoverage(0, &.{0x10ffff}));
    try std.testing.expectEqual(.absent, try set.faceCoverage(0, &.{0xfe00}));
    try std.testing.expectError(error.InvalidFace, set.faceCoverage(2, &.{'0'}));
    try std.testing.expectError(error.InvalidText, set.faceCoverage(0, &.{0xd800}));
    try std.testing.expectEqual(@as(?u8, 1), try set.faceFor(&.{ '0', 0xfe00 }));
}
