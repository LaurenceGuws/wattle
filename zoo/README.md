# Wattle Zoo

A finite, deterministic application using Wattle's public package APIs.
It owns scene state, seeded workload generation and pacing, not rendering,
windowing, media decoding or platform implementations.

Build the executable from the distribution root:

    zig build zoo-build -Doptimize=ReleaseFast

Run an offscreen workload or an explicitly selected live Wayland window:

    zig-out/bin/wattle-zoo --frames 120 --dose 256 --seed 7
    zig-out/bin/wattle-zoo --live --frames 120 --dose 256 --seed 7

The initial scene combines a decoded static sprite, a changing 320x180
RGBA raster, retained texture updates, fractional sprite placement, opacity,
nearest/bilinear filtering, text shaping, glyph textures and a text-field
composition display. Raster frames are synthetic: no video codec, audio,
media clock, game engine or actual interactive IME is implied.

`--frames` accepts 1..3600, `--dose` accepts 0..4096 sprites per frame,
`--seed` accepts u32, and `--width` / `--height` accept 96..4096.
The default is 60 frames, 64 sprites, seed 7, 720x520. Live drawing is
paced by compositor frame callbacks and actual buffer availability. It
does not claim a configured FPS or presentation timestamps. A JSON
receipt on stderr identifies the final completed raster. Actual pixels
and presentation are measured independently by the qualification host.

The live host is native Wayland CPU presentation. The opt-in private
Vulkan lane uses the same scene and UI painter offscreen, with explicit
target extent, completion and final diagnostic readback. The
ordinary headless GPU lane allocates host pixels only for its final capture. It
rejects --live and --hold; it is not GPU presentation. Other GPU and OS
backends will consume the same workload as they become qualified; there
is no hidden fallback. Ordinary root tests run bounded headless scene
and CLI proofs when all required packages are selected. Building the
library does not require a live compositor, video libraries or Python.

## Measurement

From the distribution root:

    zig build zoo-bench -Doptimize=ReleaseFast
    zig build zoo-build -Doptimize=ReleaseFast
    python -B zoo/benchmark.py --binary zig-out/bin/wattle-zoo --doses 0 16 64 256 1024 4096 --frames 60 --repeats 3

The shared lifecycle controller uses the ordinary headless scene with
`--measure`, ten warmup frames and identical seeded measured frames.
Supply `--out` for a fresh evidence directory (default zig-out/bench/zoo),
`--width`, `--height`, `--seed`, `--cpu` and `--controller-cpu` to select
conditions, or `--baseline` for matched frozen executable comparison.
The root build also accepts `-Dzoo-bench-out`, `-Dzoo-bench-frames` and
`-Dzoo-bench-repeats`. This is headless scene cost, not compositor or
presented-frame timing.


For actual CPU/Vulkan comparisons, build both lanes with the explicit
hardware qualification gate:

    zig build zoo-build -Dvulkan-tests=true -Doptimize=ReleaseFast
    zig build zoo-vulkan-bench -Dvulkan-tests=true -Doptimize=ReleaseFast
    python -B zoo/benchmark.py --binary zig-out/bin/wattle-zoo --reference zig-out/bin/wattle-zoo-vulkan --width 3840 --height 2160 --frames 20 --doses 0 64 1024 4096 --repeats 3

The comparison requires byte-identical final captures and records both
frozen executable identities. Vulkan timing includes command recording,
coordinate preparation, texture upload and fence completion, excluding
the diagnostic readback. GPU host-target pages need not be resident during
timing; host PSS is not total GPU memory. The sprite and text workloads
and their input generation are shared, not two renderer-specific scenes.

The GPU executable also accepts `--async`. This overlaps CPU generation
of the next raster with the previous frame's GPU submission. Texture
upload and new recording still wait for the exact previous completion.
The last fence is included in warmup and measured work, before idle or
diagnostic capture. Compare the same executable under both policies:

    python -B zoo/benchmark.py --binary zig-out/bin/wattle-zoo-vulkan --reference zig-out/bin/wattle-zoo-vulkan --reference-async --doses 0 64 1024 4096 --frames 100 --repeats 5

No extra frame in flight, frame skipping, presentation or automatic
selection is implied. The CPU executable refuses --async.


The explicit headless resize workloads replace the target every frame,
without recreating the GPU device or static textures:

    python -B zoo/benchmark.py --binary zig-out/bin/wattle-zoo --reference zig-out/bin/wattle-zoo-vulkan --resize --width 3840 --height 2160 --frames 20 --doses 0 64 1024 4096 --repeats 3
    python -B zoo/benchmark.py --binary zig-out/bin/wattle-zoo --reference zig-out/bin/wattle-zoo-vulkan --resize-letterbox --width 3840 --height 2160 --frames 20 --doses 0 64 1024 4096 --repeats 3

`--resize` alternates half and full extents, deliberately rebuilding the
density-specific glyph cache. `--resize-letterbox` reduces half the
letterbox space on alternate frames, preserving exact viewport density
and warm glyphs. It refuses extents without a valid smaller letterbox.
Both require even frame counts and full sides >=192, and finish at the
full extent for the independent capture. The GPU Zoo reserves transfer
capacity for its initially admitted full extent. The time includes
target replacement and any cold glyph uploads; this is not a claim
about compositor resize behavior. Async resize retires the previous
submission explicitly before changing the target. No live GPU surface
or multi-target execution is implied.

The earlier isolated UI scene (without Window or image decoding) remains
available from the distribution:

    zig build drawing-bench -Dpackages=ui -Ddrawing-bench-workloads=ui -Doptimize=ReleaseFast

## Private capture

The existing Window simulator controller supplies the isolated,
hash-verified compositor fixture. The opt-in `--hold` flag requires
its explicit private environment marker and refuses inherited sockets.
It holds the completed image for independent capture until stdin is ready
or a bounded deadline expires. It is not an interactive application mode.

    python -B zoo/proof.py --binary zig-out/bin/wattle-zoo --out /path/to/fresh/evidence

Use the fixture environment described in
[Window qualification](../wattle-window/simulation/README.md).
The proof compares final headless pixels with the live buffer receipt
and an independent compositor capture, then verifies idle and role
retirement. The controller is not part of the executable.
