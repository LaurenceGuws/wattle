//! Unicode 17.0.0 UAX #9 revision 51, one paragraph on one unwrapped line.
//! Resolves P2/P3, X1-X10, W1-W7, N0-N2, I1/I2 and L1/L2.
//! No glyph shaping, mirroring, grapheme editing, or paragraph splitting.
const std = @import("std");
const tables = @import("data/bidi_tables.zig");
const properties = @embedFile("data/bidi-properties.bin");
const brackets = @embedFile("data/bidi-brackets.bin");

/// Exact Unicode bidi class from pinned Unicode 17 data.
pub const Class = tables.Class;
/// Caller-selected paragraph embedding direction.
pub const Base = enum { auto_ltr, left_to_right, right_to_left };
/// Maximum scalar count for one bounded resolution.
pub const max_scalars: comptime_int = @import("bidi-capacity").bidi_max_scalars;
/// Marks characters removed from ordering by X9, not a resolved level.
pub const removed_level: u8 = 255;
/// Refusal reasons before directional resolution.
pub const Error = error{ InvalidScalar, ParagraphLimit, MultipleParagraphs, AliasedStorage };
/// Marks a logical position with no visual index after X9.
pub const removed_index: u16 = std.math.maxInt(u16);
const none = removed_index;
const max_depth = 125;

comptime {
    if (properties.len != tables.property_bytes or brackets.len != tables.bracket_count * 9)
        @compileError("invalid Unicode bidi data extent");
}

/// Read exact Unicode 17 bidi classification, including default classes
/// for unassigned codepoints. Surrogates are not admitted scalars.
pub fn class(cp: u21) error{InvalidScalar}!Class {
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return error.InvalidScalar;
    return classAdmitted(cp);
}

fn classAdmitted(cp: u21) Class {
    const page = properties[cp >> tables.page_shift];
    const at = tables.page_count + (@as(usize, page) << tables.page_shift) + (cp & ((1 << tables.page_shift) - 1));
    return @fromBackingInt(properties[at]);
}

/// Canonical closing-bracket key and opening/closing role from UCD.
pub const Bracket = struct { key: u32, open: bool };

/// Exact paired-bracket identity, including canonical equivalence.
/// This is a property lookup, not an independent pairing algorithm.
pub fn pairedBracket(cp: u21) error{InvalidScalar}!?Bracket {
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return error.InvalidScalar;
    return bracket(cp);
}

fn bracket(cp: u21) ?Bracket {
    var lo: usize = 0;
    var hi: usize = tables.bracket_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const value = std.mem.readInt(u32, brackets[mid * 9 ..][0..4], .little);
        if (value < cp) lo = mid + 1 else hi = mid;
    }
    if (lo == tables.bracket_count) return null;
    const entry = brackets[lo * 9 ..][0..9];
    if (std.mem.readInt(u32, entry[0..4], .little) != cp) return null;
    return .{ .key = std.mem.readInt(u32, entry[4..8], .little), .open = entry[8] != 0 };
}

fn isIsolate(c: Class) bool {
    return c == .lri or c == .rli or c == .fsi;
}
fn isRemoved(c: Class) bool {
    return switch (c) {
        .lre, .rle, .lro, .rlo, .pdf, .bn => true,
        else => false,
    };
}
fn isNeutral(c: Class) bool {
    return switch (c) {
        .b, .s, .ws, .on, .lri, .rli, .fsi, .pdi => true,
        else => false,
    };
}
fn resettable(c: Class) bool {
    return c == .ws or isIsolate(c) or c == .pdi;
}
fn strong(c: Class) ?Class {
    return switch (c) {
        .l => .l,
        .r, .en, .an => .r,
        else => null,
    };
}
fn direction(level: u8) Class {
    return if (level & 1 == 0) .l else .r;
}

const LevelRun = struct {
    first: u16,
    after: u16,
    next: u16 = none,
    linked: bool = false,
};

