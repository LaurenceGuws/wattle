# Wattle

Wattle is a modular graphical application foundation written in Zig.
It owns the reusable mechanisms required by graphical applications,
favouring Zig implementations, explicit resource ownership, bounded
execution and narrow foreign interfaces.

Its scope is driven by application requirements, and its implementations
are qualified against the strongest relevant alternatives in correctness,
performance and overall efficiency.

Rendering, image, Unicode, text, UI, windowing and platform capabilities are
independently selectable packages in one repository. Howl and Wayspot are
consumers, not scope limits. Applications retain their state, consent,
editing and scheduling policy; Wattle is not a resident or application
framework. SDL replacement is a consumer milestone, not a feature-parity
obligation. SDL remains a comparison reference where capabilities overlap.

## Packages

| Package | Responsibility | Dependencies |
| --- | --- | --- |
| [wattle-render](wattle-render/README.md) | Drawing, geometry and render resources | Zig standard library |
| [wattle-image](wattle-image/README.md) | Bounded static raster decoding | Pinned private STB |
| [wattle-unicode](wattle-unicode/README.md) | Unicode 17 grapheme boundaries, bidi and script properties | Zig standard library |
| [wattle-text](wattle-text/README.md) | Font ownership, shaping, glyph rasterization and bounded visual line layout | FreeType/HarfBuzz; Unicode for layout |
| [wattle-ui](wattle-ui/README.md) | Editing, text presentation, controls and optional icons | Render, Text (editing alone: Zig standard library) |
| [wattle-window](wattle-window/README.md) | Window lifecycle, presentation and input | Linux: pinned Wayland inputs, optional XKB/libwayland; Windows: Win32 |
| [wattle-platform](wattle-platform/README.md) | Clipboard and data transfer mechanisms | Linux: Zig and selected Window API; Windows: Win32 |

On Linux, Platform owns bounded clipboard pipe transfers and focused ordinary
and primary selection receive/source publication on either explicitly
selected transport. Independent channel identities and one shared
selection implementation are qualified by controlled and live consumers.
Incoming and outgoing copy-only pointer drag/drop reuse the ordinary
device, bounded read/send jobs and immutable source ownership.
Linux Window optionally owns serial-free attention hints and explicit
input-authorized XDG activation requests; compositor policy remains
independent. Move/ask, touch drags and drag icons remain open.
CPU drawing and presentation are implemented; GPU
rendering and presentation are not implied by the public exports. The
private GPU, driver WSI and explicit DMA-BUF qualification graphs are
explicit opt-in Zoo paths.

Windows x86_64 selects the Win32 CPU Window (ordered keyboard, pointer,
committed characters and managed IME input) and Unicode-text Clipboard
modules. They use the compiler's SDK declarations and OS DLLs; their runtime
requires no C library. Select the pinned bundled font libraries on Windows
with `-Dtext-bundled=true`.
The shared Zoo scene qualifies actual Win32 presentation and resize. The
private D3D12 raster module admits independent targets, rounded coverage,
retained textures with exact alpha compositing, preservation of owned images
and direct DXGI flip-discard presentation. Select it with
`-Drenderer-backends=d3d12`; see the Render package contract.

## Build

Use the compiler pinned in `.zigversion` and zig-audit (schema 2, ruleset 3).
Each package owns its build requirements and complete `test`, `audit`, and
`check` gates. The root composes the selected packages; the default selects
all and runs `check` in ReleaseSafe. Tests do not require a running compositor.

```sh
zig build
zig build test
zig build sim
zig build check -Doptimize=ReleaseFast
zig build check -Dpackages=render
zig build test -Dpackages=window -Dwindow-backends=wattle -Dwindow-input=false
```

`zig build sim` builds the private Window simulator (`zig-out/bin/wattle-sim`);
it does not start a compositor or use the desktop. See the
[simulation contract](wattle-window/simulation/README.md) for the explicit
private fixture and transport matrix.

Repeat `-Dpackages=NAME` for multiple selections. UI includes its exact
Text and renderer unless explicitly selected with `-Dui-editor-only=true`. That
selection exports the dependency-free `wattle_ui_editor` module without
configuring the UI font or presentation graph. Optional
`-Dui-grapheme-editor=true` adds grapheme editing and display-only
composition without fonts. Rendering and window transport selections are independent.
Render defaults to `-Drenderer-backends=cpu`; opt into the private
Vulkan modules with `vulkan_raster` or `all`. Hardware proofs are separately
selected by `-Dvulkan-tests=true`. The renderer's private WSI and export
features (`-Dvulkan-wsi`, `-Dvulkan-dmabuf`) are distinct from the
window's transport capabilities (`-Dwindow-dmabuf`). See the owning
package contracts for admission. Select the independent Linux
EGL/GLES renderer with `-Drenderer-backends=gles`; its explicit hardware
proofs use `-Dgles-tests=true`. CPU-only Render fetches no external
packages. Unicode is independent through `-Dpackages=unicode` or its
standalone child archive, with no font or foreign-library dependency.
Its bidi and script modules are independently selectable with
`-Dunicode-bidi=false` and `-Dunicode-scripts=false`.
Text may be selected independently with
`-Dpackages=text`, with `-Dtext-bundled=true` to build its pinned
dependencies. Text includes the optional bounded segment layout and
its exact Unicode module; use `-Dtext-line-layout=false` for only the
low-level font shaping and rasterization. Select full visual-line layout with
`-Dtext-visual-layout=true`; this also selects bidi and script properties.
The default full distribution qualifies visual layout. Neither Text nor plain Render depends on UI or Window. Use `zig build --help` for current options.

## Consume

Pin an immutable distribution commit and Zig content hash (see
[release operations](RELEASES.md)). Select only the modules needed:

```zig
const wattle = b.dependency("wattle", .{
    .target = target,
    .optimize = optimize,
    .packages = @as([]const []const u8, &.{ "ui", "image", "window" }),
    .@"window-backends" = .wattle,
});
app.addImport("wattle_render", wattle.module("wattle_render"));
app.addImport("wattle_ui", wattle.module("wattle_ui"));
app.addImport("wattle_image", wattle.module("wattle_image"));
app.addImport("wattle_window", wattle.module("wattle_window"));
```

Read the selected package README for its API and ownership contract.

## Development and operations

- [AGENTS.md](AGENTS.md): engineering and repository conventions.
- [Wattle Zoo](zoo/README.md): deterministic cross-package graphical workloads.
- [Renderer benchmark](wattle-render/bench/README.md): isolated drawing measurements.
- [Qualification utilities](utils/README.md): shared measurement and simulation conventions.
- [Window simulation and transport benchmark](wattle-window/simulation/README.md): private compositor qualification.
- [RELEASES.md](RELEASES.md): source preparation, release identities and product pinning.
- [decisionlog.md](decisionlog.md): immutable historical operator decisions.

MIT source; preserve [LICENSE](LICENSE) and the applicable child/vendor asset
notices. Package manifests and source-local provenance identify exact inputs.
