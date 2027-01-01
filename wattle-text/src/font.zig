//! Owns reusable font loading, metrics, shaping, and alpha rasterization.

const std = @import("std");

const c = @import("font_abi");

// Public bounds, failures, and owned text values.

/// Bounds fallback sources supplied by one construction config.
pub const max_fallbacks: u8 = 24;
/// Bounds each copied font path to 4,096 bytes before external library access.
pub const max_font_path_bytes: usize = 4_096;
/// Bounds each in-memory font before any copy or library access.
pub const max_font_bytes: usize = 32 * 1024 * 1024;
/// Bounds aggregate font data in one in-memory font set.
pub const max_font_set_bytes: usize = 64 * 1024 * 1024;
/// Bounds one shaping call before external library ingestion.
pub const max_codepoints: u32 = 65_536;
/// Bounds one HarfBuzz result before allocation.
pub const max_glyphs: u32 = 65_536;
/// Bounds one owned alpha mask to sixteen MiB.
pub const max_raster_bytes: usize = 16 * 1024 * 1024;
// Four bytes per output pixel allow ordinary row padding while keeping
// the external bitmap finite before its pointer becomes a slice.
const max_source_bitmap_bytes: usize = max_raster_bytes * 4;
const PixelMode = @TypeOf(@as(c.FT_Bitmap, undefined).pixel_mode);

/// Names construction failures before a complete font set exists.
pub const InitError = error{
    OutOfMemory,
    InvalidConfig,
    FreeTypeInit,
    FontOpen,
    UnicodeCharmap,
    FontSize,
    HarfBuzzFont,
    InvalidMetrics,
};

/// Names failures while shaping one borrowed Unicode sequence.
pub const ShapeError = error{
    InvalidText,
    TextTooLong,
    GlyphLimit,
    InsufficientShapeBuffer,
    InsufficientGlyphs,
    HarfBuzzBuffer,
    InvalidShapeResult,
    InvalidGlyphIdentity,
    MissingGlyph,
};

/// Names invalid or unavailable reusable shaping storage.
pub const ShapeBufferInitError = error{ InvalidCapacity, HarfBuzzBuffer };

/// Names failures while producing one owned glyph alpha mask.
pub const RasterError = error{
    OutOfMemory,
    InvalidRaster,
    GlyphLoad,
    GlyphRender,
    UnsupportedPixelMode,
    RasterTooLarge,
    InvalidBitmap,
    InvalidPlacement,
};

/// Names failures while resolving one Unicode scalar to one configured face.
pub const GlyphLookupError = error{ InvalidFace, MissingGlyph };

/// Preserves one canonical point-size and DPI construction identity.
pub const PointSize = struct {
    points: f64,
    dpi_x: u32,
    dpi_y: u32,

    /// Validates every canonical and derived FreeType/metric input.
    pub fn validate(self: PointSize) error{InvalidConfig}!void {
        const height_26_6 = try pointHeight26Dot6(self);
        const dpi_x = try dpiArgument(self.dpi_x);
        const dpi_y = try dpiArgument(self.dpi_y);
        const nominal_height = try pointNominalPixelHeight(height_26_6, dpi_y);
        std.debug.assert(height_26_6 > 0);
        std.debug.assert(dpi_x > 0);
        std.debug.assert(nominal_height > 0);
    }
};

/// Selects either exact pixel sizing or point sizing at an integer DPI.
pub const Size = union(enum) {
    pixels: u16,
    points: PointSize,
};

/// Borrows one bounded NUL-free primary path, up to 24 bounded NUL-free
/// fallback paths, and one exact FreeType size during construction.
pub const Config = struct {
    /// Borrows the required primary font path for construction only.
    primary: []const u8,
    /// Borrows ordered fallback font paths for construction only.
    fallbacks: []const []const u8 = &.{},
    /// Selects exact pixel sizing or point/DPI sizing.
    size: Size,
};

/// Identifies one on-demand file face, including its index inside a collection.
/// The caller lends the path until admission returns; the font owner copies it.
pub const FallbackFile = struct {
    path: []const u8,
    collection_index: u32 = 0,
};

/// A failed optional face admission leaves the existing ordered face set intact.
pub const AppendError = InitError || error{ InvalidText, TextTooLong };

/// Borrows font bytes only during construction. A successful FontSet owns
/// independent copies, retained until the corresponding FreeType faces close.
pub const MemoryConfig = struct {
    /// Required primary font data, bounded by max_font_bytes.
    primary: []const u8,
    /// Ordered fallback data, bounded in count and aggregate copied bytes.
    fallbacks: []const []const u8 = &.{},
    /// Selects exact pixel sizing or point/DPI sizing.
    size: Size,
};

/// Describes validated nonzero font-derived text geometry. Decoration lines
/// use font metrics when valid and bounded configured fallbacks otherwise.
pub const Metrics = struct {
    /// Reports the nonzero nominal horizontal advance in pixels.
    advance_width: u16,
    /// Reports the nonzero nominal line height in pixels.
    line_height: u16,
    /// Locates the baseline from the line's top edge.
    baseline: u16,
    /// Locates the underline from the line's top edge.
    underline_y: u16,
    /// Reports the nonzero underline thickness.
    underline_height: u16,
    /// Locates the strike line from the line's top edge.
    strike_y: u16,
    /// Reports the nonzero strike-line thickness.
    strike_height: u16,
};

/// Borrows 1..65,536 valid Unicode scalars and one source-cluster identifier
/// per scalar.
pub const Text = struct {
    /// Borrows valid Unicode scalar values for the shaping call.
    codepoints: []const u32,
    /// Borrows one caller-owned source identity per codepoint.
    clusters: []const u32,
    /// Requires one glyph after shaping and removal of default-ignorable
    /// controls; search the configured faces before reporting absence.
    single_glyph: bool = false,
};

/// Records one exact HarfBuzz glyph, source cluster, and 26.6 position.
pub const Glyph = struct {
    /// Identifies the selected FreeType face glyph.
    id: u32,
    /// Retains the caller's source identity for this glyph.
    cluster: u32,
    /// Reports horizontal pen movement in FreeType 26.6 units.
    x_advance: i32,
    /// Reports vertical pen movement in FreeType 26.6 units.
    y_advance: i32,
    /// Reports horizontal placement offset in FreeType 26.6 units.
    x_offset: i32,
    /// Reports vertical placement offset in FreeType 26.6 units.
    y_offset: i32,
};

/// Owns one bounded reusable HarfBuzz buffer for synchronous shaping.
pub const ShapeBuffer = struct {
    /// Owns the nonempty HarfBuzz buffer until `deinit`.
    handle: *c.hb_buffer_t,
    /// Bounds accepted input scalars and retained shaping output.
    capacity: u32,

    /// Requests storage once for up to `capacity` shaped glyphs.
    /// HarfBuzz owns its internal allocation behavior; the library rejects
    /// input or output beyond this accepted ceiling.
    pub fn init(capacity: u32) ShapeBufferInitError!ShapeBuffer {
        if (capacity == 0 or capacity > max_glyphs) return error.InvalidCapacity;
        const handle = try createHbBuffer();
        errdefer c.hb_buffer_destroy(handle);
        if (c.hb_buffer_pre_allocate(handle, capacity) == 0)
            return error.HarfBuzzBuffer;
        return .{ .handle = handle, .capacity = capacity };
    }

    /// Releases the sole HarfBuzz buffer and invalidates the owner.
    pub fn deinit(self: *ShapeBuffer) void {
        c.hb_buffer_destroy(self.handle);
        self.* = undefined;
    }
};

/// Borrows caller storage containing one complete bounded shaping result.
pub const Run = struct {
    /// Identifies the primary or ordered fallback face used for the whole run.
    face_index: u8,
    /// Borrows the initialized prefix of caller-owned glyph storage.
    glyphs: []const Glyph,
};

/// Actual horizontal segment direction, or an explicit shaping request.
pub const Direction = enum { left_to_right, right_to_left };

/// Coverage quality of one explicitly selected configured font face.
pub const FaceCoverage = enum { absent, nominal_variant, exact };

/// One caller-itemized horizontal shaping range. The surrounding
/// paragraph remains available as context; only this range emits glyphs.
pub const Item = struct {
    start: u32,
    end: u32,
    face_index: u8,
    script: [4]u8,
    direction: Direction,
};

/// Failures from explicit item shaping, before publishing either array.
pub const ItemShapeError = DetailedShapeError || error{ InvalidItem, InvalidFace, InvalidScript };

/// One HarfBuzz monotone cluster group in output order. Scalar intervals
/// index the input codepoint slice, independently of caller cluster labels.
pub const ClusterSpan = struct {
    scalar_start: u32,
    scalar_after: u32,
    glyph_start: u32,
    glyph_after: u32,
};

/// Detailed single-segment shaping borrows both caller output arrays.
pub const DetailedRun = struct {
    run: Run,
    direction: Direction,
    spans: []const ClusterSpan,
};

/// Detailed output refuses incomplete/nonmonotone horizontal grouping,
/// aliased input/output and insufficient span storage before publication.
pub const DetailedShapeError = ShapeError || error{
    UnsupportedSegment,
    IncompleteClusters,
    InsufficientClusters,
    AliasedStorage,
};

/// Exact ligature-caret query failures.
pub const CaretError = error{
    InvalidFace,
    InvalidGlyphIdentity,
    CaretLimit,
    InsufficientCarets,
    InvalidShapeResult,
};

/// Bound one glyph's queried OpenType GDEF caret list.
pub const max_ligature_carets = 64;

const DetailRequest = struct {
    direction: ?Direction,
    storage: []ClusterSpan,
};

const ItemDetail = struct {
    direction: ?Direction,
    storage: []ClusterSpan,
    context: []const u32,
    start: u32,
    script: c.hb_script_t,
};

fn harfbuzzDirection(direction: Direction) c.hb_direction_t {
    return switch (direction) {
        .left_to_right => c.HB_DIRECTION_LTR,
        .right_to_left => c.HB_DIRECTION_RTL,
    };
}

fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

/// Owns one tightly packed alpha mask of at most sixteen MiB and validated
/// signed placement relative to the baseline.
pub const Raster = struct {
    /// Retains the allocator that owns `pixels`.
    allocator: std.mem.Allocator,
    /// Reports tightly packed mask width in pixels.
    width: u16,
    /// Reports tightly packed mask height in pixels.
    height: u16,
    /// Places the mask left edge relative to the shaped pen.
    left: i16,
    /// Places the mask top edge relative to the text baseline.
    top: i16,
    /// Owns `width × height` alpha bytes.
    pixels: []u8,

    /// Releases the owned alpha mask exactly once.
    pub fn deinit(self: *Raster) void {
        self.allocator.free(self.pixels);
        self.* = undefined;
    }
};

