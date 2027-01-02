# Wattle Zoo

A finite, deterministic application using Wattle's public package APIs.
It owns scene state, seeded workload generation and pacing, not rendering,
windowing, media decoding or platform implementations.

Build the executable from the distribution root:

    zig build zoo-build -Doptimize=ReleaseFast

Run an offscreen workload or an explicitly selected live Wayland window:

    zig-out/bin/wattle-zoo --frames 120 --dose 256 --seed 7
    zig-out/bin/wattle-zoo --live --frames 120 --dose 256 --seed 7

On Windows x86_64 build the same CPU scene and the native ownership proof:

    zig build zoo-build zoo-win32-test-build -Dtarget=x86_64-windows-gnu -Dtext-bundled=true -Doptimize=ReleaseSafe

Execute `wattle-zoo-win32-ownership.exe` and `wattle-zoo-win32.exe --private`
on Windows. The proofs create a new noninteractive window station (requires
administrator membership), validate actual HWND resize and readback, stale
frame/owner and allocation bounds, Unicode clipboard transfer, ordered native
keyboard/pointer/character messages, managed IME occurrence and queue
exhaustion, focus retirement and close requests. They retire all private resources. `wattle-zoo-win32.exe --visible`
shows the same scene for up to five seconds and compares the actual client
DC with the CPU buffer; run only on an explicitly admitted desktop. No
clipboard operation takes place in visible mode. `--input` opens the same
canary for up to 45 seconds and admits only an operator interaction proof:
click, type `Wattle42`, press Right Arrow, move the pointer and scroll.
It records matching text length, event counts and capture boundaries without
recording arbitrary typed text. No desktop input is injected.

`--ime` opens a separate one-minute manual composition proof with the Windows
Yu Gothic font. Enable Japanese Microsoft IME, focus the window, use
Ctrl+Caps Lock for Hiragana, type `a`, pause at あ, then press Enter.
It draws the test preedit and caret, reads native candidate geometry,
and records the test transaction and exact single あ commit. Run only
on an explicitly admitted desktop and type only the test text.

With the Windows D3D12 renderer selected, the distribution test graph also
builds `wattle-zoo-d3d12`. Its hardware proofs
(`-Drenderer-backends=d3d12 -Dd3d12-tests=true -Dtext-bundled=true`)
run the real Wattle UI glyph painter through independently submitted
targets, revoke the glyph cache during recording and compare complete
frames against CPU text output. The full seeded scene uses the same decoded
sprite, generated stream, text and editing field across target replacement
and increasing sprite doses. Build the exact executable with
`zig build zoo-d3d12-test-build` using the same target and options.
The proof uses the established Windows Text LLVM/LLD linker exception.

With Win32 Window and full Image/UI also selected,
`zig build zoo-d3d12-presentation-build` builds the hidden presentation
test and the `wattle-zoo-win32-d3d12` canary. It exercises the actual
external HWND lease, full Zoo pixels, two independent flip chains and
physical resize, with zero window-owned DIB bytes. The hidden test runs
with `-Dd3d12-tests=true` in a logged-in Windows session. The executable
accepts `--hidden` or an explicitly authorized `--visible` run. Visible
mode requests square compositor corners for the canary's full rectangular
pixel comparison, presents the finite scene without taking keyboard focus,
compares the displayed client rectangle in memory and closes both windows.

The matched Win32 race is built by `zig build zoo-win32-race-build`
with D3D12, full UI/Image and Win32 selected. The two optimized executables
are `wattle-zoo-win32-cpu-race` and `wattle-zoo-win32-d3d12-race`.
Their `verify` action emits deterministic per-frame XRGB identities at
doses 0, 64, 1024 and 4096 outside measured work. The `race` action
measures warm idle, refresh-paced and uncapped dose curves, one/two/four
window lifecycle and repeated physical resize. `--seconds` admits an
active interval of 1–10 seconds per dose. Both use actual visible Window
owners; the second window stays visible and the other two remain hidden
after one initial draw. The D3D12 lane shares its painter and sprite and
uses two stream textures with exact per-stream completion before update.
Normal timed draws contain no readback.

