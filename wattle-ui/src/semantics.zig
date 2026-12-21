//! Toolkit vocabulary, independent of display, transport, and action authority.
const std = @import("std");

/// Roles supported by an accessible Wattle control.
pub const Role = enum { button };

/// A bounded, owned UTF-8 name. The caller chooses which text it may expose.
pub const Name = struct {
    /// Maximum name size in UTF-8 bytes, excluding the terminator.
    pub const capacity = 80;
    bytes: [capacity:0]u8 = @splat(0),
    len: u8 = 0,

    /// Copy one nonempty, single-line label without truncating UTF-8.
    pub fn init(value: []const u8) !Name {
        if (value.len == 0 or value.len > capacity or !std.unicode.utf8ValidateSlice(value)) return error.InvalidAccessibleName;
        for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidAccessibleName;
        var result: Name = .{ .len = @intCast(value.len) };
        @memcpy(result.bytes[0..value.len], value);
        return result;
    }

    /// Borrow the exact validated label.
    pub fn text(self: *const Name) [:0]const u8 {
        return self.bytes[0..self.len :0];
    }
};

/// A control's description, never an input grant or an action callback.
pub const Control = struct {
    name: Name,
    role: Role,
    enabled: bool = true,
    focused: bool = false,
};

test "semantic labels preserve whole names and reject control characters" {
    const t = std.testing;
    const copied = try Name.init("Clipboard · Copy");
    try t.expectEqualStrings("Clipboard · Copy", copied.text());
    try t.expectError(error.InvalidAccessibleName, Name.init(""));
    try t.expectError(error.InvalidAccessibleName, Name.init("Clipboard\nCopy"));
    try t.expectError(error.InvalidAccessibleName, Name.init("Clipboard\x00Copy"));
    try t.expectError(error.InvalidAccessibleName, Name.init("\xe2\x80"));
}
