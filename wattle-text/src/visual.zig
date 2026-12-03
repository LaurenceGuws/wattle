//! Retained visual runs and logical grapheme geometry for one unwrapped
//! editable paragraph. No renderer, editing, IME, or font discovery.
const std = @import("std");
const text = @import("wattle_text");
const segment = @import("wattle_text_line");
const bidi = @import("wattle_unicode_bidi");
const planner = @import("visual_plan.zig");

/// Maximum admitted UTF-8 source bytes.
pub const max_bytes = segment.max_bytes;
/// Maximum admitted source scalars and visual runs.
pub const max_runs = segment.max_scalars;
/// Maximum glyphs across all shaped items.
pub const max_glyphs = segment.max_glyphs;
/// Maximum visual stops, including both sides of item boundaries.
pub const max_stops = max_runs * 2;
/// Maximum logical grapheme boundary entries.
pub const max_boundaries = max_runs + 1;
comptime {
    if (bidi.max_scalars != max_runs) @compileError("visual layout requires matching bidi and segment scalar capacities");
}

/// Physical 26.6 pen coordinate.
pub const Unit = segment.Unit;
/// Explicit base paragraph direction.
pub const Base = bidi.Base;
/// Scalar-level field control admission (not full layout admission).
pub fn admitsControl(scalar: u21) bool {
    if (!planner.admitsControl(scalar)) return false;
    const class = bidi.class(scalar) catch return false;
    return class != .bn or planner.admitsRemoved(scalar);
}
/// Provenance of an exact or estimated caret.
pub const CaretKind = segment.CaretKind;
/// A half-open visual advance interval.
pub const Interval = segment.Interval;
/// Layout, source, capacity and lifetime refusals.
pub const Error = segment.Error || planner.Error || error{ InsufficientRuns, InsufficientStops, InsufficientIntervals, InvalidRange };
/// Sentinel in Boundary: no admitted stop for that affinity.
pub const unavailable_stop: u16 = std.math.maxInt(u16);
const none = unavailable_stop;

/// Caller policy for one preparation. Interpolation is opt-in and
/// tagged; strict preparation may retain incomplete interior geometry.
pub const Options = struct {
    base: Base = .auto_ltr,
    missing_carets: segment.MissingCaretPolicy = .strict,
};

/// Which logical side of a boundary supplies the visual position.
pub const Affinity = enum { upstream, downstream };
/// A visual stop may serve one or both logical affinities.
pub const Side = enum { upstream, downstream, both };

/// One retained visual caret occurrence, including its provenance.
pub const Stop = struct {
    byte: u32,
    x: Unit,
    kind: CaretKind,
    side: Side,
};

/// Logical boundary index. The two optional indices refer to retained
/// visual stops; absent geometry is represented explicitly.
pub const Boundary = struct {
    byte: u32,
    upstream: u16 = none,
    downstream: u16 = none,
};

/// One contextual shaped item in left-to-right visual order.
/// Glyph and caret ranges refer to the retained drawing/stop arrays.
pub const Run = struct {
    start: u32,
    end: u32,
    x: Unit,
    advance: Unit,
    glyph_first: u16,
    glyph_after: u16,
    stop_first: u16,
    stop_after: u16,
    face_index: u8,
    level: u8,
    script: [4]u8,
};

/// Reusable transient plan/shape storage, shared serially across lines.
pub const Scratch = struct {
    plan: planner.Plan = .{},
    spans: [max_runs]text.ClusterSpan = undefined,
    carets: [max_boundaries]segment.Caret = undefined,
};

