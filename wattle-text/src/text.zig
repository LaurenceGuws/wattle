//! Public boundary for bounded reusable text production.
//!
//! Font loading/shaping/rasterization and caller-sized generated glyphs
//! share one owner; presentation, layout, clipping, caches, and backend resources do not.

const std = @import("std");
const font = @import("font.zig");

/// Owns caller-sized generated glyph classification and alpha rasterization.
pub const generated = @import("generated.zig");

/// Bounds fallback sources supplied by one construction config.
pub const max_fallbacks = font.max_fallbacks;
/// Bounds each copied font path before external library access.
pub const max_font_path_bytes = font.max_font_path_bytes;
/// Bounds each owned in-memory font before any copy or library access.
pub const max_font_bytes = font.max_font_bytes;
/// Bounds aggregate copied font data in one in-memory font set.
pub const max_font_set_bytes = font.max_font_set_bytes;
/// Bounds one shaping call before external library ingestion.
pub const max_codepoints = font.max_codepoints;
/// Bounds one HarfBuzz result before allocation.
pub const max_glyphs = font.max_glyphs;
/// Bounds one owned glyph alpha mask.
pub const max_raster_bytes = font.max_raster_bytes;

/// Names construction failures before a complete font set exists.
pub const InitError = font.InitError;
/// Names failures while shaping one borrowed Unicode sequence.
pub const ShapeError = font.ShapeError;
/// Names caller-buffer initialization failures, including allocation failure.
pub const ShapeBufferInitError = font.ShapeBufferInitError || error{OutOfMemory};
/// Names failures while producing one owned glyph alpha mask.
pub const RasterError = font.RasterError;
/// Names failures while resolving one Unicode scalar to one configured face.
pub const GlyphLookupError = font.GlyphLookupError;

/// Preserves one canonical point-size and DPI construction identity.
pub const PointSize = font.PointSize;
/// Selects exact pixel sizing or point sizing at an integer DPI.
pub const Size = font.Size;
/// Borrows bounded font paths and one exact FreeType size during construction.
pub const Config = font.Config;
/// One borrowed on-demand font file and collection face index.
pub const FallbackFile = font.FallbackFile;
/// Names optional FreeType face admission failures.
pub const AppendError = font.AppendError;
/// Borrows font bytes only during construction; successful owners retain independent copies.
pub const MemoryConfig = font.MemoryConfig;
/// Describes validated nonzero font-derived text geometry.
pub const Metrics = font.Metrics;
/// Borrows a bounded Unicode scalar sequence and its source-cluster identities.
pub const Text = font.Text;
/// Records one exact HarfBuzz glyph, source cluster, and 26.6 position.
pub const Glyph = font.Glyph;
/// Borrows caller storage containing one complete bounded shaping result.
pub const Run = font.Run;
/// Horizontal segment direction.
pub const Direction = font.Direction;
/// Explicit contextual shaping item over caller scalar indices.
pub const Item = font.Item;
/// Coverage quality of one selected face.
pub const FaceCoverage = font.FaceCoverage;
/// Explicit item shaping failures.
pub const ItemShapeError = font.ItemShapeError;

/// Monotone cluster interval over logical scalars and output glyphs.
pub const ClusterSpan = font.ClusterSpan;
/// Complete borrowed single-segment detailed shaping result.
pub const DetailedRun = font.DetailedRun;
/// Atomic detailed-shaping refusal reasons.
pub const DetailedShapeError = font.DetailedShapeError;
/// Font ligature-caret query refusal reasons.
pub const CaretError = font.CaretError;
/// Maximum admitted caret list per glyph.
pub const max_ligature_carets = font.max_ligature_carets;

/// Owns one bounded tightly packed glyph alpha mask and validated baseline placement.
pub const Raster = font.Raster;
/// Names tightly packed glyph pixel formats.
pub const RasterFormat = font.RasterFormat;
/// Owns either an alpha mask or straight RGBA intrinsic-colour glyph.
pub const GlyphRaster = font.GlyphRaster;

const FontOwner = struct {
    value: font.FontSet,
};

