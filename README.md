# Wattle

Wattle gives applications their visual vocabulary.

A small Zig 0.17 drawing and UI composition library, extracted from
Wayspot's actual picker and notification renderer. Wattle is a source
distribution, not a process, compositor, desktop shell, or retained widget
framework. The native renderer and native UI are independent package roots;
the original SDL-backed module resides under `legacy/sdl-ui/` as a staged
migration reference. The root coordinates the distribution and build graph;
new runtime implementation belongs in the independent child packages.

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

The ordinary build installs no executable. Consumers import the `wattle` module from a pinned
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
clipped canvases, alpha masks, sampled RGBA and opaque XRGB images, retained textures and
synchronous frame leases. Import
`wattle_render` from the root dependency (or build the child directly).
The child owns its own version, tests and source audit; the root forwards
its exact module and composes its gates. No SDL, font or window dependency
is required by this child. The existing `wattle` module remains available until the
consumer migration is qualified.

## Bounded image decoding

[`wattle-image/`](wattle-image/README.md) is the independent image package.
It uses the operator-selected pinned STB 2.30 snapshot through a narrow
private C translation unit, explicit Zig ownership and caller limits.
Qualified static PNG, 8-bit Huffman JPEG, uncompressed BMP and raw/RLE
TGA, binary PGM/PPM and static first-frame GIF return tight straight RGBA8,
with explicit in-place XRGB matte normalization; other formats await
their individual gates. There is no
dependency on the image package in renderer or UI. Root forwards the
exact child module and composes its gates. Import `wattle_image` only when
the application needs decoding.

## Optional icons

