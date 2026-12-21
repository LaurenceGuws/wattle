//! Concrete UI composition. Application state and presentation belong
//! to the caller. The CPU painter uses the renderer's exact Canvas.
const render = @import("wattle_render");
/// The exact independent bounded editing module.
pub const editor = @import("wattle_ui_editor");
/// Caller-owned logical selection state.
pub const Editor = editor.Editor;

/// The renderer's borrowed, clipped canvas.
pub const Canvas = render.Canvas;
/// Half-open logical rectangle.
pub const Rect = render.Rect;
/// Fractional logical drawing geometry.
pub const FractionalRect = render.FractionalRect;
/// Opaque colour.
pub const Rgb = render.Rgb;
/// Density-specific shaped text and retained alpha/colour glyph owner.
pub const Painter = @import("text.zig").Painter;
/// Compile-time specialization of the same shaping and glyph owner.
pub const PainterFor = @import("text.zig").PainterFor;
/// Maximum cached glyph occurrences per painter.
pub const glyph_cache_capacity = @import("text.zig").glyph_cache_capacity;
/// Maximum bytes in one text operation.
pub const max_text_bytes = @import("text.zig").max_text_bytes;

/// Accessible control names and roles, without a platform transport.
pub const semantics = @import("semantics.zig");

/// Fixed row geometry and hit testing.
pub const RowLayout = @import("row_layout.zig").RowLayout;
/// Stateless bounds for a visible window of rows.
pub const RowRange = @import("row_layout.zig").RowRange;
/// Committed and preedit text presentation.
pub const TextField = @import("text_field.zig").TextField;
/// Shared retention, source offsets and click mapping for shaped editable lines.
pub const field_line = @import("field_line.zig");
/// Explicit display-only missing-grapheme substitution (visual-layout selection).
pub const display = @import("wattle_ui_display");

test {
    // zig-audit: acknowledge discard
    // reason: Collect semantic name validation proofs.
    _ = semantics;
    // zig-audit: acknowledge discard
    // reason: Collect text ownership and raster proofs.
    _ = @import("text.zig");
    // zig-audit: acknowledge discard
    // reason: Collect shared row geometry proofs.
    _ = @import("row_layout.zig");
    // zig-audit: acknowledge discard
    // reason: Collect committed and composition text proofs.
    _ = @import("text_field.zig");
}

test "UI and renderer share exact drawing and geometry types" {
    comptime {
        @import("std").debug.assert(Canvas == render.Canvas);
        @import("std").debug.assert(Rect == render.Rect);
        @import("std").debug.assert(FractionalRect == render.FractionalRect);
        @import("std").debug.assert(Rgb == render.Rgb);
    }
}