/// Opaque owner of one ordered font/fallback set.
// zig-audit: acknowledge opaque_type
// reason: This handle intentionally hides its backing owner layout so callers can use only the bounded public lifetime/API.
pub const FontSet = opaque {
    /// Copies the config and transactionally opens all font state.
    pub fn init(allocator: std.mem.Allocator, config: Config) InitError!*FontSet {
        try font.validateConfig(config);
        const owner = allocator.create(FontOwner) catch return error.OutOfMemory;
        errdefer allocator.destroy(owner);
        owner.* = .{ .value = try font.FontSet.init(allocator, config) };
        // zig-audit: acknowledge ptr_cast
        // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
        return @ptrCast(owner);
    }

    /// Opens the immutable compile-time primary without copying it. Runtime
    /// fallback bytes are copied, and all face state remains independently owned.
    pub fn initEmbedded(allocator: std.mem.Allocator, comptime primary: []const u8, fallbacks: []const []const u8, size: Size) InitError!*FontSet {
        try font.validateMemoryConfig(.{ .primary = primary, .fallbacks = fallbacks, .size = size });
        const owner = allocator.create(FontOwner) catch return error.OutOfMemory;
        errdefer allocator.destroy(owner);
        owner.* = .{ .value = try font.FontSet.initEmbedded(allocator, primary, fallbacks, size) };
        // zig-audit: acknowledge ptr_cast
        // reason: Return the opaque handle to the allocated FontOwner.
        return @ptrCast(owner);
    }

    /// Copies bounded font bytes into this owner. Caller buffers may be
    /// released or overwritten as soon as construction returns.
    pub fn initMemory(allocator: std.mem.Allocator, config: MemoryConfig) InitError!*FontSet {
        try font.validateMemoryConfig(config);
        const owner = allocator.create(FontOwner) catch return error.OutOfMemory;
        errdefer allocator.destroy(owner);
        owner.* = .{ .value = try font.FontSet.initMemory(allocator, config) };
        // zig-audit: acknowledge ptr_cast
        // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
        return @ptrCast(owner);
    }

    /// Releases every FreeType face/library and the opaque owner exactly once.
    pub fn deinit(self: *FontSet) void {
        const owner = fontOwner(self);
        const allocator = owner.value.allocator;
        owner.value.deinit();
        allocator.destroy(owner);
    }

    /// Copies the validated metrics for this configured font set.
    pub fn metrics(self: *const FontSet) Metrics {
        return fontOwnerConst(self).value.metrics;
    }

    /// Adds a supporting fallback without relocating existing face indices.
    /// Unsupported, repeated, or over-limit candidates do not change this owner.
    pub fn appendFallback(self: *FontSet, source: FallbackFile, codepoints: []const u32) AppendError!bool {
        return fontOwner(self).value.appendFallback(source, codepoints);
    }

    /// Shapes one validated sequence into caller-owned glyph storage.
    pub fn shape(
        self: *FontSet,
        buffer: *ShapeBuffer,
        text: Text,
        glyph_storage: []Glyph,
    ) ShapeError!Run {
        return fontOwner(self).value.shape(
            &shapeOwner(buffer).value,
            text,
            glyph_storage,
        );
    }

    /// Shape one horizontal segment with direction and scalar spans, into
    /// disjoint caller-owned arrays. Null direction uses HarfBuzz's guess.
    /// This does not perform bidi itemization or Unicode grapheme breaking.
    pub fn shapeDetailed(
        self: *FontSet,
        buffer: *ShapeBuffer,
        value: Text,
        direction: ?Direction,
        glyph_storage: []Glyph,
        span_storage: []ClusterSpan,
    ) DetailedShapeError!DetailedRun {
        return fontOwner(self).value.shapeDetailed(&shapeOwner(buffer).value, value, direction, glyph_storage, span_storage);
    }

    /// Shape the requested face/script/range with surrounding scalar
    /// context. Returned cluster spans are item-relative, glyph labels
    /// preserve the full input identities. No automatic face substitution.
    pub fn shapeItem(self: *FontSet, buffer: *ShapeBuffer, context: Text, item: Item, glyph_storage: []Glyph, span_storage: []ClusterSpan) ItemShapeError!DetailedRun {
        return fontOwner(self).value.shapeItem(&shapeOwner(buffer).value, context, item, glyph_storage, span_storage);
    }

    /// Nominal configured glyph advance before shaping adjustments.
    pub fn glyphHorizontalAdvance(self: *FontSet, face_index: u8, glyph_id: u32) CaretError!i32 {
        return fontOwner(self).value.glyphHorizontalAdvance(face_index, glyph_id);
    }

    /// Borrow the written prefix of original font ligature-caret positions.
    /// Values are unshaped, scaled 26.6 coordinates; an empty slice is an
    /// explicit absence, and failures preserve the caller's storage.
    pub fn ligatureCarets(self: *FontSet, face_index: u8, glyph_id: u32, direction: Direction, storage: []i32) CaretError![]const i32 {
        return fontOwner(self).value.ligatureCarets(face_index, glyph_id, direction, storage);
    }

    /// Prefers exact whole-sequence variants, then nominal bases for unsupported selectors.
    pub fn faceFor(
        self: *FontSet,
        codepoints: []const u32,
    ) error{ InvalidText, TextTooLong }!?u8 {
        return fontOwner(self).value.faceFor(codepoints);
    }

    /// Query exact or nominal-variant coverage on a specific face.
    /// No face selection, allocation or font-owner mutation occurs.
    pub fn faceCoverage(self: *FontSet, face_index: u8, codepoints: []const u32) error{ InvalidFace, InvalidText, TextTooLong }!FaceCoverage {
        return fontOwner(self).value.faceCoverage(face_index, codepoints);
    }

    /// Returns the selected face's exact glyph identity for one scalar.
    pub fn glyphForCodepoint(
        self: *FontSet,
        face_index: u8,
        codepoint: u21,
    ) GlyphLookupError!u32 {
        return fontOwner(self).value.glyphForCodepoint(face_index, codepoint);
    }

    /// Rasterizes one glyph at the configured size with natural bearings.
    pub fn rasterize(
        self: *FontSet,
        allocator: std.mem.Allocator,
        face_index: u8,
        glyph_id: u32,
    ) RasterError!Raster {
        return fontOwner(self).value.rasterize(
            allocator,
            face_index,
            glyph_id,
        );
    }
    /// Preserves intrinsic font colour when available; ordinary glyphs remain alpha.
    pub fn rasterizeGlyph(
        self: *FontSet,
        allocator: std.mem.Allocator,
        face_index: u8,
        glyph_id: u32,
    ) RasterError!GlyphRaster {
        return fontOwner(self).value.rasterizeGlyph(allocator, face_index, glyph_id);
    }
    /// Re-rasterizes substantial outline overflow to a caller-owned ink width.
    /// Natural alpha rasterization and the FontSet's configured size stay intact.
    pub fn rasterizeGlyphFitted(
        self: *FontSet,
        allocator: std.mem.Allocator,
        face_index: u8,
        glyph_id: u32,
        maximum_width: u16,
        tolerated_overflow: u16,
    ) RasterError!GlyphRaster {
        return fontOwner(self).value.rasterizeGlyphFitted(allocator, face_index, glyph_id, maximum_width, tolerated_overflow);
    }
};

