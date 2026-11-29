//! Local Linux resource retirement. The protocol owner separately owns moved FDs.
const std = @import("std");
const linux = std.os.linux;

/// Consume an owned local descriptor exactly once. Linux releases it even on
/// EINTR and delayed I/O errors. EBADF means our ownership invariant failed;
/// retrying could close a descriptor already reused by another owner.
pub fn closeOwned(fd: linux.fd_t) void {
    switch (linux.errno(linux.close(fd))) {
        .SUCCESS, .INTR => {},
        // zig-audit: acknowledge panic
        // reason: No valid kernel close of our live descriptor reports EBADF; this is an ownership violation, not a retryable I/O error.
        .BADF => @panic("owned local descriptor is not live"),
        else => |err| std.log.warn("owned descriptor retirement: {t}", .{err}),
    }
}
