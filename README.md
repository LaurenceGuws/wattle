# Wattle

Wattle gives applications their visual vocabulary.

A native Zig 0.17 application foundation, extracted from actual Wayspot
rendering and windowing requirements. Wattle is one project and source
distribution, not a process, compositor, desktop shell, or retained widget
framework. Renderer, UI, image decoding and windowing have independently
versioned package roots. The distribution root forwards their exact modules
and composes their selected gates. Native platform integration, beginning
with clipboard ownership for Howl, is planned but not implemented. New
runtime implementation belongs in the child that owns it.

- `Canvas`: borrowed local coordinates and inherited clipping over one renderer.
- `Painter`: bounded UTF-8 shaping, wrapping and renderer-local glyph textures.
- `RowLayout`: shared row and hit geometry, with an optional trailing paint gap.
- `Menu`: concrete navigation and drawing, returning candidate row indices.
- `TextField`: committed and preedit presentation, including logical caret geometry.

The application owns data, editing, input routing, invalidation, and
presentation policy. The drawing children allocate no window buffers or
retained command lists. A caller may independently select wattle-window to
own bounded Wayland connection, surface and buffer lifetimes. Renderer-only
applications do not open displays or acquire window dependencies.

## Build

Requires pinned Zig 0.17.0. The current qualified window host is Linux;
render-only needs only Zig's standard library. UI requires FreeType and
HarfBuzz, window input requires XKB, and the optional libwayland transport
requires Wayland client development libraries. Normal builds launch no
compositor, simulator or benchmark. The default test/check graph includes
all maintained child packages. Select a subset with repeated `-Dpackages`:

```sh
zig build test
zig build check # also requires zig-audit
zig build check -Dpackages=render
zig build test -Dpackages=window -Dwindow-backends=native -Dwindow-input=false
zig build window-sim -Dpackages=window -Dwindow-backends=all
```

Selection names are `render`, `image`, `ui`, `window`. UI includes its exact
renderer module; no duplicated renderer identity. `-Drenderer-backends`
and `-Dwindow-backends` are independent. Child roots may be built directly.
Consumers pass an exact immutable distribution dependency, explicitly
choosing packages and backend options when configuring it:

```zig
const wattle = b.dependency("wattle", .{
    .target = target,
    .optimize = optimize,
    .packages = @as([]const []const u8, &.{ "ui", "image", "window" }),
    .@"window-backends" = .native,
});
app.addImport("wattle_render", wattle.module("wattle_render"));
app.addImport("wattle_ui", wattle.module("wattle_ui"));
app.addImport("wattle_window", wattle.module("wattle_window_native"));
```

```zig
const render = @import("wattle_render");
const ui = @import("wattle_ui");

// renderer, target and resource budgets are caller-owned.
const painter = try ui.Painter.init(allocator, renderer, .{ .font_size = 16 });
defer painter.deinit();
const frame = try renderer.begin(target, null);
errdefer frame.abort() catch |err| std.log.err("frame abort: {t}", .{err});
const panel = try (try frame.canvas()).child(.{ .x = 8, .y = 8, .width = 704, .height = 30 });
try panel.fill(.{ .red = 29, .green = 33, .blue = 43 });
try painter.draw(panel, "Wattle", .{ .red = 235, .green = 235, .blue = 240 }, 12, 5);
try frame.end();
```

The caller creates a `Painter` for its renderer and density, destroys it
before the renderer, and controls frame completion and submission. Current concrete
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
is required by this child.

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

The child can also be built directly within the complete distribution.
Root forwards the same module objects and composes each child-owned
test/check/audit gate. The Noto Sans asset resides once in wattle-ui.

## Native windowing

[`wattle-window/`](wattle-window/README.md) owns Linux Wayland transport,
XDG/layer roles, mutable and immutable CPU presentation, optional input,
cursor and IME. Native Zig and libwayland are independent selectable
transports on separate connections. The child owns actual private
simulator and benchmark gates. The root forwards its exact selected
modules and test/audit/check steps. CPU-only exports exclude XKB; native-only
exports exclude libwayland-client. GPU presentation and standard Vulkan
WSI remain separate unqualified future scope.

The imported source preserves its qualified vendor and protocol notices.
It derives from the sealed native-rendering local source checkpoint
`84fd87e25c33a471ea931ecc87e4f6aec1b79e90`; that history is provenance, not a
second maintained repository. Future implementation checkpoints belong in
this repository.

## Renderer benchmark

The root build owns the comparative renderer benchmark. On a native Linux
host, with Python 3 and taskset:

```sh
zig build bench-build -Doptimize=ReleaseFast -Dcpu=native
zig build bench -Doptimize=ReleaseFast -Dcpu=native
```

The benchmark builds one native LLVM executable with the requested
optimization and CPU target. It can measure alone or compare explicitly
supplied frozen executables using the same workload protocol.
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
`-Dbench-reference=/path/to/reference-bench` adds a frozen comparison
executable without requiring identical pixels. Historical SDL results can
be reproduced from commit `066be72db300a734c5b0a9a45d787634b81f9143`
or measured using its frozen executable; no SDL source or module remains
in the current build. Both comparison options may be supplied together.
The run saves exact executable copies in `bin/` for future comparison.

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
Zig-owned allocation accounting. The external allocator counter is kept
in the finite wire protocol for historical executable compatibility;
native reports it unavailable (-1). Output includes `identity.json`, `raw.json`, `summary.json`,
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
ImageMagick only in this optional preparation step, outside benchmark
processes and timed intervals. It retains exact native-endian decoded XRGB
inputs with hashes and preparation metadata. Every selected executable
receives those same bytes. The native path uses borrowed PixelView/Target.
These workloads do not include window presentation or the product's
actual decoder. `-Dbench-workloads=all` selects all six cases.
The ordinary build and synthetic benchmark do not require ImageMagick.
Run identity schema v3 records per-workload extents and wallpaper inputs.

The independent shaped-text UI benchmark uses the same measurement
protocol with a separate native UI executable, so the renderer-only
benchmark remains font/libc-independent:

```sh
zig build bench -Doptimize=ReleaseFast -Dcpu=native -Dbench-workloads=ui
```

It paints the same header, search preedit, fourteen menu rows and wrapped
footer at 1x and 1.25x. It measures warm shaped text and drawing together,
with separate cold/ready/warm/post/released snapshots. Exact native
glyph payload is recorded.
No actual application discovery, decoder, Wayland or input cost is included.
`all` still means all six renderer workloads, not the separately linked UI
suite. External references can differ from the chosen raster contract;
the native baseline option requires exact frame equality.

## Provenance and licenses

The initial UI source and embedded Noto Sans asset come from Wayspot at
`7b16355`. MIT copyright and redistribution terms are preserved in `LICENSE`.
Howl Text's source and notices are in `vendor/howl-text`, the font license
in `wattle-ui/assets/fonts/LICENSE`, and decoder and icon provenance in
their owning packages. Historical operator decisions are recorded in
[decisionlog.md](decisionlog.md).
Vendor snapshots retain the previously accepted source; update deliberately
against exact upstream revisions and real consumer qualification.

## Releases

See [release operations](RELEASES.md) for independent package tags,
source archive preparation and exact downstream pin qualification.
