//! Linux DRM UAPI subset for binary sync-file/timeline interoperation.
//! No libdrm or Vulkan dependency. The ioctl encoding here is admitted
//! only for Linux x86_64 and aarch64 (generic 14-bit size encoding).
const std = @import("std");
const linux = std.os.linux;
const builtin = @import("builtin");
const resources = @import("resources");

const Create = extern struct { handle: u32 = 0, flags: u32 = 0 };
const Destroy = extern struct { handle: u32, pad: u32 = 0 };
const Handle = extern struct { handle: u32, flags: u32 = 0, fd: i32, pad: u32 = 0, point: u64 = 0 };
const Transfer = extern struct { src_handle: u32, dst_handle: u32, src_point: u64, dst_point: u64, flags: u32 = 0, pad: u32 = 0 };
const Wait = extern struct {
    handles: u64,
    points: u64,
    timeout_nsec: i64,
    count_handles: u32,
    flags: u32,
    first_signaled: u32 = 0,
    pad: u32 = 0,
    deadline_nsec: u64 = 0,
};
const EventFd = extern struct { handle: u32, flags: u32 = 0, point: u64, fd: i32, pad: u32 = 0 };
const TimelineArray = extern struct { handles: u64, points: u64, count_handles: u32, flags: u32 = 0 };

fn iowr(comptime nr: u32, comptime T: type) u32 {
    return 3 << 30 | @sizeOf(T) << 16 | @as(u32, 'd') << 8 | nr;
}

comptime {
    std.debug.assert(@sizeOf(Create) == 8 and @sizeOf(Destroy) == 8);
    std.debug.assert(@sizeOf(Handle) == 24 and @offsetOf(Handle, "point") == 16);
    std.debug.assert(@sizeOf(Transfer) == 32 and @sizeOf(Wait) == 48 and @offsetOf(Wait, "deadline_nsec") == 40);
    std.debug.assert(@sizeOf(TimelineArray) == 24);
    std.debug.assert(@sizeOf(EventFd) == 24 and @offsetOf(EventFd, "point") == 8 and @offsetOf(EventFd, "fd") == 16);
}

/// Explicit kernel synchronization mechanism. No fallback after refusal.
pub const Bridge = enum { transfer, timeline };