/// Caller-selected, disjoint retention arrays. The owner must remain at
/// a stable address; do not modify its buffers during a borrow.
/// Admitted prepare attempts retire the previous occurrence on error.
pub const Storage = struct {
    bytes: []u8,
    glyphs: []text.Glyph,
    runs: []Run,
    stops: []Stop,
    boundaries: []Boundary,
    byte_len: usize = 0,
    glyph_count: usize = 0,
    run_count: usize = 0,
    stop_count: usize = 0,
    boundary_count: usize = 0,
    estimated_count: u32 = 0,
    paragraph_level: u8 = 0,
    advance: Unit = 0,
    font: ?*text.FontSet = null,
    options: Options = .{},
    generation: u64 = 0,
    ready: bool = false,
    complete_geometry: bool = false,

    /// Adopt disjoint caller-sized arrays; no allocation or initialization.
    pub fn init(bytes: []u8, glyphs: []text.Glyph, runs: []Run, stops: []Stop, boundaries: []Boundary) Error!Storage {
        if (bytes.len > max_bytes or glyphs.len > max_glyphs or runs.len > max_runs or stops.len == 0 or stops.len > max_stops or boundaries.len == 0 or boundaries.len > max_boundaries) return error.InvalidStorage;
        const result: Storage = .{ .bytes = bytes, .glyphs = glyphs, .runs = runs, .stops = stops, .boundaries = boundaries };
        const retained = result.parts();
        for (retained, 0..) |part, i| {
            for (retained[0..i]) |prior| if (overlap(part, prior)) return error.AliasedStorage;
        }
        return result;
    }

    fn parts(self: *const Storage) [5][]const u8 {
        return .{ self.bytes, std.mem.sliceAsBytes(self.glyphs), std.mem.sliceAsBytes(self.runs), std.mem.sliceAsBytes(self.stops), std.mem.sliceAsBytes(self.boundaries) };
    }

    /// Prepare one complete visual line with contextual shaping of
    /// grapheme-safe items. No missing-glyph substitution: a missing
    /// configured face, unresolved script or unsupported control refuses.
    /// Exact caller source is copied only on success.
    pub fn prepare(self: *Storage, font: *text.FontSet, shaper: *text.ShapeBuffer, scratch: *Scratch, bytes: []const u8, options: Options) Error!Line {
        const own = std.mem.asBytes(self);
        const work = std.mem.asBytes(scratch);
        if (overlap(own, work) or overlap(bytes, own) or overlap(bytes, work)) return error.AliasedStorage;
        const retained = self.parts();
        for (retained, 0..) |part, i| {
            if (overlap(part, own) or overlap(part, work) or overlap(part, bytes)) return error.AliasedStorage;
            for (retained[0..i]) |prior| if (overlap(part, prior)) return error.AliasedStorage;
        }
        self.ready = false;
        if (self.generation == std.math.maxInt(u64)) return error.GenerationLimit;
        self.generation += 1;
        if (bytes.len > self.bytes.len or bytes.len > max_bytes) return error.LineLimit;

        const plan = &scratch.plan;
        try plan.prepare(bytes, font, options.base);
        if (plan.count > self.runs.len) return error.InsufficientRuns;
        var count: usize = 0;
        for (plan.breaks[0 .. plan.length + 1]) |br| if (br) {
            count += 1;
        };
        if (count > self.boundaries.len) return error.InsufficientCarets;
        // Worst case includes every grapheme stop and one extra at
        // each internal item edge, even if strict geometry omits some.
        const stop_limit = if (plan.count == 0) 1 else count + plan.count - 1;
        if (stop_limit > self.stops.len) return error.InsufficientStops;

        self.boundary_count = 0;
        for (plan.breaks[0 .. plan.length + 1], plan.offsets[0 .. plan.length + 1]) |br, byte| {
            if (!br) continue;
            self.boundaries[self.boundary_count] = .{ .byte = byte };
            self.boundary_count += 1;
        }
        self.glyph_count = 0;
        self.run_count = 0;
        self.stop_count = 0;
        self.estimated_count = 0;
        self.advance = 0;
        self.paragraph_level = plan.paragraph_level;
        self.options = options;
        self.font = font;
        if (plan.count == 0) {
            self.stops[0] = .{ .byte = 0, .x = 0, .kind = .cluster_edge, .side = .both };
            self.boundaries[0].upstream = 0;
            self.boundaries[0].downstream = 0;
            self.stop_count = 1;
        }
        for (plan.order[0..plan.count]) |id| {
            const planned = plan.runs[id];
            const item = planned.item;
            const glyph_first = self.glyph_count;
            const shaped = try font.shapeItem(shaper, plan.context(), item, self.glyphs[glyph_first..], &scratch.spans);
            if (shaped.run.face_index != item.face_index or shaped.direction != item.direction) return error.UnsupportedGeometry;
            const geometry = try segment.deriveGeometry(font, shaped, plan.offsets[item.start .. item.end + 1], plan.breaks[item.start .. item.end + 1], &scratch.carets, options.missing_carets);
            if (@as(i64, self.advance) + geometry.advance > std.math.maxInt(Unit)) return error.UnsupportedGeometry;
            const start = plan.offsets[item.start];
            const end = plan.offsets[item.end];
            const stop_first = self.stop_count;
            for (geometry.carets) |caret| {
                const side: Side = if (caret.byte == start) .downstream else if (caret.byte == end) .upstream else .both;
                const stop: Stop = .{ .byte = caret.byte, .x = self.advance + caret.x, .kind = caret.kind, .side = side };
                const boundary = self.findBoundary(caret.byte) orelse return error.UnsupportedGeometry;
                const index: u16 = @intCast(self.stop_count);
                if (side != .downstream) {
                    if (self.boundaries[boundary].upstream != none) return error.UnsupportedGeometry;
                    self.boundaries[boundary].upstream = index;
                }
                if (side != .upstream) {
                    if (self.boundaries[boundary].downstream != none) return error.UnsupportedGeometry;
                    self.boundaries[boundary].downstream = index;
                }
                self.stops[self.stop_count] = stop;
                self.stop_count += 1;
            }
            self.glyph_count += shaped.run.glyphs.len;
            self.runs[self.run_count] = .{
                .start = start,
                .end = end,
                .x = self.advance,
                .advance = geometry.advance,
                .glyph_first = @intCast(glyph_first),
                .glyph_after = @intCast(self.glyph_count),
                .stop_first = @intCast(stop_first),
                .stop_after = @intCast(self.stop_count),
                .face_index = item.face_index,
                .level = planned.level,
                .script = item.script,
            };
            self.run_count += 1;
            self.advance += geometry.advance;
            self.estimated_count += geometry.estimated_count;
        }
        self.complete_geometry = for (self.boundaries[0..self.boundary_count]) |boundary| {
            if (boundary.upstream == none and boundary.downstream == none) break false;
        } else true;
        @memcpy(self.bytes[0..bytes.len], bytes);
        self.byte_len = bytes.len;
        self.ready = true;
        return .{ .storage = self, .generation = self.generation };
    }

    fn findBoundary(self: *const Storage, byte: u32) ?usize {
        const values = self.boundaries[0..self.boundary_count];
        var lo: usize = 0;
        var hi = values.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (values[mid].byte < byte) lo = mid + 1 else hi = mid;
        }
        return if (lo < values.len and values[lo].byte == byte) lo else null;
    }

    fn atBoundary(self: *const Storage, byte: u32, affinity: Affinity) Error!Stop {
        const index = self.findBoundary(byte) orelse return error.UnavailableCaret;
        const boundary = self.boundaries[index];
        const preferred = if (affinity == .upstream) boundary.upstream else boundary.downstream;
        const other = if (affinity == .upstream) boundary.downstream else boundary.upstream;
        const stop = if (preferred != none) preferred else other;
        if (stop == none) return error.UnavailableCaret;
        return self.stops[stop];
    }
};

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