Typed RACE JSON receipts include QPC wall and frame-service latency,
process CPU time, accepted submissions, missed pace slots, busy retries
and renderer-owned allocation bytes. The clocks and submitted counts do
not claim per-window scanout timing. `--observe` emits an acknowledged
snapshot marker and waits on one bounded, PID-scoped Win32 event (name
provided in the receipt), allowing an external sampler to observe working
set, private working set, GPU memory and compositor state between trials.
The timed interval excludes snapshot waiting and serialization.
The separate `render-only` action warms each dose and measures the same
scene on owned targets with no window presentation. Its D3D12 receipt
includes host time spent on stream reuse, preparation, recording and
submission, and waits for completed GPU work before timing closes.
`idle-probe --seconds 30` distinguishes process CPU from caller-thread
CPU through a bounded idle observation, an explicit DWM flush and one
interval-zero flip. These diagnostics retain their own timing receipts.

The initial scene combines a decoded static sprite, a changing 320x180
RGBA raster, retained texture updates, fractional sprite placement, opacity,
nearest/bilinear filtering, text shaping, glyph textures and a text-field
composition display. Raster frames are synthetic: no video codec, audio,
media clock or game engine is implied. Live IME is exercised by the separate
`--ime` proof.

`--frames` accepts 1..3600, `--dose` accepts 0..4096 sprites per frame,
`--seed` accepts u32, and `--width` / `--height` accept 96..4096.
The default is 60 frames, 64 sprites, seed 7, 720x520. Live drawing is
paced by compositor frame callbacks and actual buffer availability. It
does not claim a configured FPS or presentation timestamps. A JSON
receipt on stderr identifies the final completed raster. Actual pixels
and presentation are measured independently by the qualification host.

The ordinary live host uses Zig-wire Wayland CPU presentation when
that Window module is selected; otherwise the same executable is
headless-only and rejects live options. The explicit libwayland CPU
live executable is built when that transport is selected. Neither
silently substitutes a transport. Headless scene builds need render,
UI and image, not Window. Hardware renderer proofs are separately
selected with `-Dvulkan-tests=true`.
The opt-in private
Vulkan raster and compute lanes use the same scene and UI painter offscreen,
with explicit target extent, completion and final diagnostic readback.
Those headless GPU executables reject `--live` and `--hold`. The separate
explicit WSI lane below presents actual GPU images. Ordinary root tests
run bounded headless scene and CLI proofs when all required packages are
selected. Building the library does not require a live compositor, video
libraries or Python.

## Clipboard Lab

A finite, interactive consumer of the exact Window, Platform, UI, Render
and Image modules. It requires an explicitly selected input-enabled
Window transport and the existing private fixture marker; unmarked or inherited desktop
authority refuses before opening a connection. No SDL, GPU or
clipboard-manager privilege is required.

```sh
zig build clipboard-lab-build -Dwindow-backends=wattle -Doptimize=ReleaseFast
python -B zoo/clipboard_live.py --binary zig-out/bin/wattle-clipboard-lab \
  --fixture-root /path/to/frozen-snowman \
  --fixture-manifest /path/to/four-file-fixture.sha256 \
  --scratch /path/to/short-owned-scratch --out /path/to/new-evidence
```

Select `-Dwindow-backends=libwayland` and use
`zig-out/bin/wattle-clipboard-lab-libwayland` for the C transport,
or build both with `-Dwindow-backends=all`. The same build also
produces `wattle-primary-lab` and `wattle-primary-lab-libwayland`.
All four executables use the exact same application and Platform
source. Run the controller with `--primary` and the matching primary
Lab executable to exercise primary selection; it uses independent
wl-copy/wl-paste primary requests and holds a distinct ordinary
clipboard sentinel throughout publication, replacement and clear.
The ordinary sentinel must remain byte-identical. The Lab retains
explicit button-driven actions; highlight-to-copy and middle-button
paste mapping belong to the eventual application, not Platform.