/// Caller-owned reusable resolution memory; no allocation. Results
/// borrow its output arrays until the next resolve call. Do not mutate
/// or copy scratch while a result is borrowed.
pub const Scratch = struct {
    original: [max_scalars]Class = undefined,
    resolved: [max_scalars]Class = undefined,
    explicit: [max_scalars]u8 = undefined,
    levels: [max_scalars]u8 = undefined,
    matching: [max_scalars]u16 = undefined,
    visible: [max_scalars]u16 = undefined,
    run_of: [max_scalars]u16 = undefined,
    runs: [max_scalars]LevelRun = undefined,
    sequence: [max_scalars]u16 = undefined,
    pair_after: [max_scalars]u16 = undefined,
    visual: [max_scalars]u16 = undefined,
    inverse: [max_scalars]u16 = undefined,
};

/// Scalar-level resolution through L2 for one line. The visual array
/// includes zero-width isolate/mark characters but excludes X9 removals.
/// Neither array is a glyph sequence or a caret traversal order.
pub const Result = struct {
    paragraph_level: u8,
    levels: []const u8,
    visual_to_logical: []const u16,
    /// X9-removed input positions have no visual index (removed_index).
    logical_to_visual: []const u16,
};

fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

/// Resolve one validated scalar paragraph (optional B only at the end)
/// as a single unwrapped line. The caller keeps the scratch exclusive.
pub fn resolve(cp: []const u21, base: Base, scratch: *Scratch) Error!Result {
    if (cp.len > max_scalars) return error.ParagraphLimit;
    if (overlaps(std.mem.sliceAsBytes(cp), std.mem.asBytes(scratch))) return error.AliasedStorage;
    // In an automatic/LTR paragraph, printable ASCII contains no R,
    // AL, AN, embedding/isolate, or separator classes. W/N/I resolve
    // every position to level zero. RTL requests use the full rules.
    if (base != .right_to_left) {
        const printable = for (cp) |value| {
            if (value < 0x20 or value > 0x7e) break false;
        } else true;
        if (printable) {
            @memset(scratch.levels[0..cp.len], 0);
            for (scratch.visual[0..cp.len], scratch.inverse[0..cp.len], 0..) |*v, *i, index| {
                v.* = @intCast(index);
                i.* = @intCast(index);
            }
            return .{
                .paragraph_level = 0,
                .levels = scratch.levels[0..cp.len],
                .visual_to_logical = scratch.visual[0..cp.len],
                .logical_to_visual = scratch.inverse[0..cp.len],
            };
        }
    }

    for (cp, 0..) |value, i| {
        const c = try class(value);
        if (c == .b and i + 1 != cp.len) return error.MultipleParagraphs;
        scratch.original[i] = c;
    }
    return resolveAdmitted(scratch, cp.len, cp, base);
}

// P2/P3, also applied inside FSI by X5c. Matched isolates are
// jumped over; an unterminated isolate consumes the remaining scan.
fn firstStrong(s: *const Scratch, first: usize, after: usize) u8 {
    var i = first;
    while (i < after) : (i += 1) {
        switch (s.original[i]) {
            .l => return 0,
            .r, .al => return 1,
            .lri, .rli, .fsi => {
                const end = s.matching[i];
                if (end == none or end >= after) return 0;
                i = end;
            },
            else => {},
        }
    }
    return 0;
}

const Status = struct { level: u8, override: ?Class = null, isolate: bool = false };

