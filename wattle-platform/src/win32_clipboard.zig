//! Immediate Win32 CF_UNICODETEXT transfers. Caller owns consent, window and
//! scheduling; the system owns a successfully published movable allocation.
const std = @import("std");
const windows = std.os.windows;

/// Exact bounded text admission and Win32 clipboard acquisition failures.
pub const Error = error{
    InvalidText,
    ClipboardLimit,
    ClipboardBusy,
    ClipboardEmpty,
    ClipboardMemory,
    ClipboardPublish,
    ClipboardRead,
};

const win32 = @import("win32-abi");

/// Isolated transfer lifetime for callers that cannot block their graphical reactor.
pub const transfer = @import("win32_clipboard_transfer.zig");

/// Copy exactly the supplied UTF-8 into a NUL-terminated UTF-16 allocation.
/// Both UTF-8 input and requested UTF-16 storage (including the terminator) are
/// bounded by max_bytes. Newline and selection policy belong to the caller.
/// Only a successful SetClipboardData transfers allocation ownership.
pub fn publish(owner: windows.HWND, utf8: []const u8, max_bytes: usize) Error!void {
    const bytes = try publicationBytes(utf8, max_bytes);
    const memory = win32.GlobalAlloc(win32.GMEM_MOVEABLE, bytes) orelse return error.ClipboardMemory;
    var transferred = false;
    defer if (!transferred) {
        // zig-audit: acknowledge panic
        // reason: This movable allocation has never been transferred to the system.
        if (win32.GlobalFree(memory) != null) @panic("Win32 clipboard allocation retirement failed");
    };
    {
        const locked = win32.GlobalLock(memory) orelse return error.ClipboardMemory;
        defer unlock(memory);
        // zig-audit: acknowledge ptr_cast
        // reason: GlobalAlloc admitted bytes of storage for this exact UTF-16 block.
        // zig-audit: acknowledge align_cast
        // reason: Win32 GlobalAlloc returns storage aligned for the Unicode text representation.
        const units: [*]u16 = @ptrCast(@alignCast(locked));
        const count = std.unicode.utf8ToUtf16Le(units[0 .. bytes / 2 - 1], utf8) catch return error.InvalidText;
        std.debug.assert(count + 1 == bytes / 2);
        units[count] = 0;
    }
    if (win32.OpenClipboard(owner) == 0) return error.ClipboardBusy;
    defer close();
    if (win32.EmptyClipboard() == 0) return error.ClipboardPublish;
    if (win32.SetClipboardData(win32.CF_UNICODETEXT, memory) == null) return error.ClipboardPublish;
    transferred = true;
}

/// Read a bounded immediate Unicode text occurrence into caller storage.
/// Validate the complete UTF-16 text and UTF-8 output size before writing.
/// Win32 may supply allocator padding after the first terminator.
pub fn read(owner: windows.HWND, output: []u8, max_bytes: usize) Error![]u8 {
    if (win32.OpenClipboard(owner) == 0) return error.ClipboardBusy;
    defer close();
    if (win32.IsClipboardFormatAvailable(win32.CF_UNICODETEXT) == 0) return error.ClipboardEmpty;
    const memory = win32.GetClipboardData(win32.CF_UNICODETEXT) orelse return error.ClipboardRead;
    const bytes = win32.GlobalSize(memory);
    if (bytes < 2 or bytes > max_bytes or bytes % 2 != 0) return error.ClipboardLimit;
    const locked = win32.GlobalLock(memory) orelse return error.ClipboardMemory;
    defer unlock(memory);
    // zig-audit: acknowledge ptr_cast
    // reason: GlobalSize bounded the locked Win32 Unicode text allocation.
    // zig-audit: acknowledge align_cast
    // reason: GlobalLock returns aligned Win32 Unicode text allocation memory.
    const units: [*]const u16 = @ptrCast(@alignCast(locked));
    return copyText(units[0 .. bytes / 2], output, max_bytes);
}

fn publicationBytes(utf8: []const u8, max_bytes: usize) Error!usize {
    if (utf8.len > max_bytes) return error.ClipboardLimit;
    if (std.mem.indexOfScalar(u8, utf8, 0) != null) return error.InvalidText;
    const units = std.unicode.calcUtf16LeLen(utf8) catch return error.InvalidText;
    const terminated = std.math.add(usize, units, 1) catch return error.ClipboardLimit;
    const bytes = std.math.mul(usize, terminated, 2) catch return error.ClipboardLimit;
    if (bytes > max_bytes) return error.ClipboardLimit;
    return bytes;
}

fn copyText(units: []const u16, output: []u8, max_bytes: usize) Error![]u8 {
    const count = std.mem.indexOfScalar(u16, units, 0) orelse return error.InvalidText;
    const text = units[0..count];
    const capacity = @min(output.len, max_bytes);
    var iterator = std.unicode.Utf16LeIterator.init(text);
    var length: usize = 0;
    while (iterator.nextCodepoint() catch return error.InvalidText) |codepoint| {
        const width = std.unicode.utf8CodepointSequenceLength(codepoint) catch return error.InvalidText;
        if (width > capacity - length) return error.ClipboardLimit;
        length += width;
    }
    // zig-audit: acknowledge catch_unreachable
    // reason: The complete locked source and exact destination byte count were validated above.
    const written = std.unicode.utf16LeToUtf8(output[0..length], text) catch unreachable;
    std.debug.assert(written == length);
    return output[0..written];
}

fn unlock(memory: windows.HANDLE) void {
    win32.SetLastError(0);
    // zig-audit: acknowledge panic
    // reason: Every successful GlobalLock is released exactly once. Zero with no last error is normal retirement.
    if (win32.GlobalUnlock(memory) == 0 and win32.GetLastError() != 0) @panic("Win32 clipboard unlock failed");
}

fn close() void {
    // zig-audit: acknowledge panic
    // reason: The current thread owns exactly one successful OpenClipboard.
    if (win32.CloseClipboard() == 0) @panic("Win32 clipboard close failed");
}

test "publication validates both encodings, terminator, and exact transferred bytes" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 6), try publicationBytes("🦉", 6));
    try t.expectEqual(@as(usize, 2), try publicationBytes("", 2));
    try t.expectError(error.ClipboardLimit, publicationBytes("abc", 7));
    try t.expectError(error.InvalidText, publicationBytes("a\x00b", 16));
    try t.expectError(error.InvalidText, publicationBytes("\xff", 16));
}

test "clipboard decode admits complete text or leaves caller output intact" {
    const t = std.testing;
    var destination: [32]u8 = @splat(0xcc);
    const initial = destination;
    try t.expectError(error.InvalidText, copyText(&.{ 0xd800, 0 }, &destination, 32));
    try t.expectError(error.InvalidText, copyText(&.{ 'a', 'b' }, &destination, 32));
    try t.expectError(error.ClipboardLimit, copyText(&.{ 'a', 'b', 0 }, destination[0..1], 32));
    try t.expectEqualSlices(u8, &initial, &destination);
    const sample = std.unicode.utf8ToUtf16LeStringLiteral("café 🦉");
    const decoded = try copyText(sample[0 .. sample.len + 1], &destination, 32);
    try t.expectEqualStrings("café 🦉", decoded);
    try t.expectEqual(@as(u8, 0xcc), destination[decoded.len]);
}

test {
    std.testing.refAllDecls(transfer);
}
