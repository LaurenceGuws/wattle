//! UAX29 revision 47 property inventory and minimized streaming DFA generator.
const std = @import("std");
const ucd = @import("ucd.zig");
const Io = std.Io;
const Gcb = enum(u4) { Other, CR, LF, Control, Extend, ZWJ, Regional_Indicator, Prepend, SpacingMark, L, V, T, LV, LVT };
const Indic = enum(u2) { None, Consonant, Extend, Linker };
const Emoji = enum { none, pictograph, joiner };
const IndicContext = enum { none, consonant, linker };
const State = struct { previous: ?Gcb = null, ri: bool = false, emoji: Emoji = .none, indic: IndicContext = .none };
const Transition = struct { boundary: bool, next: State };
const expected_alphabet = [_]u8{ 0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 16, 36, 37, 52, 64 };
const names = [_][]const u8{ "other", "cr", "lf", "control", "extend", "regional_indicator", "prepend", "spacing_mark", "l", "v", "t", "lv", "lvt", "indic_consonant", "indic_extend", "indic_zwj", "indic_linker", "extended_pictographic" };

fn control(value: Gcb) bool {
    return value == .CR or value == .LF or value == .Control;
}
fn step(state: State, value: u8) Transition {
    const current: Gcb = @fromBackingInt(@intCast(value & 15));
    const indic_class: Indic = @fromBackingInt(@intCast((value >> 4) & 3));
    const ep = value & 0x40 != 0;
    const boundary = if (state.previous) |prior| blk: {
        if (prior == .CR and current == .LF) break :blk false;
        if (control(prior) or control(current)) break :blk true;
        if (prior == .L and (current == .L or current == .V or current == .LV or current == .LVT)) break :blk false;
        if ((prior == .LV or prior == .V) and (current == .V or current == .T)) break :blk false;
        if ((prior == .LVT or prior == .T) and current == .T) break :blk false;
        if (current == .Extend or current == .ZWJ or current == .SpacingMark or prior == .Prepend) break :blk false;
        if (state.indic == .linker and indic_class == .Consonant) break :blk false;
        if (state.emoji == .joiner and ep) break :blk false;
        if (prior == .Regional_Indicator and current == .Regional_Indicator and state.ri) break :blk false;
        break :blk true;
    } else true;
    return .{ .boundary = boundary, .next = .{
        .previous = current,
        .ri = current == .Regional_Indicator and (state.previous != .Regional_Indicator or !state.ri),
        .emoji = if (ep) .pictograph else if (current == .Extend and state.emoji == .pictograph) .pictograph else if (current == .ZWJ and state.emoji == .pictograph) .joiner else .none,
        .indic = switch (indic_class) {
            .Consonant => .consonant,
            .Extend => state.indic,
            .Linker => if (state.indic != .none) .linker else .none,
            else => .none,
        },
    } };
}
const Dfa = struct { bytes: []const u8, reachable: usize, minimized: usize };
fn automaton(a: std.mem.Allocator) !Dfa {
    var states: [128]State = undefined;
    states[0] = .{};
    var count: usize = 1;
    var rows: [128][expected_alphabet.len]u8 = undefined;
    var row_index: usize = 0;
    while (row_index < count) : (row_index += 1) {
        for (expected_alphabet, 0..) |symbol, column| {
            const transition = step(states[row_index], symbol);
            var index: usize = 0;
            while (index < count and !std.meta.eql(states[index], transition.next)) : (index += 1) {}
            if (index == count) {
                if (count >= 127) return error.StateLimit;
                states[count] = transition.next;
                count += 1;
            }
            rows[row_index][column] = @as(u8, @intCast(index)) | (if (transition.boundary) @as(u8, 128) else 0);
        }
    }
    var classes: [128]u8 = @splat(0);
    var class_count: usize = 0;
    var minimized = false;
    for (0..count + 1) |_| {
        var keys: [128][expected_alphabet.len]u8 = undefined;
        var updated: [128]u8 = undefined;
        class_count = 0;
        for (rows[0..count], 0..) |row, i| {
            var key: [expected_alphabet.len]u8 = undefined;
            for (row, 0..) |x, j| key[j] = (x & 128) | classes[x & 127];
            var index: usize = 0;
            while (index < class_count and !std.mem.eql(u8, &keys[index], &key)) : (index += 1) {}
            if (index == class_count) {
                keys[index] = key;
                class_count += 1;
            }
            updated[i] = @intCast(index);
        }
        if (std.mem.eql(u8, classes[0..count], updated[0..count])) {
            minimized = true;
            break;
        }
        @memcpy(classes[0..count], updated[0..count]);
    }
    if (!minimized) return error.StateMinimization;
    const data = try a.alloc(u8, class_count * expected_alphabet.len);
    for (0..class_count) |k| {
        const index = std.mem.indexOfScalar(u8, classes[0..count], @intCast(k)) orelse return error.StateClass;
        for (rows[index], 0..) |x, j| data[k * expected_alphabet.len + j] = (x & 128) | classes[x & 127];
    }
    return .{ .bytes = data, .reachable = count, .minimized = class_count };
}
fn apply(properties: []u8, bytes: []const u8, mode: enum { grapheme, indic, emoji }) !void {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const field_line = ucd.content(line);
        if (field_line.len == 0) continue;
        var storage: [16][]const u8 = undefined;
        const parts = try ucd.fields(field_line, &storage);
        if (parts.len < 2) return error.PropertyRecord;
        const range = try ucd.bounds(parts[0]);
        const region = properties[range.start..range.end];
        switch (mode) {
            .grapheme => @memset(region, @backingInt(std.meta.stringToEnum(Gcb, parts[1]) orelse return error.PropertyName)),
            .indic => if (std.mem.eql(u8, parts[1], "InCB")) {
                if (parts.len != 3) return error.PropertyRecord;
                const bits = @as(u8, @backingInt(std.meta.stringToEnum(Indic, parts[2]) orelse return error.PropertyName)) << 4;
                for (region) |*item| item.* |= bits;
            },
            .emoji => if (std.mem.eql(u8, parts[1], "Extended_Pictographic")) {
                for (region) |*item| item.* |= 0x40;
            },
        }
    }
}
const Corpus = struct { bytes: []const u8, cases: u16, scalars: u32 };
fn corpus(a: std.mem.Allocator, bytes: []const u8) !Corpus {
    var out: Io.Writer.Allocating = .init(a);
    try ucd.writeInt(&out.writer, u16, 0);
    var cases: u16 = 0;
    var scalars: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        var tokens = std.mem.tokenizeAny(u8, text, " \t");
        var marker = tokens.next() orelse return error.Corpus;
        if (!std.mem.eql(u8, marker, "÷")) return error.Corpus;
        const offset = out.written().len;
        try out.writer.writeByte(0);
        var count: u8 = 0;
        while (tokens.next()) |token| {
            const cp = try std.fmt.parseInt(u32, token, 16);
            if (cp >= ucd.codepoints or count == 255) return error.Corpus;
            if (!std.mem.eql(u8, marker, "÷") and !std.mem.eql(u8, marker, "×")) return error.Corpus;
            try ucd.writeInt(&out.writer, u32, cp | if (std.mem.eql(u8, marker, "÷")) @as(u32, 1) << 31 else 0);
            marker = tokens.next() orelse return error.Corpus;
            count += 1;
        }
        if (!std.mem.eql(u8, marker, "÷") or count == 0) return error.Corpus;
        out.written()[offset] = count;
        cases = try std.math.add(u16, cases, 1);
        scalars += count;
    }
    std.mem.writeInt(u16, out.written()[0..2], cases, .little);
    return .{ .bytes = try out.toOwnedSlice(), .cases = cases, .scalars = scalars };
}

