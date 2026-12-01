//! Private fixture admission shared by the finite diagnostic executables.
const std = @import("std");

/// Refuse inherited or unmarked desktop authority before opening a connection.
pub fn requirePrivate(env: *const std.process.Environ.Map) !void {
    try requireNamed(env, "wayland-0");
}

/// Admit an explicitly selected, owner-marked private fixture socket.
/// The caller must arrange actual private compositor ownership before launch.
pub fn requireNamed(env: *const std.process.Environ.Map, comptime socket_name: []const u8) !void {
    if (env.get("WAYLAND_SOCKET") != null) return error.InheritedSocketRefused;
    const runtime = env.get("XDG_RUNTIME_DIR") orelse return error.PrivateFixtureRequired;
    const socket = env.get("WAYLAND_DISPLAY") orelse return error.PrivateFixtureRequired;
    const marked = env.get("WATTLE_SIM_RUNTIME") orelse return error.PrivateFixtureRequired;
    if (!std.fs.path.isAbsolute(runtime) or !std.mem.eql(u8, runtime, marked) or !std.mem.eql(u8, socket, socket_name)) return error.PrivateFixtureRequired;
}
