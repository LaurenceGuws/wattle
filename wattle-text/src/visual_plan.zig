//! Bounded script/face planning for one editable horizontal paragraph.
//! The caller supplies ordered font coverage; no discovery or replacement.
const std = @import("std");
const text = @import("wattle_text");
const unicode = @import("wattle_unicode");
const bidi = @import("wattle_unicode_bidi");
const script = @import("wattle_unicode_script");
const segment = @import("wattle_text_line");
const Set = std.EnumSet(script.Script);
const limit = segment.max_scalars;

/// Bounded planning refusals, before any line is published.
pub const Error = text.ItemShapeError || bidi.Error || unicode.Error || error{
    InvalidUtf8,
    LineLimit,
    UnsupportedFormatting,
    SplitGraphemeLevel,
    UnknownScript,
    ConflictingScripts,
    UnattachedControl,
    AmbiguousScript,
    NonContiguousItem,
    BracketLimit,
};

/// One explicit contextual item and its resolved embedding level.
pub const Planned = struct { item: text.Item, level: u8 };
const Cluster = struct {
    start: u16,
    end: u16,
    candidates: Set,
    chosen: ?script.Script,
    unconstrained: bool,
    level: u8,
    face: u8,
};

/// Single-line field control admission, shared with explicit display
/// projection. Grapheme attachment and bidi constraints are checked later.
pub fn admitsControl(scalar: u21) bool {
    return !(scalar < 0x20 or (scalar >= 0x7f and scalar <= 0x9f) or scalar == 0x2028 or scalar == 0x2029 or scalar == 0x061c or scalar == 0x200e or scalar == 0x200f or (scalar >= 0x202a and scalar <= 0x202e) or (scalar >= 0x2066 and scalar <= 0x2069));
}

/// Removed scalar classes which may remain in an attached grapheme's
/// original shaping context.
pub fn admitsRemoved(scalar: u21) bool {
    return scalar == 0x200c or scalar == 0x200d or (scalar >= 0xe0020 and scalar <= 0xe007f);
}

