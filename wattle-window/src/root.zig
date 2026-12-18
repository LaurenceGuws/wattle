//! Input-enabled consumer entrypoint. One semantic model, explicit transport.
const model = @import("window-model");
/// Selected transport connection/owner interface.
pub const client = @import("client");
/// Transport-neutral ordered input facts and explicit repeat/cursor policy.
pub const input = model.input;
/// Text-input-v3 context and edit transactions; editing remains caller-owned.
pub const ime = model.ime;
/// Checked logical/physical extent and allocation layout.
pub const geometry = model.geometry;
/// Generated bindings for the admitted Wayland protocol subset.
pub const protocols = @import("protocols");
/// Protocol handles, argument metadata and occurrence identity.
pub const wire = @import("wire");
/// Surface model specialized for the selected transport and XKB input.
pub const Window = model.InputModel(client, @import("input-abi"));
/// Stable descriptor and connection ownership domain.
pub const Domain = client.Domain;
/// Caller-owned poll and absolute monotonic deadline operations.
pub const wait = client.wait;

/// XKB keysym constants for consumer-owned keyboard policy.
pub const keysyms = @import("input-abi");

/// Cursor choice and exact pointer-focus authority for input consumers.
pub const cursor = model.cursor;

/// A noninteractive layer-shell role bound to one output.
pub const LayerSurface = model.LayerSurface(client);
/// Single-use SHM pixels; replace the buffer rather than repainting it.
pub const StaticBuffer = model.StaticBuffer(client);