The controller owns a fresh private 1024x720 seat and uses the frozen
fixture's virtual input actor, ordinary independent wl-copy/wl-paste,
grim and Linux procfs. Exact input, window geometry, MIME inventory and
completed redraw receipts precede the next action. Actual core protocol
traces refuse data-control requests. The reference bytes are independent
of the application; verify all eleven outbound representations,
seven inbound representations (including 16 MiB), self-receive,
decoded PNG/JPEG previews, explicit selection refusal, replacement,
clear, idle/FD census and allocator retirement. Synthetic fixtures
are shared with the controlled wire suite. Captures and receipts
belong in the requested evidence directory, not tracked source.
No physical desktop or ordinary user clipboard is accessed.

For incoming copy-drop qualification, the ordinary Lab accepts
`--drop-mime MIME` after its private-seat option and before the lifetime.
This explicit synthetic-fixture policy chooses one exact MIME for the
whole test window, reads only after an accepted copy drop, hashes the
bytes and explicitly finishes. It is not an application-default policy.
The independent GTK4 source and WMIO private gesture controller in
`zoo/drag_live.py` run as the application child of a Fleet-owned headless
kwin-seat workload, with explicit binary, wmio executable, MIME and
evidence output arguments. The controller verifies actual source
performed/send/finished ordering, exact bytes, refusal without send,
private input/geometry, idle and retirement. It never uses the physical
seat or opens URI references. See kwin-seat's owner documentation for
provisioning; the older frozen Snowman clipboard fixture does not admit
drag start.

For outgoing copy-drag qualification, select the mutually exclusive
`--drag-mime text/uri-list` or `--drag-mime application/octet-stream`
Lab option and `--outgoing` on the same private controller. The first
button becomes an explicitly synthetic drag handle; the real delivered
left press initiates the source, with no icon or clipboard mutation.
The independent GTK target reads the selected representation through
EOF, verifies its own byte/hash oracle, then finishes copy. The source
must report confirmed finish and completed local sends. A separate
refusing target region must cancel without receive or finish.
Both directions use the same exact private-seat owner and capture
retirement receipts. These fixture policies are not defaults for
production applications.

For attended testing, the Lab also accepts `--kwin-seat [seconds]`
when launched inside the explicitly owned private kwin-seat workload.
The seat owner must provision the isolated runtime and D-Bus, verify
its live attachment, and pass its exact runtime as WATTLE_SIM_RUNTIME.
This option requires the private wayland-seat socket name instead of
the Snowman fixture's wayland-0. Both modes reject inherited socket
authority and require an absolute runtime equal to the explicit marker.
The marker is an admission check, not proof of compositor identity or
a security sandbox. No physical-session fallback or implicit socket
discovery is supported. The attended private KWin seat can host an
independent ordinary clipboard client alongside the Lab.

The Lab publishes a synthetic eleven-format bundle with either a tiny
binary blob or a 16 MiB binary stream. The caller's genuine matched
pointer press/release selects the intended action. Choose an exact MIME
row and then Read selected format; changes of offer or focus reset
that choice. A received stream is hashed incrementally, limited to
32 MiB, with explicit total/idle deadlines and cancellation.
No maximum-sized receive buffer is preallocated. Opaque binary is not
interpreted. Text previews are inert, printable and bounded to 512
captured bytes (160 displayed); HTML/RTF/SVG and URI references are
never executed or opened. PNG/JPEG preview decoding uses the Image
package with 4 MiB encoded and explicit decoded allocation limits.
The payload hash is independent of preview success.

The application owns one poll set covering the selected display, one
receive and up to eight send interests. Redraw occurs on state changes,
not an idle timer. Exit via Close lab or Escape; the default lifetime
is 300 seconds (optional single integer argument 1..900). Diagnostic
stdout records exact MIME hashes, counts, payload hashes and lifecycle
facts, not arbitrary payload bytes. Actual screenshot content is
synthetic test data. Tracker totals exclude foreign-library and kernel
allocations. A successful hash computation does not by itself certify
the received bytes; the live controller compares its independent oracle.

