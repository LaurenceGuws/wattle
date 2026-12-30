//! Development-only foreground private Snowman session ownership.
const std = @import("std");
const process = @import("process");
const measure = @import("measurement");
const Io = std.Io;
const linux = std.os.linux;

const Attachment = struct {
    schema: []const u8,
    incarnation_id: []const u8,
    command_socket: []const u8,
    runtime_dir: []const u8,
    wayland_display: []const u8,
    bus_address: []const u8,
    bus_id: []const u8,
    compositor_pid: i32,
};

/// Explicit private headless output geometry, refresh and density.
pub const OutputSpec = struct {
    name: []const u8,
    mode: struct { width: u32, height: u32, refresh_mhz: u32 = 60000 },
    scale: ?struct { numerator: u32 = 1, denominator: u32 = 1 } = null,
    at: ?struct { x: i32 = 0, y: i32 = 0 } = null,
};

/// Matched two-output qualification topology with one fractional-density output.
pub const mixed_density_outputs = [_]OutputSpec{
    .{ .name = "HEADLESS-2", .mode = .{ .width = 1280, .height = 720 }, .scale = .{}, .at = .{} },
    .{ .name = "HEADLESS-1", .mode = .{ .width = 1536, .height = 960 }, .scale = .{ .numerator = 3, .denominator = 2 }, .at = .{ .x = 1280 } },
};
const HeadlessConfig = struct {
    schema: []const u8 = "snowman-config/v3",
    backend: struct { driver: []const u8 = "headless", input: []const u8 = "none", headless_outputs: u8 },
    renderer: struct { render_node: []const u8 },
    session: struct { publish_environment: bool = false } = .{},
    outputs: []const OutputSpec,
};

/// Compose the current private session configuration from caller-selected outputs.
pub fn headlessConfig(render_node: []const u8, count: u8, outputs: []const OutputSpec) !HeadlessConfig {
    if (count == 0 or count > 3 or (outputs.len != 0 and outputs.len != count)) return error.OutputCount;
    return .{ .backend = .{ .headless_outputs = count }, .renderer = .{ .render_node = render_node }, .outputs = outputs };
}

