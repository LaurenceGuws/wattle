//! One isolated Win32 clipboard transfer. The caller owns consent and deadlines;
//! the kernel job owns process retirement. No thread waits on a foreign provider.
const std = @import("std");
const abi = @import("win32-abi");
const clipboard = @import("win32_clipboard.zig");
const windows = std.os.windows;

/// Reserved entrypoint for the consumer's own executable, before UI startup.
pub const argument = "--wattle-clipboard-transfer";
const prefix = "Local\\WattleClipboard-";
const name_length = prefix.len + 32;
const read_limit = 1024 * 1024;
const publish_limit = 64 * 1024 * 1024;
const signature: u64 = 0x5754434c49505431;
const Operation = enum(u32) { read, publish, _ };

/// The caller owns the exact requested byte limit or immutable text to publish.
pub const Request = union(enum) { read: usize, publish: []const u8 };

const Result = enum(u32) { pending, complete, invalid, limit, busy, empty, memory, provider, focus, _ };
const Header = extern struct {
    signature: u64,
    window: u64,
    owner_pid: u32,
    capacity: u32,
    operation: Operation,
    length: u32 = 0,
    result: Result = .pending,
};

/// Isolated process and native mapping ownership errors, plus clipboard refusal.
pub const Error = clipboard.Error || error{ ClipboardProcess, ClipboardMapping, ClipboardFocus, ClipboardPending, ClipboardCancelled };

fn require(ok: bool) void {
    // zig-audit: acknowledge panic
    // reason: Every native handle and view is exclusively owned; failed retirement is an invariant violation.
    if (!ok) @panic("clipboard transfer retirement failed");
}

const Mapping = struct {
    handle: abi.HANDLE,
    bytes: []u8,

    fn map(handle: abi.HANDLE, capacity: usize) Error!Mapping {
        const length = @sizeOf(Header) + capacity;
        const view = abi.MapViewOfFile(handle, abi.FILE_MAP_READ | abi.FILE_MAP_WRITE, 0, 0, length) orelse return error.ClipboardMapping;
        // zig-audit: acknowledge ptr_cast
        // reason: MapViewOfFile admits the declared view extent.
        const bytes: [*]u8 = @ptrCast(view);
        return .{ .handle = handle, .bytes = bytes[0..length] };
    }

    fn header(self: Mapping) *Header {
        // zig-audit: acknowledge ptr_cast
        // reason: Every view begins with one complete, page-aligned Header.
        // zig-audit: acknowledge align_cast
        // reason: Native mapping bases are aligned to the system allocation granularity.
        return @ptrCast(@alignCast(self.bytes.ptr));
    }

    fn payload(self: Mapping) []u8 {
        return self.bytes[@sizeOf(Header)..];
    }

    fn close(self: Mapping) void {
        require(abi.UnmapViewOfFile(self.bytes.ptr) != 0);
        require(abi.CloseHandle(self.handle) != 0);
    }
};

fn wideName(name: []const u8, buffer: *[name_length + 1]u16) Error![:0]u16 {
    if (name.len != name_length or !std.mem.startsWith(u8, name, prefix)) return error.ClipboardMapping;
    for (name[prefix.len..]) |byte| if (!std.ascii.isHex(byte)) return error.ClipboardMapping;
    const count = std.unicode.utf8ToUtf16Le(buffer, name) catch return error.ClipboardMapping;
    buffer[count] = 0;
    return buffer[0..count :0];
}

