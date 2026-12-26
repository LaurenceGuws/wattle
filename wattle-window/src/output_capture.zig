//! One opt-in native output capture. The caller owns consent and pacing;
//! this owner borrows the Window display and never re-resolves an output name.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire");
const api = @import("protocols");
const wl = api.wl;
const ext = api.ext;
const geometry = @import("geometry.zig");
const resources = @import("resources");
const Source = ext.ImageCaptureSourceV1;
const Session = ext.ImageCopyCaptureSessionV1;
const CursorSession = ext.ImageCopyCaptureCursorSessionV1;
const Copy = ext.ImageCopyCaptureFrameV1;
const CopyManager = ext.ImageCopyCaptureManagerV1;
const SourceManager = ext.OutputImageCaptureSourceManagerV1;

/// Progress is advanced by ordinary Window display dispatch.
pub const Status = enum { idle, constraints, ready, copying, stopped };

/// Pixels borrow the one capture mapping until the next request or retirement.
pub const Pixels = struct {
    extent: geometry.Extent,
    stride: usize,
    format: wl.Shm.Format,
    transform: wl.Output.Transform,
    presentation_ns: u64,
    bytes: []const u8,
};

/// A cursor observation is independent of the ordinary output image. Position is
/// the signed hotspot position in transformed output pixels. Bitmap hotspot and
/// pixels belong to the same completed cursor frame. Hidden observations carry
/// no bitmap; a visible observation borrows a separately retained AR24 bitmap.
pub const CursorSnapshot = struct {
    sequence: u64,
    visible: bool,
    position: [2]i32,
    hotspot: [2]i32,
    pixels: ?Pixels,
};

const cursor_max_side: u32 = 1024;
const cursor_max_bytes: usize = cursor_max_side * cursor_max_side * 4;