/// Reusable plan scratch; not a retained public line result.
pub const Plan = struct {
    scalars: [limit]u32 = undefined,
    offsets: [limit + 1]u32 = undefined,
    breaks: [limit + 1]bool = undefined,
    cp: [limit]u21 = undefined,
    clusters: [limit]Cluster = undefined,
    runs: [limit]Planned = undefined,
    order: [limit]u16 = undefined,
    ids: [limit]u16 = undefined,
    bidi_work: bidi.Scratch = undefined,
    length: usize = 0,
    count: usize = 0,
    paragraph_level: u8 = 0,

    /// Build a grapheme-safe logical item partition and visual permutation.
    pub fn prepare(self: *Plan, bytes: []const u8, font: *text.FontSet, base: bidi.Base) Error!void {
        self.count = 0;
        self.length = 0;
        if (bytes.len > segment.max_bytes) return error.LineLimit;
        const ascii = for (bytes) |c| {
            if (c < 0x20 or c > 0x7e) break false;
        } else true;
        if (ascii) {
            if (bytes.len > limit) return error.LineLimit;
            self.length = bytes.len;
            var latin = false;
            for (bytes, 0..) |c, i| {
                self.scalars[i] = c;
                self.cp[i] = c;
                self.offsets[i] = @intCast(i);
                self.breaks[i] = true;
                latin = latin or std.ascii.isAlphabetic(c);
            }
            self.offsets[bytes.len] = @intCast(bytes.len);
            self.breaks[bytes.len] = true;
            if (bytes.len == 0) {
                self.paragraph_level = if (base == .right_to_left) 1 else 0;
                return;
            }
            // Printable ASCII auto/LTR with full primary coverage:
            // all levels zero and all script/face choices compatible.
            if (base != .right_to_left and (try font.faceFor(self.scalars[0..self.length])) == @as(?u8, 0)) {
                self.runs[0] = .{ .level = 0, .item = .{ .start = 0, .end = @intCast(self.length), .face_index = 0, .script = if (latin) "Latn".* else "Zyyy".*, .direction = .left_to_right } };
                self.count = 1;
                self.order[0] = 0;
                self.paragraph_level = 0;
                return;
            }
        } else {
            var state: unicode.State = .{};
            var it = (std.unicode.Utf8View.init(bytes) catch return error.InvalidUtf8).iterator();
            var at: u32 = 0;
            while (it.nextCodepointSlice()) |slice| {
                if (self.length == limit) return error.LineLimit;
                const scalar = std.unicode.utf8Decode(slice) catch return error.InvalidUtf8;
                // Explicit bidi controls are handled by the Unicode
                // algorithm, but not yet presented by this field layout.
                if (!admitsControl(scalar)) return error.UnsupportedFormatting;
                self.cp[self.length] = scalar;
                self.scalars[self.length] = scalar;
                self.offsets[self.length] = at;
                self.breaks[self.length] = try state.push(scalar);
                at += @intCast(slice.len);
                self.length += 1;
            }
            self.offsets[self.length] = at;
            self.breaks[self.length] = true;
        }
        const resolved = try bidi.resolve(self.cp[0..self.length], base, &self.bidi_work);
        self.paragraph_level = resolved.paragraph_level;
        var n: usize = 0;
        var first: usize = 0;
        while (first < self.length) {
            var end = first + 1;
            while (!self.breaks[end]) : (end += 1) {}
            var candidates: Set = .full;
            candidates.remove(.zyyy);
            candidates.remove(.zinh);
            candidates.remove(.zzzz);
            var unconstrained = true;
            var preferred: ?script.Script = null;
            var level: ?u8 = null;
            var prefer_common = false;
            for (self.cp[first..end], resolved.levels[first..end]) |scalar, embedding| {
                if (embedding == bidi.removed_level) {
                    if (!admitsRemoved(scalar)) return error.UnsupportedFormatting;
                } else {
                    if (level) |prior| {
                        if (prior != embedding) return error.SplitGraphemeLevel;
                    } else level = embedding;
                }
                prefer_common = prefer_common or (try unicode.property(scalar)) == .extended_pictographic;
                const p = try script.properties(scalar);
                if (p.primary == .zzzz) {
                    // Private-use scalars have font-defined glyphs but no
                    // Unicode script. Treat them as Common for shaping only;
                    // the exact source, bidi levels and face checks stay intact.
                    switch (scalar) {
                        0xe000...0xf8ff, 0xf0000...0xffffd, 0x100000...0x10fffd => {
                            prefer_common = true;
                            continue;
                        },
                        else => return error.UnknownScript,
                    }
                }
                if (p.extensions.len == 1 and (p.extensions[0] == .zyyy or p.extensions[0] == .zinh)) continue;
                if (preferred == null and p.primary != .zyyy and p.primary != .zinh) preferred = p.primary;
                candidates.setIntersection(Set.initMany(p.extensions));
                unconstrained = false;
            }
            if (candidates.count() == 0) return error.ConflictingScripts;
            const face = (try font.faceFor(self.scalars[first..end])) orelse return error.MissingGlyph;
            var chosen: ?script.Script = null;
            if (prefer_common and unconstrained) {
                chosen = .zyyy;
            } else if (candidates.count() == 1) {
                var options = candidates.iterator();
                chosen = options.next().?;
            } else if (preferred) |p| {
                if (candidates.contains(p)) chosen = p;
            }
            self.clusters[n] = .{ .start = @intCast(first), .end = @intCast(end), .candidates = candidates, .chosen = chosen, .unconstrained = unconstrained, .level = level orelse return error.UnattachedControl, .face = face };
            n += 1;
            first = end;
        }
        const clusters = self.clusters[0..n];
        // Explicit policy: inherit a compatible previous script within
        // the resolved level; otherwise the next compatible concrete
        // script. Do not resolve a nontrivial ambiguous extension by ID.
        // Emoji and unconstrained private-use glyphs stay Common.
        for (clusters, 0..) |*c, i| {
            if (c.chosen != null) continue;
            if (i > 0 and clusters[i - 1].level == c.level) {
                if (clusters[i - 1].chosen) |previous| {
                    if (c.candidates.contains(previous)) c.chosen = previous;
                }
            }
            if (c.chosen == null) {
                for (clusters[i + 1 ..]) |next| {
                    if (next.level != c.level) break;
                    if (next.chosen) |following| {
                        if (following == .zyyy) continue;
                        if (c.candidates.contains(following)) c.chosen = following;
                        break;
                    }
                }
            }
            if (c.chosen == null) c.chosen = if (c.unconstrained) .zyyy else return error.AmbiguousScript;
        }
        // Paired Common punctuation at the same resolved level follows
        // its opener's chosen script. This is script context policy,
        // not a second implementation of UAX9 bracket resolution.
        var stack: [63]struct { key: u32, index: u16 } = undefined;
        var depth: usize = 0;
        for (clusters, 0..) |*c, i| {
            if (c.end - c.start != 1 or !c.unconstrained) continue;
            const pair = try bidi.pairedBracket(self.cp[c.start]) orelse continue;
            if (pair.open) {
                if (depth == stack.len) return error.BracketLimit;
                stack[depth] = .{ .key = pair.key, .index = @intCast(i) };
                depth += 1;
            } else {
                var k = depth;
                while (k != 0) {
                    k -= 1;
                    const open = clusters[stack[k].index];
                    if (stack[k].key == pair.key and open.level == c.level) {
                        c.chosen = open.chosen;
                        depth = k;
                        break;
                    }
                }
            }
        }
        // Preserve ordinary per-grapheme ordered face preference. Only
        // ASCII spaces may borrow an adjacent same-script/level face
        // with exact coverage, preventing gratuitous one-space runs.
        for (clusters, 0..) |*c, i| {
            if (c.end - c.start != 1 or self.cp[c.start] != ' ') continue;
            if (i != 0) {
                const prior = clusters[i - 1];
                if (prior.level == c.level and prior.chosen == c.chosen and try font.faceCoverage(prior.face, self.scalars[c.start..c.end]) == .exact) {
                    c.face = prior.face;
                    continue;
                }
            }
            for (clusters[i + 1 ..]) |next| {
                if (next.level != c.level or next.chosen != c.chosen) break;
                if (next.end - next.start == 1 and self.cp[next.start] == ' ') continue;
                if (try font.faceCoverage(next.face, self.scalars[c.start..c.end]) == .exact) c.face = next.face;
                break;
            }
        }
        for (clusters) |c| {
            const tag = script.tag(c.chosen.?);
            if (self.count != 0) {
                const prior = &self.runs[self.count - 1];
                if (prior.level == c.level and prior.item.face_index == c.face and std.mem.eql(u8, &prior.item.script, &tag)) {
                    prior.item.end = c.end;
                    @memset(self.ids[c.start..c.end], @as(u16, @intCast(self.count - 1)));
                    continue;
                }
            }
            self.runs[self.count] = .{ .level = c.level, .item = .{ .start = c.start, .end = c.end, .face_index = c.face, .script = tag, .direction = if (c.level & 1 == 0) .left_to_right else .right_to_left } };
            @memset(self.ids[c.start..c.end], @as(u16, @intCast(self.count)));
            self.count += 1;
        }
        var seen: [limit]bool = @splat(false);
        var count: usize = 0;
        var previous: ?u16 = null;
        for (resolved.visual_to_logical) |logical| {
            const id = self.ids[logical];
            if (previous != null and previous.? == id) continue;
            if (seen[id]) return error.NonContiguousItem;
            seen[id] = true;
            self.order[count] = id;
            count += 1;
            previous = id;
        }
        if (count != self.count) return error.NonContiguousItem;
    }

    /// Borrow the full original shaping context and source labels.
    pub fn context(self: *const Plan) text.Text {
        return .{ .codepoints = self.scalars[0..self.length], .clusters = self.offsets[0..self.length] };
    }
};