const FontStorage = union(enum) {
    path: [:0]u8,
    memory: []const u8,
    embedded: []const u8,

    fn deinit(self: FontStorage, allocator: std.mem.Allocator) void {
        switch (self) {
            .path => |path| allocator.free(path),
            .memory => |bytes| allocator.free(bytes),
            .embedded => {},
        }
    }
};

/// FreeType colour is converted to straight RGBA; alpha-only callers keep Raster.
pub const RasterFormat = enum { alpha8, rgba8 };
/// Owns one raster with an explicit bytes-per-pixel contract.
pub const GlyphRaster = struct {
    format: RasterFormat,
    raster: Raster,
    /// Releases either format with its originating allocator.
    pub fn deinit(self: *GlyphRaster) void {
        self.raster.deinit();
        self.* = undefined;
    }
};

const RasterScale = struct {
    numerator: u32 = 1,
    denominator: u32 = 1,

    fn fits(self: RasterScale, value: i32) bool {
        const result = @divTrunc(@as(i64, value) * self.numerator, self.denominator);
        return result >= std.math.minInt(i32) and result <= std.math.maxInt(i32);
    }

    fn position(self: RasterScale, value: i32) error{InvalidPlacement}!i32 {
        const result = @divTrunc(@as(i64, value) * self.numerator, self.denominator);
        return std.math.cast(i32, result) orelse error.InvalidPlacement;
    }

    fn extent(self: RasterScale, value: u16) error{RasterTooLarge}!u16 {
        if (value == 0) return 0;
        const result = (@as(u64, value) * self.numerator + self.denominator - 1) / self.denominator;
        return std.math.cast(u16, result) orelse error.RasterTooLarge;
    }
};

const Face = struct {
    storage: FontStorage,
    ft: c.FT_Face,
    hb: *c.hb_font_t,
    scale: RasterScale,
    collection_index: u32,

    fn deinit(self: Face, allocator: std.mem.Allocator) void {
        c.hb_font_destroy(self.hb);
        doneFace(self.ft);
        self.storage.deinit(allocator);
    }
};

fn openFace(library: c.FT_Library, storage: FontStorage, collection_index: u32, size: Size) InitError!Face {
    const index = std.math.cast(c.FT_Long, collection_index) orelse return error.InvalidConfig;
    var ft: c.FT_Face = undefined;
    const opened = switch (storage) {
        .path => |path| c.FT_New_Face(library, path.ptr, index, &ft),
        .memory, .embedded => |bytes| c.FT_New_Memory_Face(library, bytes.ptr, @intCast(bytes.len), index, &ft),
    };
    if (opened != 0) return error.FontOpen;
    errdefer doneFace(ft);
    if (c.FT_Select_Charmap(ft, c.FT_ENCODING_UNICODE) != 0) return error.UnicodeCharmap;
    const scale = try setConfiguredSize(ft, size);
    const hb = try createHbFont(ft);
    return .{ .storage = storage, .ft = ft, .hb = hb, .scale = scale, .collection_index = collection_index };
}

// Font construction, shaping, and rasterization.