/// Generate the exact property inventory, minimized DFA and independent corpus.
pub fn generate(g: *ucd.Generation) !void {
    const derived = try g.read("DerivedCoreProperties.txt", "24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08");
    const grapheme = try g.read("GraphemeBreakProperty.txt", "d6b51d1d2ae5c33b451b7ed994b48f1f4dc62b2272a5831e7fd418514a6bae89");
    const tests = try g.read("GraphemeBreakTest.txt", "e2d134d2c52919bace503ebb6a551c1855fe1a1faec18478c78fff254a1793ec");
    const license = try g.read("LICENSE.txt", "e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96");
    if (license.len == 0) return error.InputIdentity;
    const emoji = try g.read("emoji-data.txt", "2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b");
    const props = try g.a.alloc(u8, ucd.codepoints);
    @memset(props, 0);
    try apply(props, grapheme, .grapheme);
    try apply(props, derived, .indic);
    try apply(props, emoji, .emoji);
    var found: [256]bool = @splat(false);
    for (props) |prop| found[prop] = true;
    var ids: [256]u8 = @splat(0);
    var count: usize = 0;
    for (found, 0..) |present, i| if (present) {
        if (count >= expected_alphabet.len or expected_alphabet[count] != i) return error.PropertyAlphabet;
        ids[i] = @intCast(count);
        count += 1;
    };
    if (count != expected_alphabet.len) return error.PropertyAlphabet;
    const encoded = try g.a.alloc(u8, props.len);
    for (props, encoded) |prop, *byte| byte.* = ids[prop];
    const lookup = try ucd.pages(g.a, encoded, 1);
    if (lookup.index_width != 1) return error.PageWidth;
    const dfa = try automaton(g.a);
    const proof = try corpus(g.a, tests);
    const inventory = ucd.digest(props);
    try g.write("properties.bin", lookup.data);
    try g.write("transitions.bin", dfa.bytes);
    try g.write("tests.bin", proof.bytes);
    var text: Io.Writer.Allocating = .init(g.a);
    const w = &text.writer;
    try w.print("//! Generated from pinned Unicode 17.0.0 UCD by tools/grapheme_data.zig.\n/// Shift of the two-level property lookup.\npub const page_shift = {d};\n/// Number of property-page indices.\npub const page_count = {d};\n/// Exact property-table byte extent.\npub const property_bytes = {d};\n/// Number of actual UCD property combinations.\npub const symbol_count = {d};\n/// Number of minimized streaming states.\npub const state_count = {d};\n/// Raw UCD property combinations in generated ID order.\npub const symbols = [_]u8{{ ", .{ lookup.shift, lookup.count, lookup.data.len, expected_alphabet.len, dfa.minimized });
    for (expected_alphabet, 0..) |x, i| {
        if (i != 0) try w.writeAll(", ");
        try w.print("{d}", .{x});
    }
    try w.print(" }};\n/// Complete uncompressed UCD property inventory SHA-256.\npub const property_digest = \"{s}\";\n/// Version-bound exact generated property IDs.\npub const Property = enum(u8) {{ ", .{inventory});
    for (names, 0..) |name, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll(name);
    }
    try w.writeAll(" };\n/// Complete finite streaming state inventory.\npub const State = enum(u8) { ");
    for (0..dfa.minimized) |i| {
        if (i != 0) try w.writeAll(", ");
        try w.print("s{d}", .{i});
    }
    try w.writeAll(" };\n");
    try g.write("tables.zig", text.written());
    var alphabet: [expected_alphabet.len]u16 = undefined;
    for (expected_alphabet, &alphabet) |symbol, *slot| slot.* = symbol;
    try g.manifest("manifest.json", .{ .unicode = "17.0.0", .uax29_revision = @as(u8, 47), .alphabet = alphabet, .reachable_states = dfa.reachable, .minimized_states = dfa.minimized, .page_choices = lookup.choices, .property_bytes = lookup.data.len, .transition_bytes = dfa.bytes.len, .property_inventory_sha256 = inventory, .tests = proof.cases, .test_scalars = proof.scalars, .input_sha256 = g.input_sha256, .output_sha256 = try g.sortedOutputHashes() });
}

test "DFA minimization retains the qualified transition identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dfa = try automaton(arena.allocator());
    try std.testing.expectEqual(@as(usize, 24), dfa.reachable);
    try std.testing.expectEqual(@as(usize, 12), dfa.minimized);
    try std.testing.expectEqualStrings("33495914fe16c80c5c5c32236d1503c35eccd9a66b567ff8180fff64104af7bf", &ucd.digest(dfa.bytes));
}