const ShapeOwner = struct {
    allocator: std.mem.Allocator,
    value: font.ShapeBuffer,
};

/// Opaque owner of one bounded reusable shaping buffer.
// zig-audit: acknowledge opaque_type
// reason: This handle intentionally hides its backing owner layout so callers can use only the bounded public lifetime/API.
pub const ShapeBuffer = opaque {
    /// Allocates one opaque owner and preallocates shaping capacity.
    pub fn init(
        allocator: std.mem.Allocator,
        capacity: u32,
    ) ShapeBufferInitError!*ShapeBuffer {
        if (capacity == 0 or capacity > max_glyphs) return error.InvalidCapacity;
        const owner = allocator.create(ShapeOwner) catch return error.OutOfMemory;
        errdefer allocator.destroy(owner);
        owner.* = .{
            .allocator = allocator,
            .value = try font.ShapeBuffer.init(capacity),
        };
        // zig-audit: acknowledge ptr_cast
        // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
        return @ptrCast(owner);
    }

    /// Releases shaping storage and the opaque owner exactly once.
    pub fn deinit(self: *ShapeBuffer) void {
        const owner = shapeOwner(self);
        const allocator = owner.allocator;
        owner.value.deinit();
        allocator.destroy(owner);
    }
};

fn fontOwner(value: *FontSet) *FontOwner {
    // zig-audit: acknowledge ptr_cast
    // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
    // zig-audit: acknowledge align_cast
    // reason: The originating allocation/ABI preserves this type alignment; the cast asserts that invariant before recovering the concrete view.
    return @ptrCast(@alignCast(value));
}

fn fontOwnerConst(value: *const FontSet) *const FontOwner {
    // zig-audit: acknowledge ptr_cast
    // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
    // zig-audit: acknowledge align_cast
    // reason: The originating allocation/ABI preserves this type alignment; the cast asserts that invariant before recovering the concrete view.
    return @ptrCast(@alignCast(value));
}

fn shapeOwner(value: *ShapeBuffer) *ShapeOwner {
    // zig-audit: acknowledge ptr_cast
    // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
    // zig-audit: acknowledge align_cast
    // reason: The originating allocation/ABI preserves this type alignment; the cast asserts that invariant before recovering the concrete view.
    return @ptrCast(@alignCast(value));
}
