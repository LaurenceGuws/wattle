//! CPU surface entrypoint without the input/XKB link graph.
const model = @import("window-model");
/// Selected CPU-only transport interface.
pub const client = @import("client");
/// Checked logical and physical pixel layout.
pub const geometry = model.geometry;
/// Generated admitted protocol bindings.
pub const protocols = @import("protocols");
/// Protocol handles and argument metadata.
pub const wire = @import("wire");
/// Surface model without input or XKB state.
pub const Window = model.Model(client);
/// Stable connection ownership domain.
pub const Domain = client.Domain;
/// Caller-owned polling and monotonic deadlines.
pub const wait = client.wait;

/// A noninteractive layer-shell role bound to one output.
pub const LayerSurface = model.LayerSurface(client);
/// Single-use SHM pixels; replace the buffer rather than repainting it.
pub const StaticBuffer = model.StaticBuffer(client);
