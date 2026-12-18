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

/// Output-bound layer-shell role factory.
pub const LayerSurface = @import("layer_surface.zig").LayerSurface;
/// Single-use SHM buffer factory.
pub const StaticBuffer = @import("static_buffer.zig").StaticBuffer;
