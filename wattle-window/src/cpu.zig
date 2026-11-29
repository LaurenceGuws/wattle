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

/// Independent immutable CPU layer and buffer publication.
pub const Immutable = model.Immutable(client);
