# wattle-ui

Native immediate-mode UI composition over the exact wattle-render module.
Uses the pinned Howl Text font engine (FreeType/HarfBuzz) and embedded Noto
Sans. No SDL or window dependency. Build from this package root in the
complete Wattle distribution, or import wattle_ui from Wattle's root.
The original UI source and Noto Sans asset derive from Wayspot `7b16355`;
the font and its unchanged license are owned here.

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
empty/clipped text is harmless. Rendering uses the renderer's encoded-domain Alpha8 source-over contract. Logical pen
advances, bearings, widths, fallback and ordinary wrap decisions retain
Howl Text shaping. Explicit input limit 16 KiB; each shape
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

The standalone check composes the renderer gates and proves text/layout,
cache lifetime, budget refusal and allocation failure. The optional
[Zoo qualification](../zoo/README.md) includes isolated shaped-text UI measurement.


## Bounded editing

The independent `wattle_ui_editor` module (also exposed as
`wattle_ui.editor`) owns bounded UTF-8 mutation and logical selection
mechanics only. Import it from this child or the distribution. To select
only editing, use `-Deditor-only=true` in the child or
`-Dpackages=ui -Dui-editor-only=true` at the distribution root.
This selection does not configure or link a renderer, font, or window.

An `Editor` is caller-owned cursor and optional anchor state. The caller
supplies the current text, or mutable buffer and length, at every
operation. No allocator, retained text pointer, widget lifetime, input
event, shortcut, scroll state or application authority is acquired.
Positions are UTF-8 byte offsets at scalar boundaries in logical order;
grapheme and visual navigation are not implied. Use `Editor.init` to
bind existing text, and checked `jump`, `selectAll` and `moveScalar`
for navigation. Plain movement collapses an existing selection in the
requested direction. `selected(text)` validates both endpoints before
returning a logical range.

Insertion replaces the active selection or inserts at the cursor;
erasure deletes a selection or one adjacent scalar. Explicit
`replaceRange` admits a caller-resolved range independently of the
current selection (for example an IME delete-and-commit transaction).
Every mutation validates the current value, endpoints, inserted UTF-8,
capacity and disjoint storage before changing any bytes or metadata.
Refusal is atomic. Aliased input is refused; there is no hidden staging.
The caller owns a reserved terminator, if needed, outside the supplied
capacity. An optional synchronous pure constraint sees three borrowed
slices of the proposed value (prefix, inserted, suffix). It may reject
syntax but must neither retain those borrows nor mutate their storage.
The editor does not choose field syntax or disallow valid UTF-8 controls.
Focus, IME preedit/commit authority, clipboard consent, draft acceptance,
undo policy and text presentation remain application decisions.

## Private GPU qualification

The existing CPU Painter, Canvas and widget APIs retain their concrete
types. `PainterFor(Owner, Canvas)` specializes the same shaping, raster,
cache and composition implementation against a retained drawing owner.
The owner must implement immediate logical texture revocation even if
physical retirement is deferred. TextField.drawWith and Menu.drawRowWith
consume the exact specialized painter/canvas pair; their CPU methods
delegate to the same bodies. The opt-in Vulkan Zoo uses this path.
Reset within a recorded frame preserves earlier glyph references through
submission; new draws cannot use revoked handles. Recorded and immediate
frame lifetimes remain distinct; no public GPU renderer selection, icon
adapter, editing or presentation behavior is implied.

## Optional curated icons

Import the sibling module `wattle_icons` from this package or Wattle's
distribution root. It uses the exact renderer module and does not import
UI text, fonts, SDL or the image decoder. It is not imported by ordinary
`wattle_ui` or `wattle_render`. Choose a compile-time name subset:

```zig
const icons = @import("wattle_icons");
const Controls = icons.Catalog(&.{ .lucide_search, .lucide_x });
const name = try Controls.lookup("lucide_search"); // optional runtime lookup
const texture = try Controls.prepare(renderer, name, 24);
defer renderer.destroyTexture(texture) catch |err| {
    std.log.err("icon retirement failed: {t}", .{err});
};
// In a live managed frame:
try canvas.drawTextureMask(texture, .{
    .destination = .{ .x = 4, .y = 4, .width = 16, .height = 16 },
    .filter = .linear,
}, .{ .red = 235, .green = 235, .blue = 240 });
```

Catalog selection is compile-time and immutable; duplicate names are a
compile error. Empty, custom subset, `icons.lucide`, `icons.devicon`, or
`icons.all` are explicit choices. Runtime lookup distinguishes unknown
from excluded names, and unsupported physical sizes fail explicitly.
No global index, resolver, fallback, or per-application cache. The
catalog includes nine controls (search, x, plus, three
chevrons, ellipsis, minus, pencil) and original-color Git and Neovim
marks. Stable enum tag spellings are the runtime names.

Exact physical square sizes: 16, 18, 20, 23, 24, 25, 27, 28, 30, 32,
35, 36, 40, 48, 64. The set includes nearest-integer physical extents
for 16/18/20-unit controls at 1, 1.25, 1.5, 1.75 and 2 densities.
The caller chooses an admitted size from its viewport, density and
logical bounds; no implicit nearest-size substitution or hidden
rasterization. Use existing sampling geometry for placement/opacity.
Lucide uses Alpha8 coverage, tint at draw time. Devicon uses straight
original-color RGBA8, no tint. Check `name.format()` if selecting
dynamically. `view` borrows immutable static pixels for direct
drawMask/drawImage, `prepare` creates an ordinary renderer-owned
Texture; the application owns the handle lifetime, recreates as needed
on density changes and shares existing renderer budgets. Draw with
drawTextureMask or drawTexture and retire through destroyTexture.
No extra per-draw allocation, upload, rasterization or texture owner.
Prepared textures may be reused only within their original live renderer.

Source assets, generated raw rasters, exact manifest and notices are
under `assets/icons/`. See `assets/icons/NOTICE.md`: Lucide/Feather
ISC/MIT, Devicon MIT and separate CC BY 3.0 artwork attribution for Git
and Neovim. Preserve applicable notices with redistribution, including
binary consumers. This is not a blanket license to other logos.
Offline regeneration is explicit, with the pinned tools recorded in
`raster/manifest.json`: run `python3 assets/icons/generate.py --output
FRESH_DIRECTORY` and compare that directory byte-for-byte with
`assets/icons/raster/`. Ordinary builds do not invoke the rasterizer,
Python, network, SVG parser or image decoder. All eleven icon blobs
total 283356 raw bytes across 165 variants; actual executable exclusion
has been checked for a two-icon and empty selection. The rest of the
distribution and ordinary UI do not acquire these assets merely by
being built. Broader developer catalogs and general SVG are deferred.