noinline fn resolveAdmitted(s: *Scratch, n: usize, cp: ?[]const u21, base: Base) Result {
    // BD8/BD9 syntactic isolate pairing, independent of overflow limits.
    @memset(s.matching[0..n], none);
    var depth: usize = 0;
    for (s.original[0..n], 0..) |c, i| {
        if (isIsolate(c)) {
            s.sequence[depth] = @intCast(i);
            depth += 1;
        } else if (c == .pdi and depth != 0) {
            depth -= 1;
            const opener = s.sequence[depth];
            s.matching[opener] = @intCast(i);
            s.matching[i] = opener;
        }
    }
    const paragraph: u8 = switch (base) {
        .auto_ltr => firstStrong(s, 0, n),
        .left_to_right => 0,
        .right_to_left => 1,
    };
    @memcpy(s.resolved[0..n], s.original[0..n]);

    // X1-X8: explicit stack, independent overflow counters.
    var stack: [max_depth + 1]Status = undefined;
    stack[0] = .{ .level = paragraph };
    depth = 1;
    var overflow_iso: usize = 0;
    var overflow_embed: usize = 0;
    var valid_iso: usize = 0;
    var visible_count: usize = 0;
    for (s.original[0..n], 0..) |c, i| {
        const current = stack[depth - 1];
        s.explicit[i] = current.level;
        switch (c) {
            .lre, .rle, .lro, .rlo, .lri, .rli, .fsi => {
                const iso = isIsolate(c);
                const rtl = switch (c) {
                    .rle, .rlo, .rli => true,
                    .fsi => firstStrong(s, i + 1, if (s.matching[i] == none) n else s.matching[i]) == 1,
                    else => false,
                };
                if (iso) {
                    if (current.override) |value| s.resolved[i] = value;
                }
                const next = if (rtl) (current.level + 1) | 1 else (current.level + 2) & ~@as(u8, 1);
                if (next <= max_depth and overflow_iso == 0 and overflow_embed == 0) {
                    stack[depth] = .{
                        .level = next,
                        .override = switch (c) {
                            .lro => .l,
                            .rlo => .r,
                            else => null,
                        },
                        .isolate = iso,
                    };
                    depth += 1;
                    if (iso) valid_iso += 1;
                } else if (iso) {
                    overflow_iso += 1;
                } else if (overflow_iso == 0) {
                    overflow_embed += 1;
                }
            },
            .pdi => {
                if (overflow_iso != 0) {
                    overflow_iso -= 1;
                } else if (valid_iso != 0) {
                    overflow_embed = 0;
                    while (!stack[depth - 1].isolate) depth -= 1;
                    depth -= 1;
                    valid_iso -= 1;
                }
                const outer = stack[depth - 1];
                s.explicit[i] = outer.level;
                if (outer.override) |value| s.resolved[i] = value;
            },
            .pdf => {
                if (overflow_iso == 0) {
                    if (overflow_embed != 0) {
                        overflow_embed -= 1;
                    } else if (depth > 1 and !current.isolate) depth -= 1;
                }
            },
            .b => s.explicit[i] = paragraph,
            .bn => {},
            else => if (current.override) |value| {
                s.resolved[i] = value;
            },
        }
        // X9 removes formatting positions from all subsequent rules.
        if (isRemoved(c)) {
            s.explicit[i] = removed_level;
        } else {
            s.visible[visible_count] = @intCast(i);
            visible_count += 1;
        }
    }
    @memcpy(s.levels[0..n], s.explicit[0..n]);

    // BD7/BD13: maximal equal-level runs, then link the last isolate
    // initiator's run to its matching PDI's run when separated.
    const visible = s.visible[0..visible_count];
    var run_count: usize = 0;
    var at: usize = 0;
    while (at < visible.len) {
        const first = at;
        const level = s.explicit[visible[at]];
        at += 1;
        while (at < visible.len and s.explicit[visible[at]] == level) : (at += 1) {}
        s.runs[run_count] = .{ .first = @intCast(first), .after = @intCast(at) };
        for (visible[first..at]) |i| s.run_of[i] = @intCast(run_count);
        run_count += 1;
    }
    for (s.runs[0..run_count], 0..) |*run, index| {
        const last = visible[run.after - 1];
        if (!isIsolate(s.original[last])) continue;
        const match = s.matching[last];
        if (match == none) continue;
        const next = s.run_of[match];
        if (next == index) continue;
        std.debug.assert(next > index);
        std.debug.assert(visible[s.runs[next].first] == match);
        run.next = next;
        s.runs[next].linked = true;
    }

    // X10. Compute sos/eos from immutable explicit levels, not
    // levels already implicitly modified in a previous sequence.
    for (s.runs[0..run_count], 0..) |run, index| {
        if (run.linked) continue;
        const first = run.first;
        const level = s.explicit[visible[first]];
        const sos = direction(@max(level, if (first == 0) paragraph else s.explicit[visible[first - 1]]));
        var seq_len: usize = 0;
        var next: u16 = @intCast(index);
        var after: usize = first;
        while (next != none) {
            const part = s.runs[next];
            const len = part.after - part.first;
            @memcpy(s.sequence[seq_len..][0..len], visible[part.first..part.after]);
            seq_len += len;
            after = part.after;
            next = part.next;
        }
        const eos = direction(@max(level, if (after == visible.len or isIsolate(s.original[visible[after - 1]])) paragraph else s.explicit[visible[after]]));
        resolveSequence(s, s.sequence[0..seq_len], cp, sos, eos, level);
    }

    // L1 uses the original bidi types, skipping X9 positions.
    var end = visible.len;
    while (end != 0 and resettable(s.original[visible[end - 1]])) {
        end -= 1;
        s.levels[visible[end]] = paragraph;
    }
    for (visible, 0..) |i, j| {
        if (s.original[i] != .s and s.original[i] != .b) continue;
        s.levels[i] = paragraph;
        end = j;
        while (end != 0 and resettable(s.original[visible[end - 1]])) {
            end -= 1;
            s.levels[visible[end]] = paragraph;
        }
    }

    // L2 reverse runs from highest level down through lowest odd.
    const order = s.visual[0..visible.len];
    @memcpy(order, visible);
    var high: u8 = 0;
    var low: u8 = removed_level;
    for (visible) |i| {
        const level = s.levels[i];
        high = @max(high, level);
        if (level & 1 != 0) low = @min(low, level);
    }
    while (high >= low) : (high -= 1) {
        at = 0;
        while (at < order.len) {
            if (s.levels[order[at]] < high) {
                at += 1;
                continue;
            }
            const first = at;
            while (at < order.len and s.levels[order[at]] >= high) : (at += 1) {}
            std.mem.reverse(u16, order[first..at]);
        }
    }
    @memset(s.inverse[0..n], none);
    for (order, 0..) |i, index| s.inverse[i] = @intCast(index);
    return .{
        .paragraph_level = paragraph,
        .levels = s.levels[0..n],
        .visual_to_logical = order,
        .logical_to_visual = s.inverse[0..n],
    };
}

