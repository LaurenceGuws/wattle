# wattle-ui

Immediate-mode UI composition over the exact wattle-render module.
Uses Wattle Text (FreeType/HarfBuzz) and a shared immutable embedded Noto
Sans asset. No window dependency. Develop against the sibling packages in the
Wattle checkout, or consume the standalone UI release with pinned Render,
Text and Unicode dependencies.
The original UI source and Noto Sans asset derive from Wayspot `7b16355`;
the font and its unchanged license are owned here.

The renderer's Canvas, Rect, FractionalRect and Rgb are the UI's exact
types. There is no additional clip or drawing adapter. Layout bounds are
integer logical geometry with checked signed edges. RowLayout admits whole
rows, a positive pitch and a smaller paint gap; the caller preserves the
admitted layout value. RowRange clamps the visible interval without retaining
selection, hover, or input policy. Callers compose and paint their own rows.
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
empty/clipped text is harmless. Rendering uses the renderer's encoded-domain source-over contract: Alpha8 masks are tinted, intrinsic straight RGBA glyphs retain their own colour. Logical pen
advances, bearings, widths, fallback and ordinary wrap decisions retain
Wattle Text shaping. Explicit input limit 16 KiB; each shape
consumes at most 512 scalars with 1024 glyph storage. Single-line width/draw
use that prefix, and wrapped lines split at the scalar cap rather than
consume unshaped tail text.

With visual layout enabled, `field_line.Cache(bytes)` retains one editable
line at a stable address. Use its display offsets for caret placement and
its hit test to recover original byte positions, including across missing
glyph substitution. Cache storage, font lifetime, and field behavior remain
caller-owned. `drawVisualPixelAligned` paints those same retained glyphs
without filtering the cached masks between physical pixels.

Use `drawPixelAligned` for labels that should preserve the native raster on
the destination grid. It rounds individual glyph origins in the full canvas
viewport, not logical coordinates, and does not round the shaping advances.
Ordinary `draw` retains fractional placement and linear sampling.

The painter retains at most 192 glyph entries, including empty masks.
Only the renderer owns texture bytes and resource admission budgets.
Cold glyphs rasterize using the Zig allocator, copy the tight Alpha8 or
straight RGBA raster once into a texture, then release the temporary raster.
The optional caller-selected primary and ordered fallback font bytes
are copied by the font owner during Painter.init. The default remains
the embedded Noto Sans font; no discovery or implicit loading occurs.
Painter.initPath instead opens an explicit borrowed primary/fallback path
recipe through Text, with the same checked density and ownership.
Advanced consumers may use the UI-owned addPresentationModule build
factory over their exact selected Render, Editor, Text and optional
visual module; the normal UI build uses this same factory. A visual
capacity beyond ordinary glyph storage lazily admits a separate bounded
shaping buffer on first preparation, retaining the ordinary label bound.
Call releaseVisualScratch when the larger workspace retires; prepared
lines and cached glyphs do not borrow that scratch. Cache lookup is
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

### Optional grapheme editing and composition

`wattle_ui_grapheme_editor` composes the exact scalar editor with the
shared Unicode module. `move` navigates logical extended graphemes
and collapses selection toward the requested direction; an interior
scalar position snaps in that direction. `erase` deletes a complete
grapheme or selection via the scalar editor, refusing interior
grapheme endpoints. Explicit IME byte transactions continue to use
`Editor.replaceRange`; ordinary deletion does not reinterpret the
platform's byte counts. The optional graph is available with
`-Dui-grapheme-editor=true` at the distribution root, including with
`-Dui-editor-only=true`. It is included by visual UI selection.
Editor-only with grapheme editing has no font/renderer dependency;
the default scalar-only editor still requires only the standard library. Advanced consumers may
select the scalar-only editor and compose `ui_build.addGraphemeEditing`
from the distribution build with their already-owned Unicode module.
It returns exact grapheme-editor and composition modules and adds
their proofs to the supplied test step; the caller forwards or
imports them explicitly. No second Unicode graph is required.

