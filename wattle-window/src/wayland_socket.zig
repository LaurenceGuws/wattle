//! Bounded Linux Unix-stream transport for Wayland. Frame bytes and SCM_RIGHTS
//! have independent FIFO order: a descriptor may arrive next to any byte.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("wayland_wire.zig");
const Fd = linux.fd_t;
const endian = @import("builtin").cpu.arch.endian();
const descriptor_limit = 64;
const control_header = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);
const control_capacity = control_header + 256 * @sizeOf(Fd);

fn close(fd: Fd) void {
    // zig-audit: acknowledge discard
    // reason: Linux retires the descriptor even when close reports EINTR.
    _ = linux.close(fd);
}

/// Tracks one nonblocking write of borrowed bytes and descriptors. The
/// caller owns the descriptors and keeps them open until first progress.
pub const Send = struct {
    bytes: []const u8,
    descriptors: []const Fd,
    offset: usize = 0,

    /// Refuse an empty send or more descriptors than the queue admits.
    pub fn init(bytes: []const u8, descriptors: []const Fd) error{InvalidSend}!Send {
        if (bytes.len == 0 or descriptors.len > descriptor_limit) return error.InvalidSend;
        return .{ .bytes = bytes, .descriptors = descriptors };
    }

    /// True once every byte is accepted by the kernel.
    pub fn complete(self: Send) bool {
        return self.offset == self.bytes.len;
    }

    /// Return the accepted byte count, or zero when blocked/interrupted.
    /// Rights are sent only with the first successful write of any bytes.
    pub fn advance(self: *Send, socket: Fd) error{SocketSend}!usize {
        if (self.complete()) return 0;
        const rest = self.bytes[self.offset..];
        var control: [control_capacity]u8 align(linux.cmsg_align) = undefined;
        var size: usize = 0;
        if (self.offset == 0 and self.descriptors.len != 0) {
            const payload = std.mem.sliceAsBytes(self.descriptors);
            const header: linux.cmsghdr = .{ .len = control_header + payload.len, .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
            size = std.mem.alignForward(usize, header.len, linux.cmsg_align);
            @memset(control[0..size], 0);
            @memcpy(control[0..@sizeOf(linux.cmsghdr)], std.mem.asBytes(&header));
            @memcpy(control[control_header..][0..payload.len], payload);
        }
        const iov: [1]std.posix.iovec_const = .{.{ .base = rest.ptr, .len = rest.len }};
        const message: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = if (size == 0) null else &control,
            .controllen = size,
            .flags = 0,
        };
        const result = linux.sendmsg(socket, &message, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL);
        switch (linux.errno(result)) {
            .SUCCESS => {
                self.offset += result;
                return result;
            },
            .AGAIN, .INTR => return 0,
            else => return error.SocketSend,
        }
    }
};

