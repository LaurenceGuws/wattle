# Wattle

Wattle gives applications their visual vocabulary.

A small Zig 0.17 CPU drawing and UI composition library, extracted from
Wayspot's actual picker and notification renderer. Wattle is a source module,
not a process, compositor, desktop shell, or retained widget framework.

- `Canvas`: borrowed local coordinates and inherited clipping over one renderer.
- `Painter`: bounded UTF-8 shaping, wrapping and renderer-local glyph textures.
- `RowLayout`: shared row and hit geometry, with an optional trailing paint gap.
- `Menu`: concrete navigation and drawing, returning candidate row indices.
- `TextField`: committed and preedit presentation, including logical caret geometry.

The application owns data, editing, input routing, invalidation, surfaces and
presentation. Children allocate no buffers or retained command lists. The
presenter can use immediate painting or choose a separately qualified partial
repaint policy. Wattle does not initialize SDL video or open any display.

## Build

Requires Zig 0.17.0, Linux and development libraries for FreeType and HarfBuzz.
The existing SDL 3.4.12 snapshot is built statically with video and accelerated
renderers disabled. Howl Text is pinned to the exact previously qualified
snapshot; system FreeType and HarfBuzz remain its native dependencies.

```sh
zig build test
zig build check # also requires zig-audit
```

No executable is installed. Consumers import the `wattle` module from a pinned
Zig package dependency, passing their target and optimization mode.

```zig
const wattle = b.dependency("wattle", .{ .target = target, .optimize = optimize });
app.addImport("wattle", wattle.module("wattle"));
```

```zig
const wattle = @import("wattle");
const sdl = wattle.sdl;

// renderer is the caller's existing CPU software renderer.
const root = try wattle.Canvas.root(renderer, 720, 520);
const panel = try root.child(.{ .x = 8, .y = 8, .w = 704, .h = 30 });
try panel.fill(.{ 29, 33, 43 });
try panel.text(&painter, "Wattle", .{ 235, 235, 240 }, 12, 5);
```

The caller creates a `Painter` for its renderer and density, destroys it
before the renderer, and controls flush and submission. Current concrete
components retain the qualified styling from Wayspot; configurable styling,
font selection, additional widgets, and retained rendering are deliberate
future decisions, not promises of the initial API. Standalone tests do not
need a compositor or D-Bus session.

## Native renderer foundation

The independent `wattle-render/` package now provides checked borrowed
physical XRGB targets, logical viewports, fractional solid drawing, nested
clipped canvases, alpha masks, sampled RGBA images, retained textures and
synchronous frame leases. Import
`wattle_render` from the root dependency (or build the child directly).
The child owns its own version, tests and source audit; the root forwards
its exact module and composes its gates. No SDL, font or window dependency
is required by this child. The existing `wattle` module and SDL-backed UI
remain unchanged until the consumer migration is qualified.

## Provenance and licenses

The initial UI source and embedded Noto Sans asset come from Wayspot at
`7b16355`. MIT copyright and redistribution terms are preserved in `LICENSE`.
SDL's source and notices are in `vendor/sdl`, Howl Text's source and notices
in `vendor/howl-text`, and the font license in `assets/fonts/LICENSE`.
Vendor snapshots retain the previously accepted source; update deliberately
against exact upstream revisions and real consumer qualification.
