# Drawing benchmarks

Run from the renderer package or distribution root on Linux. Measures
CPU drawing, not decoding, input or window presentation. The distribution
can also select the isolated Zoo UI scene.

```sh
zig build drawing-bench-build -Dpackages=render -Doptimize=ReleaseFast -Dcpu=native
zig build drawing-bench -Dpackages=render -Doptimize=ReleaseFast -Dcpu=native
```

Omit `-Dpackages=render` when building from the renderer directory.

## Workloads

| `-Ddrawing-bench-workloads` | Work |
| --- | --- |
| `core` | 720x520 solid, glyph and sampled image drawing |
| `fractional` | Density-matched glyph masks, 576x416 logical at 1.25x |
| `synthetic` (default) | Core and fractional |
| `wallpaper` | Real-image 3840x2160 to 1920x1080 reduction and reverse enlargement |
| `all` | All six renderer workloads |

Wallpaper uses the [frozen CC0 inputs](fixtures/README.md); ImageMagick
prepares exact XRGB bytes outside timed intervals. All executables receive
the same prepared input. The renderer executable stays font/libc-independent. For the independent
UI scene see Zoo in the full distribution.

## Measurement

- `-Ddrawing-bench-out=PATH`: fresh evidence directory (default
  `zig-out/bench/render/run-*`). Existing directories are refused.
- `-Ddrawing-bench-repeats=N`: 1..20, default 5.
- `-Ddrawing-bench-cpu=N`, `-Ddrawing-bench-controller-cpu=N`: explicit
  affinity, otherwise choose from the allowed CPUs.
- `-Ddrawing-bench-baseline=PATH`: same Wattle workload protocol, exact
  pixel equality required. `-Ddrawing-bench-reference=PATH`: independent
  reference, pixel differences reported. Both may be supplied together.

The native Zig controller uses the shared qualification utilities in the
distribution or bundled `utils/` directory in a standalone renderer archive.
Its process-mod and cli-mod identities are pinned build-only inputs. Ordinary
builds do not execute measurements. Timing alone is not an acceptance threshold.

Historical isolated SDL comparisons use the frozen executable or source
commit `066be72db300a734c5b0a9a45d787634b81f9143`. The actual
[Zoo competition](../../zoo/README.md#sdl-reference-competition) additionally
provides opt-in current system SDL software and Vulkan reference lanes.
Neither is a production renderer backend.


## Vulkan sampling comparison

From the distribution root:

    zig build vulkan-bench -Drenderer-backends=vulkan_raster -Dpackages=render -Doptimize=ReleaseFast

The child owns this step; use `-Dbackends=vulkan_raster` and omit the package selector there.
With `-Drenderer-backends=all`, the same step compares CPU, raster and
compute. The built executables are wattle-sampled-cpu, wattle-sampled-vulkan
and (when selected) wattle-sampled-vulkan-compute. The three-lane run
requires both Vulkan captures to match CPU exactly.
The measurement controller accepts --workloads opaque, linear, rgba, mask,
mixed, mapped, ordered or composite for focused runs.
`vulkan-bench-build` builds the selected executables without measuring.
The Vulkan step also accepts the drawing benchmark output and CPU affinity options.
The same 320x180 XRGB texture is scaled to 720x520 and 3840x2160, either
retained or fully updated every frame. All selected lanes use identical input
generation, clears and nearest/bilinear sampling. RGBA cases exercise
alpha-aware bilinear with opacity 211. Alpha8 cases draw 64 or 1024
tinted masks respectively, including overlapping writes. Mixed workloads
retain a 320x180 RGBA stream, a 32x32 XRGB sprite and 192 8x12 alpha8
textures, updating the stream and drawing 64 or 1024 additional samples
per frame. Mapped workloads use the same resource population and draw
dose through a near-1.25x viewport with nonintegral destinations and
letterbox offsets. Ordered workloads insert 8 or 128 solid fills into
the mapped list, overlapping preceding and following samples. All selected lanes
reserve their command storage at setup. Command generation and coordinate
table preparation are inside timed work. Three timing repetitions with
rotating lane order and separate memory trials require byte-identical
final captures. Vulkan times
include its exact fence waits and, in the update workload, a separate upload
submission. Readback is outside timed work. No display or GPU-timestamp claim.

Driver heap cost is visible in host process samples; actual Vulkan target,
texture and transfer allocation sizes are reported separately in stderr.
The shared sampler also reports main-task scheduler-runtime boundary deltas,
not a second estimate of whole-process CPU time.
