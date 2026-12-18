//! Wayland byte framing (wayland.freedesktop.org/docs/book/Protocol.html).
//! Object lifetimes, protocol signatures, socket I/O and descriptors belong
//! to the connection. A descriptor argument occupies no bytes here.
const std = @import("std");
const testing = std.testing;

const endian = @import("builtin").cpu.arch.endian();
/// Bytes occupied by the sender ID and combined size/opcode word.
pub const header_size = 8;
/// Largest aligned frame representable in the 16-bit length field.
pub const max_message_size: usize = std.math.maxInt(u16) & ~@as(u16, 3);

/// One complete frame borrowing the caller's input buffer.
pub const Message = struct {
    object: u32,
    opcode: u16,
    payload: []const u8,

    /// Borrow one complete frame without consuming any prefix on failure.
    /// A partial header or frame means the caller needs more stream bytes.
    pub fn take(bytes: *[]const u8) error{InvalidHeader}!?Message {
        if (bytes.len < header_size) return null;
        const object = std.mem.readInt(u32, bytes.*[0..4], endian);
        const word = std.mem.readInt(u32, bytes.*[4..8], endian);
        const length: usize = word >> 16;
        if (object == 0 or length < header_size or length % 4 != 0) return error.InvalidHeader;
        if (bytes.len < length) return null;
        const message: Message = .{ .object = object, .opcode = @truncate(word), .payload = bytes.*[header_size..length] };
        bytes.* = bytes.*[length..];
        return message;
    }
};

/// Assemble one frame in caller-owned storage without allocating.
pub const Builder = struct {
    buffer: []u8,
    length: usize = header_size,
    object: u32,
    opcode: u16,

    /// Reserve the header and cap the buffer to the largest aligned frame.
    pub fn init(buffer: []u8, object: u32, opcode: u16) error{ InvalidHeader, NoSpace }!Builder {
        if (object == 0) return error.InvalidHeader;
        if (buffer.len < header_size) return error.NoSpace;
        return .{ .buffer = buffer[0..@min(buffer.len, max_message_size)], .object = object, .opcode = opcode };
    }

    /// Append one host-order argument word.
    pub fn word(self: *Builder, value: u32) error{NoSpace}!void {
        if (self.buffer.len - self.length < 4) return error.NoSpace;
        std.mem.writeInt(u32, self.buffer[self.length..][0..4], value, endian);
        self.length += 4;
    }

    /// Append a length-prefixed byte array and its alignment padding.
    pub fn array(self: *Builder, bytes: []const u8) error{NoSpace}!void {
        try self.counted(bytes, false);
    }

    /// Append nullable UTF-8 with a terminator only for non-null strings.
    pub fn string(self: *Builder, bytes: ?[]const u8) error{ NoSpace, InvalidString }!void {
        const text = bytes orelse return self.word(0);
        if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text))
            return error.InvalidString;
        try self.counted(text, true);
    }

    fn counted(self: *Builder, value: []const u8, terminated: bool) error{NoSpace}!void {
        const available = self.buffer.len - self.length;
        if (value.len > available) return error.NoSpace;
        const length = value.len + @intFromBool(terminated);
        const padded = (length + 3) & ~@as(usize, 3);
        if (4 + padded > available) return error.NoSpace;
        try self.word(@intCast(length));
        @memcpy(self.buffer[self.length..][0..value.len], value);
        @memset(self.buffer[self.length + value.len ..][0 .. padded - value.len], 0);
        self.length += padded;
    }

    /// Write the header and borrow the complete encoded bytes.
    pub fn finish(self: *Builder) []const u8 {
        std.mem.writeInt(u32, self.buffer[0..4], self.object, endian);
        std.mem.writeInt(u32, self.buffer[4..8], (@as(u32, @intCast(self.length)) << 16) | self.opcode, endian);
        return self.buffer[0..self.length];
    }
};

/// Decode the argument bytes of one frame in protocol-signature order.
pub const Reader = struct {
    bytes: []const u8,

    /// Consume one word, or leave the cursor unchanged on truncation.
    pub fn word(self: *Reader) error{Truncated}!u32 {
        if (self.bytes.len < 4) return error.Truncated;
        const value = std.mem.readInt(u32, self.bytes[0..4], endian);
        self.bytes = self.bytes[4..];
        return value;
    }

    /// Borrow the array contents and skip alignment padding of any value.
    pub fn array(self: *Reader) error{Truncated}![]const u8 {
        var next = self.*;
        const length = try next.word();
        if (length > next.bytes.len) return error.Truncated;
        const tail = next.bytes[length..];
        const padding = (0 -% length) & 3;
        if (tail.len < padding) return error.Truncated;
        const value = next.bytes[0..length];
        self.bytes = tail[padding..];
        return value;
    }

    /// Distinguish null from empty and reject invalid text without consuming it.
    pub fn string(self: *Reader) error{ Truncated, InvalidString }!?[]const u8 {
        var next = self.*;
        const wire = try next.array();
        if (wire.len == 0) {
            self.* = next;
            return null;
        }
        if (wire[wire.len - 1] != 0) return error.InvalidString;
        const value = wire[0 .. wire.len - 1];
        if (std.mem.indexOfScalar(u8, value, 0) != null or !std.unicode.utf8ValidateSlice(value))
            return error.InvalidString;
        self.* = next;
        return value;
    }

    /// True when the signature has consumed the entire frame payload.
    pub fn exhausted(self: Reader) bool {
        return self.bytes.len == 0;
    }
};

