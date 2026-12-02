//! Bounded visual geometry for one caller-itemized horizontal text segment.
//! No bidi itemization, wrapping, editing, renderer or application policy.
const std = @import("std");
const text = @import("wattle_text");
const unicode = @import("wattle_unicode");

/// A short editable line is bounded explicitly; never truncate text silently.
pub const max_scalars = 512;
/// Maximum admitted UTF-8 source bytes.
/// Maximum admitted UTF-8 source bytes.
pub const max_bytes = max_scalars * 4;
/// Maximum admitted glyph occurrences in one segment.
/// Maximum admitted glyph occurrences in one segment.
pub const max_glyphs = 1024;

/// Physical 26.6 coordinates from the shaped pen, not logical UI pixels.
pub const Unit = i32;

/// The provenance of an admitted caret.
pub const CaretKind = enum { cluster_edge, font_caret };

/// One exact logical UTF-8 boundary and corresponding visual coordinate.
pub const Caret = struct {
    byte: u32,
    x: Unit,
    kind: CaretKind,
};

/// Half-open visual advance interval, not an ink or clipping rectangle.
pub const Interval = struct { left: Unit, right: Unit };

/// Layout admission and lifetime failures.
pub const Error = text.DetailedShapeError || text.CaretError || error{
    InvalidUtf8,
    LineLimit,
    UnsupportedControl,
    UnsupportedGeometry,
    RetiredLayout,
    WrongFont,
    UnavailableCaret,
    GenerationLimit,
    InvalidStorage,
};

/// Reusable transient shaping input and span storage. One serial caller
/// may prepare many retained segments with the same scratch.
pub const Scratch = struct {
    codepoints: [max_scalars]u32 = undefined,
    offsets: [max_scalars + 1]u32 = undefined,
    breaks: [max_scalars + 1]bool = undefined,
    spans: [max_scalars]text.ClusterSpan = undefined,
};

