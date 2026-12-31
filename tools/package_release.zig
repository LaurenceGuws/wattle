//! Prepare one immutable source package at an exact committed Wattle revision.
const std = @import("std");
const cli = @import("cli");
const process = @import("process");
const evidence = @import("debug").evidence;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Package = enum { wattle, @"wattle-render", @"wattle-image", @"wattle-unicode", @"wattle-text", @"wattle-ui", @"wattle-window", @"wattle-platform" };
const PackageName = enum { wattle, wattle_render, wattle_image, wattle_unicode, wattle_text, wattle_ui, wattle_window, wattle_platform };
const G = cli.Grammar(enum { prepare });
const grammar: G.Command = .{
    .name = "wattle-package-release",
    .description = "Prepare an immutable archive from a committed Wattle revision",
    .action = .prepare,
    .arguments = &.{
        .{ .name = "PACKAGE", .kind = .text, .choices = cli.enumChoices(Package), .description = "Distribution or child package" },
        .{ .name = "COMMIT", .description = "Git revision resolving to a commit" },
        .{ .name = "OUTPUT_DIRECTORY", .description = "Destination directory for a new immutable archive" },
    },
    .options = &.{.{ .name = "repo", .kind = .text, .description = "Repository directory, default current working tree" }},
};
const Manifest = struct { name: PackageName, version: []const u8, paths: []const []const u8 = &.{} };
const Pin = struct { url: []const u8, hash: []const u8 };
const Ast = std.zig.Ast;

fn parseZon(comptime T: type, a: Allocator, source: []const u8, ignore_unknown: bool) !T {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{ .gpa = a, .arena = a, .source = try a.dupeSentinel(u8, source, 0), .diagnostics = &diagnostics, .ignore_unknown_fields = ignore_unknown });
}
fn span(tree: *const Ast, node: Ast.Node.Index) struct { start: usize, end: usize } {
    const first = tree.firstToken(node);
    const last = tree.lastToken(node);
    return .{ .start = tree.tokenStart(first), .end = tree.tokenStart(last) + tree.tokenSlice(last).len };
}
fn fieldName(tree: *const Ast, node: Ast.Node.Index) ![]const u8 {
    const first = tree.firstToken(node);
    if (first < 2) return error.ManifestField;
    const name = tree.tokenSlice(first - 2);
    if (name.len == 0) return error.ManifestField;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.ManifestField;
    return name;
}
fn dependencies(tree: *const Ast) !Ast.Node.Index {
    var fields: [2]Ast.Node.Index = undefined;
    const root = tree.fullStructInit(&fields, tree.rootDecls()[0]) orelse return error.ManifestShape;
    for (root.ast.fields) |node| if (std.mem.eql(u8, try fieldName(tree, node), "dependencies")) return node;
    return error.ManifestDependencies;
}
fn dependencyNames(a: Allocator, source: []const u8, tree: *const Ast, node: Ast.Node.Index, pinned: bool) !std.StringHashMapUnmanaged(void) {
    var fields: [2]Ast.Node.Index = undefined;
    const init = tree.fullStructInit(&fields, node) orelse return error.ManifestDependencies;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (init.ast.fields) |field| {
        const name = try fieldName(tree, field);
        const entry = try names.getOrPut(a, name);
        if (entry.found_existing) return error.DuplicateDependency;
        if (pinned) {
            const extent = span(tree, field);
            const pin = try parseZon(Pin, a, source[extent.start..extent.end], false);
            if (!std.mem.startsWith(u8, pin.url, "https://") or pin.url.len <= "https://".len or pin.hash.len == 0) return error.UnpinnedDependency;
            for (pin.url) |byte| if (std.ascii.isWhitespace(byte) or byte == 0) return error.UnpinnedDependency;
            for (pin.hash) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "._+-", byte) == null) return error.UnpinnedDependency;
        }
    }
    return names;
}
fn validateOverlay(a: Allocator, development: []const u8, release: []const u8) !void {
    const dev_source = try a.dupeSentinel(u8, development, 0);
    const release_source = try a.dupeSentinel(u8, release, 0);
    var dev = try Ast.parse(a, dev_source, .{ .mode = .zon });
    defer dev.deinit(a);
    var published = try Ast.parse(a, release_source, .{ .mode = .zon });
    defer published.deinit(a);
    if (dev.errors.len != 0 or published.errors.len != 0) return error.ManifestSyntax;
    const dev_deps = try dependencies(&dev);
    const release_deps = try dependencies(&published);
    const dev_extent = span(&dev, dev_deps);
    const release_extent = span(&published, release_deps);
    if (!std.mem.eql(u8, development[0..dev_extent.start], release[0..release_extent.start]) or
        !std.mem.eql(u8, development[dev_extent.end..], release[release_extent.end..])) return error.OverlayChangedMetadata;
    const expected = try dependencyNames(a, development, &dev, dev_deps, false);
    const actual = try dependencyNames(a, release, &published, release_deps, true);
    if (expected.count() != actual.count()) return error.OverlayChangedDependencies;
    var keys = expected.keyIterator();
    while (keys.next()) |key| if (!actual.contains(key.*)) return error.OverlayChangedDependencies;
}

