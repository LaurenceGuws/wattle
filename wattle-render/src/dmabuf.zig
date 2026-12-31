//! Linux DMA-BUF value contracts and borrowed descriptor operations.
//! Image ownership, API bindings and submissions belong to the selected renderer.
const std = @import("std");
const linux = std.os.linux;
const render = @import("root.zig");

/// Explicit Linux render-device identity and bounded exported-image count.
pub const DmaBufOptions = struct {
    render_major: u32,
    render_minor: u32,
    max_images: u32,
    /// Upper bound on active grants plus reclaimable image bindings.
    max_imports: u32 = 0,
};

/// Explicit native-endian packed external source semantics.
pub const DmaBufFormat = enum {
    xrgb8888,
    /// 0xAARRGGBB, colour channels already weighted by alpha.
    argb8888_premultiplied,
    /// 0xAABBGGRR, colour channels already weighted by alpha.
    abgr8888_premultiplied,
};

/// Borrowed layout for one explicit packed DMA-BUF allocation. This
/// carries no acquire fence, sampling authority or immutable grant.
pub const DmaBufLayout = struct {
    format: DmaBufFormat,
    render_device: u64,
    extent: render.Extent,
    modifier: u64,
    stride: u32,
    offset: u32,
    memory_fd: i32,
};

/// A packed writable external allocation supplied by its owner.
/// importRenderExport requires fresh uninitialized XR24 storage; a
/// one-shot importCaptureDestination retains existing XR24/AR24 pixels.
/// For capture, exclusive writable admission and the exact implicit
/// reservation are independent of allocation import. The memory
/// descriptor is borrowed; an importing implementation owns any duplicate.
pub const DmaBufDestination = struct {
    /// Direct raster imports retain the default opaque XR24 contract;
    /// capture destinations explicitly name XR24 or premultiplied AR24.
    format: DmaBufFormat = .xrgb8888,
    render_device: u64,
    extent: render.Extent,
    modifier: u64,
    stride: u32,
    offset: u32,
    memory_fd: i32,
};

/// Exact allocation occurrence; independent of target selection and resizing.
pub const ExportId = struct {
    owner_identity: u64,
    slot: u32,
    generation: u64,
};

/// Exact producer write occurrence. A release belongs to this write only.
pub const ExportWrite = struct {
    image: ExportId,
    serial: u64,
};

/// Borrowed sync-file fd proving the caller's exact external release.
pub const ExportRelease = struct {
    write: ExportWrite,
    fd: i32,
};

/// Selected physical DRM device identity.
pub const DmaBufDevice = struct {
    render: u64,
    primary: ?u64,
};

/// One packed BGRA8 storage image; no CPU mapping or implicit modifier.
pub const ExportInfo = struct {
    format: DmaBufFormat = .xrgb8888,
    extent: render.Extent,
    modifier: u64,
    stride: u32,
    offset: u32,
    allocation_bytes: u64,
    fd_bytes: u64,
};

/// Memory export returns a new owned fd; the image owner remains live.
pub const ExportMemory = struct {
    info: ExportInfo,
    fd: i32,
};

/// Linux dev_t wire representation; primary and render nodes may both
/// identify the selected physical device, but never a different GPU.
pub fn deviceNumber(major: u64, minor: u64) u64 {
    return (minor & 0xff) | (major & 0xfff) << 8 | (minor & ~@as(u64, 0xff)) << 12 | (major & ~@as(u64, 0xfff)) << 32;
}

/// Kernel identity of the backing allocation, independent of descriptor number.
pub const StorageIdentity = struct {
    major: u32,
    minor: u32,
    inode: u64,
};

/// Read the backing identity without mapping or taking ownership.
pub fn storageIdentity(fd: i32) error{DescriptorFailure}!StorageIdentity {
    if (fd < 0) return error.DescriptorFailure;
    var info: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &info);
    if (linux.errno(rc) != .SUCCESS or !info.mask.INO or info.ino == 0) return error.DescriptorFailure;
    return .{ .major = info.dev_major, .minor = info.dev_minor, .inode = info.ino };
}

/// Ensure a descriptor closes across exec without taking ownership.
pub fn normalizeCloexec(fd: i32) error{DescriptorFailure}!void {
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS) return error.DescriptorFailure;
    if (flags & linux.FD_CLOEXEC == 0) {
        if (linux.errno(linux.fcntl(fd, linux.F.SETFD, flags | linux.FD_CLOEXEC)) != .SUCCESS) return error.DescriptorFailure;
        const actual = linux.fcntl(fd, linux.F.GETFD, 0);
        if (linux.errno(actual) != .SUCCESS or actual & linux.FD_CLOEXEC == 0) return error.DescriptorFailure;
    }
}

// Linux sync_file UAPI: query only the aggregate status, not a borrowed
// fence-array pointer. POLLIN alone also accepts ordinary readable files.
const SyncFileInfo = extern struct {
    name: [32]u8 = @splat(0),
    status: i32 = 0,
    flags: u32 = 0,
    num_fences: u32 = 0,
    pad: u32 = 0,
    fence_info: u64 = 0,
};

/// Verify the kernel sync-file descriptor and its non-error fence status.
pub fn syncFileReady(fd: i32) error{DescriptorFailure}!bool {
    if (fd == -1) return true;
    if (fd < 0) return error.DescriptorFailure;
    var info: SyncFileInfo = .{};
    const rc = linux.ioctl(fd, linux.IOCTL.IOWR('>', 4, SyncFileInfo), @intFromPtr(&info));
    if (linux.errno(rc) != .SUCCESS or info.num_fences == 0) return error.DescriptorFailure;
    return switch (info.status) {
        0 => false,
        1 => true,
        else => error.DescriptorFailure,
    };
}

/// Verify a borrowed release sync-file without blocking.
pub fn requireSignaled(fd: i32) error{ DescriptorFailure, ExportBusy }!void {
    if (!try syncFileReady(fd)) return error.ExportBusy;
}

test "sync file query has the Linux UAPI layout" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(SyncFileInfo));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(SyncFileInfo, "fence_info"));
}