## Headless GLES

Build the same headless Zoo scene and exact CPU reference with
`zig build zoo-build -Drenderer-backends=gles -Doptimize=ReleaseFast`.
Select the caller's render node, an admitted modifier and the explicit
destination-read mechanism through `WATTLE_GLES_RENDER_NODE`,
`WATTLE_GLES_MODIFIER` and `WATTLE_GLES_READ` (see the Render contract).
Run the existing `wattle-zoo-measure` with `--binary` pointing to the
GLES executable and `--reference` to the CPU executable. The controller
requires byte-identical captures and records the same memory, idle and
timing phases for both.

## Private live WSI

Build the actual private WSI raster/compute canaries and matched
libwayland CPU caller, without changing a desktop or product pin:

```sh
zig build zoo-wsi-build -Drenderer-backends=all \
  -Dvulkan-wsi=true -Doptimize=ReleaseFast
zig-out/bin/wattle-zoo-live-measure --binary-dir zig-out/bin \
  --snowman /absolute/path/to/snowman --render-node /dev/dri/renderD128 \
  --out /path/to/new-evidence --dose 128 --dose 1024 --dose 4096 --repeats 3
```

The native controller uses Snowman’s foreground private-session contract
and verifies the private attachment. Every trial records the exact Snowman
and workload binary identities, launches one headless output with the
explicit render node, captures that output through the owning CLI and
retires the complete private session. Controller, compositor and client
use distinct admitted CPUs (defaults 0, 3 and 11; override with the
corresponding `--*-cpu` flags).

All three lanes use the same libwayland transport, scene, seed and
compositor callback pacing. Twelve warmup frames include initial
configure/resize. At the verified 1280x720 extent, time 120 frames
with no readback, validation or wire tracing; then draw one untimed
sentinel frame. Verify that independent CPU render, client and actual
compositor capture agree exactly. Record individual draw, publication
and subsequent callback-observation spans, process CPU/wall clocks,
warm/post process and compositor residency, one-second idle ticks,
logical WSI payload and explicit renderer allocation receipts. The
callback interval is not display latency, and client PSS is not GPU
VRAM. The CPU publication span covers buffer admission/commit and the
GPU publication span also covers acquire, on-GPU copy and presentation
fence retirement. The separate diagnostic fault/ABI studies must not
be mixed into the ordinary timing cohorts.

The WSI canaries also support the finite no-argument private lifecycle
proof (12 frames, actual initial resize, terminal callback abandon,
controlled stdin holds). These are qualification executables, not a
general public GPU surface API.

### Scoped placement for pixel checks

CPU `--live --hold` and the single-window WSI clients accept a private
Snowman workspace launch in addition to the marked named display.
Use the verified attachment's runtime for both `XDG_RUNTIME_DIR` and
`WATTLE_SIM_RUNTIME`. Request workspace control with `--no-outline` for
pixel comparisons: a visible control border changes the composed pixels.
After acceptance, use `snowman --session "$runtime/attachment.json" launch
workspace "$workspace" --agent "$agent" -- "$binary" ...`. The launcher
disables display fallback. The inherited stream must match the attachment
PID and the live private command socket's peer. This checks routing, not
identity against a hostile same-user process. Other fixtures still reject
inherited descriptors.

### Independent live surfaces

The same opt-in build produces `wattle-zoo-wsi-multi-raster` and
`wattle-zoo-wsi-multi-compute`. The maintained multi-surface controller
uses the exact frozen compositor fixture, three explicit scale-one
headless outputs and its existing private virtual-input actor; it never
addresses the physical session.

```sh
python -B zoo/live_multi.py --binary zig-out/bin/wattle-zoo-wsi-multi-compute \
  --cpu-reference zig-out/bin/wattle-zoo --mode shared --timing \
  --fixture-root /path/to/frozen-snowman \
  --fixture-manifest /path/to/four-file-fixture.sha256 \
  --scratch /path/to/short-owned-scratch --render-node /dev/dri/renderD128 \
  --out /path/to/new-evidence
```