fn resolveSequence(s: *Scratch, seq: []const u16, cp: ?[]const u21, sos: Class, eos: Class, level: u8) void {
    const t = &s.resolved;
    // W1: nonspacing marks inherit the current preceding type.
    var prior = sos;
    for (seq) |i| {
        if (t[i] == .nsm) t[i] = if (isIsolate(prior) or prior == .pdi) .on else prior;
        prior = t[i];
    }
    // W2/W3. Retain AL as the last strong type until W2 is resolved.
    var last = sos;
    for (seq) |i| {
        switch (t[i]) {
            .l, .r, .al => last = t[i],
            .en => if (last == .al) {
                t[i] = .an;
            },
            else => {},
        }
        if (t[i] == .al) t[i] = .r;
    }
    // W4: only single numeric separators.
    if (seq.len >= 3) for (1..seq.len - 1) |j| {
        const i = seq[j];
        const a = t[seq[j - 1]];
        const b = t[seq[j + 1]];
        if (a == b and ((a == .en and (t[i] == .es or t[i] == .cs)) or (a == .an and t[i] == .cs))) t[i] = a;
    };
    // W5: maximal ET sequences touching EN.
    var j: usize = 0;
    while (j < seq.len) {
        if (t[seq[j]] != .et) {
            j += 1;
            continue;
        }
        const first = j;
        while (j < seq.len and t[seq[j]] == .et) : (j += 1) {}
        if ((first != 0 and t[seq[first - 1]] == .en) or (j < seq.len and t[seq[j]] == .en))
            for (seq[first..j]) |i| {
                t[i] = .en;
            };
    }
    // W6/W7. Remaining separators neutral; EN after L resolves L.
    last = sos;
    for (seq) |i| {
        switch (t[i]) {
            .es, .et, .cs => t[i] = .on,
            .l, .r => last = t[i],
            .en => if (last == .l) {
                t[i] = .l;
            },
            else => {},
        }
    }

    const embedding = direction(level);
    // BD16/N0. Only actual scalar input has bracket identities.
    if (cp) |scalars| {
        const Open = struct { key: u32, pos: u16 };
        var opens: [63]Open = undefined;
        var count: usize = 0;
        @memset(s.pair_after[0..seq.len], none);
        for (seq, 0..) |i, pos| {
            if (t[i] != .on) continue;
            const b = bracket(scalars[i]) orelse continue;
            if (b.open) {
                if (count == opens.len) {
                    // BD16 overflow discards the entire pair list.
                    @memset(s.pair_after[0..seq.len], none);
                    break;
                }
                opens[count] = .{ .key = b.key, .pos = @intCast(pos) };
                count += 1;
            } else {
                var k = count;
                while (k != 0) {
                    k -= 1;
                    if (opens[k].key == b.key) {
                        s.pair_after[opens[k].pos] = @intCast(pos);
                        count = k;
                        break;
                    }
                }
            }
        }
        // Sorted by opening position, not order of closing discovery.
        for (s.pair_after[0..seq.len], 0..) |after, first| {
            if (after == none) continue;
            var opposite = false;
            var same = false;
            for (seq[first + 1 .. after]) |i| {
                const d = strong(t[i]) orelse continue;
                if (d == embedding) {
                    same = true;
                    break;
                }
                opposite = true;
            }
            const value: Class = if (same) embedding else if (opposite) blk: {
                var k = first;
                while (k != 0) {
                    k -= 1;
                    if (strong(t[seq[k]])) |d| break :blk d;
                }
                break :blk sos;
            } else continue;
            t[seq[first]] = value;
            t[seq[after]] = value;
            // Original NSMs following either bracket inherit the new
            // bracket direction, including across removed X9 positions.
            for ([_]usize{ first, after }) |p| {
                var k = p + 1;
                while (k < seq.len and s.original[seq[k]] == .nsm) : (k += 1)
                    t[seq[k]] = value;
            }
        }
    }
    // N1/N2: maximal neutral sequences, considering EN/AN as R.
    prior = sos;
    j = 0;
    while (j < seq.len) {
        if (!isNeutral(t[seq[j]])) {
            prior = strong(t[seq[j]]) orelse embedding;
            j += 1;
            continue;
        }
        const first = j;
        while (j < seq.len and isNeutral(t[seq[j]])) : (j += 1) {}
        const following = if (j == seq.len) eos else strong(t[seq[j]]) orelse embedding;
        const value = if (prior == following) prior else embedding;
        for (seq[first..j]) |i| t[i] = value;
        prior = value;
    }

    // I1/I2 apply only to the sequence's active characters.
    for (seq) |i| {
        s.levels[i] = level + @as(u8, if (level & 1 == 0)
            switch (t[i]) {
                .r => 1,
                .an, .en => 2,
                else => 0,
            }
        else switch (t[i]) {
            .l, .an, .en => 1,
            else => 0,
        });
    }
}