fn invoke(init: std.process.Init, args: []const []const u8, cwd: []const u8) ![]u8 {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, args, cwd, null, .fromSeconds(120), null, .{});
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) {
        std.log.err("{s} failed: {s}", .{ args[0], result.stderr });
        return error.ReleaseCommandFailed;
    }
    return a.dupe(u8, result.stdout);
}
fn command(init: std.process.Init, argv: []const []const u8, cwd: []const u8) ![]const u8 {
    const bytes = try invoke(init, argv, cwd);
    return std.mem.trim(u8, bytes, " \n\r\t");
}
fn archiveTree(init: std.process.Init, repo: []const u8, revision: []const u8, path: []const u8, destination: []const u8) !void {
    const a = init.arena.allocator();
    const archive_arg = try std.fmt.allocPrint(a, "--output={s}", .{path});
    // zig-audit: acknowledge discard
    // reason: Archive and extraction commands communicate success by exit status.
    _ = try command(init, &.{ "git", "-C", repo, "archive", "--format=tar", archive_arg, revision }, repo);
    // zig-audit: acknowledge discard
    // reason: The extraction destination is the fresh owned release staging directory.
    _ = try command(init, &.{ "tar", "-xf", path, "-C", destination }, repo);
}
fn checkFile(io: Io, dir: Io.Dir, path: []const u8) !bool {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .file) return error.NonRegularReleaseFile;
    return true;
}
fn prepare(init: std.process.Init, call: G.Invocation) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    const package = call.argument(0).?.asEnum(Package).?;
    const package_name = @tagName(package);
    const start = try cwd.realPathFileAlloc(io, if (call.option("repo")) |option| option.text else ".", a);
    const repo = try command(init, &.{ "git", "-C", start, "rev-parse", "--show-toplevel" }, start);
    const commit_arg = try std.fmt.allocPrint(a, "{s}^{{commit}}", .{call.argument(1).?.text});
    const revision = try command(init, &.{ "git", "-C", repo, "rev-parse", "--verify", "--end-of-options", commit_arg }, repo);
    const zig_path = try std.fmt.allocPrint(a, "{s}:.zigversion", .{revision});
    const expected = try command(init, &.{ "git", "-C", repo, "show", zig_path }, repo);
    if (!std.mem.eql(u8, expected, try command(init, &.{ "zig", "version" }, repo))) return error.CompilerVersion;
    const manifest_path = if (package == .wattle) "build.zig.zon" else try std.fmt.allocPrint(a, "{s}/build.zig.zon", .{package_name});
    const manifest_ref = try std.fmt.allocPrint(a, "{s}:{s}", .{ revision, manifest_path });
    const manifest = try parseZon(Manifest, a, try invoke(init, &.{ "git", "-C", repo, "show", manifest_ref }, repo), true);
    // zig-audit: acknowledge discard
    // reason: SemanticVersion parsing validates the exact archive name component.
    _ = try std.SemanticVersion.parse(manifest.version);
    if (manifest.name != @as(PackageName, @fromBackingInt(@intCast(@backingInt(package))))) return error.PackageIdentity;
    const archive = try std.fmt.allocPrint(a, "{s}-{s}.tar.gz", .{ package_name, manifest.version });
    try cwd.createDirPath(io, call.argument(2).?.text);
    const output_path = try cwd.realPathFileAlloc(io, call.argument(2).?.text, a);
    var output = try Io.Dir.openDirAbsolute(io, output_path, .{});
    defer output.close(io);
    if (try checkFile(io, output, archive)) return error.ArchiveExists;
    var random: [12]u8 = undefined;
    io.random(&random);
    const work_name = try std.fmt.allocPrint(a, ".wattle-release.{s}", .{std.fmt.bytesToHex(random, .lower)});
    try output.createDir(io, work_name, .fromMode(0o700));
    defer output.deleteTree(io, work_name) catch |err| std.log.err("release scratch retirement: {t}", .{err});
    const work_path = try std.fs.path.join(a, &.{ output_path, work_name });
    const source_path = try std.fs.path.join(a, &.{ work_path, "source" });
    try cwd.createDir(io, source_path, .default_dir);
    var source = try Io.Dir.openDirAbsolute(io, source_path, .{});
    defer source.close(io);
    const raw_tar = try std.fs.path.join(a, &.{ work_path, "git.tar" });
    const tree = if (package == .wattle) revision else try std.fmt.allocPrint(a, "{s}:{s}", .{ revision, package_name });
    try archiveTree(init, repo, tree, raw_tar, source_path);
    if (package != .wattle) {
        for (manifest.paths) |path| {
            if (std.mem.eql(u8, path, ".gitignore") and !try checkFile(io, source, ".gitignore")) {
                const ref = try std.fmt.allocPrint(a, "{s}:.gitignore", .{revision});
                try source.writeFile(io, .{ .sub_path = ".gitignore", .data = try invoke(init, &.{ "git", "-C", repo, "show", ref }, repo) });
            }
            if (std.mem.eql(u8, path, "utils")) {
                try source.createDir(io, "utils", .default_dir);
                const ref = try std.fmt.allocPrint(a, "{s}:utils", .{revision});
                try archiveTree(init, repo, ref, raw_tar, try std.fs.path.join(a, &.{ source_path, "utils" }));
            }
        }
    }
    const overlay = try checkFile(io, source, "build.release.zon");
    if (package == .@"wattle-ui" and !overlay) return error.OverlayRequired;
    if (overlay) {
        const dev = try source.readFileAlloc(io, "build.zig.zon", a, .limited(64 * 1024));
        const release = try source.readFileAlloc(io, "build.release.zon", a, .limited(64 * 1024));
        try validateOverlay(a, dev, release);
        try source.rename("build.release.zon", source, "build.zig.zon", io);
    }
    const tar_path = try std.fs.path.join(a, &.{ work_path, "archive.tar" });
    const gzip_path = try std.fs.path.join(a, &.{ work_path, "archive.tar.gz" });
    // zig-audit: acknowledge discard
    // reason: GNU tar owns deterministic archive encoding and reports its completion.
    _ = try command(init, &.{ "tar", "--sort=name", "--mtime=@0", "--owner=0", "--group=0", "--numeric-owner", "--mode=u+rwX,go+rX,go-w", "-cf", tar_path, "-C", source_path, "." }, repo);
    // zig-audit: acknowledge discard
    // reason: gzip owns the deterministic compressed byte stream.
    _ = try command(init, &.{ "gzip", "-n", "-9", tar_path }, repo);
    const zig_hash = try command(init, &.{ "zig", "fetch", gzip_path }, repo);
    const prefix = try std.fmt.allocPrint(a, "{t}-", .{manifest.name});
    if (!std.mem.startsWith(u8, zig_hash, prefix) or zig_hash.len == prefix.len) return error.PackageHash;
    for (zig_hash) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "._+-", byte) == null) return error.PackageHash;
    var staging = try Io.Dir.openDirAbsolute(io, work_path, .{});
    defer staging.close(io);
    try staging.hardLink("archive.tar.gz", output, archive, io, .{});
    const sha = try evidence.digest(io, output, archive);
    var buffer: [4096]u8 = undefined;
    var writer = Io.File.stdout().writerStreaming(io, &buffer);
    try writer.interface.print("commit: {s}\npackage: {s}\nversion: {s}\ntag: {s}-v{s}\nscope: {s}\nzig: {s}\n{s}  {s}/{s}\n", .{ revision, package_name, manifest.version, package_name, manifest.version, if (package == .wattle) "distribution" else "child", zig_hash, sha, output_path, archive });
    try writer.interface.flush();
}