Repeat with `--mode separate` for three independent devices in the same
process, on the same Wayland connection and with the same content.
Use the raster executable to compare that executor. The controller
freezes input binaries, records CPU affinities and fixture identity,
and rotates no policy behind the caller's back. Without `--timing`,
it enables Vulkan synchronization validation and per-role wire
lifetime census instead of treating those measurements as timings.

After each role's two mapping/settlement frames, two epochs render
120 primary frames and 15 occasional updates each; the idle role
never redraws. Independently resize the occasional output and recreate
its role. In shared mode this rebinds the same retained target with a
fresh presentation identity. Four checkpoints verify all three actual
displayed images against independent CPU and GPU captures. The timed
epochs exclude fixture control and diagnostic readback; record process
CPU/wall clocks, actual callback overlap observations, PSS, descriptor
count, explicit allocation bytes and logical WSI reservations. Sample
one-second held idle intervals separately. Host PSS is not VRAM and
frame callbacks are not scanout receipts. Same-process comparisons
account for shared driver state rather than multiplying per-process
measurements.

For WSI fault tests use `--mode shared` without `--timing`. Select a fault with `--fault` and supply the
matching diagnostic library with `--interposer`. The `cross_connection` case
runs without a library. [The controller](live_multi.py) validates the pair,
copies the supplied library and records its SHA-256 before launch. Keep these
runs separate from timings. The traced healthy proof checks per-surface attachment,
commit, buffer and explicit-sync timeline identity through numeric
Wayland object ID reuse. A cross-connection trace uses aggregate
counts because numeric proxy IDs are connection-local.

## Private live explicit DMA-BUF

Select the separate direct presentation graph and actual render node:

```sh
zig build zoo-dmabuf-build zoo-build -Drenderer-backends=all \
  -Dvulkan-dmabuf=true -Dwindow-dmabuf=true -Doptimize=ReleaseFast
python -B zoo/live_multi.py --binary zig-out/bin/wattle-zoo-dmabuf-multi-compute \
  --cpu-reference zig-out/bin/wattle-zoo --transport dmabuf --mode shared \
  --bridge timeline --modifier 0300000000606010 \
  --fixture-root /path/to/frozen-snowman \
  --fixture-manifest /path/to/four-file-fixture.sha256 \
  --scratch /path/to/short-owned-scratch --render-node /dev/dri/renderD128 \
  --out /path/to/new-evidence
```

Use an explicitly admitted modifier for the actual selected device;
the example is one qualified tiled NVIDIA modifier, not a default.
The transfer bridge is the compatibility selection. The timeline
bridge requires the actual point-FD kernel operations; refusal is
not a fallback. Use the raster or compute executable, shared or
separate owner and `--timing` for a matched uninstrumented cohort.
The same three-role workload, fixture and independent CPU/GPU/
compositor capture checks apply as above. The explicit path uses
the Zig wire transport, so import and release identity receipts
are not a libwayland debug-wire census. Diagnostic runs verify
release notifications, stale identities, retained target replacement
and independent resizing. The explicit disconnect mode shuts the
private connection down and waits for genuine releases; unresolved
releases are not treated as completion. The single-surface diagnostic
executables and their separately preserved fault interposer/controller
cover bounded recovery and actual resize. They are not public
application hosts.

## Measurement

From the distribution root:

    zig build zoo-bench -Doptimize=ReleaseFast
    zig build zoo-build -Doptimize=ReleaseFast
    zig-out/bin/wattle-zoo-measure --binary zig-out/bin/wattle-zoo --dose 0 --dose 16 --dose 64 --dose 256 --dose 1024 --dose 4096 --frames 60 --repeats 3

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

    zig build zoo-build -Drenderer-backends=vulkan_raster -Doptimize=ReleaseFast
    zig build zoo-vulkan-bench -Drenderer-backends=vulkan_raster -Doptimize=ReleaseFast
    zig-out/bin/wattle-zoo-measure --binary zig-out/bin/wattle-zoo --reference zig-out/bin/wattle-zoo-vulkan --width 3840 --height 2160 --frames 20 --dose 0 --dose 64 --dose 1024 --dose 4096 --repeats 3