/// Owns an adopted socket and pending descriptors. Keep one instance per
/// connection, at one address; never copy a live owner.
pub const Receive = struct {
    socket: Fd,
    // Leave read-ahead after a maximum-size frame: its final FD can arrive
    // attached to a later byte. The caller must drain complete frames first.
    bytes: [wire.max_message_size + 4096]u8 = undefined,
    begin: usize = 0,
    end: usize = 0,
    descriptors: [descriptor_limit]Fd = undefined,
    descriptor_count: usize = 0,
    failed: bool = false,
    eof: bool = false,

    /// Adopt the socket. Only this owner may read from it.
    pub fn init(socket: Fd) Receive {
        return .{ .socket = socket };
    }

    /// Close queued rights and the adopted socket, once.
    pub fn deinit(self: *Receive) void {
        self.retireDescriptors();
        close(self.socket);
        self.* = undefined;
    }

    fn retireDescriptors(self: *Receive) void {
        for (self.descriptors[0..self.descriptor_count]) |fd| close(fd);
        self.descriptor_count = 0;
    }

    /// A read either made progress, would block, or reached a frame boundary at EOF.
    pub const Progress = enum { progress, blocked, closed };

    /// Read one available fragment, with close-on-exec for delivered rights.
    /// On failure the connection is poisoned and all pending rights close.
    pub fn advance(self: *Receive) error{ ConnectionFailed, InputFull, SocketRead, InvalidControl, DescriptorLimit, TruncatedStream }!Progress {
        if (self.failed) return error.ConnectionFailed;
        if (self.eof) return .closed;
        if (self.begin != 0) {
            const used = self.end - self.begin;
            std.mem.copyForwards(u8, self.bytes[0..used], self.bytes[self.begin..self.end]);
            self.begin = 0;
            self.end = used;
        }
        if (self.end == self.bytes.len) return error.InputFull;
        errdefer {
            self.retireDescriptors();
            self.failed = true;
        }
        var control: [control_capacity]u8 align(linux.cmsg_align) = undefined;
        var iov: [1]std.posix.iovec = .{.{ .base = self.bytes[self.end..].ptr, .len = self.bytes.len - self.end }};
        var message: linux.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const result = linux.recvmsg(self.socket, &message, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return .blocked,
            else => return error.SocketRead,
        }

        var bad = message.flags & linux.MSG.CTRUNC != 0;
        var overflow = false;
        var at: usize = 0;
        while (at < message.controllen) {
            const remaining = control[at..message.controllen];
            if (remaining.len < control_header) return error.InvalidControl;
            const header = std.mem.bytesToValue(linux.cmsghdr, remaining[0..@sizeOf(linux.cmsghdr)]);
            if (header.len < control_header or header.len > remaining.len) return error.InvalidControl;
            const payload = remaining[control_header..header.len];
            const rights = header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS;
            const pidfd = header.level == linux.SOL.SOCKET and header.type == linux.SCM.PIDFD;
            if (!rights or payload.len % @sizeOf(Fd) != 0) bad = true;
            if (rights or pidfd) {
                var index: usize = 0;
                while (index + @sizeOf(Fd) <= payload.len) : (index += @sizeOf(Fd)) {
                    const fd = std.mem.readInt(Fd, payload[index..][0..@sizeOf(Fd)], endian);
                    if (pidfd or self.descriptor_count == self.descriptors.len) {
                        close(fd);
                        overflow = overflow or rights;
                    } else {
                        self.descriptors[self.descriptor_count] = fd;
                        self.descriptor_count += 1;
                    }
                }
            }
            at += @min(std.mem.alignForward(usize, header.len, linux.cmsg_align), remaining.len);
        }
        if (bad) return error.InvalidControl;
        if (overflow) return error.DescriptorLimit;
        if (result == 0) {
            if (self.end != 0 or self.descriptor_count != 0) return error.TruncatedStream;
            self.eof = true;
            return .closed;
        }
        self.end += result;
        return .progress;
    }

    /// Peek at the next complete byte frame for protocol-signature lookup.
    /// Like a taken payload, it remains borrowed until the next advance.
    pub fn peek(self: *Receive) error{ ConnectionFailed, InvalidHeader }!?wire.Message {
        if (self.failed) return error.ConnectionFailed;
        var bytes: []const u8 = self.bytes[self.begin..self.end];
        return wire.Message.take(&bytes) catch {
            self.failed = true;
            self.retireDescriptors();
            return error.InvalidHeader;
        };
    }

    /// Take the next frame and transfer exactly the signature's FD count.
    /// A null result leaves both queues intact; the caller must pass a slice
    /// sized to the validated signature. Closing returned FDs is its job.
    pub fn take(self: *Receive, descriptors: []Fd) error{ ConnectionFailed, InvalidHeader, DescriptorLimit }!?wire.Message {
        if (descriptors.len > self.descriptors.len) return error.DescriptorLimit;
        const frame = (try self.peek()) orelse return null;
        if (self.descriptor_count < descriptors.len) return null;
        @memcpy(descriptors, self.descriptors[0..descriptors.len]);
        const remains = self.descriptor_count - descriptors.len;
        std.mem.copyForwards(Fd, self.descriptors[0..remains], self.descriptors[descriptors.len..self.descriptor_count]);
        self.descriptor_count = remains;
        self.begin += frame.payload.len + wire.header_size;
        return frame;
    }
};