/// Admit the exact release request and produce one new source archive.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    switch (G.parse(&grammar, args[1..], &bindings, .{})) {
        .invoke => |call| try prepare(init, call),
        .help => |scope| {
            var buffer: [4096]u8 = undefined;
            var writer = Io.File.stdout().writerStreaming(init.io, &buffer);
            try G.writeHelp(scope, &writer.interface, .plain);
            try writer.interface.flush();
        },
        else => return error.InvalidArguments,
    }
}

test "release overlay admits only source pins with unchanged manifest metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = ".{ .version = \"1.0.0\", .dependencies = .{ .foo = .{ .path = \"../foo\" } }, .paths = .{\"src\"} }";
    const valid = ".{ .version = \"1.0.0\", .dependencies = .{ .foo = .{ .url = \"https://example.com/archive\", .hash = \"foo-abc\" } }, .paths = .{\"src\"} }";
    try validateOverlay(a, dev, valid);
    try std.testing.expectError(error.ParseZon, validateOverlay(a, dev, dev));
    try std.testing.expectError(error.OverlayChangedMetadata, validateOverlay(a, dev, ".{ .version = \"1.0.1\", .dependencies = .{ .foo = .{ .url = \"https://example.com/archive\", .hash = \"foo-abc\" } }, .paths = .{\"src\"} }"));
    try std.testing.expectError(error.OverlayChangedDependencies, validateOverlay(a, dev, ".{ .version = \"1.0.0\", .dependencies = .{ .bar = .{ .url = \"https://example.com/archive\", .hash = \"foo-abc\" } }, .paths = .{\"src\"} }"));
}
