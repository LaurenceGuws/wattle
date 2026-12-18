//! One Wayland connection, driven by the caller's readiness loop. No worker,
//! private poll, ambient display discovery or fallback transport.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("wayland_wire.zig");
const socket = @import("wayland_socket.zig");
const objects = @import("wayland_objects.zig");
const Fd = linux.fd_t;
const descriptor_limit = 64;

fn close(fd: Fd) void {
    // zig-audit: acknowledge discard
    // reason: Linux retires the descriptor even when close reports EINTR.
    _ = linux.close(fd);
}

/// An event borrowing input bytes and transferring any returned descriptors.
pub const Event = struct {
    value: objects.Event,
    descriptor_count: usize,
};

/// Connection owner. Keep one live instance at one address. Queued writes
/// own byte copies and CLOEXEC copies of their descriptors until the kernel
/// accepts them. Payloads returned by next borrow until the next read.
pub const Connection = struct {
    receiver: socket.Receive,
    objects: objects.Table = .{},
    outgoing: [wire.max_message_size]u8 = undefined,
    send_begin: usize = 0,
    send_end: usize = 0,
    outgoing_descriptors: [descriptor_limit]Fd = undefined,
    descriptor_count: usize = 0,
    failed: bool = false,

    /// Adopt one Unix stream descriptor. Close it only through this owner.
    pub fn adopt(descriptor: Fd) Connection {
        return .{ .receiver = socket.Receive.init(descriptor) };
    }

    /// Open the caller-selected pathname, never a default or inherited socket.
    pub fn connect(io: std.Io, path: []const u8) !Connection {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidWaylandPath;
        const address = try std.Io.net.UnixAddress.init(path);
        const stream = try address.connect(io);
        return adopt(stream.socket.handle);
    }

    /// Close the socket and any unsent or unread descriptor copies.
    pub fn deinit(self: *Connection) void {
        self.closeOutgoing();
        self.receiver.deinit();
    }

    fn closeOutgoing(self: *Connection) void {
        for (self.outgoing_descriptors[0..self.descriptor_count]) |descriptor| close(descriptor);
        self.descriptor_count = 0;
    }

    /// Descriptor for the caller's poll set.
    pub fn fd(self: *const Connection) Fd {
        return self.receiver.socket;
    }

    /// Request writable readiness only while there are queued bytes.
    pub fn wantsWrite(self: *const Connection) bool {
        return !self.failed and self.send_begin != self.send_end;
    }

    /// Copy exactly one complete request frame and duplicate every descriptor
    /// atomically. On failure no bytes or descriptors are added.
    pub fn queue(self: *Connection, bytes: []const u8, descriptors: []const Fd) !void {
        if (self.failed) return error.ConnectionFailed;
        var frame = bytes;
        if ((try wire.Message.take(&frame)) == null or frame.len != 0) return error.InvalidRequestFrame;
        const used = self.send_end - self.send_begin;
        if (bytes.len > self.outgoing.len - used or descriptors.len > descriptor_limit - self.descriptor_count)
            return error.RequestQueueFull;

        const old_count = self.descriptor_count;
        errdefer {
            for (self.outgoing_descriptors[old_count..self.descriptor_count]) |descriptor| close(descriptor);
            self.descriptor_count = old_count;
        }
        for (descriptors) |descriptor| {
            const result = linux.fcntl(descriptor, linux.F.DUPFD_CLOEXEC, 0);
            if (linux.errno(result) != .SUCCESS) return error.DuplicateDescriptor;
            self.outgoing_descriptors[self.descriptor_count] = @intCast(result);
            self.descriptor_count += 1;
        }

        if (self.outgoing.len - self.send_end < bytes.len) {
            std.mem.copyForwards(u8, self.outgoing[0..used], self.outgoing[self.send_begin..self.send_end]);
            self.send_begin = 0;
            self.send_end = used;
        }
        @memcpy(self.outgoing[self.send_end..][0..bytes.len], bytes);
        self.send_end += bytes.len;
    }

    /// Attempt one nonblocking send. A positive result transfers all queued
    /// descriptor copies with the first byte, even when the write is short.
    pub fn flush(self: *Connection) !usize {
        if (self.failed) return error.ConnectionFailed;
        if (!self.wantsWrite()) return 0;
        var send = try socket.Send.init(self.outgoing[self.send_begin..self.send_end], self.outgoing_descriptors[0..self.descriptor_count]);
        const sent = send.advance(self.fd()) catch |err| {
            self.failed = true;
            self.closeOutgoing();
            return err;
        };
        if (sent == 0) return 0;
        self.closeOutgoing();
        self.send_begin += sent;
        if (self.send_begin == self.send_end) {
            self.send_begin = 0;
            self.send_end = 0;
        }
        return sent;
    }

    /// Attempt one read after draining the currently dispatchable frames.
    pub fn read(self: *Connection) !socket.Receive.Progress {
        if (self.failed) return error.ConnectionFailed;
        return self.receiver.advance() catch |err| {
            self.failed = true;
            return err;
        };
    }

    /// Dispatch an available frame using the registered event signature.
    /// A short descriptor slice refuses without consuming that frame.
    /// Discarded events close their FDs here; other results transfer ownership.
    pub fn next(self: *Connection, descriptors: []Fd) !?Event {
        if (self.failed) return error.ConnectionFailed;
        const upcoming = self.receiver.peek() catch |err| {
            self.failed = true;
            return err;
        };
        const preview = upcoming orelse return null;
        const count = self.objects.descriptorCount(preview) catch |err| {
            self.failed = true;
            return err;
        };
        if (count > descriptors.len) return error.DescriptorOutputTooSmall;
        const frame = (try self.receiver.take(descriptors[0..count])) orelse return null;
        const event = self.objects.dispatch(frame, count) catch |err| {
            for (descriptors[0..count]) |descriptor| close(descriptor);
            self.failed = true;
            return err;
        };
        if (event == .discarded) {
            for (descriptors[0..count]) |descriptor| close(descriptor);
            return .{ .value = event, .descriptor_count = 0 };
        }
        return .{ .value = event, .descriptor_count = count };
    }
};
