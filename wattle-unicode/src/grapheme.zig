//! Unicode 17 default extended grapheme boundaries (UAX29 revision 47).
//! Pure scalar/UTF-8 mechanism. No font, terminal, locale or editing policy.
const std = @import("std");
const tables = @import("data/tables.zig");
const properties = @embedFile("data/properties.bin");
const transitions = @embedFile("data/transitions.bin");

/// Unicode data version, fixed independently of font library versions.
pub const unicode_version = "17.0.0";
/// Exact admitted failures from the pure boundary mechanism.
pub const Error = error{ InvalidScalar, InvalidUtf8, InsufficientBoundaries, AliasedStorage };
/// Finite grapheme property ID for the exact Unicode version. Generated
/// consumers may store these IDs beside other properties after verifying
/// the complete code-point mapping against this owner.
pub const Property = tables.Property;

comptime {
    if (properties.len != tables.property_bytes or transitions.len != tables.symbol_count * tables.state_count)
        @compileError("invalid generated grapheme table extent");
}

fn propertyAdmitted(cp: u21) Property {
    const page = properties[cp >> tables.page_shift];
    const at = tables.page_count + (@as(usize, page) << tables.page_shift) + (cp & ((1 << tables.page_shift) - 1));
    return @fromBackingInt(@intCast(properties[at]));
}

/// Classify a valid scalar using the authoritative generated properties.
pub fn property(cp: u21) error{InvalidScalar}!Property {
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return error.InvalidScalar;
    return propertyAdmitted(cp);
}

/// Copyable streaming state with finite generated identity. A fresh
/// state reports a boundary before the first scalar. End-of-text is
/// supplied by the caller; no bytes or history are retained.
pub const State = struct {
    state: tables.State = .s0,

    /// Return true for a boundary immediately before this valid scalar.
    /// Invalid scalar refusal leaves the state unchanged.
    pub fn push(self: *State, cp: u21) Error!bool {
        return self.pushProperty(try property(cp));
    }

    /// Advance with a previously classified property from this exact
    /// generated version. Does not look up a scalar or allocate storage.
    pub fn pushProperty(self: *State, value: Property) bool {
        const next = transitions[@as(usize, @backingInt(self.state)) * tables.symbol_count + @backingInt(value)];
        self.state = @fromBackingInt(next & 0x7f);
        return next & 0x80 != 0;
    }

    fn pushAdmitted(self: *State, cp: u21) bool {
        return self.pushProperty(propertyAdmitted(cp));
    }
};

/// Half-open UTF-8 byte interval of one extended grapheme.
pub const Range = struct { start: usize, end: usize };

/// Validates the entire UTF-8 value before borrowing it. Each next call
/// consumes one complete cluster; no allocation or reverse rescanning.
pub const Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,
    state: State = .{},
    // The first scalar of the next cluster is already admitted by the
    // previous lookahead. Its exact end avoids decoding it twice.
    admitted_after: usize = 0,

    /// Invalid UTF-8 is refused before any iterator state exists.
    pub fn init(bytes: []const u8) Error!Iterator {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        return .{ .bytes = bytes };
    }

    /// Borrow the next complete byte interval, or null at end of text.
    pub fn next(self: *Iterator) ?Range {
        if (self.offset == self.bytes.len) return null;
        const start = self.offset;
        var cursor = self.admitted_after;
        if (cursor == start) {
            const cp = decode(self.bytes, cursor);
            // zig-audit: acknowledge discard
            // reason: The first scalar of this cluster is admitted, not a returned boundary.
            _ = self.state.pushAdmitted(cp.value);
            cursor = cp.after;
        }
        while (cursor < self.bytes.len) {
            const cp = decode(self.bytes, cursor);
            if (self.state.pushAdmitted(cp.value)) {
                self.offset = cursor;
                self.admitted_after = cp.after;
                return .{ .start = start, .end = cursor };
            }
            cursor = cp.after;
        }
        self.offset = cursor;
        self.admitted_after = cursor;
        return .{ .start = start, .end = cursor };
    }
};

fn decode(bytes: []const u8, at: usize) struct { value: u21, after: usize } {
    // Exact UTF-8 prevalidated by Iterator.init. No mutable input borrow.
    // zig-audit: acknowledge catch_unreachable
    // reason: Iterator.init validated the complete immutable input and at is a scalar boundary.
    const n = std.unicode.utf8ByteSequenceLength(bytes[at]) catch unreachable;
    // zig-audit: acknowledge catch_unreachable
    // reason: The exact admitted scalar was validated before iterator construction.
    return .{ .value = std.unicode.utf8Decode(bytes[at..][0..n]) catch unreachable, .after = at + n };
}

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

/// Write sorted UTF-8 offsets, including zero and the end (once for
/// empty input). Refusal leaves every output entry untouched. The
/// caller owns storage, text identity and any later navigation policy.
pub fn boundaries(bytes: []const u8, storage: []usize) Error![]const usize {
    if (overlap(bytes, std.mem.sliceAsBytes(storage))) return error.AliasedStorage;
    // Printable ASCII has one grapheme per byte. Controls and mixed
    // Unicode take the complete boundary path (CRLF must stay together).
    const printable = for (bytes) |byte| {
        if (byte < 0x20 or byte > 0x7e) break false;
    } else true;
    if (printable) {
        if (bytes.len >= storage.len) return error.InsufficientBoundaries;
        const result = storage[0 .. bytes.len + 1];
        for (result, 0..) |*point, index| point.* = index;
        return result;
    }

    var it = try Iterator.init(bytes);
    if (bytes.len >= storage.len) {
        var count: usize = 1;
        var check = it;
        while (check.next()) |_| count += 1;
        if (count > storage.len) return error.InsufficientBoundaries;
    }
    storage[0] = 0;
    var at: usize = 1;
    while (it.next()) |range| {
        storage[at] = range.end;
        at += 1;
    }
    return storage[0..at];
}
