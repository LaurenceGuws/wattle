//! Optional curated icon assets. Applications select their catalog at
//! compile time and own prepared textures through the existing renderer.
const std = @import("std");
const render = @import("wattle_render");

/// Stable names identify exact source artwork and variant.
pub const Name = enum {
    lucide_search,
    lucide_x,
    lucide_plus,
    lucide_chevron_right,
    lucide_chevron_up,
    lucide_chevron_down,
    lucide_ellipsis,
    lucide_minus,
    lucide_pencil,
    devicon_git_original,
    devicon_neovim_original,
    lucide_layout_grid,
    lucide_clipboard,
    lucide_bell,
    wattle_video,
    wattle_stop,
    wattle_hourglass,

    /// The source is either tintable coverage or straight original color.
    pub fn format(self: Name) render.PixelFormat {
        return switch (self) {
            .devicon_git_original, .devicon_neovim_original => .rgba8,
            .lucide_search, .lucide_x, .lucide_plus, .lucide_chevron_right, .lucide_chevron_up, .lucide_chevron_down, .lucide_ellipsis, .lucide_minus, .lucide_pencil, .lucide_layout_grid, .lucide_clipboard, .lucide_bell, .wattle_video, .wattle_stop, .wattle_hourglass => .alpha8,
        };
    }
};

/// Curated Lucide control icons.
pub const lucide = [_]Name{ .lucide_search, .lucide_x, .lucide_plus, .lucide_chevron_right, .lucide_chevron_up, .lucide_chevron_down, .lucide_ellipsis, .lucide_minus, .lucide_pencil, .lucide_layout_grid, .lucide_clipboard, .lucide_bell };
/// Initial original-color developer marks, not a theme resolver.
pub const devicon = [_]Name{ .devicon_git_original, .devicon_neovim_original };
/// Original Wattle control icons.
pub const wattle = [_]Name{ .wattle_video, .wattle_stop, .wattle_hourglass };
/// Complete catalog selection.
pub const all = lucide ++ devicon ++ wattle;

/// Exact physical square raster sizes, including 16/18/20 logical pixels
/// at common fractional densities. Callers choose; no implicit rescaling.
pub const sizes = [_]u16{ 16, 18, 20, 23, 24, 25, 27, 28, 30, 32, 35, 36, 40, 48, 64 };

/// Selection failures are distinct from renderer admission failures.
pub const Error = error{ UnknownIcon, NotIncluded, UnsupportedSize };

const total_area = area: {
    var sum: usize = 0;
    for (sizes) |size| sum += @as(usize, size) * size;
    break :area sum;
};

fn pixels(comptime name: Name, size: u16) (Error || render.Error)!render.PixelView {
    const blob = @embedFile(@tagName(name) ++ ".bin");
    const format = comptime name.format();
    const bpp = comptime format.bytesPerPixel();
    comptime std.debug.assert(blob.len == total_area * bpp);
    var offset: usize = 0;
    for (sizes) |extent| {
        const area = @as(usize, extent) * extent * bpp;
        if (size == extent) return render.PixelView.init(blob[offset..][0..area], .{
            .extent = .{ .width = size, .height = size },
            .stride_bytes = @as(usize, size) * bpp,
            .max_bytes = area,
            .format = format,
        });
        offset += area;
    }
    return error.UnsupportedSize;
}

/// Compile only selected assets into the consumer. No catalog state,
/// resolver, allocator or cache. Duplicates are a build error.
pub fn Catalog(comptime selection: []const Name) type {
    comptime {
        for (selection, 0..) |name, index| {
            for (selection[0..index]) |prior| {
                if (prior == name) @compileError("duplicate icon selection");
            }
        }
    }
    return struct {
        /// The exact selected names; useful for a caller-owned setup loop.
        pub const included = selection;

        /// Resolve a stable name only among included assets.
        pub fn lookup(text: []const u8) Error!Name {
            const name = std.meta.stringToEnum(Name, text) orelse return error.UnknownIcon;
            for (included) |candidate| {
                if (candidate == name) return name;
            }
            return error.NotIncluded;
        }

        /// Borrow immutable tightly packed pixels with no allocation.
        pub fn view(name: Name, size_px: u16) (Error || render.Error)!render.PixelView {
            inline for (selection) |candidate| {
                if (candidate == name) return pixels(candidate, size_px);
            }
            return error.NotIncluded;
        }

        /// Upload exactly one retained texture through the renderer's
        /// existing budget and ownership. Destroy with renderer.destroyTexture.
        /// Use drawTextureMask for alpha8 and drawTexture for rgba8.
        pub fn prepare(renderer: *render.Renderer, name: Name, size_px: u16) (Error || render.Error || std.mem.Allocator.Error)!render.Texture {
            return renderer.createTexture(try view(name, size_px));
        }
    };
}

test {
    // zig-audit: acknowledge discard
    // reason: Collect optional icon asset and texture proof cases.
    _ = @import("icon_tests.zig");
}