/// Owns one FT library and initialized FT/HB faces in fallback order.
/// Each face retains copied sources or the immutable compiled primary.
/// Its mutable FreeType faces support one exclusive caller at a time;
/// methods borrow the owner for the call, and returned values retain no owner
/// state.
pub const FontSet = struct {
    /// Owns all Zig allocations retained by this font set.
    allocator: std.mem.Allocator,
    /// Owns the initialized FreeType library until `deinit`.
    library: c.FT_Library,
    /// Owns initialized FreeType/HarfBuzz faces and their source lifetimes.
    faces: []Face,
    /// The configured cascade precedes faces admitted by on-demand discovery.
    configured_count: usize,
    /// Retains validated font metrics for the configured size.
    metrics: Metrics,
    /// Preserves the exact size for on-demand faces without changing cell geometry.
    size: Size,

    /// Copies and transactionally opens the complete config. Invalid config,
    /// font library initialization, metrics, and allocation failures release all
    /// staged state.
    pub fn init(allocator: std.mem.Allocator, config: Config) InitError!FontSet {
        try validateConfig(config);
        return initSources(.path, allocator, config.primary, config.fallbacks, config.size);
    }

    /// Copies each font before creating its memory-backed FreeType face. Font
    /// faces are destroyed before their byte copies on every cleanup path.
    pub fn initMemory(allocator: std.mem.Allocator, config: MemoryConfig) InitError!FontSet {
        try validateMemoryConfig(config);
        return initSources(.memory, allocator, config.primary, config.fallbacks, config.size);
    }

    /// Borrow the immutable compile-time primary and own copies of runtime
    /// fallback bytes. Each face still owns its configured size and state.
    pub fn initEmbedded(allocator: std.mem.Allocator, comptime primary: []const u8, fallbacks: []const []const u8, size: Size) InitError!FontSet {
        try validateMemoryConfig(.{ .primary = primary, .fallbacks = fallbacks, .size = size });
        // Prove the contents are compile-time known even if the address
        // is known at compile time. Borrow the original compiled storage.
        comptime {
            const bytes: [primary.len]u8 = primary[0..primary.len].*;
            // zig-audit: acknowledge discard
            // reason: The array value proves the font contents are compile-time known without emitting a second runtime asset.
            _ = bytes;
        }
        return initSources(.embedded, allocator, primary, fallbacks, size);
    }

    const SourceKind = enum { path, memory, embedded };

    fn initSources(
        comptime source_kind: SourceKind,
        allocator: std.mem.Allocator,
        primary: []const u8,
        fallbacks: []const []const u8,
        size: Size,
    ) InitError!FontSet {
        var library: c.FT_Library = undefined;
        if (c.FT_Init_FreeType(&library) != 0) return error.FreeTypeInit;
        errdefer doneLibrary(library);

        const count = fallbacks.len + 1;
        const faces = allocator.alloc(Face, count) catch return error.OutOfMemory;
        errdefer allocator.free(faces);
        var loaded: usize = 0;
        errdefer {
            for (faces[0..loaded]) |face| face.deinit(allocator);
        }

        while (loaded < count) : (loaded += 1) {
            const source = if (loaded == 0) primary else fallbacks[loaded - 1];
            const storage: FontStorage = if (source_kind == .path)
                .{ .path = allocator.dupeSentinel(u8, source, 0) catch return error.OutOfMemory }
            else if (source_kind == .embedded and loaded == 0)
                .{ .embedded = source }
            else
                .{ .memory = allocator.dupe(u8, source) catch return error.OutOfMemory };
            errdefer storage.deinit(allocator);
            faces[loaded] = try openFace(library, storage, 0, size);
        }

        const nominal_height_px = try nominalPixelHeight(size);
        const metrics = try metricsFromFace(faces[0].ft, nominal_height_px);
        return .{
            .allocator = allocator,
            .library = library,
            .faces = faces,
            .configured_count = count,
            .metrics = metrics,
            .size = size,
        };
    }

    /// Tries one file only after a missing sequence has been observed.
    /// Keeps FreeType face indices stable; an unsupported, repeated, or over-limit
    /// source is not retained. Admission does not change terminal metrics.
    pub fn appendFallback(self: *FontSet, source: FallbackFile, codepoints: []const u32) AppendError!bool {
        try validateCodepoints(codepoints);
        try validatePath(source.path);
        if (self.faces.len >= @as(usize, max_fallbacks) + 1) return false;
        for (self.faces) |face| switch (face.storage) {
            .path => |path| if (face.collection_index == source.collection_index and
                std.mem.eql(u8, path, source.path)) return false,
            .memory, .embedded => {},
        };
        const storage: FontStorage = .{ .path = self.allocator.dupeSentinel(u8, source.path, 0) catch return error.OutOfMemory };
        errdefer storage.deinit(self.allocator);
        const face = try openFace(self.library, storage, source.collection_index, self.size);
        var retained = false;
        defer if (!retained) {
            c.hb_font_destroy(face.hb);
            doneFace(face.ft);
        };
        // The borrowed storage is released by errdefer on errors; unsupported
        // sources complete normally and must release it explicitly.
        if (!faceSupportsSequence(face.hb, codepoints, false) and
            !faceSupportsSequence(face.hb, codepoints, true))
        {
            storage.deinit(self.allocator);
            return false;
        }
        const enlarged = self.allocator.realloc(self.faces, self.faces.len + 1) catch return error.OutOfMemory;
        self.faces = enlarged;
        self.faces[self.faces.len - 1] = face;
        retained = true;
        return true;
    }

    /// Exclusively releases every HB font, FT face, copied source, and FT
    /// library after all method borrows end. Independent runs and rasters may
    /// outlive this owner.
    pub fn deinit(self: *FontSet) void {
        for (self.faces) |face| face.deinit(self.allocator);
        self.allocator.free(self.faces);
        doneLibrary(self.library);
        self.* = undefined;
    }

    /// Exclusively borrows the FreeType faces to shape one validated sequence
    /// with exact whole-sequence variants preferred over nominal base fallback.
    /// The returned run borrows the
    /// initialized prefix of `glyph_storage`; insufficient storage leaves that
    /// destination unchanged.
    pub fn shape(
        self: *FontSet,
        buffer: *ShapeBuffer,
        text: Text,
        glyph_storage: []Glyph,
    ) ShapeError!Run {
        return self.shapeImpl(false, buffer, text, glyph_storage, {});
    }

    /// Shape a single horizontal segment and return exact shaping direction
    /// and monotone cluster intervals. Caller labels need not be unique.
    /// This is not itemization, grapheme segmentation or bidi layout.
    pub fn shapeDetailed(
        self: *FontSet,
        buffer: *ShapeBuffer,
        text: Text,
        direction: ?Direction,
        glyph_storage: []Glyph,
        span_storage: []ClusterSpan,
    ) DetailedShapeError!DetailedRun {
        return self.shapeImpl(true, buffer, text, glyph_storage, .{ .direction = direction, .storage = span_storage });
    }

    /// Shape an explicit face, script and scalar range, with the full
    /// supplied context. Glyph labels stay caller-defined; span scalar
    /// indices are relative to the item start. No implicit face retry.
    pub fn shapeItem(self: *FontSet, buffer: *ShapeBuffer, context: Text, item: Item, glyph_storage: []Glyph, span_storage: []ClusterSpan) ItemShapeError!DetailedRun {
        try validateText(context);
        if (context.single_glyph or item.start >= item.end or item.end > context.codepoints.len) return error.InvalidItem;
        if (item.face_index >= self.faces.len) return error.InvalidFace;
        if (!std.ascii.isUpper(item.script[0])) return error.InvalidScript;
        for (item.script[1..]) |ch| if (!std.ascii.isLower(ch)) return error.InvalidScript;
        const tag = std.mem.readInt(u32, &item.script, .big);
        const script = c.hb_script_from_iso15924_tag(tag);
        if (script == c.HB_SCRIPT_INVALID) return error.InvalidScript;
        const g = std.mem.sliceAsBytes(glyph_storage);
        const spans = std.mem.sliceAsBytes(span_storage);
        const cp = std.mem.sliceAsBytes(context.codepoints);
        const labels = std.mem.sliceAsBytes(context.clusters);
        if (overlaps(g, spans) or overlaps(g, cp) or overlaps(g, labels) or overlaps(spans, cp) or overlaps(spans, labels)) return error.AliasedStorage;
        const value: Text = .{
            .codepoints = context.codepoints[item.start..item.end],
            .clusters = context.clusters[item.start..item.end],
        };
        if (value.codepoints.len > buffer.capacity) return error.InsufficientShapeBuffer;
        // A caller selects the face. Nominal variants are allowed as in
        // the existing explicit fallback path; never switch faces here.
        if (!faceSupportsSequence(self.faces[item.face_index].hb, value.codepoints, true)) return error.MissingGlyph;
        return self.shapeOnFace(true, true, buffer, value, glyph_storage, item.face_index, .{
            .direction = item.direction,
            .storage = span_storage,
            .context = context.codepoints,
            .start = item.start,
            .script = script,
        });
    }

    fn shapeImpl(
        self: *FontSet,
        comptime detailed: bool,
        buffer: *ShapeBuffer,
        text: Text,
        glyph_storage: []Glyph,
        detail: if (detailed) DetailRequest else void,
    ) (if (detailed) DetailedShapeError!DetailedRun else ShapeError!Run) {
        try validateText(text);
        if (detailed) {
            const g = std.mem.sliceAsBytes(glyph_storage);
            const spans = std.mem.sliceAsBytes(detail.storage);
            const cp = std.mem.sliceAsBytes(text.codepoints);
            const labels = std.mem.sliceAsBytes(text.clusters);
            if (overlaps(g, spans) or overlaps(g, cp) or overlaps(g, labels) or
                overlaps(spans, cp) or overlaps(spans, labels)) return error.AliasedStorage;
        }
        if (text.codepoints.len > buffer.capacity)
            return error.InsufficientShapeBuffer;
        if (!text.single_glyph) {
            const face_index = self.selectFace(text.codepoints) orelse return error.MissingGlyph;
            return self.shapeOnFace(detailed, false, buffer, text, glyph_storage, @intCast(face_index), detail);
        }
        const preferred = preferredColour(text.codepoints);
        // Search the configured cascade before discovered faces. Within
        // each cascade, exact mappings precede nominal coverage and ties
        // retain face order. A failed candidate never writes caller storage.
        for ([_]usize{ 0, self.configured_count }, [_]usize{ self.configured_count, self.faces.len }) |first, end| {
            for (0..3) |rank| {
                for (self.faces[first..end], first..) |face, index| {
                    if (faceRank(face, text.codepoints, preferred) != @as(u2, @intCast(rank))) continue;
                    return self.shapeOnFace(detailed, false, buffer, text, glyph_storage, @intCast(index), detail) catch |failure| switch (failure) {
                        error.MissingGlyph, error.InvalidGlyphIdentity => continue,
                        else => return failure,
                    };
                }
            }
        }
        return error.MissingGlyph;
    }

    fn shapeOnFace(
        self: *FontSet,
        comptime detailed: bool,
        comptime contextual: bool,
        buffer: *ShapeBuffer,
        text: Text,
        glyph_storage: []Glyph,
        face_index: u8,
        detail: if (contextual) ItemDetail else if (detailed) DetailRequest else void,
    ) (if (detailed) DetailedShapeError!DetailedRun else ShapeError!Run) {
        try validateText(text);
        if (text.codepoints.len > buffer.capacity)
            return error.InsufficientShapeBuffer;
        if (face_index >= self.faces.len) return error.MissingGlyph;
        const face = self.faces[face_index];
        c.hb_buffer_clear_contents(buffer.handle);
        // HarfBuzz retains joiners during substitutions, removing
        // default-ignorables only from the final shaped result.
        const flags: c.hb_buffer_flags_t = if (contextual) @as(c.hb_buffer_flags_t, (if (detail.start == 0) @as(c_uint, c.HB_BUFFER_FLAG_BOT) else 0) |
            (if (detail.start + text.codepoints.len == detail.context.len) @as(c_uint, c.HB_BUFFER_FLAG_EOT) else 0)) else if (text.single_glyph) c.HB_BUFFER_FLAG_REMOVE_DEFAULT_IGNORABLES else c.HB_BUFFER_FLAG_DEFAULT;
        c.hb_buffer_set_flags(buffer.handle, flags);
        defer c.hb_buffer_set_flags(buffer.handle, c.HB_BUFFER_FLAG_DEFAULT);
        try requireHbBuffer(buffer.handle);
        const context = if (contextual) detail.context else text.codepoints;
        const item_start: u32 = if (contextual) detail.start else 0;
        c.hb_buffer_add_utf32(
            buffer.handle,
            context.ptr,
            @intCast(context.len),
            item_start,
            @intCast(text.codepoints.len),
        );
        try requireHbBuffer(buffer.handle);
        if (detailed) {
            if (detail.direction) |direction| c.hb_buffer_set_direction(buffer.handle, harfbuzzDirection(direction));
        }
        if (contextual) {
            c.hb_buffer_set_script(buffer.handle, detail.script);
            // Deterministic language-neutral item lane; language-specific
            // locl selection is a separate caller policy.
            c.hb_buffer_set_language(buffer.handle, c.hb_language_from_string("und", 3));
        }
        c.hb_buffer_guess_segment_properties(buffer.handle);
        try requireHbBuffer(buffer.handle);
        c.hb_shape(face.hb, buffer.handle, null, 0);
        try requireHbBuffer(buffer.handle);

        var info_count: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(buffer.handle, &info_count);
        try requireHbBuffer(buffer.handle);
        var position_count: c_uint = 0;
        const positions = c.hb_buffer_get_glyph_positions(buffer.handle, &position_count);
        try requireHbBuffer(buffer.handle);
        if (info_count != position_count) return error.InvalidShapeResult;
        if (text.single_glyph and info_count != 1) return error.MissingGlyph;
        if (info_count > 0 and (infos == null or positions == null))
            return error.HarfBuzzBuffer;
        for (0..info_count) |i| {
            if (contextual) {
                if (infos[i].cluster < item_start or infos[i].cluster >= item_start + text.clusters.len)
                    return error.InvalidShapeResult;
                if (infos[i].codepoint == 0) return error.InvalidGlyphIdentity;
            } else try validateGlyphInfo(infos[i], text.clusters.len);
        }
        // Preflight every scaled HarfBuzz position before touching caller storage.
        // Shape errors retain the public all-or-nothing destination contract.
        if (face.scale.numerator != face.scale.denominator) {
            for (0..position_count) |i| {
                const position = positions[i];
                if (!face.scale.fits(position.x_advance) or !face.scale.fits(position.y_advance) or
                    !face.scale.fits(position.x_offset) or !face.scale.fits(position.y_offset))
                    return error.InvalidShapeResult;
            }
        }
        const glyphs = try shapeDestination(
            info_count,
            buffer.capacity,
            glyph_storage,
        );
        // Preflight all metadata before changing either caller destination.
        const facts = if (detailed) blk: {
            const direction: Direction = switch (c.hb_buffer_get_direction(buffer.handle)) {
                c.HB_DIRECTION_LTR => .left_to_right,
                c.HB_DIRECTION_RTL => .right_to_left,
                else => return error.UnsupportedSegment,
            };
            const rtl = direction == .right_to_left;
            if (info_count == 0 or infos[if (rtl) info_count - 1 else 0].cluster != item_start)
                return error.IncompleteClusters;
            var count: usize = 1;
            for (1..info_count) |index| {
                const prior = infos[index - 1].cluster;
                const current = infos[index].cluster;
                if (current == prior) continue;
                if (if (rtl) current > prior else current < prior) return error.IncompleteClusters;
                count += 1;
            }
            if (count > detail.storage.len) return error.InsufficientClusters;
            break :blk .{ .direction = direction, .count = count };
        } else {};
        for (glyphs, 0..) |*glyph, i| {
            const cp_index: usize = infos[i].cluster - item_start;
            glyph.* = .{
                .id = infos[i].codepoint,
                .cluster = text.clusters[cp_index],
                .x_advance = positions[i].x_advance,
                .y_advance = positions[i].y_advance,
                .x_offset = positions[i].x_offset,
                .y_offset = positions[i].y_offset,
            };
        }
        if (face.scale.numerator != face.scale.denominator) {
            for (glyphs) |*glyph| {
                glyph.x_advance = face.scale.position(glyph.x_advance) catch return error.InvalidShapeResult;
                glyph.y_advance = face.scale.position(glyph.y_advance) catch return error.InvalidShapeResult;
                glyph.x_offset = face.scale.position(glyph.x_offset) catch return error.InvalidShapeResult;
                glyph.y_offset = face.scale.position(glyph.y_offset) catch return error.InvalidShapeResult;
            }
        }
        const run: Run = .{ .face_index = face_index, .glyphs = glyphs };
        if (detailed) {
            const spans = detail.storage[0..facts.count];
            var first: u32 = 0;
            var logical_after: u32 = @intCast(text.codepoints.len);
            for (spans) |*span| {
                const start = infos[first].cluster - item_start;
                var after = first + 1;
                while (after < info_count and infos[after].cluster == start + item_start) : (after += 1) {}
                span.* = .{
                    .scalar_start = start,
                    .scalar_after = if (facts.direction == .right_to_left) logical_after else if (after < info_count) infos[after].cluster - item_start else @intCast(text.codepoints.len),
                    .glyph_start = first,
                    .glyph_after = after,
                };
                logical_after = start;
                first = after;
            }
            return .{ .run = run, .direction = facts.direction, .spans = spans };
        }
        return run;
    }

    /// Return the selected glyph's nominal configured horizontal advance
    /// before shaping adjustments. Used to qualify font-relative carets.
    pub fn glyphHorizontalAdvance(self: *FontSet, face_index: u8, glyph_id: u32) CaretError!i32 {
        if (face_index >= self.faces.len) return error.InvalidFace;
        const face = self.faces[face_index];
        if (glyph_id == 0 or @as(i64, glyph_id) >= face.ft.*.num_glyphs) return error.InvalidGlyphIdentity;
        return face.scale.position(c.hb_font_get_glyph_h_advance(face.hb, glyph_id)) catch return error.InvalidShapeResult;
    }

    /// Query the font's original GDEF ligature carets, in the requested
    /// horizontal direction and the configured face's 26.6 scale.
    /// These are unshaped positions, not final line caret coordinates.
    /// Zero positions means no table entry, never invented subdivisions.
    pub fn ligatureCarets(self: *FontSet, face_index: u8, glyph_id: u32, direction: Direction, storage: []i32) CaretError![]const i32 {
        if (face_index >= self.faces.len) return error.InvalidFace;
        const face = self.faces[face_index];
        if (glyph_id == 0 or @as(i64, glyph_id) >= face.ft.*.num_glyphs) return error.InvalidGlyphIdentity;
        const dir = harfbuzzDirection(direction);
        var count: c_uint = 0;
        const total = c.hb_ot_layout_get_ligature_carets(face.hb, dir, glyph_id, 0, &count, null);
        if (total > max_ligature_carets) return error.CaretLimit;
        if (total > storage.len) return error.InsufficientCarets;
        if (total == 0) return storage[0..0];
        var scratch: [max_ligature_carets]i32 = undefined;
        count = total;
        const confirmed = c.hb_ot_layout_get_ligature_carets(face.hb, dir, glyph_id, 0, &count, &scratch);
        if (confirmed != total or count != total) return error.InvalidShapeResult;
        for (scratch[0..count]) |*value| value.* = face.scale.position(value.*) catch return error.InvalidShapeResult;
        @memcpy(storage[0..count], scratch[0..count]);
        return storage[0..count];
    }

    /// Prefers exact whole-sequence variants, then nominal bases for unsupported selectors.
    ///
    /// A null result identifies optional font coverage absence. Invalid Unicode
    /// remains an exact caller error and cannot be normalized as a missing glyph.
    pub fn faceFor(
        self: *FontSet,
        codepoints: []const u32,
    ) error{ InvalidText, TextTooLong }!?u8 {
        try validateCodepoints(codepoints);
        const index = self.selectFace(codepoints) orelse return null;
        return @intCast(index);
    }

    /// Check one configured face without selecting or changing it.
    /// Exact variation mappings are distinguished from nominal fallback.
    pub fn faceCoverage(self: *FontSet, face_index: u8, codepoints: []const u32) error{ InvalidFace, InvalidText, TextTooLong }!FaceCoverage {
        try validateCodepoints(codepoints);
        if (face_index >= self.faces.len) return error.InvalidFace;
        const face = self.faces[face_index];
        if (faceSupportsSequence(face.hb, codepoints, false)) return .exact;
        if (faceSupportsSequence(face.hb, codepoints, true)) return .nominal_variant;
        return .absent;
    }

    /// Returns the exact selected-face glyph for one Unicode scalar.
    pub fn glyphForCodepoint(
        self: *FontSet,
        face_index: u8,
        codepoint: u21,
    ) GlyphLookupError!u32 {
        if (face_index >= self.faces.len) return error.InvalidFace;
        const glyph = c.FT_Get_Char_Index(self.faces[face_index].ft, codepoint);
        if (glyph == 0) return error.MissingGlyph;
        return glyph;
    }

    /// Rasterizes one selected glyph at the configured font size into one
    /// tightly packed bounded alpha mask with its natural bearings.
    pub fn rasterize(
        self: *FontSet,
        allocator: std.mem.Allocator,
        face_index: u8,
        glyph_id: u32,
    ) RasterError!Raster {
        if (face_index >= self.faces.len or glyph_id == 0) return error.InvalidRaster;
        const face = self.faces[face_index];
        return (try rasterizeFace(allocator, face.ft, glyph_id, face.scale, false)).raster;
    }

    /// Rasterizes intrinsic colour when available, otherwise the ordinary alpha
    /// mask. FreeType bitmap strikes are scaled to this FontSet's requested size.
    pub fn rasterizeGlyph(
        self: *FontSet,
        allocator: std.mem.Allocator,
        face_index: u8,
        glyph_id: u32,
    ) RasterError!GlyphRaster {
        if (face_index >= self.faces.len or glyph_id == 0) return error.InvalidRaster;
        const face = self.faces[face_index];
        return rasterizeFace(allocator, face.ft, glyph_id, face.scale, true);
    }

    /// Fits substantial glyph overflow by re-rasterizing scalable outlines.
    /// Caller-selected small overhang keeps its FreeType hinting. The exact original
    /// FT_Size is restored before return, including every failure path.
    pub fn rasterizeGlyphFitted(
        self: *FontSet,
        allocator: std.mem.Allocator,
        face_index: u8,
        glyph_id: u32,
        maximum_width: u16,
        tolerated_overflow: u16,
    ) RasterError!GlyphRaster {
        if (face_index >= self.faces.len or glyph_id == 0 or maximum_width == 0) return error.InvalidRaster;
        const face = self.faces[face_index];
        const ft = face.ft;
        if (c.FT_Load_Glyph(ft, glyph_id, @intCast(c.FT_LOAD_RENDER | c.FT_LOAD_COLOR)) != 0)
            return error.GlyphLoad;
        const slot = ft.*.glyph orelse return error.GlyphRender;
        const geometry = try bitmapGeometry(slot.*.bitmap);
        const current_width = try face.scale.extent(geometry.width);
        if (current_width <= @as(u32, maximum_width) + tolerated_overflow)
            return rasterizeLoaded(allocator, slot, face.scale, true);
        if (ft.*.face_flags & c.FT_FACE_FLAG_SCALABLE == 0) {
            // FreeType bitmap strikes cannot be re-hinted. Filter their complete
            // premultiplied raster to the requested extent instead.
            return rasterizeLoaded(allocator, slot, .{
                .numerator = maximum_width,
                .denominator = geometry.width,
            }, true);
        }

        const original = ft.*.size orelse return error.GlyphLoad;
        var fitted: c.FT_Size = undefined;
        if (c.FT_New_Size(ft, &fitted) != 0) return error.GlyphLoad;
        defer if (c.FT_Done_Size(fitted) != 0)
            // zig-audit: acknowledge panic
            // reason: This FreeType size was created by this call; failing to retire it violates exclusive FontSet ownership.
            @panic("FreeType rejected an owned temporary glyph size");
        defer if (c.FT_Activate_Size(original) != 0)
            // zig-audit: acknowledge panic
            // reason: Original FT_Size remains live under the exclusively borrowed FontSet; restoration failure would poison all later shaping and cache identities.
            @panic("FreeType could not restore the original font size");
        if (c.FT_Activate_Size(fitted) != 0) return error.GlyphLoad;
        const width: c.FT_F26Dot6 = @intCast(@max(1, @as(u64, original.*.metrics.x_ppem) * 64 * maximum_width / geometry.width));
        const height: c.FT_F26Dot6 = @intCast(@max(1, @as(u64, original.*.metrics.y_ppem) * 64 * maximum_width / geometry.width));
        if (c.FT_Set_Char_Size(ft, width, height, 72, 72) != 0 or
            c.FT_Load_Glyph(ft, glyph_id, @intCast(c.FT_LOAD_RENDER | c.FT_LOAD_COLOR)) != 0)
            return error.GlyphLoad;
        const resized = ft.*.glyph orelse return error.GlyphRender;
        const actual = try bitmapGeometry(resized.*.bitmap);
        // Hinting may round the new outline up by a pixel. Keep all its ink;
        // filter that small residual rather than cutting off the symbol.
        const scale: RasterScale = if (actual.width > maximum_width)
            .{ .numerator = maximum_width, .denominator = actual.width }
        else
            .{};
        return rasterizeLoaded(allocator, resized, scale, true);
    }

    fn selectFace(self: *FontSet, codepoints: []const u32) ?usize {
        if (selectFaceIn(self.faces[0..self.configured_count], codepoints)) |index| return index;
        const index = selectFaceIn(self.faces[self.configured_count..], codepoints) orelse return null;
        return self.configured_count + index;
    }
};