test "wl_display.sync matches the protocol words, including each fragmented prefix" {
    var storage: [12]u8 = undefined;
    var build = try Builder.init(&storage, 1, 0);
    try build.word(3);
    const bytes = build.finish();
    const expected = [_]u32{ 1, 12 << 16, 3 };
    try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), bytes);
    for (0..bytes.len) |length| {
        var prefix = bytes[0..length];
        try testing.expect((try Message.take(&prefix)) == null);
        try testing.expectEqual(length, prefix.len);
    }
    var stream = bytes;
    const message = (try Message.take(&stream)).?;
    try testing.expectEqual(@as(u32, 1), message.object);
    try testing.expectEqual(@as(u16, 0), message.opcode);
    try testing.expectEqual(@as(usize, 0), stream.len);
    var read: Reader = .{ .bytes = message.payload };
    try testing.expectEqual(@as(u32, 3), try read.word());
    try testing.expect(read.exhausted());
}

test "strings and arrays preserve padding, null and empty as distinct values" {
    var storage: [48]u8 = undefined;
    var build = try Builder.init(&storage, 2, 7);
    try build.string(null);
    try build.string("");
    try build.string("é");
    try build.array(&.{ 0, 5, 0, 3, 1 });
    const bytes = build.finish();
    // The receiving side must ignore padding values.
    storage[bytes.len - 1] = 0xff;
    var stream = bytes;
    const message = (try Message.take(&stream)).?;
    var read: Reader = .{ .bytes = message.payload };
    try testing.expectEqual(@as(u16, 7), message.opcode);
    try testing.expect((try read.string()) == null);
    try testing.expectEqualStrings("", (try read.string()).?);
    try testing.expectEqualStrings("é", (try read.string()).?);
    try testing.expectEqualSlices(u8, &.{ 0, 5, 0, 3, 1 }, try read.array());
    try testing.expect(read.exhausted());
}

test "bad sizes, impossible counts, interior NUL and capacity refuse without advancing" {
    var header = [_]u32{ 1, 10 << 16 };
    var stream: []const u8 = std.mem.asBytes(&header);
    try testing.expectError(error.InvalidHeader, Message.take(&stream));
    try testing.expectEqual(@as(usize, 8), stream.len);
    const oversized = [_]u32{std.math.maxInt(u32)};
    var read: Reader = .{ .bytes = std.mem.asBytes(&oversized) };
    try testing.expectError(error.Truncated, read.array());
    try testing.expectEqual(@as(usize, 4), read.bytes.len);
    var storage: [12]u8 = undefined;
    var build = try Builder.init(&storage, 1, 0);
    try testing.expectError(error.InvalidString, build.string("a\x00b"));
    try testing.expectError(error.NoSpace, build.string("a"));
    try build.word(3);
    try testing.expectEqual(@as(usize, 12), build.finish().len);
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

test "private compositor acknowledges sync and releases the callback ID" {
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    const path = std.mem.span(getenv("WATTLE_WIRE_PROOF_SOCKET") orelse return error.SkipZigTest);
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(testing.io);
    defer stream.close(testing.io);

    var request: [12]u8 = undefined;
    var build = try Builder.init(&request, 1, 0);
    try build.word(2);
    var write_storage: [64]u8 = undefined;
    var write = stream.writer(testing.io, &write_storage);
    try write.interface.writeAll(build.finish());
    try write.interface.flush();

    var reply: [24]u8 = undefined;
    var read_storage: [64]u8 = undefined;
    var read = stream.reader(testing.io, &read_storage);
    try read.interface.readSliceAll(&reply);
    var messages: []const u8 = &reply;
    const done = (try Message.take(&messages)) orelse return error.MissingCallback;
    try testing.expectEqual(@as(u32, 2), done.object);
    try testing.expectEqual(@as(u16, 0), done.opcode);
    try testing.expectEqual(@as(usize, 4), done.payload.len);

    const delete_id = (try Message.take(&messages)) orelse return error.MissingDeleteId;
    try testing.expectEqual(@as(u32, 1), delete_id.object);
    try testing.expectEqual(@as(u16, 1), delete_id.opcode);
    var deleted: Reader = .{ .bytes = delete_id.payload };
    try testing.expectEqual(@as(u32, 2), try deleted.word());
    try testing.expect(deleted.exhausted());
    try testing.expectEqual(@as(usize, 0), messages.len);
}
