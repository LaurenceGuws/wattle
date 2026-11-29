# Drawing benchmarks

Run from the distribution root on Linux (Python 3, taskset). Measures CPU
drawing and UI composition, not decoding, input or window presentation.

```sh
zig build drawing-bench-build -Dpackages=render -Doptimize=ReleaseFast -Dcpu=native
zig build drawing-bench -Dpackages=render -Doptimize=ReleaseFast -Dcpu=native
zig build drawing-bench -Dpackages=ui -Doptimize=ReleaseFast -Dcpu=native -Ddrawing-bench-workloads=ui
```

## Workloads

| `-Ddrawing-bench-workloads` | Work |
| --- | --- |
| `core` | 720x520 solid, glyph and sampled image drawing |
| `fractional` | Density-matched glyph masks, 576x416 logical at 1.25x |
| `synthetic` (default) | Core and fractional |
| `wallpaper` | Real-image 3840x2160 to 1920x1080 reduction and reverse enlargement |
| `all` | All six renderer workloads |
| `ui` | Shaped text, search preedit, fourteen menu rows and footer at 1x/1.25x |

Wallpaper uses the [frozen CC0 inputs](fixtures/README.md); ImageMagick
prepares exact XRGB bytes outside timed intervals. All executables receive
the same prepared input. UI has a separate executable and requires the UI
selection; the renderer executable stays font/libc-independent.

## Measurement

- `-Ddrawing-bench-out=PATH`: fresh evidence directory (default
  `zig-out/bench/drawing/run-*`). Existing directories are refused.
- `-Ddrawing-bench-repeats=N`: 1..20, default 5.
- `-Ddrawing-bench-cpu=N`, `-Ddrawing-bench-controller-cpu=N`: explicit
  affinity, otherwise choose from the allowed CPUs.
- `-Ddrawing-bench-baseline=PATH`: same native workload protocol, exact
  pixel equality required. `-Ddrawing-bench-reference=PATH`: independent
  reference, pixel differences reported. Both may be supplied together.

The controller freezes executable identities, alternates fresh process
order and measures process CPU/monotonic wall time. Separate memory runs
record cold, ready, active peak, warm, post, released and idle state,
RSS/PSS/private/shared/anonymous/file/shmem/virtual/swap/page tables and
Zig allocation accounting. The external allocation field remains in the
historical benchmark protocol; native reports unavailable (-1).

Evidence: `identity.json`, `raw.json`, `summary.json`, exact binaries,
inputs, frame captures and stderr. Completion requires every selected run
and requested exact native comparison to pass. Timing alone is not an
acceptance threshold. Normal builds do not execute the benchmark.

Historical SDL comparisons use the frozen executable or source commit
`066be72db300a734c5b0a9a45d787634b81f9143`, not an active SDL backend.
