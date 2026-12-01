//! Shared synthetic payload oracle for the controlled and graphical canaries.
const clipboard = @import("wattle_platform").clipboard;

/// Deliberately large binary stream, including NUL and non-UTF8.
pub const large_size = 16 * 1024 * 1024;
/// Exact eleven names; the first two intentionally alias one blob.
pub const representations = [_]clipboard.Representation{
    .{ .mime = "text/plain;charset=utf-8", .blob = 0 },
    .{ .mime = "UTF8_STRING", .blob = 0 },
    .{ .mime = "text/html", .blob = 1 },
    .{ .mime = "text/rtf", .blob = 2 },
    .{ .mime = "image/png", .blob = 3 },
    .{ .mime = "image/jpeg", .blob = 4 },
    .{ .mime = "image/svg+xml", .blob = 5 },
    .{ .mime = "text/uri-list", .blob = 6 },
    .{ .mime = "application/octet-stream", .blob = 7 },
    .{ .mime = "application/x-wattle-test", .blob = 8 },
    .{ .mime = "application/x-wattle-empty", .blob = 9 },
};

/// Borrow all ten blobs; the source owner captures them before returning.
pub fn bundle(text: []const u8, binary: []const u8) [10][]const u8 {
    return .{
        text,
        "<b>Wattle</b><i> styled</i>",
        "{\\rtf1\\ansi\\b Wattle\\b0}",
        @embedFile("fixtures/clipboard/sample.png"),
        @embedFile("fixtures/clipboard/sample.jpg"),
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"2\"><rect width=\"2\" height=\"2\" fill=\"red\"/></svg>",
        "file:///synthetic/clipboard-test.png\r\n",
        binary,
        &.{ 0, 255, 1, 128, 0 },
        "",
    };
}

/// Deterministic large-stream generator; no random state or host input.
pub fn fillLarge(bytes: []u8) void {
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% (i >> 9));
}
