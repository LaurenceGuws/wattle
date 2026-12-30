//! Development-only file identity, immutable executable snapshots and typed evidence.
const std = @import("std");
const Io = std.Io;
const process = @import("process");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Hex-encoded SHA-256 digest.
pub const Hash = [64]u8;

/// Digest a finite in-memory payload.
pub fn hash(bytes: []const u8) Hash {
    var hash_bytes: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &hash_bytes, .{});
    return std.fmt.bytesToHex(hash_bytes, .lower);
}

/// Stream a file into a SHA-256 digest.
pub fn digest(io: Io, dir: Io.Dir, path: []const u8) !Hash {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buffer: [65536]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var hasher = Sha256.init(.{});
    while (true) {
        const bytes = reader.interface.take(65536) catch |err| switch (err) {
            error.EndOfStream => {
                hasher.update(reader.interface.buffered());
                break;
            },
            else => return err,
        };
        hasher.update(bytes);
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

/// Atomically replace a typed JSON evidence file.
// zig-audit: acknowledge anytype
// reason: Evidence schemas are typed at each owning caller.
pub fn dump(io: Io, dir: Io.Dir, path: []const u8, value: anytype) !void {
    const a = std.heap.page_allocator;
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 });
    defer a.free(bytes);
    var name: [128]u8 = undefined;
    const temporary = try std.fmt.bufPrint(&name, "{s}.new", .{path});
    const file = try dir.createFile(io, temporary, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.writeStreamingAll(io, "\n");
    try dir.rename(temporary, dir, path, io);
}

/// Execute one finite local metadata command with bounded stdout and stderr.
pub fn command(init: std.process.Init, argv: []const []const u8) ![]const u8 {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, argv, "/", null, .fromSeconds(10), null, .{});
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return error.CommandFailed;
    return a.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n\t"));
}

/// Exact copied executable identity for comparison with the caller's source.
pub const BinaryIdentity = struct { sha256: Hash, bytes: u64, source: []const u8 };
/// Frozen executable path and immutable measured identity.
pub const FrozenBinary = struct { path: []const u8, identity: BinaryIdentity };

/// Create and resolve a new evidence directory owned by this invocation.
pub fn freshDirectory(init: std.process.Init, parent: []const u8, requested: ?[]const u8) ![]const u8 {
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    if (requested) |path| {
        if (std.fs.path.dirname(path)) |directory| try cwd.createDirPath(init.io, directory);
        try cwd.createDir(init.io, path, .fromMode(0o700));
        return cwd.realPathFileAlloc(init.io, path, a);
    }
    try cwd.createDirPath(init.io, parent);
    var random: [12]u8 = undefined;
    init.io.random(&random);
    const name = try std.fmt.allocPrint(a, "{s}/run-{s}", .{ parent, std.fmt.bytesToHex(random, .lower) });
    try cwd.createDir(init.io, name, .fromMode(0o700));
    return cwd.realPathFileAlloc(init.io, name, a);
}

/// Freeze one executable by content and retain the exact source identity.
pub fn freezeBinary(init: std.process.Init, output: Io.Dir, output_path: []const u8, original: []const u8, name: []const u8) !FrozenBinary {
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    const source = try cwd.realPathFileAlloc(init.io, original, a);
    try cwd.access(init.io, source, .{ .execute = true });
    const meta = try cwd.statFile(init.io, source, .{});
    if (meta.kind != .file) return error.InvalidExecutable;
    const expected = try digest(init.io, cwd, source);
    const dest = try std.fmt.allocPrint(a, "bin/{s}-bench", .{name});
    const in = try cwd.openFile(init.io, source, .{});
    defer in.close(init.io);
    const out = try output.createFile(init.io, dest, .{ .exclusive = true, .permissions = .fromMode(0o700) });
    defer out.close(init.io);
    var buffer: [65536]u8 = undefined;
    var copied: u64 = 0;
    while (copied < meta.size) {
        const count = try in.readStreaming(init.io, &.{buffer[0..@min(buffer.len, meta.size - copied)]});
        if (count == 0) return error.ExecutableChanged;
        try out.writeStreamingAll(init.io, buffer[0..count]);
        copied += count;
    }
    if (!std.mem.eql(u8, &expected, &(try digest(init.io, output, dest)))) return error.ExecutableChanged;
    return .{ .identity = .{ .sha256 = expected, .bytes = copied, .source = source }, .path = try std.fs.path.join(a, &.{ output_path, dest }) };
}
