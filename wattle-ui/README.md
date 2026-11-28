# wattle-ui

Native immediate-mode UI composition over the exact wattle-render module.
Uses the pinned Howl Text font engine (FreeType/HarfBuzz) and embedded Noto
Sans. No SDL or window dependency. Build from this package root in the
complete Wattle distribution, or import wattle_ui from Wattle's root.
The font asset and its unchanged license are owned here; the staged legacy
reference borrows that same build-owned asset and Howl Text module.

The renderer's Canvas, Rect, FractionalRect and Rgb are the UI's exact
types. There is no additional clip or drawing adapter. Layout bounds are
integer logical geometry with checked signed edges. RowLayout admits whole
rows, a positive pitch and a smaller paint gap; the caller preserves the
admitted layout value. Menu owns hover/navigation geometry, not actions.
TextField owns committed/preedit presentation and logical caret geometry,
not editor state or platform requests. Components borrow a live frame.

```zig
const ui = @import("wattle_ui");
const render = @import("wattle_render");

// renderer and target are caller-owned; budget for glyphs and other textures.
const painter = try ui.Painter.init(allocator, renderer, .{
    .font_size = 16, .scale = 1.25,
});
defer painter.deinit(); // before renderer.deinit()
const frame = try renderer.begin(target, viewport);
const canvas = try frame.canvas();
try painter.draw(canvas, "Wattle", .{ .red = 235, .green = 235, .blue = 240 }, 12, 5);
try frame.end();
```

Painter is a unique caller-serialized owner; neither it nor its textures
may outlive the renderer. Its font is opened at round(font_size * scale),
minimum one physical pixel, with positive u16 logical size, finite scale
in [0.125, 8] and checked u16 physical size. The caller recreates the
painter when changing raster density. Measurement has no frame dependency.
Drawing validates the exact live managed canvas and owner before uploads;
empty/clipped text is harmless. Rendering uses the existing encoded-domain
Alpha8 source-over contract, not SDL's placement/rounding. Logical pen
advances, bearings, widths, fallback and ordinary wrap decisions retain
the previous Howl Text shaping. Explicit input limit 16 KiB; each shape
consumes at most 512 scalars with 1024 glyph storage. Single-line width/draw
use that prefix, and wrapped lines split at the scalar cap rather than
consume unshaped tail text.

The painter retains at most 192 glyph entries, including empty masks.
Only the renderer owns texture bytes and resource admission budgets.
Cold glyphs rasterize using the Zig allocator, copy the tight Alpha8 mask
once into a texture, then release the temporary raster. Cache lookup is
bounded to initialized entries. Eviction retires a victim before upload;
failed upload leaves an empty reusable slot and propagates its exact error.
No hidden budget expansion or fallback; caller budgets must include
glyphs and other resources. Warm draws do not allocate/upload in this
cache. Tint is draw-time state, not a cache key. Reset retires all private
glyphs, retaining font state. Deinit retires textures then font/shape/state.
A composite draw can partially paint before a later error; aborting a
frame does not roll back writes. The presenter controls publication.

The standalone check composes the renderer gates. Root-owned comparison
tests preserve exact legacy width and caret geometry across six densities;
the native tests verify clipped pixels, direct mask equivalence, actual
font rendering, wrap/caret/row semantics, cache eviction, budget refusal,
wrong-owner/stale frames and Zig allocation failure cleanup. The optional
root `-Dbench-workloads=ui` comparison measures a real shaped-text scene
with the same pinned font and widget content. It does not replace real
Wayspot visual/input or lifecycle qualification.
