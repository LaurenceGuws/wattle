//! Exact UAX9 revision 51 property and conformance corpus generator.
const std = @import("std");
const ucd = @import("ucd.zig");
const Io = std.Io;
const Class = enum(u8) { L, R, AL, EN, ES, ET, AN, CS, NSM, BN, B, S, WS, ON, LRE, LRO, RLE, RLO, PDF, LRI, RLI, FSI, PDI };
const class_names = "l, r, al, en, es, et, an, cs, nsm, bn, b, s, ws, on, lre, lro, rle, rlo, pdf, lri, rli, fsi, pdi";
fn class(text: []const u8) !u8 {
    const aliases = .{ .{ "Left_To_Right", Class.L }, .{ "Right_To_Left", Class.R }, .{ "Arabic_Letter", Class.AL }, .{ "European_Terminator", Class.ET } };
    inline for (aliases) |alias| if (std.mem.eql(u8, text, alias[0])) return @backingInt(alias[1]);
    return @backingInt(std.meta.stringToEnum(Class, text) orelse return error.BidiClass);
}
fn assign(props: []u8, text: []const u8) !void {
    var storage: [16][]const u8 = undefined;
    const parts = try ucd.fields(text, &storage);
    if (parts.len != 2) return error.BidiRecord;
    const range = try ucd.bounds(parts[0]);
    @memset(props[range.start..range.end], try class(parts[1]));
}
fn properties(g: *ucd.Generation, raw: []const u8) ![]const u8 {
    const props = try g.a.alloc(u8, ucd.codepoints);
    @memset(props, 0);
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    const prefix = "# @missing: ";
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) try assign(props, std.mem.trim(u8, line[prefix.len..], " \t\r"));
    }
    lines.reset();
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len != 0) try assign(props, text);
    }
    return props;
}
fn brackets(g: *ucd.Generation, bytes: []const u8) !usize {
    var out: Io.Writer.Allocating = .init(g.a);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var previous: ?u32 = null;
    var count: usize = 0;
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        var storage: [16][]const u8 = undefined;
        const fields = try ucd.fields(text, &storage);
        if (fields.len != 3) return error.BracketRecord;
        const cp = try std.fmt.parseInt(u32, fields[0], 16);
        var pair = try std.fmt.parseInt(u32, fields[1], 16);
        if (cp >= ucd.codepoints or pair >= ucd.codepoints or (previous != null and previous.? >= cp)) return error.BracketOrder;
        const opening = std.mem.eql(u8, fields[2], "o");
        if (!opening and !std.mem.eql(u8, fields[2], "c")) return error.BracketRecord;
        if (pair == 0x232a) pair = 0x3009;
        if (!opening) pair = if (cp == 0x232a) 0x3009 else cp;
        try ucd.writeInt(&out.writer, u32, cp);
        try ucd.writeInt(&out.writer, u32, pair);
        try out.writer.writeByte(@intFromBool(opening));
        previous = cp;
        count += 1;
    }
    try g.write("bidi-brackets.bin", out.written());
    return count;
}
const ByteList = struct {
    storage: [255]u8 = undefined,
    len: usize = 0,
    fn slice(self: *const ByteList) []const u8 {
        return self.storage[0..self.len];
    }
};
fn parseBytes(text: []const u8, mode: enum { classes, levels, order }) !ByteList {
    var result: ByteList = .{};
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r");
    while (tokens.next()) |token| {
        if (result.len == result.storage.len) return error.CorpusLength;
        result.storage[result.len] = switch (mode) {
            .classes => try class(token),
            .levels => if (std.mem.eql(u8, token, "x")) 255 else try std.fmt.parseInt(u8, token, 10),
            .order => try std.fmt.parseInt(u8, token, 10),
        };
        result.len += 1;
    }
    return result;
}
fn validateLengths(count: usize, levels: ByteList, order: ByteList) !void {
    if (count != levels.len) return error.CorpusLength;
    var retained: usize = 0;
    for (levels.slice()) |level| if (level != 255) {
        retained += 1;
    };
    if (retained != order.len) return error.CorpusLength;
}
const Proof = struct { raw_bytes: usize, raw_sha256: ucd.Hash, compressed_bytes: usize, compressed_sha256: ucd.Hash };
fn writeProof(g: *ucd.Generation, name: []const u8, raw: []const u8) !Proof {
    var compressed = try Io.Writer.Allocating.initCapacity(g.a, 4096);
    const buffer = try g.a.alloc(u8, std.compress.flate.max_window_len);
    var compressor = try std.compress.flate.Compress.init(&compressed.writer, buffer, .gzip, .level_9);
    try compressor.writer.writeAll(raw);
    try compressor.finish();
    // Encode a host-independent gzip header and preserve the exact decoded corpus.
    const bytes = compressed.written();
    if (bytes.len < 18) return error.ProofCompression;
    bytes[8] = 2;
    bytes[9] = 255;
    try g.write(name, bytes);
    return .{ .raw_bytes = raw.len, .raw_sha256 = ucd.digest(raw), .compressed_bytes = bytes.len, .compressed_sha256 = ucd.digest(bytes) };
}
const ClassCorpus = struct { proof: Proof, cases: u32, runs: u32 };
fn classCorpus(g: *ucd.Generation, input: []const u8) !ClassCorpus {
    var out: Io.Writer.Allocating = .init(g.a);
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    var levels: ?ByteList = null;
    var order: ?ByteList = null;
    var count: u32 = 0;
    var runs: u32 = 0;
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        if (std.mem.startsWith(u8, text, "@Levels:")) {
            levels = try parseBytes(text["@Levels:".len..], .levels);
            continue;
        }
        if (std.mem.startsWith(u8, text, "@Reorder:")) {
            order = try parseBytes(text["@Reorder:".len..], .order);
            continue;
        }
        if (text[0] == '@') continue;
        var storage: [16][]const u8 = undefined;
        const parts = try ucd.fields(text, &storage);
        if (parts.len != 2) return error.CorpusRecord;
        const seq = try parseBytes(parts[0], .classes);
        const lev = levels orelse return error.CorpusRecord;
        const ord = order orelse return error.CorpusRecord;
        try validateLengths(seq.len, lev, ord);
        const mask = try std.fmt.parseInt(u8, parts[1], 16);
        try out.writer.writeAll(&.{ @intCast(seq.len), mask, 255 });
        try out.writer.writeAll(seq.slice());
        try out.writer.writeAll(lev.slice());
        try out.writer.writeAll(ord.slice());
        count += 1;
        runs += @popCount(mask);
    }
    return .{ .proof = try writeProof(g, "bidi-class-tests.bin.gz", out.written()), .cases = count, .runs = runs };
}
const ScalarCorpus = struct { proof: Proof, cases: u32 };
fn scalarCorpus(g: *ucd.Generation, input: []const u8) !ScalarCorpus {
    var out: Io.Writer.Allocating = .init(g.a);
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| {
        const text = ucd.content(line);
        if (text.len == 0) continue;
        var storage: [16][]const u8 = undefined;
        const parts = try ucd.fields(text, &storage);
        if (parts.len != 5) return error.CorpusRecord;
        var codepoints: [255]u32 = undefined;
        var len: usize = 0;
        var tokens = std.mem.tokenizeAny(u8, parts[0], " \t");
        while (tokens.next()) |token| {
            if (len == codepoints.len) return error.CorpusLength;
            codepoints[len] = try std.fmt.parseInt(u32, token, 16);
            if (codepoints[len] >= ucd.codepoints) return error.CorpusRecord;
            len += 1;
        }
        const levels = try parseBytes(parts[3], .levels);
        const order = try parseBytes(parts[4], .order);
        try validateLengths(len, levels, order);
        try out.writer.writeAll(&.{ @intCast(len), try std.fmt.parseInt(u8, parts[1], 10), try std.fmt.parseInt(u8, parts[2], 10) });
        for (codepoints[0..len]) |cp| try ucd.writeInt(&out.writer, u32, cp);
        try out.writer.writeAll(levels.slice());
        try out.writer.writeAll(order.slice());
        count += 1;
    }
    return .{ .proof = try writeProof(g, "bidi-character-tests.bin.gz", out.written()), .cases = count };
}

