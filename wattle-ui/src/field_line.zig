//! Retained editable-line geometry shared by painting, the caret and pointer hits.
const std = @import("std");
const text = @import("wattle_text");
const visual = @import("wattle_text_visual");
const display = @import("wattle_ui_display");

/// Classify a layout refusal without swallowing renderer or allocation failures.
// zig-audit: acknowledge anyerror
// reason: Field callers can classify the complete preparation error union.
pub fn isLayoutRefusal(failure: anyerror) bool {
    return switch (failure) {
        error.LineLimit, error.DisplayLimit, error.MissingGlyph, error.UnsupportedFormatting, error.UnknownScript, error.ConflictingScripts, error.AmbiguousScript, error.UnattachedControl, error.SplitGraphemeLevel, error.NonContiguousItem, error.BracketLimit, error.SubstitutionBoundary, error.UnsupportedGeometry, error.UnavailableCaret, error.UnavailableBoundary, error.InsufficientGlyphs, error.InsufficientRuns, error.InsufficientCarets, error.InsufficientStops => true,
        else => false,
    };
}

/// Reveal a caret in the supplied usable width, reserving its stroke at the caller.
pub fn reveal(advance: f32, caret: f32, available: f32, previous: f32) f32 {
    const maximum = @max(0, advance - available);
    var next = std.math.clamp(previous, 0, maximum);
    if (caret < next) next = caret;
    if (caret > next + available) next = caret - available;
    return std.math.clamp(next, 0, maximum);
}

/// Retain one shaped line at a stable address. The caller supplies the memory,
/// font owner, capacity, and source text; the cache owns no window or editor.
/// A warm prepare of the same bytes and painter returns the same occurrence.
pub fn Cache(comptime capacity: usize) type {
    if (capacity == 0 or capacity > visual.max_bytes) @compileError("invalid retained field byte capacity");
    const run_capacity: usize = @min(capacity, visual.max_runs);
    const boundary_capacity: usize = @min(capacity + 1, visual.max_boundaries);
    return struct {
        const Self = @This();
        const options: visual.Options = .{ .missing_carets = .interpolate };

        bytes: [capacity]u8 = undefined,
        glyphs: [@min(capacity * 4, visual.max_glyphs)]text.Glyph = undefined,
        runs: [run_capacity]visual.Run = undefined,
        stops: [@min(run_capacity * 2, visual.max_stops)]visual.Stop = undefined,
        boundaries: [boundary_capacity]visual.Boundary = undefined,
        scratch: visual.Scratch = .{},
        substituted: [capacity]u8 = undefined,
        edges: [boundary_capacity]display.Edge = undefined,
        cache_source: [capacity]u8 = undefined,
        cache_len: usize = 0,
        storage: visual.Storage = undefined,
        projection: ?display.Projection = null,
        value: ?visual.Line = null,

        /// Initialize in place before lending out a line or changing painters.
        pub fn init(self: *Self) !void {
            self.* = .{};
            self.storage = try visual.Storage.init(&self.bytes, &self.glyphs, &self.runs, &self.stops, &self.boundaries);
        }

        /// Prepare the exact source, projecting missing glyphs for display only.
        // zig-audit: acknowledge anytype
        // reason: CPU and GPU painters borrow different exact canvas owners.
        pub fn prepare(self: *Self, painter: anytype, source: []const u8) !visual.Line {
            if (self.value) |prior| {
                if (std.mem.eql(u8, source, self.cache_source[0..self.cache_len])) {
                    if (try painter.matchesVisual(prior, if (self.projection) |p| p.bytes else source, options)) return prior;
                }
            }
            self.value = null;
            self.projection = null;
            if (source.len > capacity) return error.LineLimit;
            const value = painter.prepareVisual(&self.storage, &self.scratch, source, options) catch |failure| switch (failure) {
                error.MissingGlyph => blk: {
                    const projection = try painter.projectMissing(source, &self.substituted, &self.edges);
                    self.projection = projection;
                    break :blk try painter.prepareVisual(&self.storage, &self.scratch, projection.bytes, options);
                },
                else => return failure,
            };
            if (!try value.complete()) return error.UnavailableCaret;
            @memcpy(self.cache_source[0..source.len], source);
            self.cache_len = source.len;
            self.value = value;
            return value;
        }

        /// Map a source byte to the prepared line's displayed byte coordinate.
        pub fn displayOffset(self: *const Self, source: usize) !u32 {
            if (self.value == null or source > self.cache_len) return error.InvalidRange;
            if (self.projection) |p| return p.displayOffset(@intCast(source));
            return @intCast(source);
        }

        /// Resolve a physical x relative to the shaped line to an original byte.
        /// The caller owns clipping, scrolling and the painted occurrence.
        pub fn hit(self: *const Self, physical_x: f32) !visual.Stop {
            if (!std.math.isFinite(physical_x)) return error.InvalidGeometry;
            const line = self.value orelse return error.InvalidRange;
            var point = try line.hitTest(@intFromFloat(std.math.clamp(@as(f64, physical_x) * 64, -2147483648, 2147483647)));
            if (self.projection) |p| point.byte = try p.sourceOffset(point.byte);
            return point;
        }
    };
}
