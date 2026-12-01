//! Caller-driven platform mechanisms. Application payload policy, scheduling,
//! consent and terminal semantics do not belong to this package.

/// Bounded nonblocking clipboard byte transfer over real Linux pipes.
pub const transfer = @import("transfer.zig");

/// Independent ordinary and primary selection owners, specialized on Window.
pub const clipboard = @import("clipboard.zig");

test {
    // zig-audit: acknowledge discard
    // reason: Collect the owned transfer proofs in the package test root.
    _ = @import("transfer_tests.zig");
    // zig-audit: acknowledge discard
    // reason: Collect the bounded MIME inventory proof.
    _ = clipboard;
}