// Proof-only decompression; neither data nor allocation enters the
// production resolver. Bound exact decoded size and verify the source
// corpus identity before interpreting any records.
fn decodeProof(compressed: []const u8, expected: usize, digest: []const u8) ![]u8 {
    const bytes = try std.testing.allocator.alloc(u8, expected + 1);
    errdefer std.testing.allocator.free(bytes);
    var input = std.Io.Reader.fixed(compressed);
    var decompress: std.compress.flate.Decompress = .init(&input, .gzip, &.{});
    var output = std.Io.Writer.fixed(bytes);
    const count = try decompress.reader.streamRemaining(&output);
    try std.testing.expectEqual(@as(u64, expected), count);
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[0..expected], &actual, .{});
    try std.testing.expectEqualStrings(digest, &std.fmt.bytesToHex(actual, .lower));
    return bytes;
}

// Full official class corpus uses the same resolver without bracket data.
test "Unicode 17 complete BidiTest class corpus through L2" {
    const decoded = try decodeProof(@embedFile("data/bidi-class-tests.bin.gz"), tables.class_proof_bytes, tables.class_proof_sha256);
    defer std.testing.allocator.free(decoded);
    const corpus = decoded[0..tables.class_proof_bytes];
    var scratch: Scratch = undefined;
    var offset: usize = 0;
    var cases: usize = 0;
    var runs: usize = 0;
    while (offset < corpus.len) {
        const n = corpus[offset];
        const mask = corpus[offset + 1];
        offset += 3;
        for (corpus[offset..][0..n], 0..) |value, i| scratch.original[i] = @fromBackingInt(value);
        offset += n;
        const levels = corpus[offset..][0..n];
        offset += n;
        var order_len: usize = 0;
        for (levels) |l| if (l != removed_level) {
            order_len += 1;
        };
        const order = corpus[offset..][0..order_len];
        offset += order_len;
        for ([_]Base{ .auto_ltr, .left_to_right, .right_to_left }, 0..) |base, b| {
            if (mask & (@as(u8, 1) << @as(u3, @intCast(b))) == 0) continue;
            const r = resolveAdmitted(&scratch, n, null, base);
            if (!std.mem.eql(u8, levels, r.levels) or !orderEqual(order, r.visual_to_logical)) {
                std.debug.print("CLASS case={d} base={t} input={any} expected={any} actual={any} order={any} got={any}\n", .{ cases, base, scratch.original[0..n], levels, r.levels, order, r.visual_to_logical });
                return error.CorpusMismatch;
            }
            runs += 1;
        }
        cases += 1;
    }
    try std.testing.expectEqual(@as(usize, 490846), cases);
    try std.testing.expectEqual(@as(usize, 770241), runs);
    std.debug.print("BIDI_CLASS cases={d} runs={d}\n", .{ cases, runs });
}