/// The process handle is the only readiness source. The caller never waits
/// synchronously for a provider and retains at most one operation per owner.
pub const Transfer = struct {
    mapping: Mapping,
    process: abi.HANDLE,
    job: abi.HANDLE,
    operation: Operation,
    cancelled: bool = false,

    /// Create an exclusive page-file mapping and start the exact consumer
    /// executable suspended. The job is assigned before any code executes.
    pub fn start(allocator: std.mem.Allocator, io: std.Io, owner: windows.HWND, request: Request) !Transfer {
        const capacity = try requestCapacity(request);
        const operation: Operation = switch (request) {
            .read => .read,
            .publish => .publish,
        };
        // zig-audit: acknowledge ptr_cast
        // reason: The translated SDK and consumer identify the same borrowed HWND.
        const hwnd: abi.HWND = @ptrCast(owner);
        var pid: u32 = 0;
        if (abi.GetWindowThreadProcessId(hwnd, &pid) == 0 or pid != abi.GetCurrentProcessId() or abi.GetForegroundWindow() != hwnd) return error.ClipboardFocus;
        var entropy: [16]u8 = undefined;
        try io.randomSecure(&entropy);
        const hex = std.fmt.bytesToHex(entropy, .lower);
        var name: [name_length]u8 = undefined;
        @memcpy(name[0..prefix.len], prefix);
        @memcpy(name[prefix.len..], &hex);
        var wide: [name_length + 1]u16 = undefined;
        const mapping_name = try wideName(&name, &wide);
        abi.SetLastError(0);
        const section = abi.CreateFileMappingW(abi.INVALID_HANDLE_VALUE, null, abi.PAGE_READWRITE, 0, @intCast(@sizeOf(Header) + capacity), mapping_name) orelse return error.ClipboardMapping;
        if (abi.GetLastError() == abi.ERROR_ALREADY_EXISTS) {
            require(abi.CloseHandle(section) != 0);
            return error.ClipboardMapping;
        }
        const mapping = Mapping.map(section, capacity) catch |failure| {
            require(abi.CloseHandle(section) != 0);
            return failure;
        };
        errdefer mapping.close();
        mapping.header().* = .{ .signature = signature, .window = @intFromPtr(owner), .owner_pid = pid, .capacity = @intCast(capacity), .operation = operation };
        if (request == .publish) {
            @memcpy(mapping.payload(), request.publish);
            mapping.header().length = @intCast(capacity);
        }
        const job = abi.CreateJobObjectW(null, null) orelse return error.ClipboardProcess;
        errdefer require(abi.CloseHandle(job) != 0);
        var limits: abi.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std.mem.zeroes(abi.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        limits.BasicLimitInformation.LimitFlags = abi.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (abi.SetInformationJobObject(job, abi.JobObjectExtendedLimitInformation, &limits, @sizeOf(@TypeOf(limits))) == 0) return error.ClipboardProcess;
        const child = try spawn(allocator, io, &name, capacity);
        const process = child.hProcess;
        const thread = child.hThread;
        errdefer {
            // An unexpected resume/assignment failure must never join a process.
            require(abi.TerminateProcess(process, 1) != 0 or abi.WaitForSingleObject(process, 0) == abi.WAIT_OBJECT_0);
            require(abi.CloseHandle(thread) != 0);
            require(abi.CloseHandle(process) != 0);
        }
        if (abi.AssignProcessToJobObject(job, process) == 0) return error.ClipboardProcess;
        if (abi.ResumeThread(thread) != 1) return error.ClipboardProcess;
        // Retire the initial thread; only the process completion handle remains.
        require(abi.CloseHandle(thread) != 0);
        return .{ .mapping = mapping, .process = process, .job = job, .operation = operation };
    }

    fn spawn(allocator: std.mem.Allocator, io: std.Io, name: []const u8, capacity: usize) !abi.PROCESS_INFORMATION {
        const executable = try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(executable);
        const application = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, executable);
        defer allocator.free(application);
        // A Windows executable path cannot contain a double quote, and the
        // remaining arguments are a fixed marker, hexadecimal name and size.
        if (std.mem.indexOfScalar(u8, executable, '"') != null) return error.ClipboardProcess;
        const command = try std.fmt.allocPrint(allocator, "\"{s}\" {s} {s} {d}", .{ executable, argument, name, capacity });
        defer allocator.free(command);
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, command);
        defer allocator.free(wide);
        var startup: abi.STARTUPINFOW = std.mem.zeroes(abi.STARTUPINFOW);
        startup.cb = @sizeOf(abi.STARTUPINFOW);
        var child: abi.PROCESS_INFORMATION = undefined;
        // No console allocation and no inherited handles: the named section
        // is the only IPC mechanism, and the child cannot run before assignment.
        if (abi.CreateProcessW(application, wide, null, null, 0, abi.CREATE_SUSPENDED | abi.DETACHED_PROCESS, null, null, &startup, &child) == 0) return error.ClipboardProcess;
        return child;
    }

    /// Borrow the completion handle for the caller's message wait set.
    pub fn handle(self: Transfer) windows.HANDLE {
        // zig-audit: acknowledge ptr_cast
        // reason: The non-null process handle remains owned until retirement.
        return @ptrCast(self.process.?);
    }

    /// Query process completion without waiting.
    pub fn ready(self: Transfer) Error!bool {
        return switch (abi.WaitForSingleObject(self.process, 0)) {
            abi.WAIT_OBJECT_0 => true,
            abi.WAIT_TIMEOUT => false,
            else => error.ClipboardProcess,
        };
    }

    /// Cancel authority and request termination without joining the process.
    /// Keep the handle until signaled before starting another transfer.
    pub fn cancel(self: *Transfer) Error!void {
        if (self.cancelled) return;
        self.cancelled = true;
        if (try self.ready()) return;
        if (abi.TerminateJobObject(self.job, 1) == 0 and !try self.ready()) return error.ClipboardProcess;
    }

    /// Borrow exact validated bytes only after successful process completion.
    pub fn collect(self: Transfer) Error![]const u8 {
        if (self.cancelled) return error.ClipboardCancelled;
        if (!try self.ready()) return error.ClipboardPending;
        var code: u32 = 0;
        if (abi.GetExitCodeProcess(self.process, &code) == 0 or code != 0) return error.ClipboardProcess;
        const header = self.mapping.header().*;
        const bytes = self.mapping.payload();
        if (header.signature != signature or header.operation != self.operation or header.capacity != bytes.len or header.length > bytes.len) return error.ClipboardMapping;
        return switch (header.result) {
            .complete => complete: {
                const text = bytes[0..header.length];
                if (self.operation == .publish) {
                    if (text.len != bytes.len) return error.ClipboardMapping;
                } else if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidText;
                break :complete text;
            },
            .invalid => error.InvalidText,
            .limit => error.ClipboardLimit,
            .busy => error.ClipboardBusy,
            .empty => error.ClipboardEmpty,
            .memory => error.ClipboardMemory,
            .provider => if (self.operation == .read) error.ClipboardRead else error.ClipboardPublish,
            .focus => error.ClipboardFocus,
            .pending => error.ClipboardProcess,
            else => error.ClipboardMapping,
        };
    }

    /// Close the kill-on-close job and release the parent mapping without
    /// waiting for a provider, even when the graphical host is shutting down.
    pub fn deinit(self: Transfer) void {
        if (self.ready() catch false) std.crypto.secureZero(u8, self.mapping.payload());
        require(abi.CloseHandle(self.job) != 0);
        require(abi.CloseHandle(self.process) != 0);
        self.mapping.close();
    }
};