/// A verified private launcher and its separately owned client environment.
pub const Session = struct {
    owner: process.Child,
    runtime: []const u8,
    attachment_path: []const u8,
    compositor_pid: i32,
    executable: []const u8,
    env: std.process.Environ.Map,

    /// Launch through Snowman's foreground session contract with an explicit config.
    pub fn open(init: std.process.Init, executable: []const u8, config: []const u8, log: Io.File, cpu: u32) !Session {
        const a = init.arena.allocator();
        const io = init.io;
        var random: [8]u8 = undefined;
        io.random(&random);
        const runtime = try std.fmt.allocPrint(a, "/run/user/{d}/wattle-{s}", .{ linux.getuid(), std.fmt.bytesToHex(random, .lower) });
        const attachment_path = try std.fs.path.join(a, &.{ runtime, "attachment.json" });
        const absolute = try Io.Dir.cwd().realPathFileAlloc(io, executable, a);
        const config_path = try Io.Dir.cwd().realPathFileAlloc(io, config, a);
        var cpu_buffer: [16]u8 = undefined;
        const affinity = try std.fmt.bufPrint(&cpu_buffer, "{d}", .{cpu});
        var launcher_env = std.process.Environ.Map.init(a);
        defer launcher_env.deinit();
        try launcher_env.put("PATH", "/usr/bin:/bin");
        try launcher_env.put("LANG", "C.UTF-8");
        var owner = try process.Child.spawn(io, .{ .argv = &.{ "taskset", "-c", affinity, absolute, "session", "run", "--directory", runtime, "--config", config_path }, .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .{ .file = log }, .pgid = 0, .environ_map = &launcher_env });
        errdefer {
            if (retire(io, &owner)) |_| {
                Io.Dir.cwd().deleteTree(io, runtime) catch |err| std.log.err("private tree retirement: {t}", .{err});
            } else |err| std.log.err("private launcher cleanup: {t}", .{err});
        }
        const until = measure.child.deadline(io, 15);
        while (true) {
            try measure.child.checkInterrupted();
            if (try exited(&owner, 0)) return error.PrivateSessionExited;
            Io.Dir.cwd().access(io, attachment_path, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    if (measure.child.now(io) >= until) return error.PrivateSessionDeadline;
                    try io.sleep(.fromMilliseconds(50), .awake);
                    continue;
                },
                else => return err,
            };
            break;
        }
        const bytes = try Io.Dir.cwd().readFileAlloc(io, attachment_path, a, .limited(64 * 1024));
        const parsed = try std.json.parseFromSlice(Attachment, a, bytes, .{ .ignore_unknown_fields = false });
        const attachment = parsed.value;
        const command_socket = try std.fs.path.join(a, &.{ runtime, "snowman-command-wayland-0.sock" });
        const bus_address = try std.fmt.allocPrint(a, "unix:path={s}/bus", .{runtime});
        if (!std.mem.eql(u8, attachment.schema, "snowman-session/v1") or
            !std.mem.eql(u8, attachment.runtime_dir, runtime) or
            !std.mem.eql(u8, attachment.wayland_display, "wayland-0") or
            !std.mem.eql(u8, attachment.command_socket, command_socket) or
            !std.mem.eql(u8, attachment.bus_address, bus_address) or attachment.bus_id.len != 32 or attachment.compositor_pid <= 0) return error.PrivateAttachment;
        // The owning CLI corroborates peer identity and incarnation before any
        // workload receives the attachment's display and bus addresses.
        var status = try process.runBounded(a, io, &.{ absolute, "--session", attachment_path, "desktop", "status" }, "/", null, .fromSeconds(5), &launcher_env, .{});
        defer status.deinit(a);
        if (status.timed_out or status.truncated or status.term == null or !status.term.?.success()) return error.PrivatePeer;
        const response = try std.json.parseFromSlice(struct { ok: bool, data: struct { incarnation_id: []const u8 } }, a, status.stdout, .{ .ignore_unknown_fields = true });
        if (!response.value.ok or !std.mem.eql(u8, response.value.data.incarnation_id, attachment.incarnation_id)) return error.PrivatePeer;
        var env = std.process.Environ.Map.init(a);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("LANG", "C.UTF-8");
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME" }, [_][]const u8{ "home", "config", "data", "cache", "state" }) |key, dir| {
            try env.put(key, try std.fs.path.join(a, &.{ runtime, dir }));
        }
        try env.put("XDG_DATA_DIRS", "/usr/share");
        try env.put("XDG_RUNTIME_DIR", runtime);
        try env.put("WAYLAND_DISPLAY", attachment.wayland_display);
        try env.put("DBUS_SESSION_BUS_ADDRESS", attachment.bus_address);
        try env.put("WATTLE_SIM_RUNTIME", runtime);
        return .{ .owner = owner, .runtime = runtime, .attachment_path = attachment_path, .compositor_pid = attachment.compositor_pid, .executable = absolute, .env = env };
    }

    fn invoke(self: *const Session, init: std.process.Init, args: []const []const u8) ![]const u8 {
        const a = init.arena.allocator();
        var argv: [64][]const u8 = undefined;
        if (args.len == 0 or args.len > argv.len - 3) return error.ArgumentLimit;
        @memcpy(argv[0..3], &[_][]const u8{ self.executable, "--session", self.attachment_path });
        @memcpy(argv[3..][0..args.len], args);
        var result = try process.runBounded(a, init.io, argv[0 .. 3 + args.len], "/", null, .fromSeconds(5), &self.env, .{});
        defer result.deinit(a);
        if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) {
            std.log.err("private {s}: {s}{s}", .{ args[0], result.stdout, result.stderr });
            return error.PrivateCommand;
        }
        return a.dupe(u8, result.stdout);
    }

    /// Issue an owning desktop command against this exact private attachment.
    pub fn call(self: *const Session, init: std.process.Init, comptime T: type, args: []const []const u8) !T {
        const a = init.arena.allocator();
        const bytes = try self.invoke(init, args);
        const reply = try std.json.parseFromSlice(struct { ok: bool, data: T }, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        if (!reply.value.ok) return error.PrivateCommand;
        return reply.value.data;
    }

    /// Capture a named private output through Snowman's distinct file receipt schema.
    pub fn captureMonitor(self: *const Session, init: std.process.Init, name: []const u8, path: []const u8) !void {
        const bytes = try self.invoke(init, &.{ "capture", "monitor", name, "--format", "ppm", "--file", path });
        const receipt = (try std.json.parseFromSlice(struct { schema: []const u8, ok: bool, name: []const u8, format: []const u8, file: []const u8 }, init.arena.allocator(), bytes, .{ .ignore_unknown_fields = true })).value;
        if (!receipt.ok or !std.mem.eql(u8, receipt.schema, "snowman-capture/v1") or !std.mem.eql(u8, receipt.name, name) or !std.mem.eql(u8, receipt.format, "ppm") or !std.mem.eql(u8, receipt.file, path)) return error.PrivateCapture;
    }

    /// Confirm the foreground launcher is still alive.
    pub fn alive(self: *const Session) !void {
        if (try exited(&self.owner, 0)) return error.PrivateSessionExited;
    }

    /// Request orderly launcher retirement and then collect its owned tree.
    pub fn close(self: *Session, io: Io) !void {
        defer self.env.deinit();
        try retire(io, &self.owner);
        try Io.Dir.cwd().deleteTree(io, self.runtime);
    }
};

fn exited(owner: *const process.Child, milliseconds: i32) !bool {
    const fd = owner.handle orelse return error.PrivateSessionRetired;
    var descriptors = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const result = linux.poll(&descriptors, 1, milliseconds);
    switch (linux.errno(result)) {
        .SUCCESS => return result != 0,
        .INTR => return false,
        else => return error.PrivateSessionPoll,
    }
}

fn retire(io: Io, owner: *process.Child) !void {
    if (owner.handle == null) return;
    if (!try exited(owner, 0)) {
        try owner.signal(.TERM);
        const until = measure.child.deadline(io, 10);
        while (!try exited(owner, 50)) {
            if (measure.child.now(io) >= until) {
                const term = try owner.kill(io);
                std.log.err("forced retirement of private launcher: {f}", .{term});
                return error.PrivateSessionRetirement;
            }
        }
    }
    if (!(try owner.wait(io)).success()) return error.PrivateSessionRetirement;
}