/// Stable opened DRM render node, explicitly selected by the caller.
pub const Device = struct {
    fd: linux.fd_t,
    major: u32,
    minor: u32,
    bridge: Bridge,

    /// No node search, primary-node substitution or implicit fallback.
    pub fn open(path: [:0]const u8, bridge: Bridge) !Device {
        if (builtin.os.tag != .linux or (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64)) return error.BackendUnavailable;
        if (!std.mem.startsWith(u8, path, "/dev/dri/renderD")) return error.InvalidRenderNode;
        const result = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(result) != .SUCCESS) return error.RenderNodeOpen;
        const fd: linux.fd_t = @intCast(result);
        errdefer {
            // zig-audit: acknowledge discard
            // reason: Linux close consumes this owned fd; retry could close a reused number.
            _ = linux.close(fd);
        }
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS or !st.mask.TYPE)
            return error.RenderNodeStat;
        if (st.mode & linux.S.IFMT != linux.S.IFCHR or st.rdev_minor < 128 or st.rdev_minor > 191)
            return error.InvalidRenderNode;
        const device: Device = .{ .fd = fd, .major = st.rdev_major, .minor = st.rdev_minor, .bridge = bridge };
        if (bridge == .timeline) try device.admitTimeline();
        return device;
    }

    // Verify both directions of the actual point-FD ioctl on the selected
    // DRM file, not the installed headers or a guessed kernel version.
    fn admitTimeline(self: Device) !void {
        // A timeline export may itself be a fence chain. Linux forbids
        // nesting that chain inside another timeline point.
        const binary = try self.createObject(.{ .flags = 1 }); // DRM_SYNCOBJ_CREATE_SIGNALED
        defer self.destroy(binary) catch |err| std.debug.panic("binary probe retirement: {t}", .{err});
        const source = try self.exportBinary(binary);
        defer resources.closeOwned(source);
        const timeline = try self.create();
        defer self.destroy(timeline) catch |err| std.debug.panic("timeline probe retirement: {t}", .{err});
        try self.importSyncFile(timeline, 7, source);
        if (!try self.ready(timeline, 7, 0) or try self.ready(timeline, 8, 0)) return error.TimelineAdmission;
        const exported = try self.exportSyncFile(timeline, 7);
        defer resources.closeOwned(exported);
        var poll = [_]linux.pollfd{.{ .fd = exported, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&poll, 1, 0) != 1 or poll[0].revents != linux.POLL.IN) return error.TimelineAdmission;
    }

    /// Return the exact Linux dev_t from the admitted node.
    pub fn number(self: Device) u64 {
        const major: u64 = self.major;
        const minor: u64 = self.minor;
        return (minor & 0xff) | (major & 0xfff) << 8 | (minor & ~@as(u64, 0xff)) << 12 | (major & ~@as(u64, 0xfff)) << 32;
    }

    /// Close the exact node after timeline retirement.
    pub fn close(self: Device) void {
        // zig-audit: acknowledge discard
        // reason: Linux close consumes this owned fd; retry could close a reused number.
        _ = linux.close(self.fd);
    }

    fn ioctl(self: Device, request: u32, address: usize) !void {
        const result = linux.ioctl(self.fd, request, address);
        const e = linux.errno(result);
        if (e != .SUCCESS) {
            std.log.err("DRM ioctl 0x{x}: {t}", .{ request, e });
            return error.DrmIoctl;
        }
    }

    /// Allocate one exact kernel syncobj handle.
    pub fn create(self: Device) !u32 {
        return self.createObject(.{});
    }

    fn createObject(self: Device, request: Create) !u32 {
        var info = request;
        try self.ioctl(iowr(0xbf, Create), @intFromPtr(&info));
        if (info.handle == 0) return error.InvalidSyncobj;
        return info.handle;
    }

    /// Retire one exact local handle.
    pub fn destroy(self: Device, handle: u32) !void {
        var info: Destroy = .{ .handle = handle };
        try self.ioctl(iowr(0xc0, Destroy), @intFromPtr(&info));
    }

    fn checkedFd(fd: i32) !i32 {
        if (fd < 0) return error.InvalidSyncobj;
        const flags = linux.fcntl(fd, linux.F.GETFD, 0);
        if (linux.errno(flags) != .SUCCESS or flags & linux.FD_CLOEXEC == 0) {
            // zig-audit: acknowledge discard
            // reason: Linux close consumes this owned fd; retry could close a reused number.
            _ = linux.close(fd);
            return error.InvalidSyncobj;
        }
        return fd;
    }

    /// Export an opaque DRM timeline object, not a Vulkan opaque semaphore.
    pub fn exportTimeline(self: Device, handle: u32) !i32 {
        var info: Handle = .{ .handle = handle, .fd = -1 };
        try self.ioctl(iowr(0xc1, Handle), @intFromPtr(&info));
        return checkedFd(info.fd);
    }

    /// Transfer one borrowed sync-file into the exact timeline point.
    pub fn importSyncFile(self: Device, timeline: u32, point: u64, fd: i32) !void {
        if (fd == -1) {
            var handle = timeline;
            var value = point;
            var signal: TimelineArray = .{
                .handles = @intFromPtr(&handle),
                .points = @intFromPtr(&value),
                .count_handles = 1,
            };
            try self.ioctl(iowr(0xcd, TimelineArray), @intFromPtr(&signal));
            return;
        }
        if (fd < 0) return error.InvalidSyncFile;
        if (self.bridge == .timeline) {
            var imported: Handle = .{ .handle = timeline, .flags = 3, .fd = fd, .point = point };
            try self.ioctl(iowr(0xc2, Handle), @intFromPtr(&imported));
            return;
        }
        const temp = try self.create();
        defer self.destroy(temp) catch |err| std.debug.panic("temporary syncobj retirement: {t}", .{err});
        var imported: Handle = .{ .handle = temp, .flags = 1, .fd = fd };
        try self.ioctl(iowr(0xc2, Handle), @intFromPtr(&imported));
        var transfer: Transfer = .{ .src_handle = temp, .dst_handle = timeline, .src_point = 0, .dst_point = point };
        try self.ioctl(iowr(0xcc, Transfer), @intFromPtr(&transfer));
    }

    /// Export one exact point by the explicitly selected kernel mechanism.
    pub fn exportSyncFile(self: Device, timeline: u32, point: u64) !i32 {
        if (self.bridge == .timeline) {
            var info: Handle = .{ .handle = timeline, .flags = 3, .fd = -1, .point = point };
            try self.ioctl(iowr(0xc1, Handle), @intFromPtr(&info));
            return checkedFd(info.fd);
        }
        const temp = try self.create();
        defer self.destroy(temp) catch |err| std.debug.panic("temporary syncobj retirement: {t}", .{err});
        var transfer: Transfer = .{ .src_handle = timeline, .dst_handle = temp, .src_point = point, .dst_point = 0 };
        try self.ioctl(iowr(0xcc, Transfer), @intFromPtr(&transfer));
        return self.exportBinary(temp);
    }

    fn exportBinary(self: Device, handle: u32) !i32 {
        var info: Handle = .{ .handle = handle, .flags = 1, .fd = -1 };
        try self.ioctl(iowr(0xc1, Handle), @intFromPtr(&info));
        return checkedFd(info.fd);
    }

    /// One owned, nonblocking eventfd for completion of the exact point.
    /// A later timeline point does not grant authority to reuse this fd.
    pub fn watch(self: Device, handle: u32, point: u64) !i32 {
        const result = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(result) != .SUCCESS) return error.EventFdUnavailable;
        const fd: i32 = @intCast(result);
        errdefer resources.closeOwned(fd);
        var info: EventFd = .{ .handle = handle, .point = point, .fd = fd };
        try self.ioctl(iowr(0xcf, EventFd), @intFromPtr(&info));
        return fd;
    }

    /// Zero-time check, or bounded caller-selected absolute monotonic wait.
    pub fn ready(self: Device, handle: u32, point: u64, deadline: u64) !bool {
        var h = handle;
        var p = point;
        var info: Wait = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .timeout_nsec = std.math.cast(i64, deadline) orelse return error.InvalidDeadline, .count_handles = 1, .flags = 2 };
        const r = linux.ioctl(self.fd, iowr(0xca, Wait), @intFromPtr(&info));
        return switch (linux.errno(r)) {
            .SUCCESS => true,
            .TIME => false,
            .INTR => error.Interrupted,
            else => error.TimelineWait,
        };
    }
};

test "DRM generic Linux UAPI request encoding" {
    try std.testing.expectEqual(@as(u32, 0xc00864bf), iowr(0xbf, Create));
    try std.testing.expectEqual(@as(u32, 0xc01864c1), iowr(0xc1, Handle));
    try std.testing.expectEqual(@as(u32, 0xc03064ca), iowr(0xca, Wait));
    try std.testing.expectEqual(@as(u32, 0xc02064cc), iowr(0xcc, Transfer));
    try std.testing.expectEqual(@as(u32, 0xc01864cf), iowr(0xcf, EventFd));
}