fn orderEqual(a: []const u8, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

test "Unicode 17 complete BidiCharacterTest scalar corpus through L2" {
    const decoded = try decodeProof(@embedFile("data/bidi-character-tests.bin.gz"), tables.character_proof_bytes, tables.character_proof_sha256);
    defer std.testing.allocator.free(decoded);
    const corpus = decoded[0..tables.character_proof_bytes];
    var scratch: Scratch = undefined;
    var scalars: [max_scalars]u21 = undefined;
    var offset: usize = 0;
    var cases: usize = 0;
    while (offset < corpus.len) {
        const n = corpus[offset];
        const base: Base = switch (corpus[offset + 1]) {
            0 => .left_to_right,
            1 => .right_to_left,
            2 => .auto_ltr,
            else => return error.BadFixture,
        };
        const paragraph = corpus[offset + 2];
        offset += 3;
        for (scalars[0..n]) |*value| {
            value.* = @intCast(std.mem.readInt(u32, corpus[offset..][0..4], .little));
            offset += 4;
        }
        const levels = corpus[offset..][0..n];
        offset += n;
        var order_len: usize = 0;
        for (levels) |l| if (l != removed_level) {
            order_len += 1;
        };
        const order = corpus[offset..][0..order_len];
        offset += order_len;
        const r = try resolve(scalars[0..n], base, &scratch);
        if (r.paragraph_level != paragraph or !std.mem.eql(u8, levels, r.levels) or !orderEqual(order, r.visual_to_logical)) {
            std.debug.print("SCALAR case={d} base={t} input={any} expected_para={d} actual_para={d} expected={any} actual={any} order={any} got={any}\n", .{ cases, base, scalars[0..n], paragraph, r.paragraph_level, levels, r.levels, order, r.visual_to_logical });
            return error.CorpusMismatch;
        }
        cases += 1;
    }
    try std.testing.expectEqual(@as(usize, 91707), cases);
    std.debug.print("BIDI_CHARACTER cases={d}\n", .{cases});
}

test "complete Unicode bidi property inventory reconstructs pinned UCD digest" {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var block: [128]u8 = undefined;
    for (0..0x110000 / block.len) |p| {
        for (&block, 0..) |*value, low| {
            const cp: u21 = @intCast(p * block.len + low);
            value.* = @backingInt(classAdmitted(cp));
            if (cp < 0xd800 or cp > 0xdfff)
                try std.testing.expectEqual(value.*, @backingInt(try class(cp)));
        }
        hash.update(&block);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    try std.testing.expectEqualStrings(tables.property_digest, &std.fmt.bytesToHex(digest, .lower));
}

test "printable ASCII shortcut exactly agrees with full rule resolution" {
    var a: Scratch = undefined;
    var b: Scratch = undefined;
    for (0x20..0x7f) |x| for (0x20..0x7f) |y| {
        const cp = [_]u21{ @intCast(x), @intCast(y) };
        for (cp, 0..) |value, i| b.original[i] = try class(value);
        const expected = resolveAdmitted(&b, cp.len, &cp, .auto_ltr);
        const actual = try resolve(&cp, .auto_ltr, &a);
        try std.testing.expectEqual(expected.paragraph_level, actual.paragraph_level);
        try std.testing.expectEqualSlices(u8, expected.levels, actual.levels);
        try std.testing.expectEqualSlices(u16, expected.visual_to_logical, actual.visual_to_logical);
        try std.testing.expectEqualSlices(u16, expected.logical_to_visual, actual.logical_to_visual);
    };
}

test "paragraph admission refuses invalid scalars multiple paragraphs and aliasing" {
    var s: Scratch align(4) = undefined;
    const a = try resolve(&.{ 'a', 0x5d0, '1' }, .auto_ltr, &s);
    const prior = a.levels[0..3].*;
    const prior_order = a.visual_to_logical[0..3].*;
    try std.testing.expectError(error.InvalidScalar, resolve(&.{ 'a', 0xd800 }, .auto_ltr, &s));
    try std.testing.expectError(error.InvalidScalar, resolve(&.{0x110000}, .auto_ltr, &s));
    try std.testing.expectError(error.MultipleParagraphs, resolve(&.{ 'a', 10, 'b' }, .auto_ltr, &s));
    try std.testing.expectEqualSlices(u8, &prior, s.levels[0..3]);
    try std.testing.expectEqualSlices(u16, &prior_order, s.visual[0..3]);
    const excess: [max_scalars + 1]u21 = @splat('a');
    try std.testing.expectError(error.ParagraphLimit, resolve(&excess, .left_to_right, &s));
    const empty = try resolve(&.{}, .right_to_left, &s);
    try std.testing.expectEqual(@as(u8, 1), empty.paragraph_level);
    try std.testing.expectEqual(@as(usize, 0), empty.levels.len);
    try std.testing.expectEqual(@as(usize, 0), empty.visual_to_logical.len);
    // Scratch contains an appropriately aligned subarray for this
    // intentionally overlapping view. It must be refused before reading.
    const aliased = std.mem.bytesAsSlice(u21, std.mem.asBytes(&s)[0..16]);
    try std.testing.expectError(error.AliasedStorage, resolve(aliased, .auto_ltr, &s));
}

fn verifyPermutation(s: *const Scratch, n: usize, r: Result) !void {
    var count: usize = 0;
    var seen: [max_scalars]bool = @splat(false);
    for (s.original[0..n], 0..) |c, i| {
        if (isRemoved(c)) {
            try std.testing.expectEqual(removed_level, r.levels[i]);
            try std.testing.expectEqual(removed_index, r.logical_to_visual[i]);
        } else {
            try std.testing.expect(r.levels[i] <= max_depth + 1);
            count += 1;
        }
    }
    try std.testing.expectEqual(count, r.visual_to_logical.len);
    for (r.visual_to_logical, 0..) |i, j| {
        try std.testing.expect(i < n and !seen[i]);
        seen[i] = true;
        try std.testing.expect(!isRemoved(s.original[i]));
        try std.testing.expectEqual(@as(u16, @intCast(j)), r.logical_to_visual[i]);
    }
}

test "maximum-depth formatting overflow and deterministic hostile long sequences" {
    var s: Scratch = undefined;
    // Stress both overflow counters, nested explicit and isolate
    // scopes, PDI/PDF termination, unmatched isolates and final B.
    for ([_]Class{ .rle, .lre, .rlo, .lro, .rli, .lri, .fsi }) |opener| {
        for (0..max_scalars) |i| s.original[i] = opener;
        s.original[max_scalars - 1] = .r;
        for ([_]Base{ .auto_ltr, .left_to_right, .right_to_left }) |base| {
            const r = resolveAdmitted(&s, max_scalars, null, base);
            try verifyPermutation(&s, max_scalars, r);
        }
    }
    var rng = std.Random.DefaultPrng.init(0x4c32584149534f4c);
    const random = rng.random();
    const classes = std.enums.values(Class);
    for (0..4096) |_| {
        const n = random.intRangeAtMost(usize, 1, max_scalars);
        for (s.original[0..n], 0..) |*value, i| {
            value.* = classes[random.uintLessThan(usize, classes.len)];
            if (value.* == .b and i + 1 < n) value.* = .on;
        }
        const r = resolveAdmitted(&s, n, null, .auto_ltr);
        try verifyPermutation(&s, n, r);
    }
}

test "mixed logical paragraph and retained X9 source identities" {
    var s: Scratch = undefined;
    const cp = [_]u21{ 'a', 'b', 'c', ' ', 0x5e9, 0x5dc, 0x5d5, 0x5dd, ' ', '1', '2' };
    const r = try resolve(&cp, .auto_ltr, &s);
    try std.testing.expectEqual(@as(u8, 0), r.paragraph_level);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 1, 1, 1, 1, 1, 2, 2 }, r.levels);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 3, 9, 10, 8, 7, 6, 5, 4 }, r.visual_to_logical);
    const removed = try resolve(&.{ 'a', 0x202a, 'b', 0x202c, 0x200d, 'c' }, .auto_ltr, &s);
    try std.testing.expectEqualSlices(u16, &.{ 0, removed_index, 1, removed_index, removed_index, 2 }, removed.logical_to_visual);
}

test "public paired bracket properties preserve exact canonical keys" {
    var count: usize = 0;
    for (0..tables.bracket_count) |i| {
        const entry = brackets[i * 9 ..][0..9];
        const cp: u21 = @intCast(std.mem.readInt(u32, entry[0..4], .little));
        const value = (try pairedBracket(cp)).?;
        try std.testing.expectEqual(std.mem.readInt(u32, entry[4..8], .little), value.key);
        try std.testing.expectEqual(entry[8] != 0, value.open);
        count += 1;
    }
    try std.testing.expectEqual(tables.bracket_count, count);
    try std.testing.expectEqual((try pairedBracket(0x2329)).?, (try pairedBracket(0x3008)).?);
    try std.testing.expectEqual((try pairedBracket(0x232a)).?, (try pairedBracket(0x3009)).?);
    try std.testing.expectEqual(@as(?Bracket, null), try pairedBracket('a'));
    try std.testing.expectError(error.InvalidScalar, pairedBracket(0xd800));
    try std.testing.expectError(error.InvalidScalar, pairedBracket(0x110000));
}