The `wattle_icons` sibling module in `wattle-ui` exposes curated
Lucide masks and original-color Devicon marks. Select an explicit
compile-time catalog; borrow exact physical raster variants or prepare
ordinary renderer textures. No runtime SVG, font or image-decoder
dependency. See [the UI icon contract and usage](wattle-ui/README.md#optional-curated-icons)
and [asset notices](wattle-ui/assets/icons/NOTICE.md).

## Native UI

The independent [`wattle-ui/`](wattle-ui/README.md) package consumes that
exact renderer module. It exports the renderer's Canvas and geometry
types, a density-specific Painter using retained Alpha8 masks and the
unchanged pinned Howl Text engine, RowLayout, Menu and TextField. The caller
owns renderer, frame, state, input, resource budgets and presentation.
FreeType and HarfBuzz remain the existing native font dependencies; no SDL
or new C glue is required by native UI.

```zig
const wattle = b.dependency("wattle", .{ .target = target, .optimize = optimize });
app.addImport("wattle_render", wattle.module("wattle_render"));
app.addImport("wattle_ui", wattle.module("wattle_ui"));
```

The child can also be built directly within the complete distribution.
Root forwards the same module objects and composes each child-owned
test/check/audit gate. The Noto Sans asset resides once in wattle-ui; the
legacy reference uses the same font and Howl Text dependency.

## Native-only distribution selection

Native consumers can pass `.@"legacy-reference" = false` to the Wattle root
dependency. This retains the exact native UI, render, optional icon and
image module identities and native test graph, without requesting the
vendored SDL dependency, exporting the legacy `wattle` module or creating
the SDL comparison targets. For a standalone native-only gate use
`zig build check -Dlegacy-reference=false`. The default remains true
for existing reference consumers and the comparative benchmark commands.
This is a build selection, not a runtime renderer fallback.

## Renderer benchmark

The root build owns the comparative renderer benchmark. On a native Linux
host, with Python 3 and taskset:

```sh
zig build bench-build -Doptimize=ReleaseFast -Dcpu=native
zig build bench -Doptimize=ReleaseFast -Dcpu=native
```

The benchmark builds separate LLVM executables from the same native and
pinned SDL module graph, using the requested optimization and CPU target.
The normal test/check steps never run timing workloads. The benchmark source
is included in the ordinary formatting and owned-source audit. Neither the
native renderer nor the production UI acquires a dependency on the sampler.

The default evidence directory is a fresh `zig-out/bench/run-*`. Use
`-Dbench-out=/path/to/new-directory` to retain a named run; an existing
directory is rejected rather than overwritten. Options include
`-Dbench-repeats=5` (1..20), `-Dbench-cpu=N` and
`-Dbench-controller-cpu=N` (otherwise chosen from allowed affinity).
`-Dbench-baseline=/path/to/native-bench` adds a frozen native executable
using the same workload protocol, with exact native frame equality required.
The run saves all exact executable copies in `bin/` for future comparison.

The 720x520 synthetic workloads cover solid fills, retained alpha glyph masks,
scaled straight-RGBA images, and density-matched 15x25 glyph masks in a
576x416 logical viewport (1.25x scale, fractional pen positions). They exclude
shaping, decoding and actual window presentation. Use
`-Dbench-workloads=core` when comparing with an older three-workload baseline,
or `-Dbench-workloads=fractional` for the fractional case alone. The
default `synthetic` selects the original four cases. A supplied baseline
must support every selected workload. Timing uses process CPU and monotonic wall clocks, in
interleaved fresh processes. Separate memory runs retain cold, ready, warm,
post-render, released and idle observations, sampled active peaks, Linux
RSS/PSS/private/shared/anonymous/file/shmem/virtual/swap/page-table facts and
Zig-owned allocation accounting. SDL internal allocation counts may be
unavailable. Output includes `identity.json`, `raw.json`, `summary.json`,
frame captures and stderr; a complete identity is written only after the
run and any requested native pixel comparison pass. CPU results are not an
automatic pass/fail performance threshold. No physical display is opened.

The separate real-image workload uses the CC0 photographs in
[`bench/fixtures/`](bench/fixtures/README.md):

```sh
zig build bench -Doptimize=ReleaseFast -Dcpu=native -Dbench-workloads=wallpaper
```

It measures a 3840x2560 photograph cropped to 3840x2160 and reduced to
1920x1080, and a 1920x1280 photograph cropped to 1920x1080 and enlarged to
3840x2160. The controller verifies compressed fixture hashes and uses
ImageMagick only in this optional preparation step, outside both benchmark
processes and timed intervals. It retains exact native-endian decoded XRGB
inputs with hashes and preparation metadata. Both implementations receive
those same bytes. The native path uses borrowed PixelView/Target; the SDL
reference uses temporary surface views and SDL_BlitSurfaceScaled, as
Wayspot does. Neither benchmark includes window presentation or the
product's actual decoder. `-Dbench-workloads=all` selects all six cases.
The ordinary build and synthetic benchmark do not require ImageMagick.
Run identity schema v2 records per-workload extents and wallpaper inputs.

The independent shaped-text UI benchmark uses the same measurement
protocol and separate executable pair, so the renderer-only native
benchmark remains font/SDL/libc-independent:

```sh
zig build bench -Doptimize=ReleaseFast -Dcpu=native -Dbench-workloads=ui
```

It paints the same header, search preedit, fourteen menu rows and wrapped
footer at 1x and 1.25x. It measures warm shaped text and drawing together,
with separate cold/ready/warm/post/released snapshots. Exact native
glyph payload is recorded; SDL internal payload/count unavailable (-1).
No actual application discovery, decoder, Wayland or input cost is included.
`all` still means all six renderer workloads, not the separately linked UI
suite. Native-vs-legacy pixels can differ from the chosen raster contract;
geometry equivalence is tested separately.

## Provenance and licenses

The initial UI source and embedded Noto Sans asset come from Wayspot at
`7b16355`. MIT copyright and redistribution terms are preserved in `LICENSE`.
SDL's source and notices are in `vendor/sdl`, Howl Text's source and notices
in `vendor/howl-text`, and the font license in `wattle-ui/assets/fonts/LICENSE`.
Vendor snapshots retain the previously accepted source; update deliberately
against exact upstream revisions and real consumer qualification.