fn selectFaceIn(faces: []const Face, codepoints: []const u32) ?usize {
    // Preserve the fast ordinary/exact-variant path and caller order.
    for (faces, 0..) |face, index| {
        if (faceSupportsSequence(face.hb, codepoints, false)) return index;
    }
    const preferred = preferredColour(codepoints);
    var fallback: ?usize = null;
    for (codepoints) |codepoint| {
        if (!isVariationSelector(codepoint)) continue;
        for (faces, 0..) |face, index| {
            if (!faceSupportsSequence(face.hb, codepoints, true)) continue;
            if (preferred == null or preferred.? == faceHasColour(face)) return index;
            if (fallback == null) fallback = index;
        }
        return fallback;
    }
    return null;
}

// Glyph raster, font metrics, and external-library validation.

fn rasterizeFace(
    allocator: std.mem.Allocator,
    face: c.FT_Face,
    glyph_id: u32,
    scale: RasterScale,
    allow_color: bool,
) RasterError!GlyphRaster {
    const flags: c.FT_Int32 = @intCast(c.FT_LOAD_RENDER | (if (allow_color) @as(c_long, c.FT_LOAD_COLOR) else 0));
    if (c.FT_Load_Glyph(face, glyph_id, flags) != 0) return error.GlyphLoad;
    const slot = face.*.glyph orelse return error.GlyphRender;
    return rasterizeLoaded(allocator, slot, scale, allow_color);
}

fn rasterizeLoaded(
    allocator: std.mem.Allocator,
    slot: c.FT_GlyphSlot,
    scale: RasterScale,
    allow_color: bool,
) RasterError!GlyphRaster {
    const bitmap = slot.*.bitmap;
    const color = allow_color and bitmap.pixel_mode == c.FT_PIXEL_MODE_BGRA;
    if (!allow_color and bitmap.pixel_mode == c.FT_PIXEL_MODE_BGRA) return error.UnsupportedPixelMode;
    const geometry = try bitmapGeometry(bitmap);
    const placement = try bitmapPlacement(
        try scale.position(slot.*.bitmap_left),
        try scale.position(slot.*.bitmap_top),
    );
    const width = try scale.extent(geometry.width);
    const height = try scale.extent(geometry.height);
    const channels: usize = if (color) 4 else 1;
    const count = std.math.mul(usize, try rasterByteCount(width, height), channels) catch return error.RasterTooLarge;
    if (count > max_raster_bytes) return error.RasterTooLarge;
    const pixels = allocator.alloc(u8, count) catch return error.OutOfMemory;
    errdefer allocator.free(pixels);
    if (count > 0) try copyScaledBitmap(geometry, width, height, color, pixels);
    return .{
        .format = if (color) .rgba8 else .alpha8,
        .raster = .{ .allocator = allocator, .width = width, .height = height, .left = placement.left, .top = placement.top, .pixels = pixels },
    };
}