/// One checked, exact SHM output session on the caller's Window connection.
pub fn OutputCapture(comptime client: type) type {
    return struct {
        const Self = @This();
        const Connection = client.Connection;
        const Buffer = struct { object: wl.Buffer, bytes: []const u8, layout: geometry.Layout, format: wl.Shm.Format };
        const State = struct {
            output: wl.Output,
            source: Source,
            session: Session,
            status: Status = .constraints,
            extent: ?geometry.Extent = null,
            format: ?wl.Shm.Format = null,
            buffer: ?Buffer = null,
            frame: ?Copy = null,
            transform: ?wl.Output.Transform = null,
            time: ?u64 = null,
        };

        const Cursor = struct {
            pointer: wl.Pointer,
            metadata: CursorSession,
            session: Session,
            allocator: std.mem.Allocator,
            status: Status = .constraints,
            extent: ?geometry.Extent = null,
            argb: bool = false,
            collecting: bool = false,
            buffer: ?Buffer = null,
            frame: ?Copy = null,
            transform: ?wl.Output.Transform = null,
            time: ?u64 = null,
            entered: bool = false,
            position: ?[2]i32 = null,
            pending_hotspot: ?[2]i32 = null,
            hotspot: ?[2]i32 = null,
            image: ?struct {
                bytes: []u8,
                layout: geometry.Layout,
                transform: wl.Output.Transform,
                time: u64,
            } = null,
            sequence: u64 = 0,

            fn changed(cursor: *Cursor) void {
                if (cursor.sequence == std.math.maxInt(u64)) {
                    cursor.status = .stopped;
                    return;
                }
                cursor.sequence += 1;
            }

            fn forgetImage(cursor: *Cursor) void {
                if (cursor.image) |image| cursor.allocator.free(image.bytes);
                cursor.image = null;
            }

            fn snapshot(cursor: *const Cursor) CursorSnapshot {
                const visible = cursor.status != .stopped and cursor.entered and cursor.position != null and cursor.hotspot != null and cursor.image != null;
                return .{
                    .sequence = cursor.sequence,
                    .visible = visible,
                    .position = cursor.position orelse .{ 0, 0 },
                    .hotspot = cursor.hotspot orelse .{ 0, 0 },
                    .pixels = if (visible) blk: {
                        const image = cursor.image.?;
                        break :blk .{
                            .extent = image.layout.extent,
                            .stride = image.layout.stride,
                            .format = .argb8888,
                            .transform = image.transform,
                            .presentation_ns = image.time,
                            .bytes = image.bytes,
                        };
                    } else null,
                };
            }
        };

        copies: ?struct { global: u32, object: CopyManager } = null,
        sources: ?struct { global: u32, object: SourceManager } = null,
        live: ?State = null,
        cursor: ?Cursor = null,

        /// Recognize only the output and copy managers on opted-in displays.
        pub fn registry(self: *Self, conn: *Connection, reg: wl.Registry, event: wl.Registry.Event) !bool {
            switch (event) {
                .global => |g| {
                    if (g.version >= 1 and self.copies == null and std.mem.eql(u8, g.interface, CopyManager.interface.name)) {
                        self.copies = .{ .global = g.name, .object = try reg.bind(conn.requests(), g.name, CopyManager, 1) };
                        return true;
                    }
                    if (g.version >= 1 and self.sources == null and std.mem.eql(u8, g.interface, SourceManager.interface.name)) {
                        self.sources = .{ .global = g.name, .object = try reg.bind(conn.requests(), g.name, SourceManager, 1) };
                        return true;
                    }
                },
                .global_remove => |g| {
                    if (self.copies) |manager| if (manager.global == g.name) {
                        try self.end(conn);
                        try manager.object.destroy(conn.requests());
                        self.copies = null;
                        return true;
                    };
                    if (self.sources) |manager| if (manager.global == g.name) {
                        try self.end(conn);
                        try manager.object.destroy(conn.requests());
                        self.sources = null;
                        return true;
                    };
                },
            }
            return false;
        }

        /// No fallback when either manager or the exact source is absent.
        pub fn begin(self: *Self, conn: *Connection, output: wl.Output, paint_cursor: bool) !void {
            if (self.live != null) return error.CaptureBusy;
            const sources = self.sources orelse return error.CaptureUnavailable;
            const copies = self.copies orelse return error.CaptureUnavailable;
            const source = try sources.object.createSource(conn.requests(), output);
            errdefer conn.abandon(error.CaptureInterrupted);
            const session = try copies.object.createSession(conn.requests(), source, .{ .paint_cursors = paint_cursor });
            try conn.setListener(session, self, onSession);
            self.live = .{ .output = output, .session = session, .source = source };
        }

        /// A metadata session borrows this exact already-owned pointer. No
        /// second seat, pointer, display or socket reader is created.
        pub fn beginWithCursor(self: *Self, conn: *Connection, output: wl.Output, pointer: wl.Pointer, allocator: std.mem.Allocator) !void {
            try self.begin(conn, output, false);
            errdefer conn.abandon(error.CaptureInterrupted);
            const metadata = try self.copies.?.object.createPointerCursorSession(conn.requests(), self.live.?.source, pointer);
            const session = try metadata.getCaptureSession(conn.requests());
            self.cursor = .{ .pointer = pointer, .metadata = metadata, .session = session, .allocator = allocator };
            try conn.setListener(metadata, self, onCursor);
            try conn.setListener(session, self, onCursorSession);
        }

        /// Both managers are present; actual cursor-source admission is asynchronous.
        pub fn cursorAvailable(self: *const Self) bool {
            return self.copies != null and self.sources != null;
        }

        /// Seat capability/global retirement invalidates the entire exact
        /// metadata capture, rather than silently switching pointer or policy.
        pub fn checkPointer(self: *Self, conn: *Connection, pointer: ?wl.Pointer) !void {
            const cursor = self.cursor orelse return;
            if (pointer == null or !std.meta.eql(cursor.pointer, pointer.?)) try self.end(conn);
        }

        /// Progress of the independent cursor image session.
        pub fn cursorStatus(self: *const Self) Status {
            return if (self.cursor) |cursor| cursor.status else .idle;
        }

        /// Borrow the latest exact cursor observation until the next dispatch.
        pub fn cursorSnapshot(self: *const Self) ?CursorSnapshot {
            return if (self.cursor) |*cursor| cursor.snapshot() else null;
        }

        /// At most one copy is outstanding. Outside the captured area the
        /// source may pause indefinitely, so never require an image there.
        pub fn requestCursor(self: *Self, conn: *Connection, shm: wl.Shm, max_side: u32, max_bytes: usize) !void {
            const cursor = if (self.cursor) |*cursor| cursor else return error.CaptureInactive;
            if (!cursor.entered) return;
            if (cursor.status != .ready) return error.CaptureNotReady;
            if (cursor.buffer == null) {
                const extent = cursor.extent orelse return error.CaptureUnavailable;
                const layout = try packedLayout(extent, @min(max_side, cursor_max_side), @min(max_bytes, cursor_max_bytes), .argb8888);
                cursor.buffer = try allocate(conn, shm, layout, .argb8888);
            }
            const buffer = cursor.buffer.?;
            const frame = try cursor.session.createFrame(conn.requests());
            errdefer conn.abandon(error.CaptureInterrupted);
            cursor.frame = frame;
            cursor.time = null;
            cursor.transform = null;
            try conn.setListener(frame, self, onCursorFrame);
            try frame.attachBuffer(conn.requests(), buffer.object);
            try frame.damageBuffer(conn.requests(), 0, 0, @intCast(buffer.layout.extent.width), @intCast(buffer.layout.extent.height));
            try frame.capture(conn.requests());
            cursor.status = .copying;
        }

        /// Retire immediately when the selected output occurrence disappears.
        pub fn removed(self: *Self, conn: *Connection, output: wl.Output) !void {
            const live = self.live orelse return;
            if (std.meta.eql(live.output, output)) try self.end(conn);
        }

        /// Submit exactly one new copy into a bounded, reusable mapping.
        pub fn request(self: *Self, conn: *Connection, shm: wl.Shm, max_side: u32, max_bytes: usize) !void {
            const live = if (self.live) |*value| value else return error.CaptureInactive;
            if (live.status != .ready) return error.CaptureNotReady;
            if (live.buffer == null) {
                const extent = live.extent orelse return error.CaptureUnavailable;
                const format = live.format orelse return error.CaptureFormat;
                live.buffer = try allocate(conn, shm, try packedLayout(extent, max_side, max_bytes, format), format);
            }
            const buffer = live.buffer.?;
            const frame = try live.session.createFrame(conn.requests());
            errdefer conn.abandon(error.CaptureInterrupted);
            live.frame = frame;
            live.time = null;
            live.transform = null;
            try conn.setListener(frame, self, onFrame);
            try frame.attachBuffer(conn.requests(), buffer.object);
            // This SHM slice does not track damage. Request a full copy.
            try frame.damageBuffer(conn.requests(), 0, 0, @intCast(buffer.layout.extent.width), @intCast(buffer.layout.extent.height));
            try frame.capture(conn.requests());
            live.status = .copying;
        }

        /// No partial or invalidated frame is exposed.
        pub fn pixels(self: *const Self) ?Pixels {
            const live = self.live orelse return null;
            if (live.status != .ready) return null;
            const buffer = live.buffer orelse return null;
            return .{
                .extent = buffer.layout.extent,
                .stride = buffer.layout.stride,
                .format = buffer.format,
                .transform = live.transform orelse return null,
                .presentation_ns = live.time orelse return null,
                .bytes = buffer.bytes,
            };
        }

        /// Stop the active copy and release all locally retained bytes.
        pub fn end(self: *Self, conn: *Connection) !void {
            const live = self.live orelse return;
            if (conn.failure() == null) self.retireAll(conn, live) catch |err| {
                conn.abandon(err);
                self.freeLocal();
                return err;
            };
            self.freeLocal();
        }

        /// A closed display has retired all wire resources.
        pub fn freeLocal(self: *Self) void {
            if (self.live) |live| if (live.buffer) |buffer| unmap(buffer.bytes);
            if (self.cursor) |*cursor| {
                if (cursor.buffer) |buffer| unmap(buffer.bytes);
                cursor.forgetImage();
            }
            self.cursor = null;
            self.live = null;
        }

        fn retireAll(self: *Self, conn: *Connection, live: State) !void {
            if (self.cursor) |*cursor| {
                try discardCursorBuffer(conn, cursor);
                try conn.clearListener(cursor.session);
                try cursor.session.destroy(conn.requests());
                try conn.clearListener(cursor.metadata);
                try cursor.metadata.destroy(conn.requests());
            }
            try retireWire(conn, live);
        }

        /// Canceled cursor copies may still hold server storage. Drop the
        /// buffer object and local map; never reuse that backing in a new copy.
        fn discardCursorBuffer(conn: *Connection, cursor: *Cursor) !void {
            if (cursor.frame) |frame| {
                try conn.clearListener(frame);
                try frame.destroy(conn.requests());
                cursor.frame = null;
            }
            if (cursor.buffer) |buffer| {
                try buffer.object.destroy(conn.requests());
                unmap(buffer.bytes);
                cursor.buffer = null;
            }
        }

        fn onCursor(self: *Self, conn: *Connection, _: CursorSession, event: CursorSession.Event) !void {
            const cursor = &self.cursor.?;
            if (cursor.status == .stopped) return;
            switch (event) {
                .enter => {
                    cursor.entered = true;
                    cursor.position = null;
                    cursor.changed();
                },
                .leave => {
                    cursor.entered = false;
                    cursor.position = null;
                    cursor.pending_hotspot = null;
                    cursor.hotspot = null;
                    cursor.forgetImage();
                    if (cursor.frame != null) {
                        try discardCursorBuffer(conn, cursor);
                        cursor.status = .ready;
                    }
                    cursor.changed();
                },
                .position => |position| {
                    const next = [2]i32{ position.x, position.y };
                    if (cursor.entered and (cursor.position == null or !std.meta.eql(cursor.position.?, next))) {
                        cursor.position = next;
                        cursor.changed();
                    }
                },
                .hotspot => |hotspot| cursor.pending_hotspot = .{ hotspot.x, hotspot.y },
            }
        }

        fn beginCursorConstraints(conn: *Connection, cursor: *Cursor) !void {
            if (cursor.collecting) return;
            // All offers belong to one batch, irrespective of event ordering.
            // The previous map and pending frame cannot cross this epoch.
            try discardCursorBuffer(conn, cursor);
            cursor.forgetImage();
            cursor.extent = null;
            cursor.argb = false;
            cursor.collecting = true;
            cursor.status = .constraints;
            cursor.changed();
        }

        fn onCursorSession(self: *Self, conn: *Connection, _: Session, event: Session.Event) !void {
            const cursor = &self.cursor.?;
            if (cursor.status == .stopped) return;
            switch (event) {
                .buffer_size => |size| {
                    try beginCursorConstraints(conn, cursor);
                    cursor.extent = .{ .width = size.width, .height = size.height };
                },
                .shm_format => |offer| {
                    try beginCursorConstraints(conn, cursor);
                    if (offer.format == .argb8888) cursor.argb = true;
                },
                .done => {
                    if (!cursor.collecting or cursor.extent == null) {
                        cursor.status = .stopped;
                        cursor.changed();
                        return;
                    }
                    cursor.collecting = false;
                    const extent = cursor.extent.?;
                    // Snowman has no bitmap constraints until the cursor is
                    // first visible on this output. Keep the metadata alive.
                    if (extent.width == 0 and extent.height == 0 and !cursor.argb) return;
                    // zig-audit: acknowledge discard
                    // reason: Validate constraint bounds now; the actual allocation applies caller limits too.
                    _ = extent.layout(cursor_max_side, cursor_max_bytes) catch {
                        cursor.status = .stopped;
                        cursor.changed();
                        return;
                    };
                    cursor.status = if (cursor.argb) .ready else .stopped;
                    cursor.changed();
                },
                .stopped => {
                    try discardCursorBuffer(conn, cursor);
                    cursor.forgetImage();
                    cursor.status = .stopped;
                    cursor.changed();
                },
                .dmabuf_device, .dmabuf_format => try beginCursorConstraints(conn, cursor),
            }
        }

        fn onCursorFrame(self: *Self, conn: *Connection, frame: Copy, event: Copy.Event) !void {
            const cursor = &self.cursor.?;
            if (cursor.frame == null or !std.meta.eql(cursor.frame.?, frame)) return error.CaptureInterrupted;
            switch (event) {
                .transform => |value| cursor.transform = value.transform,
                .presentation_time => |value| cursor.time = timestamp(value.tv_sec_hi, value.tv_sec_lo, value.tv_nsec),
                .damage => {},
                .failed => |failure| {
                    try frame.destroy(conn.requests());
                    cursor.frame = null;
                    try discardCursorBuffer(conn, cursor);
                    cursor.forgetImage();
                    cursor.status = switch (failure.reason) {
                        .buffer_constraints, .unknown => .ready,
                        else => .stopped,
                    };
                    cursor.changed();
                },
                .ready => {
                    try frame.destroy(conn.requests());
                    cursor.frame = null;
                    const buffer = cursor.buffer.?;
                    if (!cursor.entered or cursor.status != .copying or cursor.time == null or cursor.transform == null or (cursor.pending_hotspot == null and cursor.hotspot == null)) {
                        cursor.forgetImage();
                        cursor.status = .stopped;
                        cursor.changed();
                        return;
                    }
                    // The completed SHM frame may be overwritten by the next
                    // request. Own one separate bounded copy for asynchronous
                    // movement and shape updates, not a second capture socket.
                    const bytes = if (cursor.image) |image| image.bytes else cursor.allocator.alloc(u8, buffer.bytes.len) catch {
                        // A failed metadata allocation must not take the shared
                        // shell display down with this optional capture lane.
                        try discardCursorBuffer(conn, cursor);
                        cursor.status = .stopped;
                        cursor.changed();
                        return;
                    };
                    @memcpy(bytes, buffer.bytes);
                    if (cursor.pending_hotspot) |hotspot| cursor.hotspot = hotspot;
                    cursor.pending_hotspot = null;
                    cursor.image = .{
                        .layout = buffer.layout,
                        .transform = cursor.transform.?,
                        .time = cursor.time.?,
                        .bytes = bytes,
                    };
                    cursor.status = .ready;
                    cursor.changed();
                },
            }
        }

        fn retireWire(conn: *Connection, live: State) !void {
            if (live.frame) |frame| {
                try conn.clearListener(frame);
                try frame.destroy(conn.requests());
            }
            try conn.clearListener(live.session);
            try live.session.destroy(conn.requests());
            try live.source.destroy(conn.requests());
            if (live.buffer) |buffer| try buffer.object.destroy(conn.requests());
        }

        fn onSession(self: *Self, _: *Connection, _: Session, event: Session.Event) void {
            const live = &self.live.?;
            if (live.status == .stopped) return;
            if (live.status != .constraints) {
                // Renegotiation or a stopped source ends this fixed-size lane.
                live.status = .stopped;
                return;
            }
            switch (event) {
                .buffer_size => |size| live.extent = .{ .width = size.width, .height = size.height },
                .shm_format => |offer| {
                    if (rank(offer.format) > rank(live.format)) live.format = offer.format;
                },
                .done => live.status = if (live.extent != null and live.format != null) .ready else .stopped,
                .stopped => live.status = .stopped,
                .dmabuf_device, .dmabuf_format => {},
            }
        }

        fn onFrame(self: *Self, conn: *Connection, frame: Copy, event: Copy.Event) !void {
            const live = &self.live.?;
            switch (event) {
                .transform => |value| live.transform = value.transform,
                .presentation_time => |value| live.time = timestamp(value.tv_sec_hi, value.tv_sec_lo, value.tv_nsec),
                .ready, .failed => {
                    try frame.destroy(conn.requests());
                    live.frame = null;
                    live.status = if (event == .ready and live.status == .copying and live.time != null and live.transform != null) .ready else .stopped;
                },
                .damage => {},
            }
        }

        fn allocate(conn: *Connection, shm: wl.Shm, layout: geometry.Layout, format: wl.Shm.Format) !Buffer {
            const rc = linux.memfd_create("wattle-output-capture", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
            if (linux.errno(rc) != .SUCCESS) return error.Memfd;
            var fd: wire.Fd = @intCast(rc);
            defer if (fd >= 0) resources.closeOwned(fd);
            if (linux.errno(linux.ftruncate(fd, @intCast(layout.bytes))) != .SUCCESS) return error.Truncate;
            if (linux.errno(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL)) != .SUCCESS) return error.Seal;
            const mapped = linux.mmap(null, layout.bytes, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
            if (linux.errno(mapped) != .SUCCESS) return error.Map;
            // zig-audit: acknowledge ptr_from_int
            // reason: A successful read-only mmap lends this exact sealed extent.
            const bytes = @as([*]const u8, @ptrFromInt(mapped))[0..layout.bytes];
            errdefer unmap(bytes);
            const req = conn.requests();
            const pool = try shm.createPool(req, .{ .move = &fd }, @intCast(layout.bytes));
            errdefer conn.abandon(error.CaptureInterrupted);
            const object = try pool.createBuffer(req, 0, @intCast(layout.extent.width), @intCast(layout.extent.height), @intCast(layout.stride), format);
            try pool.destroy(req);
            return .{ .object = object, .bytes = bytes, .layout = layout, .format = format };
        }
    };
}

fn rank(format: ?wl.Shm.Format) u8 {
    return switch (format orelse return 0) {
        .xrgb8888 => 3,
        .argb8888 => 2,
        .bgr888 => 1,
        else => 0,
    };
}

fn packedLayout(extent: geometry.Extent, max_side: u32, max_bytes: usize, format: wl.Shm.Format) !geometry.Layout {
    if (format != .bgr888) return extent.layout(max_side, max_bytes);
    try extent.validate(max_side);
    const stride = @as(u64, extent.width) * 3;
    const bytes = std.math.mul(u64, stride, extent.height) catch return error.InvalidExtent;
    if (bytes > std.math.maxInt(i32) or bytes > max_bytes) return error.BufferBudget;
    return .{ .extent = extent, .stride = @intCast(stride), .bytes = @intCast(bytes) };
}

test "packed BGR888 uses three bytes per pixel and explicit format preference" {
    const extent: geometry.Extent = .{ .width = 1280, .height = 720 };
    try std.testing.expectEqual(@as(u32, 3840), (try packedLayout(extent, 4096, 2_764_800, .bgr888)).stride);
    try std.testing.expectError(error.BufferBudget, packedLayout(extent, 4096, 2_764_799, .bgr888));
    try std.testing.expect(rank(.xrgb8888) > rank(.bgr888) and rank(.bgr888) > rank(null));
}

fn unmap(bytes: []const u8) void {
    // zig-audit: acknowledge const_cast
    // reason: munmap consumes this owned read-only mapping without writing it.
    const address = @constCast(bytes.ptr);
    // zig-audit: acknowledge panic
    // reason: Failure to retire an exact owned mapping is an invariant violation.
    if (linux.errno(linux.munmap(address, bytes.len)) != .SUCCESS) @panic("capture mapping retirement failed");
}

fn timestamp(hi: u32, lo: u32, ns: u32) ?u64 {
    if (ns >= std.time.ns_per_s) return null;
    const secs = (@as(u64, hi) << 32) | lo;
    const base = std.math.mul(u64, secs, std.time.ns_per_s) catch return null;
    return std.math.add(u64, base, ns) catch null;
}

test "presentation time is monotonic-protocol nanoseconds without overflow" {
    try std.testing.expectEqual(@as(?u64, 3_000_000_042), timestamp(0, 3, 42));
    try std.testing.expectEqual(@as(?u64, 4_294_967_296_000_000_000), timestamp(1, 0, 0));
    try std.testing.expect(timestamp(0, 1, 1_000_000_000) == null);
    try std.testing.expect(timestamp(0xffffffff, 0xffffffff, 0) == null);
}