/// Execute exactly one isolated transfer from the private mapping. Called by the
/// consumer's reserved child entrypoint, without creating a GUI or reactor.
pub fn serve(name: []const u8, size: []const u8) !u8 {
    const capacity = try std.fmt.parseInt(usize, size, 10);
    if (capacity > publish_limit) return error.ClipboardLimit;
    var wide: [name_length + 1]u16 = undefined;
    const handle = abi.OpenFileMappingW(abi.FILE_MAP_READ | abi.FILE_MAP_WRITE, 0, try wideName(name, &wide)) orelse return error.ClipboardMapping;
    const mapping = Mapping.map(handle, capacity) catch |failure| {
        require(abi.CloseHandle(handle) != 0);
        return failure;
    };
    defer mapping.close();
    const header = mapping.header();
    if (header.signature != signature or header.capacity != capacity or header.result != .pending or header.window == 0) return error.ClipboardMapping;
    switch (header.operation) {
        .read => if (capacity == 0 or capacity > read_limit or header.length != 0) return error.ClipboardMapping,
        .publish => if (header.length != capacity) return error.ClipboardMapping,
        else => return error.ClipboardMapping,
    }
    var process_info: windows.PROCESS.BASIC_INFORMATION = undefined;
    if (windows.ntdll.NtQueryInformationProcess(windows.GetCurrentProcess(), .BasicInformation, &process_info, @sizeOf(@TypeOf(process_info)), null) != .SUCCESS or
        process_info.InheritedFromUniqueProcessId != header.owner_pid) return error.ClipboardMapping;
    // zig-audit: acknowledge ptr_from_int
    // reason: The request supplies an HWND identity that is validated against the exact foreground window and process before use.
    const hwnd: abi.HWND = @ptrFromInt(header.window);
    var pid: u32 = 0;
    if (abi.GetWindowThreadProcessId(hwnd, &pid) == 0 or pid != header.owner_pid or (header.operation == .read and abi.GetForegroundWindow() != hwnd)) {
        header.result = .focus;
        return 0;
    }
    // zig-audit: acknowledge ptr_cast
    // reason: The exact admitted native HWND is non-null.
    const owner: windows.HWND = @ptrCast(hwnd.?);
    switch (header.operation) {
        .read => {
            const utf16_limit = std.mem.alignForward(usize, 2 * (capacity + 1), 4096);
            const bytes = clipboard.read(owner, mapping.payload(), utf16_limit) catch |failure| {
                header.result = resultForError(failure);
                return 0;
            };
            header.length = @intCast(bytes.len);
        },
        .publish => clipboard.publish(owner, mapping.payload(), 2 * (capacity + 1)) catch |failure| {
            header.result = resultForError(failure);
            return 0;
        },
        else => return error.ClipboardMapping,
    }
    header.result = .complete;
    return 0;
}