/// Exact retained drawing arrays, borrowed until the next preparation.
pub const Drawing = struct { runs: []const Run, glyphs: []const text.Glyph };

/// Checked borrowed occurrence. Queries never reshape or mutate text.
pub const Line = struct {
    storage: *const Storage,
    generation: u64,

    fn admitted(self: Line) error{RetiredLayout}!*const Storage {
        if (!self.storage.ready or self.storage.generation != self.generation) return error.RetiredLayout;
        return self.storage;
    }

    /// Verify exact font, source and preparation policy before reuse.
    /// Invalidate on caller-driven fallback-policy changes.
    pub fn matches(self: Line, font: *text.FontSet, bytes: []const u8, options: Options) Error!bool {
        const s = try self.admitted();
        return s.font == font and std.meta.eql(s.options, options) and std.mem.eql(u8, s.bytes[0..s.byte_len], bytes);
    }

    /// Borrow the exact glyphs and pen origins used for visual geometry.
    pub fn drawing(self: Line, font: *text.FontSet) Error!Drawing {
        const s = try self.admitted();
        if (s.font != font) return error.WrongFont;
        return .{ .runs = s.runs[0..s.run_count], .glyphs = s.glyphs[0..s.glyph_count] };
    }

    /// Exact total horizontal shaped advance.
    pub fn width(self: Line) Error!Unit {
        return (try self.admitted()).advance;
    }

    /// Resolved paragraph base level (zero or one).
    pub fn paragraphLevel(self: Line) Error!u8 {
        return (try self.admitted()).paragraph_level;
    }

    /// True when every logical grapheme boundary has an admitted stop.
    /// Interpolated geometry can be complete without being exact.
    pub fn complete(self: Line) Error!bool {
        return (try self.admitted()).complete_geometry;
    }

    /// Count of explicitly estimated visual stops.
    pub fn estimatedCount(self: Line) Error!u32 {
        return (try self.admitted()).estimated_count;
    }

    /// Exact logical grapheme boundary map, including unavailable stops.
    pub fn logicalBoundaries(self: Line) Error![]const Boundary {
        const s = try self.admitted();
        return s.boundaries[0..s.boundary_count];
    }

    /// Borrow stops in visual order (ties retain item order).
    pub fn visualStops(self: Line) Error![]const Stop {
        const s = try self.admitted();
        return s.stops[0..s.stop_count];
    }

    /// Resolve a logical byte boundary with explicit affinity. At a
    /// one-sided endpoint, the sole admitted stop serves either request.
    pub fn caret(self: Line, byte: u32, affinity: Affinity) Error!Stop {
        return (try self.admitted()).atBoundary(byte, affinity);
    }

    /// Nearest admitted visual stop. Ties prefer the preceding visual
    /// position; an exact equal-x hit chooses the first occurrence.
    pub fn hitTest(self: Line, x: i64) Error!Stop {
        const points = try self.visualStops();
        var lo: usize = 0;
        var hi = points.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (points[mid].x < x) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return points[0];
        if (lo == points.len) return points[lo - 1];
        if (points[lo].x == x) return points[lo];
        return if (x - points[lo - 1].x <= points[lo].x - x) points[lo - 1] else points[lo];
    }

    /// Map a logical selection to sorted disjoint visual advance spans,
    /// coalescing touching intervals. Refuse unavailable endpoints or
    /// short/aliased destination before publishing any output.
    pub fn selection(self: Line, a: u32, b: u32, output: []Interval) Error![]const Interval {
        const s = try self.admitted();
        const out = std.mem.sliceAsBytes(output);
        if (overlap(out, std.mem.asBytes(s))) return error.AliasedStorage;
        for (s.parts()) |part| if (overlap(out, part)) return error.AliasedStorage;
        const first = @min(a, b);
        const after = @max(a, b);
        if (after > s.byte_len) return error.InvalidRange;
        if (s.findBoundary(first) == null or s.findBoundary(after) == null) return error.UnavailableCaret;
        if (first == after) {
            // zig-audit: acknowledge discard
            // reason: A collapsed selection still validates the caret boundary.
            _ = try s.atBoundary(first, .downstream);
            return output[0..0];
        }
        var intervals: [max_runs]Interval = undefined;
        var count: usize = 0;
        for (s.runs[0..s.run_count]) |run| {
            const start = @max(first, run.start);
            const end = @min(after, run.end);
            if (start >= end) continue;
            const x = (try s.atBoundary(start, .downstream)).x;
            const y = (try s.atBoundary(end, .upstream)).x;
            const interval: Interval = .{ .left = @min(x, y), .right = @max(x, y) };
            if (interval.left == interval.right) continue;
            if (count != 0 and interval.left <= intervals[count - 1].right) {
                intervals[count - 1].right = @max(intervals[count - 1].right, interval.right);
            } else {
                intervals[count] = interval;
                count += 1;
            }
        }
        if (count > output.len) return error.InsufficientIntervals;
        @memcpy(output[0..count], intervals[0..count]);
        return output[0..count];
    }
};