The comparison requires byte-identical final captures and records both
frozen executable identities. Vulkan timing includes command recording,
coordinate preparation, texture upload and fence completion, excluding
the diagnostic readback. GPU host-target pages need not be resident during
timing; host PSS is not total GPU memory. GPU trials record explicit image,
texture, transfer, export and import allocation bytes before readback in
their bounded stderr receipt. The sprite and text workloads
and their input generation are shared, not two renderer-specific scenes.

The raster executable accepts `--async` to overlap CPU generation of the
next raster with the previous GPU submission. Texture upload and new
recording still wait for the exact previous completion. The explicit
compute Zoo is built with:

    zig build zoo-build -Drenderer-backends=all -Doptimize=ReleaseFast
    zig build zoo-vulkan-compute-bench -Drenderer-backends=all -Doptimize=ReleaseFast

`wattle-zoo-vulkan-compute --async` additionally overlaps host command
admission and tile preparation, then stages the stream upload and dispatch
together. Both keep the final fence in warmup and measured work, before
idle or diagnostic capture. Compare explicit policies with
`--native-async`, `--baseline-async` and `--reference-async` on their
corresponding benchmark lanes. For example:

    zig-out/bin/wattle-zoo-measure --binary zig-out/bin/wattle-zoo-vulkan --reference zig-out/bin/wattle-zoo-vulkan --reference-async --dose 0 --dose 64 --dose 1024 --dose 4096 --frames 100 --repeats 5

No extra frame in flight, frame skipping, presentation or automatic
selection is implied. The CPU executable refuses --async.


The explicit headless resize workloads replace the target every frame,
without recreating the GPU device or static textures:

    zig-out/bin/wattle-zoo-measure --binary zig-out/bin/wattle-zoo --reference zig-out/bin/wattle-zoo-vulkan --resize --width 3840 --height 2160 --frames 20 --dose 0 --dose 64 --dose 1024 --dose 4096 --repeats 3
    zig-out/bin/wattle-zoo-measure --binary zig-out/bin/wattle-zoo --reference zig-out/bin/wattle-zoo-vulkan --resize-letterbox --width 3840 --height 2160 --frames 20 --dose 0 --dose 64 --dose 1024 --dose 4096 --repeats 3

`--resize` alternates half and full extents, deliberately rebuilding the
density-specific glyph cache. `--resize-letterbox` reduces half the
letterbox space on alternate frames, preserving exact viewport density
and warm glyphs; it refuses extents without a valid smaller letterbox.
Both Vulkan lanes explicitly reserve 128 KiB for batched cold glyph
initialization in the fixed Zoo scene. They also reserve a 1 MiB shared
texture-memory arena, based on the measured fixed-scene requirements.
Both require even frame counts and full sides >=192, and finish at the
full extent for the independent capture. The GPU Zoo grows transfer storage
to admitted work on demand. The compute Zoo reserves the corresponding
tile work for its initially admitted full extent. The time includes
target replacement and any cold glyph uploads; this is not a claim
about compositor resize behavior. Async resize retires the previous
submission explicitly before changing the target. No live GPU surface
is implied.

The private GPU test graph also runs a three-target scene: the ordinary
animated Zoo, an occasional panel and a once-drawn idle panel share one
owner, sprite and real painter. It checks independent parked-target resize
and retirement, exact CPU panel pixels including padding, retained primary
content across switches, idle image preservation, glyph reuse and fixed
execution reservation. Cadence is application policy; the renderer admits
no additional flight or implicit redraw.

The earlier isolated UI scene (without Window or image decoding) remains
available from the distribution:

    zig build drawing-bench -Dpackages=ui -Ddrawing-bench-workloads=ui -Doptimize=ReleaseFast


## SDL reference competition