fn requestCapacity(request: Request) Error!usize {
    return switch (request) {
        .read => |capacity| if (capacity == 0 or capacity > read_limit) error.ClipboardLimit else capacity,
        .publish => |bytes| if (bytes.len > publish_limit) error.ClipboardLimit else bytes.len,
    };
}

fn resultForError(failure: clipboard.Error) Result {
    return switch (failure) {
        error.InvalidText => .invalid,
        error.ClipboardLimit => .limit,
        error.ClipboardBusy => .busy,
        error.ClipboardEmpty => .empty,
        error.ClipboardMemory => .memory,
        error.ClipboardRead, error.ClipboardPublish => .provider,
    };
}

test "isolated transfer admits only the bounded private mapping envelope" {
    var wide: [name_length + 1]u16 = undefined;
    const name = prefix ++ "0123456789abcdef0123456789abcdef";
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(name), try wideName(name, &wide));
    try std.testing.expectError(error.ClipboardMapping, wideName("Other\\0123456789abcdef0123456789abcdef", &wide));
    try std.testing.expectError(error.ClipboardMapping, wideName(prefix ++ "0123456789abcdef0123456789abcdeg", &wide));
    try std.testing.expectEqual(@as(usize, 0), try requestCapacity(.{ .publish = "" }));
    try std.testing.expectEqual(@as(usize, 3), try requestCapacity(.{ .publish = "abc" }));
    try std.testing.expectError(error.ClipboardLimit, requestCapacity(.{ .read = 0 }));
    try std.testing.expectError(error.ClipboardLimit, requestCapacity(.{ .read = read_limit + 1 }));
    try std.testing.expectError(error.ClipboardLimit, serve(name, "67108865"));
}
