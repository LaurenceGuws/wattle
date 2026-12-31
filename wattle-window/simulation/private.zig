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

const linux = std.os.linux;

const Peer = extern struct { pid: i32, uid: u32, gid: u32 };

fn peer(fd: linux.fd_t) !Peer {
    var result: Peer = undefined;
    var size: linux.socklen_t = @sizeOf(Peer);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&result), &size)) != .SUCCESS or
        size != @sizeOf(Peer) or result.pid <= 0 or result.uid != linux.geteuid()) return error.PrivatePeer;
    return result;
}

/// Only held Zoo frames may use a scoped launch. The supplied stream and the
/// marked session's live command endpoint must belong to the same compositor.
pub fn requireCapture(env: *const std.process.Environ.Map, io: std.Io, arena: std.mem.Allocator) !void {
    const value = env.get("WAYLAND_SOCKET") orelse return requirePrivate(env);
    const runtime = env.get("XDG_RUNTIME_DIR") orelse return error.PrivateFixtureRequired;
    if (!std.fs.path.isAbsolute(runtime) or runtime.len > 72 or
        !std.mem.eql(u8, runtime, env.get("WATTLE_SIM_RUNTIME") orelse "") or
        !std.mem.eql(u8, env.get("WAYLAND_DISPLAY") orelse "", "/dev/null") or
        env.contains("DISPLAY")) return error.PrivateFixtureRequired;

    const fd = std.fmt.parseInt(i32, value, 10) catch return error.InheritedSocketRefused;
    var number: [10]u8 = undefined;
    if (fd < 3 or !std.mem.eql(u8, value, try std.fmt.bufPrint(&number, "{d}", .{fd}))) return error.InheritedSocketRefused;
    var kind: u32 = 0;
    var size: linux.socklen_t = @sizeOf(u32);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.TYPE, std.mem.asBytes(&kind), &size)) != .SUCCESS or
        size != @sizeOf(u32) or kind != linux.SOCK.STREAM) return error.InheritedSocketRefused;
    const supplied = try peer(fd);

    const path = try std.fs.path.join(arena, &.{ runtime, "attachment.json" });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024));
    const Receipt = struct { schema: []const u8, runtime_dir: []const u8, wayland_display: []const u8, compositor_pid: i32, command_socket: []const u8 };
    const receipt = (try std.json.parseFromSlice(Receipt, arena, bytes, .{ .ignore_unknown_fields = true })).value;
    const endpoint = try std.fs.path.join(arena, &.{ runtime, "snowman-command-wayland-0.sock" });
    if (!std.mem.eql(u8, receipt.schema, "snowman-session/v1") or
        !std.mem.eql(u8, receipt.runtime_dir, runtime) or
        !std.mem.eql(u8, receipt.wayland_display, "wayland-0") or
        !std.mem.eql(u8, receipt.command_socket, endpoint) or
        receipt.compositor_pid != supplied.pid) return error.PrivatePeer;

    var address = std.mem.zeroes(linux.sockaddr.un);
    address.family = linux.AF.UNIX;
    if (endpoint.len >= address.path.len) return error.PrivatePeer;
    for (endpoint, 0..) |byte, i| address.path[i] = byte;
    const opened = linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(opened) != .SUCCESS) return error.PrivatePeer;
    const probe: linux.fd_t = @intCast(opened);
    // zig-audit: acknowledge discard
    // reason: Only the verification socket belongs to this check; close consumes it once.
    defer _ = linux.close(probe);
    if (linux.errno(linux.connect(probe, &address, @sizeOf(linux.sockaddr.un))) != .SUCCESS or
        !std.meta.eql(supplied, try peer(probe))) return error.PrivatePeer;
}
