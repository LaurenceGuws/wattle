# Wattle

A native Zig application foundation: independently selectable rendering,
image, UI, windowing and future platform capabilities. One repository,
independently versioned packages. Applications own their state and policy;
Wattle provides mechanisms, not a resident or desktop framework.

## Packages

| Package | Responsibility | Dependencies |
| --- | --- | --- |
| [wattle-render](wattle-render/README.md) | Drawing, geometry and render resources | Zig standard library |
| [wattle-image](wattle-image/README.md) | Bounded static raster decoding | Pinned private STB |
| [wattle-ui](wattle-ui/README.md) | Text, widgets and optional icons | Render, pinned Howl Text |
| [wattle-window](wattle-window/README.md) | Wayland connections, presentation and input | Pinned protocol inputs; optional XKB and libwayland |

Platform integration starts with clipboard ownership for Howl. It is planned,
not a shipped package. CPU drawing and presentation are implemented; GPU
rendering and presentation are not implied by the current exports.

## Build

Use the compiler pinned in `.zigversion` and zig-audit (schema 2, ruleset 3).
Each package owns its build requirements and complete `test`, `audit`, and
`check` gates. The root composes the selected packages; the default selects
all and runs `check` in ReleaseSafe. Tests do not require a running compositor.

```sh
zig build check
zig build check -Doptimize=ReleaseFast
zig build check -Dpackages=render
zig build test -Dpackages=window -Dwindow-backends=native -Dwindow-input=false
```

Repeat `-Dpackages=NAME` for multiple selections. UI includes its exact
renderer. Rendering and window transport selections are independent. Use
`zig build --help` for current options. A renderer-only build fetches no external packages.

## Consume

Pin an immutable distribution commit and Zig content hash (see
[release operations](RELEASES.md)). Select only the modules needed:

```zig
const wattle = b.dependency("wattle", .{
    .target = target,
    .optimize = optimize,
    .packages = @as([]const []const u8, &.{ "ui", "image", "window" }),
    .@"window-backends" = .native,
});
app.addImport("wattle_render", wattle.module("wattle_render"));
app.addImport("wattle_ui", wattle.module("wattle_ui"));
app.addImport("wattle_image", wattle.module("wattle_image"));
app.addImport("wattle_window", wattle.module("wattle_window_native"));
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