SDL is development-only. The opt-in Zoo graph uses the installed SDL3
headers and shared library (3.4.0 or newer, matching compile/runtime
version); it does not restore vendored SDL, SDL_ttf, public renderer
selection, window integration or a fallback. Build CPU, raster and SDL
lanes (select `-Drenderer-backends=all` for the compute lane):

    zig build zoo-build zoo-sdl-build -Drenderer-backends=vulkan_raster -Dsdl-bench=true -Doptimize=ReleaseFast

Run the fixed-target five-lane competition, including a previously frozen
Wattle Vulkan executable:

    zig build zoo-competition -Drenderer-backends=vulkan_raster -Dsdl-bench=true -Doptimize=ReleaseFast -Dzoo-bench-baseline=/path/to/previous-vulkan-executable

For explicit extents and doses:

    zig-out/bin/wattle-zoo-measure --binary zig-out/bin/wattle-zoo-vulkan --baseline /path/to/previous-vulkan-executable --reference zig-out/bin/wattle-zoo --sdl-vulkan zig-out/bin/wattle-zoo-sdl-vulkan --sdl-software zig-out/bin/wattle-zoo-sdl-software --width 3840 --height 2160 --dose 0 --dose 64 --dose 1024 --dose 4096 --frames 20 --repeats 3

The baseline and CPU reference are exact-raster gates. SDL references
must be repeatable within each lane, but their filtering, geometry
rasterization and blending do not implement Wattle's exact Q16,
alpha-aware, single-rounding contract. Report differing RGB pixels,
maximum/mean channel error and unused-byte differences separately; do not
declare SDL output equivalent or relax Wattle's correctness gate to win
a timing comparison. Only the unused XRGB byte is normalized at SDL
diagnostic capture, outside timing. Same image decode, raster generator,
sprite sequence, shared geometry/clip and actual UI painter; alpha8
coverage expands once to white RGBA at SDL upload and the video texture
uses SDL's streaming lock/copy/unlock. SDL filter/alpha/tint states
and scissor clipping are retained, not a second Wattle rasterizer.

SDL software owns an offscreen surface. SDL Vulkan explicitly requests a
hardware Vulkan GPU device and offscreen video driver, creates an offscreen
SDL GPU renderer and render-target texture, and completes each frame using
SDL_RenderPresent followed by SDL_WaitForGPUIdle. No window, compositor,
vsync, implicit driver fallback or diagnostic readback in timed work.
The device-wide idle call is the public SDL completion boundary, not a
swapchain or asynchronous throughput benchmark. SDL waits have no
caller deadline; the existing external child-process deadline bounds the
diagnostic. SDL lanes currently refuse resize, live and async flags.
No SDL dependency is linked into CPU/Vulkan Wattle executables or public
packages. Ordinary checks do not acquire SDL; explicit -Dsdl-bench=true
adds reference tests. Both reference executables report exact SDL
version/revision, renderer identity and hardware device where applicable.
The controller freezes executable identities, records the resolved SDL
library path/hash before and after measurement, rotates multi-lane trial
order, and retains raw captures and process/allocator receipts.
Host PSS is not total device memory; tracked Zig counters exclude SDL and
driver heaps. Keep the prior accepted Wattle Vulkan binary for each
subsequent competition and retain failures and losses as evidence.

## Private capture

The existing Window simulator controller supplies the isolated,
hash-verified compositor fixture. The opt-in `--hold` flag requires
its explicit private environment marker and refuses inherited sockets.
It holds the completed image for independent capture until stdin is ready
or a bounded deadline expires. It is not an interactive application mode.

    python -B zoo/proof.py --binary zig-out/bin/wattle-zoo --out /path/to/fresh/evidence

Use the frozen fixture environment described in
[Window qualification](../wattle-window/simulation/README.md#frozen-simulator-fixture).
The current native session requires a qualified private output-placement
contract before this mixed-density witness can use that launcher.
The proof compares final headless pixels with the live buffer receipt
and an independent compositor capture, then verifies idle and role
retirement. The controller is not part of the executable.
