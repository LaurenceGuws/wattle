//! Owned Wayland client building blocks, independent of vendor and C Wayland.
const std = @import("std");

/// Frame codec and bounded argument reader/writer.
pub const wire = @import("wayland_wire.zig");
/// Nonblocking Unix stream and descriptor ownership.
pub const socket = @import("wayland_socket.zig");
/// Client and compositor object lifetimes and event admission.
pub const objects = @import("wayland_objects.zig");
/// Socket, send queue and event dispatch driven by the application poll loop.
pub const Connection = @import("wayland_connection.zig").Connection;
/// Typed version-1 ext-data-control requests and events.
pub const clipboard = @import("wayland_clipboard.zig");

test {
    std.testing.refAllDecls(wire);
    std.testing.refAllDecls(socket);
    std.testing.refAllDecls(objects);
    std.testing.refAllDecls(clipboard);
}