/// Caller-owned reusable line storage. Do not copy or reinitialize
/// it or mutate its backing buffers while borrowed. Keep its address stable while
/// handles are borrowed; no allocation or retained text borrow.
/// An admitted prepare attempt retires the previous handle, even on error.
/// Aliased storage is refused before retirement or any writes.
/// A returned view is valid until the next prepare or storage destruction.
pub const Storage = struct {
    generation: u64 = 0,
    ready: bool = false,
    bytes: []u8,
    byte_len: u32 = 0,
    glyphs: []text.Glyph,
    carets: []Caret,
    glyph_count: u32 = 0,
    caret_count: u32 = 0,
    boundary_count: u32 = 0,
    face: u8 = 0,
    font: ?*text.FontSet = null,
    direction: text.Direction = .left_to_right,
    advance: Unit = 0,

    /// Adopt disjoint caller-owned retention buffers. Their sizes are
    /// caller policy, bounded by this mechanism's admitted maxima.
    /// No allocation or data initialization is performed.
    pub fn init(bytes: []u8, glyphs: []text.Glyph, carets: []Caret) Error!Storage {
        if (bytes.len > max_bytes or glyphs.len > max_glyphs or carets.len == 0 or carets.len > max_scalars + 1)
            return error.InvalidStorage;
        const g = std.mem.sliceAsBytes(glyphs);
        const c = std.mem.sliceAsBytes(carets);
        if (overlap(bytes, g) or overlap(bytes, c) or overlap(g, c)) return error.AliasedStorage;
        return .{ .bytes = bytes, .glyphs = glyphs, .carets = carets };
    }

    /// Prepare exactly one caller-itemized horizontal segment. The caller
    /// supplies direction; it is responsible for bidi/script itemization
    /// and keeping this font alive. No hidden fallback or replacement.
    pub fn prepare(self: *Storage, font: *text.FontSet, shaper: *text.ShapeBuffer, scratch: *Scratch, bytes: []const u8, direction: text.Direction) Error!Line {
        // Check both independent owners and input before retirement.
        const own = std.mem.asBytes(self);
        const work = std.mem.asBytes(scratch);
        const g = std.mem.sliceAsBytes(self.glyphs);
        const c = std.mem.sliceAsBytes(self.carets);
        const retained = [_][]const u8{ self.bytes, g, c };
        if (overlap(own, work) or overlap(bytes, own) or overlap(bytes, work)) return error.AliasedStorage;
        for (retained, 0..) |part, index| {
            if (overlap(part, own) or overlap(part, work) or overlap(part, bytes)) return error.AliasedStorage;
            for (retained[0..index]) |prior| if (overlap(part, prior)) return error.AliasedStorage;
        }

        self.ready = false;
        if (self.generation == std.math.maxInt(u64)) return error.GenerationLimit;
        self.generation += 1;
        if (bytes.len > max_bytes or bytes.len > self.bytes.len) return error.LineLimit;
        var count: usize = 0;
        var boundaries: u32 = 1; // includes the end, also for empty input
        const printable = for (bytes) |byte| {
            if (byte < 0x20 or byte > 0x7e) break false;
        } else true;
        if (printable) {
            if (bytes.len > max_scalars) return error.LineLimit;
            for (bytes, 0..) |byte, index| {
                scratch.codepoints[index] = byte;
                scratch.offsets[index] = @intCast(index);
                scratch.breaks[index] = true;
            }
            count = bytes.len;
            boundaries += @intCast(count);
        } else {
            var at: usize = 0;
            var state: unicode.State = .{};
            while (at < bytes.len) {
                if (count == max_scalars) return error.LineLimit;
                const n = std.unicode.utf8ByteSequenceLength(bytes[at]) catch return error.InvalidUtf8;
                if (n > bytes.len - at) return error.InvalidUtf8;
                const cp = std.unicode.utf8Decode(bytes[at..][0..n]) catch return error.InvalidUtf8;
                if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029 or cp == 0x061c or cp == 0x200e or cp == 0x200f or (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069)) return error.UnsupportedControl;
                scratch.codepoints[count] = cp;
                scratch.offsets[count] = @intCast(at);
                scratch.breaks[count] = state.push(cp) catch return error.InvalidUtf8;
                if (scratch.breaks[count]) boundaries += 1;
                at += n;
                count += 1;
            }
        }
        scratch.offsets[count] = @intCast(bytes.len);
        scratch.breaks[count] = true;
        // This capacity covers every admitted logical grapheme boundary,
        // even if some geometry proves unavailable.
        if (boundaries > self.carets.len) return error.InsufficientCarets;
        self.caret_count = 0;
        self.advance = 0;
        self.glyph_count = 0;
        self.face = 0;
        self.boundary_count = boundaries;
        self.direction = direction;
        self.font = font;
        if (count == 0) {
            self.appendCaret(0, 0, .cluster_edge);
        } else {
            const shaped = try font.shapeDetailed(shaper, .{
                .codepoints = scratch.codepoints[0..count],
                .clusters = scratch.offsets[0..count],
            }, direction, self.glyphs, &scratch.spans);
            self.face = shaped.run.face_index;
            self.glyph_count = @intCast(shaped.run.glyphs.len);
            if (shaped.direction != direction) return error.UnsupportedGeometry;
            const rtl = direction == .right_to_left;
            var pen: i64 = 0;
            for (shaped.spans) |span| {
                const group = shaped.run.glyphs[span.glyph_start..span.glyph_after];
                var width: i64 = 0;
                for (group) |glyph| {
                    if (glyph.y_advance != 0) return error.UnsupportedGeometry;
                    width += glyph.x_advance;
                }
                if (width < 0 or pen + width > std.math.maxInt(Unit)) return error.UnsupportedGeometry;
                const start = span.scalar_start;
                const end = span.scalar_after;
                const left = if (rtl) end else start;
                const right = if (rtl) start else end;
                if (scratch.breaks[left]) self.appendCaret(scratch.offsets[left], @intCast(pen), .cluster_edge);
                // Admit GDEF only for an unambiguous one-glyph cluster
                // with one grapheme per input scalar. Combining clusters
                // can have fewer graphemes than components; do not guess
                // that correspondence. Font coordinates must be ordered
                // and strictly inside the actual shaped advance interval.
                if (group.len == 1 and end - start > 1 and scratch.breaks[start] and scratch.breaks[end]) {
                    const all_components = for (scratch.breaks[start..end]) |br| {
                        if (!br) break false;
                    } else true;
                    const glyph = group[0];
                    if (all_components and glyph.x_offset == 0 and glyph.x_advance == try font.glyphHorizontalAdvance(self.face, glyph.id)) {
                        var positions: [text.max_ligature_carets]i32 = undefined;
                        const carets = font.ligatureCarets(self.face, glyph.id, direction, &positions) catch |err| switch (err) {
                            error.CaretLimit, error.InsufficientCarets => &.{},
                            else => return err,
                        };
                        if (carets.len == end - start - 1) {
                            var prior: i64 = 0;
                            const usable = for (carets) |raw| {
                                const x = @as(i64, glyph.x_offset) + raw;
                                if (x <= prior or x >= width) break false;
                                prior = x;
                            } else true;
                            if (usable) {
                                for (carets, 0..) |raw, index| {
                                    const logical = if (rtl) end - 1 - @as(u32, @intCast(index)) else start + 1 + @as(u32, @intCast(index));
                                    self.appendCaret(scratch.offsets[logical], @intCast(pen + glyph.x_offset + raw), .font_caret);
                                }
                            }
                        }
                    }
                }
                pen += width;
                if (scratch.breaks[right]) self.appendCaret(scratch.offsets[right], @intCast(pen), .cluster_edge);
            }
            self.advance = @intCast(pen);
        }
        @memcpy(self.bytes[0..bytes.len], bytes);
        self.byte_len = @intCast(bytes.len);
        self.ready = true;
        return .{ .storage = self, .generation = self.generation };
    }

    fn appendCaret(self: *Storage, byte: u32, x: Unit, kind: CaretKind) void {
        if (self.caret_count != 0) {
            const last = self.carets[self.caret_count - 1];
            // Adjacent shaped groups share the same logical edge.
            if (last.byte == byte) {
                std.debug.assert(last.x == x);
                return;
            }
            std.debug.assert(last.x <= x);
            std.debug.assert(if (self.direction == .left_to_right) last.byte < byte else last.byte > byte);
        }
        std.debug.assert(self.caret_count < self.carets.len);
        self.carets[self.caret_count] = .{ .byte = byte, .x = x, .kind = kind };
        self.caret_count += 1;
    }
};

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

