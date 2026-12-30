//! Explicit offline Unicode 17 regeneration using the owning Zig encoders.
const std = @import("std");
const ucd = @import("ucd.zig");
const Io = std.Io;
const Dataset = enum { grapheme, bidi, scripts };

/// Generate one dataset from pinned UCD source files into a fresh directory.
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) {
        std.debug.print("usage: wattle-unicode-generate grapheme|bidi|scripts PINNED_UCD FRESH_OUTPUT\n", .{});
        return error.InvalidArguments;
    }
    const dataset = std.meta.stringToEnum(Dataset, args[1]) orelse return error.InvalidArguments;
    var source = try Io.Dir.cwd().openDir(init.io, args[2], .{});
    defer source.close(init.io);
    if (std.fs.path.dirname(args[3])) |parent| try Io.Dir.cwd().createDirPath(init.io, parent);
    try Io.Dir.cwd().createDir(init.io, args[3], .fromMode(0o700));
    var output = try Io.Dir.cwd().openDir(init.io, args[3], .{});
    defer output.close(init.io);
    var generation: ucd.Generation = .{ .a = a, .io = init.io, .source = source, .output = output };
    switch (dataset) {
        .grapheme => try @import("grapheme_data.zig").generate(&generation),
        .bidi => try @import("bidi_data.zig").generate(&generation),
        .scripts => try @import("script_data.zig").generate(&generation),
    }
    std.debug.print("Generated {t}: {s}\n", .{ dataset, args[3] });
}

test {
    std.testing.refAllDecls(ucd);
    std.testing.refAllDecls(@import("grapheme_data.zig"));
}
