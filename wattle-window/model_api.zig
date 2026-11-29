//! A single source/module identity for all explicit transport specializations.
/// CPU-only semantic window model factory.
pub const Model = @import("window.zig").Model;
/// Input-enabled semantic window model factory.
pub const InputModel = @import("window.zig").InputModel;
/// Shared geometry and allocation layout types.
pub const geometry = @import("geometry.zig");
/// Transport-neutral input facts and policy types.
pub const input = @import("input.zig");
/// Transport-neutral text-input transactions and context.
pub const ime = @import("ime.zig");
/// Shared cursor choice and focus types.
pub const cursor = @import("cursor.zig");

/// Independent immutable background presentation factory.
pub const Immutable = @import("immutable.zig").Model;