/// Checked borrowed occurrence of one prepared segment. Querying does not
/// shape again. Caller must keep storage and the font owner alive.
pub const Line = struct {
    storage: *const Storage,
    generation: u64,

    fn admitted(self: Line) error{RetiredLayout}!*const Storage {
        if (!self.storage.ready or self.storage.generation != self.generation) return error.RetiredLayout;
        return self.storage;
    }

    /// Compare the exact live font, direction and copied source bytes.
    /// The caller must invalidate when changing its font fallback policy.
    pub fn matches(self: Line, font: *text.FontSet, bytes: []const u8, direction: text.Direction) error{RetiredLayout}!bool {
        const s = try self.admitted();
        return s.font == font and s.direction == direction and std.mem.eql(u8, s.bytes[0..s.byte_len], bytes);
    }

    /// Return the same shaped glyphs that supplied this geometry.
    /// Refuse a different font occurrence, even at identical size.
    pub fn run(self: Line, font: *text.FontSet) error{ RetiredLayout, WrongFont }!text.Run {
        const s = try self.admitted();
        if (s.font != font) return error.WrongFont;
        return .{ .face_index = s.face, .glyphs = s.glyphs[0..s.glyph_count] };
    }

    /// Exact horizontal shaped advance.
    pub fn width(self: Line) error{RetiredLayout}!Unit {
        return (try self.admitted()).advance;
    }

    /// True when every Unicode grapheme boundary has admitted geometry.
    /// False is an explicit limitation, not a fallback to prefix shaping.
    pub fn complete(self: Line) error{RetiredLayout}!bool {
        const s = try self.admitted();
        return s.caret_count == s.boundary_count;
    }

    /// Borrow the visual-order caret array until storage is prepared again.
    pub fn carets(self: Line) error{RetiredLayout}![]const Caret {
        const s = try self.admitted();
        return s.carets[0..s.caret_count];
    }

    /// Resolve a logical UTF-8 boundary in O(log n), including RTL.
    /// A non-grapheme boundary or unavailable interior caret is refused.
    pub fn caret(self: Line, byte: u32) error{ RetiredLayout, UnavailableCaret }!Caret {
        const s = try self.admitted();
        const rtl = s.direction == .right_to_left;
        const points = s.carets[0..s.caret_count];
        var lo: usize = 0;
        var hi: usize = points.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (if (rtl) points[mid].byte > byte else points[mid].byte < byte) lo = mid + 1 else hi = mid;
        }
        if (lo == points.len or points[lo].byte != byte) return error.UnavailableCaret;
        return points[lo];
    }

    /// Nearest admitted visual caret, clamped at either end.
    /// Exact ties prefer the preceding visual position; equal-position
    /// stops use the first exact hit in visual order.
    pub fn hitTest(self: Line, x: i64) error{RetiredLayout}!Caret {
        const points = try self.carets();
        var lo: usize = 0;
        var hi: usize = points.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (points[mid].x < x) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return points[0];
        if (lo == points.len) return points[lo - 1];
        if (points[lo].x == x) return points[lo];
        // x is strictly between admitted nonnegative bounded positions.
        return if (x - points[lo - 1].x <= points[lo].x - x) points[lo - 1] else points[lo];
    }

    /// Resolve a logical interval to its visual advance span. One segment
    /// has a single interval; full bidi lines may need multiple intervals.
    pub fn selection(self: Line, a: u32, b: u32) error{ RetiredLayout, UnavailableCaret }!Interval {
        const x = (try self.caret(a)).x;
        const y = (try self.caret(b)).x;
        return .{ .left = @min(x, y), .right = @max(x, y) };
    }
};