/// Encode all UAX9 classes, paired brackets and exact official proof cases.
pub fn generate(g: *ucd.Generation) !void {
    const bracket_data = try g.read("BidiBrackets.txt", "dadbaf38a0d0246e5b805bf8725cb81b7c621f93d030595635f5ba2c2f179428");
    const character_tests = try g.read("BidiCharacterTest.txt", "a3e6e905ab5afbe318a96df5401d0372a04cd73ef139ab5e3cf0ae241c255488");
    const class_tests = try g.read("BidiTest.txt", "888bdfc8090652272d1f859cdb00ae659e2dc6c26740be61ef1d03998a687620");
    const property_data = try g.read("DerivedBidiClass.txt", "4867b4b7f0731ed1bfcd34cc6251211ff1542541fce0734b6fbda139ee80b3a4");
    const props = try properties(g, property_data);
    const inventory = ucd.digest(props);
    const lookup = try ucd.pages(g.a, props, 1);
    if (lookup.index_width != 1) return error.PageWidth;
    try g.write("bidi-properties.bin", lookup.data);
    const bracket_count = try brackets(g, bracket_data);
    const class_proof = try classCorpus(g, class_tests);
    const scalar_proof = try scalarCorpus(g, character_tests);
    var text: Io.Writer.Allocating = .init(g.a);
    try text.writer.print("//! Generated from exact Unicode 17.0.0 data.\n/// Unicode bidi class.\npub const Class = enum(u8) {{ {s} }};\n/// Property lookup page shift.\npub const page_shift = {d};\n/// Number of property page indices.\npub const page_count = {d};\n/// Exact runtime property extent.\npub const property_bytes = {d};\n/// Number of paired bracket records.\npub const bracket_count = {d};\n/// SHA-256 of the complete uncompressed property inventory.\npub const property_digest = \"{s}\";\n", .{ class_names, lookup.shift, lookup.count, lookup.data.len, bracket_count, inventory });
    for ([_][]const u8{ "class", "character" }, [_]Proof{ class_proof.proof, scalar_proof.proof }) |kind, proof| {
        try text.writer.print("/// Exact decoded {s} corpus byte count.\npub const {s}_proof_bytes = {d};\n/// Exact decoded {s} corpus SHA-256.\npub const {s}_proof_sha256 = \"{s}\";\n", .{ kind, kind, proof.raw_bytes, kind, kind, proof.raw_sha256 });
    }
    try g.write("bidi_tables.zig", text.written());
    var proofs: std.json.ArrayHashMap(Proof) = .{};
    try proofs.map.put(g.a, "bidi-class-tests.bin.gz", class_proof.proof);
    try proofs.map.put(g.a, "bidi-character-tests.bin.gz", scalar_proof.proof);
    try g.manifest("bidi-manifest.json", .{ .unicode = "17.0.0", .uax9_revision = @as(u8, 51), .input_sha256 = g.input_sha256, .proofs = proofs, .class_cases = class_proof.cases, .class_runs = class_proof.runs, .character_cases = scalar_proof.cases, .property_bytes = lookup.data.len, .bracket_records = bracket_count, .property_inventory_sha256 = inventory, .output_sha256 = try g.sortedOutputHashes() });
}