`wattle_ui_composition.project` builds a display-only value in caller
storage by replacing the selected logical range (or inserting at the
cursor) with the caller's preedit bytes. The source editor and committed
bytes never change. Preedit cursor ranges are validated UTF-8 scalar
offsets relative to the preedit; normalize reversed cursor endpoints
in the caller and retain the desired active end. Null means hidden
preedit caret. The exact composition source range is returned along
with an outward-rounded grapheme highlight and cursor geometry.
If a collapsed cursor joins a neighboring grapheme, it is snapped
to its logical end for presentation only, reported by the rounded
flag. The caller decides when a composition is active, cancelled,
committed or accepted for matching. Invalid input, alias and insufficient
capacity refuse before output is written.

### Prepared visual fields

Select `-Dtext-visual-layout=true`. The same Painter owner exposes
`prepareVisual`, `matchesVisual`, `validateVisual` and `drawVisual`
over the exact retained Text visual-line module. Drawing uses the
same visual pen positions as the geometry and the same bounded
glyph cache as ordinary labels; intrinsic colour remains untinted.
No extra font owner, no prefix measurement or hidden layout cache. The display
projection is independently composable via `ui_build.addDisplayModule`
over the caller's exact visual module, without a Wattle renderer.

Missing whole-grapheme font coverage can be handled explicitly using
`Painter.projectMissing`: one missing grapheme becomes one visible
ASCII question mark, with a checked reversible source/display boundary
map. It does not mutate the original bytes, select new fonts or
silently erase unsupported formatting. The projector refuses if the
displayed grapheme partition changes. Substitution may change bidi
ordering; the result describes the displayed replacement text, not
the unavailable source layout. Caller chooses whether to substitute,
report failure or use another configured font. Partial scratch
output on refusal is unpublished. Ordinary label behavior remains
separate from this opt-in visual-field mechanism.

`TextField.drawVisual` (or its exact PainterFor specialization) accepts
a retained displayed line, explicit anchor affinity, visible/hidden
caret and optional logical selection and composition ranges in the
**displayed** byte domain. It paints selection, shaped glyphs and
composition underline from one geometry, reveals the anchor through
caller-owned horizontal scroll, and returns its logical candidate
rectangle in the supplied root's coordinate space. All geometry
and font identity are validated before painting. Scroll publishes
on success; the usual renderer partial-frame error contract applies.
The caller maps source/IME offsets through any projection, owns
preedit selection/visibility policy (the default field uses an accent
underline), and sends platform cursor rectangles and surrounding
committed bytes. No platform call or editor mutation occurs here.

## Private GPU qualification

The existing CPU Painter, Canvas and widget APIs retain their concrete
types. `PainterFor(Owner, Canvas)` specializes the same shaping, raster,
cache and composition implementation against a retained drawing owner.
The owner must implement immediate logical texture revocation even if
physical retirement is deferred. TextField.drawWith and caller-composed rows
use the exact specialized painter/canvas pair on either drawing owner.
The opt-in Vulkan Zoo uses this path.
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
catalog includes twelve controls (search, x, plus, three
chevrons, ellipsis, minus, pencil, layout grid, clipboard, bell) and original-color Git and Neovim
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
Python, network, SVG parser or image decoder. All fourteen icon blobs
total 333360 raw bytes across 210 variants; actual executable exclusion
has been checked for a two-icon and empty selection. The rest of the
distribution and ordinary UI do not acquire these assets merely by
being built. Broader developer catalogs and general SVG are deferred.


## Control semantics

`semantics.Control` carries a role, bounded UTF-8 name, and states chosen by
the caller. It is not a widget, event source, accessibility bus, or action
grant. The application supplies the name and publishes only the controls
it is willing to expose. The initial role is a button.