// Box filtering averages premultiplied channels before unpremultiplication.
// Integer overlap weights cover every source pixel, including small downscales.
fn copyScaledBitmap(
    geometry: BitmapGeometry,
    width: u16,
    height: u16,
    color: bool,
    output: []u8,
) error{InvalidBitmap}!void {
    const source = geometry.source.?[0..geometry.source_bytes];
    if (!color and width == geometry.width and height == geometry.height) {
        for (0..height) |y| for (0..width) |x| {
            output[y * width + x] = try bitmapAlpha(source, geometry, @intCast(x), @intCast(y));
        };
        return;
    }
    const channels: usize = if (color) 4 else 1;
    for (0..height) |y| for (0..width) |x| {
        const x0 = x * @as(usize, geometry.width);
        const x1 = (x + 1) * @as(usize, geometry.width);
        const y0 = y * @as(usize, geometry.height);
        const y1 = (y + 1) * @as(usize, geometry.height);
        var sums: [4]u64 = @splat(0);
        for (y0 / height..(y1 + height - 1) / height) |sy| {
            const wy = @min(y1, (sy + 1) * height) - @max(y0, sy * height);
            for (x0 / width..(x1 + width - 1) / width) |sx| {
                const wx = @min(x1, (sx + 1) * width) - @max(x0, sx * width);
                const weight: u64 = @as(u64, wx) * wy;
                if (color) {
                    const row = if (geometry.negative_pitch) geometry.source_height - 1 - sy else sy;
                    const start = row * geometry.pitch + sx * 4;
                    for (0..4) |channel| sums[channel] += source[start + channel] * weight;
                } else sums[0] += (try bitmapAlpha(source, geometry, @intCast(sx), @intCast(sy))) * weight;
            }
        }
        const area = @as(u64, geometry.width) * geometry.height;
        const dest = (y * width + x) * channels;
        if (color) {
            const alpha = (sums[3] + area / 2) / area;
            output[dest + 3] = @intCast(alpha);
            for (0..3) |channel| output[dest + channel] = if (alpha == 0 or sums[3] == 0) 0 else @intCast(@min(255, (sums[2 - channel] * 255 + sums[3] / 2) / sums[3]));
        } else output[dest] = @intCast((sums[0] + area / 2) / area);
    };
}

fn pointHeight26Dot6(value: PointSize) error{InvalidConfig}!c.FT_F26Dot6 {
    if (!std.math.isFinite(value.points) or std.math.isNan(value.points) or
        value.points <= 0.0)
        return error.InvalidConfig;
    const scaled = @ceil(value.points * 64.0);
    if (!std.math.isFinite(scaled) or scaled <= 0.0 or
        scaled > @as(f64, @floatFromInt(std.math.maxInt(c.FT_F26Dot6))))
        return error.InvalidConfig;
    return @intFromFloat(scaled);
}

fn dpiArgument(value: u32) error{InvalidConfig}!c.FT_UInt {
    if (value == 0 or value > std.math.maxInt(c.FT_UInt))
        return error.InvalidConfig;
    return @intCast(value);
}

fn nominalPixelHeight(size: Size) error{InvalidConfig}!u16 {
    return switch (size) {
        .pixels => |height| if (height == 0)
            error.InvalidConfig
        else
            height,
        .points => |value| blk: {
            const height_26_6 = try pointHeight26Dot6(value);
            const dpi_y = try dpiArgument(value.dpi_y);
            break :blk try pointNominalPixelHeight(height_26_6, dpi_y);
        },
    };
}

fn pointNominalPixelHeight(
    height_26_6: c.FT_F26Dot6,
    dpi_y: c.FT_UInt,
) error{InvalidConfig}!u16 {
    if (height_26_6 <= 0 or dpi_y == 0) return error.InvalidConfig;
    const product = std.math.mul(
        u64,
        @intCast(height_26_6),
        dpi_y,
    ) catch return error.InvalidConfig;
    const denominator: u64 = 64 * 72;
    const adjusted = std.math.add(
        u64,
        product,
        denominator - 1,
    ) catch return error.InvalidConfig;
    const pixels = adjusted / denominator;
    if (pixels == 0 or pixels > std.math.maxInt(u16))
        return error.InvalidConfig;
    return @intCast(pixels);
}

fn setConfiguredSize(face: c.FT_Face, size: Size) InitError!RasterScale {
    const result = switch (size) {
        .pixels => |height| c.FT_Set_Pixel_Sizes(face, 0, height),
        .points => |value| c.FT_Set_Char_Size(
            face,
            0,
            try pointHeight26Dot6(value),
            try dpiArgument(value.dpi_x),
            try dpiArgument(value.dpi_y),
        ),
    };
    if (result == 0) return .{};
    // Non-scalable colour fonts commonly expose one large bitmap strike. Select
    // the nearest strike, then scale its output; never change the primary grid.
    if (face.*.num_fixed_sizes <= 0 or face.*.num_fixed_sizes > 256 or
        face.*.available_sizes == null) return error.FontSize;
    const target: u32 = @as(u32, try nominalPixelHeight(size)) * 64;
    var selected: c_int = -1;
    var distance: u64 = std.math.maxInt(u64);
    for (0..@intCast(face.*.num_fixed_sizes)) |index| {
        const ppem = face.*.available_sizes[index].y_ppem;
        if (ppem <= 0 or ppem > std.math.maxInt(u32)) continue;
        const delta = @abs(@as(i64, ppem) - target);
        if (delta < distance) {
            distance = delta;
            selected = @intCast(index);
        }
    }
    if (selected < 0 or c.FT_Select_Size(face, selected) != 0) return error.FontSize;
    return .{ .numerator = target, .denominator = @intCast(face.*.available_sizes[@intCast(selected)].y_ppem) };
}

/// Validates every path source and sizing argument before allocation.
pub fn validateConfig(config: Config) error{InvalidConfig}!void {
    if (config.fallbacks.len > max_fallbacks)
        return error.InvalidConfig;
    const nominal_height = try nominalPixelHeight(config.size);
    std.debug.assert(nominal_height > 0);
    try validatePath(config.primary);
    for (config.fallbacks) |path| try validatePath(path);
}

/// Validates every memory source and sizing argument before allocation.
pub fn validateMemoryConfig(config: MemoryConfig) error{InvalidConfig}!void {
    if (config.fallbacks.len > max_fallbacks) return error.InvalidConfig;
    const nominal_height = try nominalPixelHeight(config.size);
    std.debug.assert(nominal_height > 0);
    var total: usize = 0;
    try accountFontBytes(&total, config.primary);
    for (config.fallbacks) |bytes| try accountFontBytes(&total, bytes);
}

fn accountFontBytes(total: *usize, bytes: []const u8) error{InvalidConfig}!void {
    if (bytes.len == 0 or bytes.len > max_font_bytes or bytes.len > max_font_set_bytes - total.*)
        return error.InvalidConfig;
    total.* += bytes.len;
}

