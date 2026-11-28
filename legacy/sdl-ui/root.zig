//! Wattle gives applications their visual vocabulary. CPU drawing, borrowed
//! geometry and concrete components; presentation and application state stay
//! with the caller.
/// The same translated SDL ABI used by every Wattle rendering primitive.
pub const sdl = @import("sdl_c");
/// Integer layout and fractional raster geometry.
pub const Rect = @import("canvas.zig").Rect;
/// Local fractional drawing geometry.
pub const FloatRect = @import("canvas.zig").FloatRect;
/// A borrowed spatial view of a caller-owned renderer.
pub const Canvas = @import("canvas.zig").Canvas;
/// Bounded glyph shaping and renderer-local glyph textures.
pub const Painter = @import("text.zig").Painter;
/// Vertical row geometry without owning selection or data.
pub const RowLayout = @import("row_layout.zig").RowLayout;
/// Concrete vertical menu navigation and rendering.
pub const Menu = @import("menu.zig").Menu;
/// Borrowed committed and composition text presentation.
pub const TextField = @import("text_field.zig").TextField;

test {
    // zig-audit: acknowledge discard
    // reason: Import each owned module to collect its colocated tests.
    _ = @import("canvas.zig");
    // zig-audit: acknowledge discard
    // reason: Import each owned module to collect its colocated tests.
    _ = @import("text.zig");
    // zig-audit: acknowledge discard
    // reason: Import each owned module to collect its colocated tests.
    _ = @import("row_layout.zig");
    // zig-audit: acknowledge discard
    // reason: Import each owned module to collect its colocated tests.
    _ = @import("menu.zig");
    // zig-audit: acknowledge discard
    // reason: Import each owned module to collect its colocated tests.
    _ = @import("text_field.zig");
}
