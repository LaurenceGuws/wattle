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
- `-Ddrawing-bench-baseline=PATH`: same native workload protocol, exact
  pixel equality required. `-Ddrawing-bench-reference=PATH`: independent
  reference, pixel differences reported. Both may be supplied together.

Use the shared qualification utilities in the distribution or bundled
`utils/` directory in a standalone renderer archive. Ordinary builds do
not execute measurements. Timing alone is not an acceptance threshold.

Historical SDL comparisons use the frozen executable or source commit
`066be72db300a734c5b0a9a45d787634b81f9143`, not an active SDL backend.