fn validatePath(path: []const u8) error{InvalidConfig}!void {
    if (path.len == 0 or path.len > max_font_path_bytes or
        std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidConfig;
}

// Prefer face-level presentation capability only when all explicit
// presentation selectors agree. Exact cmap14 mappings always win.
fn preferredColour(codepoints: []const u32) ?bool {
    var preference: ?bool = null;
    for (codepoints) |cp| {
        if (cp != 0xfe0e and cp != 0xfe0f) continue;
        const colour = cp == 0xfe0f;
        if (preference != null and preference.? != colour) return null;
        preference = colour;
    }
    return preference;
}

fn faceHasColour(face: Face) bool {
    return face.ft.*.face_flags & c.FT_FACE_FLAG_COLOR != 0;
}

fn faceRank(face: Face, codepoints: []const u32, preferred: ?bool) ?u2 {
    if (faceSupportsSequence(face.hb, codepoints, false)) return 0;
    if (!faceSupportsSequence(face.hb, codepoints, true)) return null;
    return if (preferred == null or preferred.? == faceHasColour(face)) 1 else 2;
}

fn faceSupportsSequence(font: *c.hb_font_t, codepoints: []const u32, allow_nominal_variant: bool) bool {
    var index: usize = 0;
    var visible = false;
    while (index < codepoints.len) {
        const base = codepoints[index];
        // These controls participate in shaping but require no standalone
        // glyph: demanding a cmap entry would reject valid emoji ZWJ/tag runs.
        if (isShapingControl(base)) {
            index += 1;
            continue;
        }
        if (isVariationSelector(base)) return false;
        visible = true;
        const selector = if (index + 1 < codepoints.len and
            isVariationSelector(codepoints[index + 1]))
            codepoints[index + 1]
        else
            0;
        var glyph: c.hb_codepoint_t = 0;
        if (c.hb_font_get_glyph(font, base, selector, &glyph) == 0 or glyph == 0) {
            if (!allow_nominal_variant or selector == 0) return false;
            if (c.hb_font_get_glyph(font, base, 0, &glyph) == 0 or glyph == 0) return false;
        }
        index += if (selector == 0) 1 else 2;
    }
    return visible;
}

fn validateGlyphInfo(
    info: c.hb_glyph_info_t,
    cluster_count: usize,
) error{ InvalidGlyphIdentity, InvalidShapeResult }!void {
    if (info.codepoint == 0) return error.InvalidGlyphIdentity;
    if (info.cluster >= cluster_count) return error.InvalidShapeResult;
}

fn shapeDestination(
    count: usize,
    capacity: u32,
    glyph_storage: []Glyph,
) error{ GlyphLimit, InsufficientShapeBuffer, InsufficientGlyphs }![]Glyph {
    if (count > max_glyphs) return error.GlyphLimit;
    if (count > capacity) return error.InsufficientShapeBuffer;
    if (count > glyph_storage.len) return error.InsufficientGlyphs;
    return glyph_storage[0..count];
}

test "shape output ceiling rejects before caller storage" {
    const sentinel = Glyph{
        .id = 0xaaaaaaaa,
        .cluster = 0xbbbbbbbb,
        .x_advance = -1,
        .y_advance = -2,
        .x_offset = -3,
        .y_offset = -4,
    };
    var output = [_]Glyph{ sentinel, sentinel };
    try std.testing.expectError(
        error.InsufficientShapeBuffer,
        shapeDestination(2, 1, &output),
    );
    try std.testing.expectEqualSlices(Glyph, &.{ sentinel, sentinel }, &output);
}

fn validateText(text: Text) error{ InvalidText, TextTooLong }!void {
    if (text.codepoints.len == 0 or text.codepoints.len != text.clusters.len)
        return error.InvalidText;
    try validateCodepoints(text.codepoints);
}

fn validateCodepoints(codepoints: []const u32) error{ InvalidText, TextTooLong }!void {
    if (codepoints.len == 0) return error.InvalidText;
    if (codepoints.len > max_codepoints) return error.TextTooLong;
    for (codepoints) |codepoint| {
        if (codepoint > 0x10ffff or codepoint >= 0xd800 and codepoint <= 0xdfff)
            return error.InvalidText;
    }
}

fn isVariationSelector(codepoint: u32) bool {
    return codepoint >= 0xfe00 and codepoint <= 0xfe0f or
        codepoint >= 0xe0100 and codepoint <= 0xe01ef;
}

fn isShapingControl(codepoint: u32) bool {
    return codepoint == 0x200c or codepoint == 0x200d or
        (codepoint >= 0xe0020 and codepoint <= 0xe007f);
}

fn metricsFromFace(face: c.FT_Face, fallback_height: u16) error{InvalidMetrics}!Metrics {
    const size = face.*.size orelse return error.InvalidMetrics;
    const raw = @field(size.*, "metrics");
    // A face-wide maximum includes patched icon advances; printable ASCII
    // supplies a stable nominal advance for callers that need one.
    var max_advance: c.FT_Pos = 0;
    var codepoint: u32 = 32;
    while (codepoint < 127) : (codepoint += 1) {
        const id = c.FT_Get_Char_Index(face, codepoint);
        if (id == 0 or c.FT_Load_Glyph(face, id, c.FT_LOAD_DEFAULT) != 0) continue;
        if (face.*.glyph) |slot| max_advance = @max(max_advance, @field(slot.*, "metrics").horiAdvance);
    }
    if (max_advance == 0) max_advance = raw.max_advance;
    if ((face.*.face_flags & c.FT_FACE_FLAG_SCALABLE) == 0)
        return metricsFromExternal(
            raw.height,
            raw.ascender,
            max_advance,
            fallback_height,
        );
    const y_scale = raw.y_scale;
    if (y_scale <= 0) return error.InvalidMetrics;
    const scaled_height = c.FT_MulFix(face.*.height, y_scale);
    const scaled_ascender = c.FT_MulFix(face.*.ascender, y_scale);
    var metrics = try metricsFromExternal(
        scaled_height,
        scaled_ascender,
        max_advance,
        0,
    );
    metrics.line_height = accommodateUnderscore(
        metrics.line_height,
        try underscoreBottom(face, metrics.baseline),
    );
    if (lineFromFontUnits(
        face.*.underline_position,
        face.*.underline_thickness,
        y_scale,
        metrics.baseline,
        metrics.line_height,
    )) |line| {
        metrics.underline_y = line.y;
        metrics.underline_height = line.height;
    }
    if (c.FT_Get_Sfnt_Table(face, c.FT_SFNT_OS2)) |raw_os2| {
        // zig-audit: acknowledge ptr_cast
        // reason: FT_Get_Sfnt_Table with FT_SFNT_OS2 returns the face-owned TT_OS2 record, borrowed only during this metrics read.
        // zig-audit: acknowledge align_cast
        // reason: FreeType's TT_OS2 table ABI supplies its concrete C record alignment while the retained face remains live.
        const os2: *const c.TT_OS2 = @ptrCast(@alignCast(raw_os2));
        if (lineFromFontUnits(
            os2.yStrikeoutPosition,
            os2.yStrikeoutSize,
            y_scale,
            metrics.baseline,
            metrics.line_height,
        )) |line| {
            metrics.strike_y = line.y;
            metrics.strike_height = line.height;
        }
    }
    return metrics;
}

fn accommodateUnderscore(line_height: u16, underscore_bottom: u16) u16 {
    return @max(line_height, underscore_bottom);
}

fn underscoreBottom(
    face: c.FT_Face,
    baseline: u16,
) error{InvalidMetrics}!u16 {
    const id = c.FT_Get_Char_Index(face, '_');
    if (id == 0 or c.FT_Load_Glyph(face, id, c.FT_LOAD_DEFAULT) != 0)
        return 0;
    const slot = face.*.glyph orelse return error.InvalidMetrics;
    const rows = slot.*.bitmap.rows;
    const top = slot.*.bitmap_top;
    if (rows == 0 or top > 0 and top >= baseline) return 0;
    const bottom = std.math.add(
        i64,
        std.math.sub(i64, baseline, top) catch
            return error.InvalidMetrics,
        rows,
    ) catch return error.InvalidMetrics;
    if (bottom < 0 or bottom > std.math.maxInt(u16))
        return error.InvalidMetrics;
    return @intCast(bottom);
}

fn metricsFromExternal(
    raw_height: c.FT_Pos,
    raw_ascender: c.FT_Pos,
    raw_advance: c.FT_Pos,
    fallback_height: u16,
) error{InvalidMetrics}!Metrics {
    const measured_height = try positiveCeil26Dot6(raw_height);
    const height = @max(measured_height, fallback_height);
    if (height == 0) return error.InvalidMetrics;
    const measured_ascender = try nonnegativeCeil26Dot6(raw_ascender);
    if (measured_ascender >= height) return error.InvalidMetrics;
    const width = try positiveCeil26Dot6(raw_advance);
    const thickness: u16 = @max(@min(height / 12, 2), 1);
    return .{
        .advance_width = width,
        .line_height = height,
        .baseline = measured_ascender,
        .underline_y = @min(measured_ascender + 1, height - 1),
        .underline_height = thickness,
        .strike_y = if (height == 1) 0 else @max(
            @as(u16, @intCast(@as(u32, measured_ascender) * 2 / 3)),
            1,
        ),
        .strike_height = thickness,
    };
}

fn positiveCeil26Dot6(value: c.FT_Pos) error{InvalidMetrics}!u16 {
    if (value <= 0) return error.InvalidMetrics;
    const pixels = try nonnegativeCeil26Dot6(value);
    if (pixels == 0) return error.InvalidMetrics;
    return pixels;
}

fn nonnegativeCeil26Dot6(value: c.FT_Pos) error{InvalidMetrics}!u16 {
    if (value < 0) return error.InvalidMetrics;
    if (value > std.math.maxInt(c.FT_Pos) - 63)
        return error.InvalidMetrics;
    const pixels = @divTrunc(value + 63, 64);
    if (pixels > std.math.maxInt(u16)) return error.InvalidMetrics;
    return @intCast(pixels);
}

const DecorationLine = struct { y: u16, height: u16 };

fn lineFromFontUnits(
    position: c.FT_Short,
    thickness: c.FT_Short,
    y_scale: c.FT_Fixed,
    baseline: u16,
    line_height: u16,
) ?DecorationLine {
    if (thickness <= 0 or y_scale <= 0) return null;
    const scaled_position = c.FT_MulFix(position, y_scale);
    const scaled_thickness = c.FT_MulFix(thickness, y_scale);
    if (scaled_thickness <= 0) return null;
    const position_px = round26Dot6(scaled_position) orelse return null;
    const thickness_px = ceilPositive26Dot6(scaled_thickness) orelse return null;
    const center = std.math.sub(i64, baseline, position_px) catch return null;
    const top = std.math.sub(
        i64,
        center,
        @divTrunc(thickness_px, 2),
    ) catch return null;
    const bottom = std.math.add(i64, top, thickness_px) catch return null;
    if (top < 0 or bottom > line_height) return null;
    return .{ .y = @intCast(top), .height = @intCast(thickness_px) };
}

fn round26Dot6(value: c.FT_Long) ?i64 {
    const rounded = std.math.add(
        c.FT_Long,
        value,
        if (value >= 0) 32 else -32,
    ) catch return null;
    return @divTrunc(rounded, 64);
}

fn ceilPositive26Dot6(value: c.FT_Long) ?i64 {
    if (value <= 0 or value > std.math.maxInt(c.FT_Long) - 63) return null;
    return @divTrunc(value + 63, 64);
}

fn rasterByteCount(width: u16, height: u16) error{RasterTooLarge}!usize {
    const byte_count = std.math.mul(usize, width, height) catch
        return error.RasterTooLarge;
    if (byte_count > max_raster_bytes) return error.RasterTooLarge;
    return byte_count;
}

const BitmapGeometry = struct {
    mode: PixelMode,
    num_grays: u16,
    source_height: u16,
    width: u16,
    height: u16,
    pitch: usize,
    negative_pitch: bool,
    source_bytes: usize,
    source: ?[*]const u8,
};

const BitmapGeometryError = error{
    UnsupportedPixelMode,
    RasterTooLarge,
    InvalidBitmap,
};

fn bitmapGeometry(bitmap: c.FT_Bitmap) BitmapGeometryError!BitmapGeometry {
    const mode = bitmap.pixel_mode;
    if (bitmap.width > std.math.maxInt(u16) or bitmap.rows > std.math.maxInt(u16))
        return error.RasterTooLarge;
    const source_width: u16 = @intCast(bitmap.width);
    const source_height: u16 = @intCast(bitmap.rows);
    if (bitmap.buffer == null) {
        if (source_width != 0 and source_height != 0 and bitmap.pitch != 0)
            return error.InvalidBitmap;
        return .{
            .mode = mode,
            .num_grays = bitmap.num_grays,
            .source_height = 0,
            .width = 0,
            .height = 0,
            .pitch = 0,
            .negative_pitch = false,
            .source_bytes = 0,
            .source = null,
        };
    }
    if (source_width == 0 or source_height == 0 or bitmap.pitch == 0) {
        return .{
            .mode = mode,
            .num_grays = bitmap.num_grays,
            .source_height = 0,
            .width = 0,
            .height = 0,
            .pitch = 0,
            .negative_pitch = false,
            .source_bytes = 0,
            .source = null,
        };
    }
    const pitch = try pitchMagnitude(bitmap.pitch);
    const minimum_pitch = try minimumPitch(mode, source_width);
    if (pitch < minimum_pitch) return error.InvalidBitmap;
    const source_bytes = std.math.mul(usize, pitch, source_height) catch
        return error.RasterTooLarge;
    if (source_bytes > max_source_bitmap_bytes) return error.RasterTooLarge;
    if (mode == c.FT_PIXEL_MODE_GRAY and
        (bitmap.num_grays < 2 or bitmap.num_grays > 256))
        return error.InvalidBitmap;
    const buffer_address = @intFromPtr(bitmap.buffer);
    const preceding_bytes = if (bitmap.pitch < 0)
        std.math.mul(usize, pitch, source_height - 1) catch
            return error.RasterTooLarge
    else
        0;
    if (buffer_address <= preceding_bytes) return error.InvalidBitmap;
    const source_address = buffer_address - preceding_bytes;
    if (source_bytes > std.math.maxInt(usize) - source_address)
        return error.InvalidBitmap;
    // zig-audit: acknowledge ptr_from_int
    // reason: FreeType owns the bitmap buffer and allocation extent; this function validates geometry and address arithmetic before recovering its lowest row address.
    const source: [*]const u8 = @ptrFromInt(source_address);
    return .{
        .mode = mode,
        .num_grays = bitmap.num_grays,
        .source_height = source_height,
        .width = source_width,
        .height = source_height,
        .pitch = pitch,
        .negative_pitch = bitmap.pitch < 0,
        .source_bytes = source_bytes,
        .source = source,
    };
}

fn minimumPitch(mode: PixelMode, width: u16) error{UnsupportedPixelMode}!usize {
    return switch (mode) {
        c.FT_PIXEL_MODE_MONO => (@as(usize, width) + 7) / 8,
        c.FT_PIXEL_MODE_GRAY => width,
        c.FT_PIXEL_MODE_BGRA => @as(usize, width) * 4,
        else => error.UnsupportedPixelMode,
    };
}

fn pitchMagnitude(pitch: c_int) error{InvalidBitmap}!usize {
    if (pitch == std.math.minInt(c_int)) return error.InvalidBitmap;
    const magnitude = if (pitch < 0) -pitch else pitch;
    return @intCast(magnitude);
}

const Placement = struct { left: i16, top: i16 };

fn bitmapPlacement(left: c_int, top: c_int) error{InvalidPlacement}!Placement {
    if (left < std.math.minInt(i16) or left > std.math.maxInt(i16) or
        top < std.math.minInt(i16) or top > std.math.maxInt(i16))
        return error.InvalidPlacement;
    return .{ .left = @intCast(left), .top = @intCast(top) };
}

fn bitmapAlpha(
    bytes: []const u8,
    geometry: BitmapGeometry,
    x: u16,
    y: u16,
) error{InvalidBitmap}!u8 {
    std.debug.assert(bytes.len == geometry.source_bytes);
    std.debug.assert(x < geometry.width and y < geometry.height);
    const source_y = y;
    const row_y = if (geometry.negative_pitch)
        geometry.source_height - 1 - source_y
    else
        source_y;
    const row = bytes[@as(usize, row_y) * geometry.pitch ..][0..geometry.pitch];
    return switch (geometry.mode) {
        c.FT_PIXEL_MODE_MONO => if ((row[x / 8] &
            (@as(u8, 0x80) >> @intCast(x & 7))) != 0) 255 else 0,
        c.FT_PIXEL_MODE_GRAY => grayAlpha(row[x], geometry.num_grays),
        else => error.InvalidBitmap,
    };
}

fn grayAlpha(value: u8, levels: u16) error{InvalidBitmap}!u8 {
    if (levels < 2 or levels > 256 or value >= levels)
        return error.InvalidBitmap;
    return @intCast((@as(u16, value) * 255) / (levels - 1));
}

fn createHbFont(face: c.FT_Face) error{HarfBuzzFont}!*c.hb_font_t {
    return requireNewHbFont(c.hb_ft_font_create_referenced(face));
}

fn requireNewHbFont(candidate: ?*c.hb_font_t) error{HarfBuzzFont}!*c.hb_font_t {
    const font = candidate orelse return error.HarfBuzzFont;
    if (font == c.hb_font_get_empty()) {
        c.hb_font_destroy(font);
        return error.HarfBuzzFont;
    }
    return font;
}

fn createHbBuffer() error{HarfBuzzBuffer}!*c.hb_buffer_t {
    return requireNewHbBuffer(c.hb_buffer_create());
}

fn requireNewHbBuffer(candidate: ?*c.hb_buffer_t) error{HarfBuzzBuffer}!*c.hb_buffer_t {
    const buffer = candidate orelse return error.HarfBuzzBuffer;
    if (buffer == c.hb_buffer_get_empty() or
        c.hb_buffer_allocation_successful(buffer) == 0)
    {
        c.hb_buffer_destroy(buffer);
        return error.HarfBuzzBuffer;
    }
    return buffer;
}

fn requireHbBuffer(buffer: *c.hb_buffer_t) error{HarfBuzzBuffer}!void {
    if (c.hb_buffer_allocation_successful(buffer) == 0)
        return error.HarfBuzzBuffer;
}

fn doneFace(face: c.FT_Face) void {
    if (c.FT_Done_Face(face) != 0)
        // zig-audit: acknowledge panic
        // reason: Teardown has no safe recovery after ownership is committed; this failure means the OS/resource ownership invariant was broken.
        @panic("FreeType rejected an owned face during cleanup");
}

fn doneLibrary(library: c.FT_Library) void {
    if (c.FT_Done_FreeType(library) != 0)
        // zig-audit: acknowledge panic
        // reason: Teardown has no safe recovery after ownership is committed; this failure means the OS/resource ownership invariant was broken.
        @panic("FreeType rejected an owned library during cleanup");
}

test "pixel modes decode exact alpha including negative pitch" {
    try expectSyntheticAlpha(&.{0b1000_0000}, c.FT_PIXEL_MODE_MONO, 1, 1, 1, 0, 0, 255);
    try expectSyntheticAlpha(&.{127}, c.FT_PIXEL_MODE_GRAY, 1, 1, 1, 0, 0, 127);
    try expectSyntheticAlpha(&.{ 11, 22 }, c.FT_PIXEL_MODE_GRAY, 1, 2, -1, 0, 0, 22);
}

test "bitmap alpha rejects unsupported modes with InvalidBitmap" {
    const geometry = BitmapGeometry{
        .mode = c.FT_PIXEL_MODE_NONE,
        .num_grays = 0,
        .source_height = 1,
        .width = 1,
        .height = 1,
        .pitch = 1,
        .negative_pitch = false,
        .source_bytes = 1,
        .source = null,
    };
    try std.testing.expectError(
        error.InvalidBitmap,
        bitmapAlpha(&.{0}, geometry, 0, 0),
    );
}

test "nonstandard gray levels normalize or reject exact samples" {
    try std.testing.expectEqual(@as(u8, 255), try grayAlpha(15, 16));
    try std.testing.expectEqual(@as(u8, 136), try grayAlpha(8, 16));
    try std.testing.expectError(error.InvalidBitmap, grayAlpha(16, 16));
    try std.testing.expectError(error.InvalidBitmap, grayAlpha(0, 1));
}

test "bitmap geometry rejects hostile external input before slicing" {
    var byte: u8 = 0;
    const pointer: [*]u8 = std.mem.asBytes(&byte).ptr;
    try expectBitmapError(error.UnsupportedPixelMode, 0, 1, 1, 1, pointer);
    try expectBitmapError(error.InvalidBitmap, c.FT_PIXEL_MODE_GRAY, 2, 1, 1, pointer);
    try expectBitmapError(error.UnsupportedPixelMode, c.FT_PIXEL_MODE_GRAY2, 1, 1, 1, pointer);
    try expectBitmapError(error.UnsupportedPixelMode, c.FT_PIXEL_MODE_GRAY4, 1, 1, 1, pointer);
    try expectBitmapError(error.UnsupportedPixelMode, c.FT_PIXEL_MODE_LCD, 3, 1, 3, pointer);
    try expectBitmapError(error.UnsupportedPixelMode, c.FT_PIXEL_MODE_LCD_V, 1, 3, 1, pointer);
    try expectBitmapError(error.InvalidBitmap, c.FT_PIXEL_MODE_BGRA, 1, 1, 3, pointer);
    try expectBitmapError(error.InvalidBitmap, c.FT_PIXEL_MODE_GRAY, 1, 1, std.math.minInt(c_int), pointer);
    try expectBitmapError(error.InvalidBitmap, c.FT_PIXEL_MODE_GRAY, 1, 1, 1, null);
    try expectBitmapError(
        error.RasterTooLarge,
        c.FT_PIXEL_MODE_GRAY,
        std.math.maxInt(u16),
        std.math.maxInt(u16),
        std.math.maxInt(c_int),
        pointer,
    );

    const empty = syntheticBitmap(c.FT_PIXEL_MODE_NONE, 1, 0, 0, null);
    const empty_geometry = try bitmapGeometry(empty);
    try std.testing.expectEqual(@as(usize, 0), empty_geometry.source_bytes);

    var bad_grays = syntheticBitmap(c.FT_PIXEL_MODE_GRAY, 1, 1, 1, pointer);
    bad_grays.num_grays = 1;
    try std.testing.expectError(error.InvalidBitmap, bitmapGeometry(bad_grays));

    const impossible_negative = syntheticBitmap(
        c.FT_PIXEL_MODE_GRAY,
        1,
        2,
        -1,
        // zig-audit: acknowledge ptr_from_int
        // reason: This hostile bitmap fixture supplies an impossible byte-buffer address that bitmapGeometry must reject before any dereference.
        @ptrFromInt(1),
    );
    try std.testing.expectError(
        error.InvalidBitmap,
        bitmapGeometry(impossible_negative),
    );

    const impossible_extent = syntheticBitmap(
        c.FT_PIXEL_MODE_GRAY,
        1,
        1,
        1,
        // zig-audit: acknowledge ptr_from_int
        // reason: This hostile bitmap fixture supplies an impossible byte-buffer address that bitmapGeometry must reject before any dereference.
        @ptrFromInt(std.math.maxInt(usize)),
    );
    try std.testing.expectError(
        error.InvalidBitmap,
        bitmapGeometry(impossible_extent),
    );
}

test "metrics and placement reject every narrowing boundary" {
    const metrics = try metricsFromExternal(20 * 64, 15 * 64, 9 * 64, 18);
    try std.testing.expectEqual(@as(u16, 20), metrics.line_height);
    const rounded = try metricsFromExternal(64 + 1, 1, 64 + 1, 1);
    try std.testing.expectEqual(@as(u16, 2), rounded.line_height);
    try std.testing.expectEqual(@as(u16, 1), rounded.baseline);
    try std.testing.expectEqual(@as(u16, 2), rounded.advance_width);
    const underline = lineFromFontUnits(-125, 50, 75_497, 20, 25).?;
    try std.testing.expectEqual(@as(u16, 22), underline.y);
    try std.testing.expectEqual(@as(u16, 1), underline.height);
    try std.testing.expect(lineFromFontUnits(-125, 0, 75_497, 20, 25) == null);
    try std.testing.expect(lineFromFontUnits(
        std.math.maxInt(c.FT_Short),
        std.math.maxInt(c.FT_Short),
        std.math.maxInt(c.FT_Fixed),
        20,
        25,
    ) == null);
    try std.testing.expectError(error.InvalidMetrics, metricsFromExternal(-1, 0, 64, 18));
    try std.testing.expectError(error.InvalidMetrics, metricsFromExternal(1, 1, 64, 1));
    try std.testing.expectError(error.InvalidMetrics, metricsFromExternal(64, 64, 64, 1));
    try std.testing.expectError(
        error.InvalidMetrics,
        metricsFromExternal(
            @as(c.FT_Pos, std.math.maxInt(u16)) * 64 + 1,
            0,
            64,
            1,
        ),
    );
    try std.testing.expectError(
        error.InvalidMetrics,
        metricsFromExternal(std.math.maxInt(c.FT_Pos), 0, 64, 1),
    );
    try std.testing.expectEqual(
        @as(u16, 25),
        accommodateUnderscore(24, 25),
    );
    try std.testing.expectEqual(
        @as(u16, 24),
        accommodateUnderscore(24, 23),
    );
    try std.testing.expectError(error.InvalidPlacement, bitmapPlacement(
        @as(c_int, std.math.maxInt(i16)) + 1,
        0,
    ));
    try std.testing.expectError(error.InvalidPlacement, bitmapPlacement(
        0,
        @as(c_int, std.math.minInt(i16)) - 1,
    ));
}

test "metric extraction is stable without allocator input" {
    const fonts = @import("test_fonts");
    var set = try FontSet.init(std.testing.allocator, .{
        .primary = fonts.primary_font,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();
    const first = try metricsFromFace(set.faces[0].ft, 18);
    const second = try metricsFromFace(set.faces[0].ft, 18);
    try std.testing.expectEqualDeep(set.metrics, first);
    try std.testing.expectEqualDeep(first, second);
}

test "point and DPI conversion is exact and separately derived" {
    const value = PointSize{
        .points = 10.1,
        .dpi_x = 153,
        .dpi_y = 192,
    };
    try std.testing.expectEqual(@as(c.FT_F26Dot6, 647), try pointHeight26Dot6(value));
    try std.testing.expectEqual(@as(c.FT_UInt, 153), try dpiArgument(value.dpi_x));
    try std.testing.expectEqual(@as(c.FT_UInt, 192), try dpiArgument(value.dpi_y));
    try std.testing.expectEqual(@as(u16, 27), try nominalPixelHeight(.{ .points = value }));
    try std.testing.expectEqual(@as(u16, 34), try nominalPixelHeight(.{ .points = .{
        .points = 16.0,
        .dpi_x = 153,
        .dpi_y = 153,
    } }));
    try std.testing.expectError(error.InvalidConfig, dpiArgument(0));
    try std.testing.expectError(
        error.InvalidConfig,
        pointHeight26Dot6(.{
            .points = std.math.inf(f64),
            .dpi_x = 96,
            .dpi_y = 96,
        }),
    );
}

test "DPI changes configured metrics and natural raster" {
    const fonts = @import("test_fonts");
    const low = PointSize{
        .points = 12.0,
        .dpi_x = 96,
        .dpi_y = 96,
    };
    const high = PointSize{
        .points = 12.0,
        .dpi_x = 192,
        .dpi_y = 192,
    };
    var low_set = try FontSet.init(std.testing.allocator, .{
        .primary = fonts.symbol_font,
        .size = .{ .points = low },
    });
    defer low_set.deinit();
    var high_set = try FontSet.init(std.testing.allocator, .{
        .primary = fonts.symbol_font,
        .size = .{ .points = high },
    });
    defer high_set.deinit();
    try std.testing.expect(high_set.metrics.line_height > low_set.metrics.line_height);
    const low_glyph_id = c.FT_Get_Char_Index(low_set.faces[0].ft, 0xf303);
    const high_glyph_id = c.FT_Get_Char_Index(high_set.faces[0].ft, 0xf303);
    var low_raster = try low_set.rasterize(
        std.testing.allocator,
        0,
        low_glyph_id,
    );
    defer low_raster.deinit();
    var high_raster = try high_set.rasterize(
        std.testing.allocator,
        0,
        high_glyph_id,
    );
    defer high_raster.deinit();
    try std.testing.expect(
        low_raster.width != high_raster.width or
            low_raster.height != high_raster.height or
            !std.mem.eql(u8, low_raster.pixels, high_raster.pixels),
    );
}

test "normal FreeType owner produces only retained monochrome and gray modes" {
    const fonts = @import("test_fonts");
    const cases = .{
        .{ fonts.primary_font, c.FT_PIXEL_MODE_GRAY },
        .{ fonts.mono_font, c.FT_PIXEL_MODE_MONO },
    };
    inline for (cases) |case| {
        var set = try FontSet.init(std.testing.allocator, .{
            .primary = case[0],
            .size = .{ .pixels = if (case[1] == c.FT_PIXEL_MODE_MONO) 16 else 18 },
        });
        defer set.deinit();
        const glyph_id = c.FT_Get_Char_Index(set.faces[0].ft, 'A');
        var raster = try set.rasterize(
            std.testing.allocator,
            0,
            glyph_id,
        );
        raster.deinit();
        const slot = set.faces[0].ft.*.glyph orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(PixelMode, case[1]), slot.*.bitmap.pixel_mode);
    }
}

test "symbol glyph natural raster preserves source overhang" {
    const fonts = @import("test_fonts");
    var set = try FontSet.init(std.testing.allocator, .{
        .primary = fonts.symbol_font,
        .size = .{ .pixels = 18 },
    });
    defer set.deinit();
    const glyph_id = c.FT_Get_Char_Index(set.faces[0].ft, 0xf303);
    var mask = try set.rasterize(std.testing.allocator, 0, glyph_id);
    defer mask.deinit();
    try std.testing.expect(
        mask.left < 0 or
            @as(i32, mask.left) + mask.width > set.metrics.advance_width,
    );
}

test "HarfBuzz empty sentinels are rejected as failed owners" {
    try std.testing.expectError(error.HarfBuzzFont, requireNewHbFont(
        c.hb_font_get_empty(),
    ));
    try std.testing.expectError(error.HarfBuzzBuffer, requireNewHbBuffer(
        c.hb_buffer_get_empty(),
    ));
}

test "shaped missing glyph and cluster failures remain distinct" {
    var info = std.mem.zeroes(c.hb_glyph_info_t);
    try std.testing.expectError(error.InvalidGlyphIdentity, validateGlyphInfo(info, 1));
    info.codepoint = 1;
    info.cluster = 1;
    try std.testing.expectError(error.InvalidShapeResult, validateGlyphInfo(info, 1));
    info.cluster = 0;
    try validateGlyphInfo(info, 1);
}

test "raster byte bound rejects hostile dimensions exactly" {
    try std.testing.expectEqual(@as(usize, 4096), try rasterByteCount(64, 64));
    try std.testing.expectError(error.RasterTooLarge, rasterByteCount(
        std.math.maxInt(u16),
        std.math.maxInt(u16),
    ));
}

fn expectSyntheticAlpha(
    bytes: []const u8,
    mode: PixelMode,
    width: c_uint,
    height: c_uint,
    pitch: c_int,
    x: u16,
    y: u16,
    expected: u8,
) !void {
    const row_offset: usize = if (pitch < 0)
        @as(usize, @intCast(height - 1)) * @as(usize, @intCast(-pitch))
    else
        0;
    const bitmap = syntheticBitmap(
        mode,
        width,
        height,
        pitch,
        // zig-audit: acknowledge const_cast
        // reason: The external raster API requires a mutable pointer type for borrowed bytes; this path does not mutate the source storage.
        @constCast(bytes.ptr + row_offset),
    );
    const geometry = try bitmapGeometry(bitmap);
    try std.testing.expectEqual(@intFromPtr(bytes.ptr), @intFromPtr(geometry.source.?));
    try std.testing.expectEqual(expected, try bitmapAlpha(bytes, geometry, x, y));
}

fn expectBitmapError(
    expected: BitmapGeometryError,
    mode: PixelMode,
    width: c_uint,
    height: c_uint,
    pitch: c_int,
    buffer: ?[*]u8,
) !void {
    const bitmap = syntheticBitmap(mode, width, height, pitch, buffer);
    try std.testing.expectError(expected, bitmapGeometry(bitmap));
}

fn syntheticBitmap(
    mode: PixelMode,
    width: c_uint,
    height: c_uint,
    pitch: c_int,
    buffer: ?[*]u8,
) c.FT_Bitmap {
    var bitmap = std.mem.zeroes(c.FT_Bitmap);
    bitmap.pixel_mode = mode;
    bitmap.width = width;
    bitmap.rows = height;
    bitmap.pitch = pitch;
    bitmap.buffer = buffer;
    bitmap.num_grays = if (mode == c.FT_PIXEL_MODE_GRAY) 256 else 0;
    return bitmap;
}

test "premultiplied colour filtering respects negative pitch and transparent edges" {
    var pixels = [_]u8{
        0, 0, 255, 255, 128, 0,   0, 128,
        0, 0, 0,   0,   0,   255, 0, 255,
    };
    var bitmap = std.mem.zeroes(c.FT_Bitmap);
    bitmap.width = 2;
    bitmap.rows = 2;
    bitmap.pitch = -8;
    bitmap.pixel_mode = c.FT_PIXEL_MODE_BGRA;
    bitmap.buffer = pixels[8..].ptr;
    const geometry = try bitmapGeometry(bitmap);
    var output: [4]u8 = undefined;
    try copyScaledBitmap(geometry, 1, 1, true, &output);
    try std.testing.expectEqual(@as(u8, 160), output[3]);
    // Weighted source colours: red=255, green=255, blue=128, alpha=638.
    try std.testing.expectEqual(@as(u8, 102), output[0]);
    try std.testing.expectEqual(@as(u8, 102), output[1]);
    try std.testing.expectEqual(@as(u8, 51), output[2]);
    pixels = @splat(0);
    try copyScaledBitmap(try bitmapGeometry(bitmap), 1, 1, true, &output);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &output);
}

test "strike scaling preflights overflowing positions and extents" {
    const scale: RasterScale = .{ .numerator = std.math.maxInt(u16) * 64, .denominator = 1 };
    try std.testing.expect(!scale.fits(std.math.maxInt(i32)));
    try std.testing.expect(!scale.fits(std.math.minInt(i32)));
    try std.testing.expectError(error.InvalidPlacement, scale.position(std.math.maxInt(i32)));
    try std.testing.expectError(error.RasterTooLarge, scale.extent(std.math.maxInt(u16)));
}
