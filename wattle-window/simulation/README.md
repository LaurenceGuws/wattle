# Wattle Window simulated caller

Development and qualification only. One caller and scenario implementation,
compiled against the actual public package exports. No runtime application
policy, compositor process or simulator dependency in the window API. The
normal package build does not build or run the simulator. No host install.

## Build and select

```sh
zig build sim -Dbackends=native -Doptimize=ReleaseFast
zig build sim -Dbackends=libwayland -Doptimize=ReleaseFast
zig build sim -Dbackends=all -Doptimize=ReleaseFast
zig build sim-test -Dbackends=all -Doptimize=ReleaseSafe
```

The executable names in `zig-out/bin` are `wattle-window-sim-native`,
`wattle-window-sim-libwayland`, and `wattle-window-sim-all`. Set
`-Dinput=false` for the corresponding `-cpu` builds. These exclude the
XKB-enabled scenarios and modules. The combined build requires an explicit
`native` or `libwayland` argument before the scenario; its `mixed` scenario
intentionally opens two distinct connections in one domain. Dedicated builds
accept the scenario directly. No fallback or live transport switch. Scenario
names: `topology`, `immutable`, `input` (optional `compose`), `cursor` (required
`prefer_shape` or `shm`), `ime`. `mixed` is combined-only.

The executable uses a finite controller protocol on stdin/stdout; it is not
an interactive desktop application. Do not launch it in a physical session.
The private-runtime marker is a caller guard, not a security sandbox. The
controller supplies an isolated environment and owns its private processes.
Inherited WAYLAND_SOCKET is explicitly refused by this simulator, independent
of the library's actual inherited-socket contract.

## Actual private fixture

Use the package-owned `simulation/controller/suite.py` with explicit paths to the
qualified Snowman fixture root, its exact SHA-256 manifest, a short existing
owned scratch directory and a fresh evidence directory. The current suite
uses the frozen Snowman fixture interface (compositor/CLI/actor and its exact
wlroots shared library); no executable discovery from the host or fallback.
Requires Python with NumPy, grim, taskset and Linux procfs. The current
qualified affinity layout uses CPUs 3 (server), 4 (provider/controller actor)
and 5 (client); do not claim portability to a different affinity layout
without adapting and qualifying it. Scratch sockets must fit Unix path limits.

```sh
python simulation/controller/suite.py \
  --binary-dir zig-out/bin \
  --fixture-root /path/to/frozen-fixtures \
  --fixture-manifest /path/to/fixture-hashes.sha256 \
  --scratch /path/to/short-owned-scratch \
  --out /path/to/new-evidence \
  --profile full
```

`full` runs all seven scenarios per backend in dedicated and combined builds
(28 runs), plus mixed. `cpu` selects the CPU-only builds and topology, immutable
and mixed scenarios. `immutable` selects just the four CPU-only immutable
lanes (dedicated and combined). The immutable fixture also requires `foot`
for an independent actual fullscreen occluder. `ime-ab --repeats 3` runs three balanced pairs per dedicated and
combined selection, with separate raw CPU/PSS observations and exact
semantic receipts. Individual scenario controllers remain callable with
explicit fixture environment and fresh output paths. No new transport
microbenchmark is claimed by the IME A/B profile.

The independent controller owns expected UTF-8 editor state and deterministic
raster/semantic assertions. Simulator paint is deliberately simple and uses
borrowed windows, not production Wattle UI. The shared caller reactor services
one display or native+C mixed ownership, a separate readiness descriptor and
absolute deadlines, dispatching pending facts before preparing reads. Every
valid C preparation retires before unrelated caller work; do not extend it
into a general multi-C reactor without a new lifecycle qualification. The
socket tests use actual unrelated pipe and timerfd readiness, actual EINTR
(on qualified x86_64), deadline and peer closure. Existing package socket
tests independently cover detailed transport backpressure and FD contracts.

This is a diagnostic consumer, not evidence of adoption by a proper
libwayland application or of standard Vulkan WSI. Immutable wallpaper,
GPU presentation and additional caller patterns remain separately gated.

## Matched transport benchmark

`zig build bench-build -Dinput=false -Doptimize=ReleaseFast` builds the selected
CPU transport benchmark executables, `wattle-window-bench-native` and
`wattle-window-bench-libwayland` (both when `-Dbackends=all`). They use the
same generated request API, ordered callback oracle, limits and explicit
readiness loop, without drawing, XKB, application editor or surface work.
Only the backend module selection differs. The caller's private-session
admission guard is shared with the simulator. No normal-build dependency
or default execution.

```sh
python simulation/controller/bench.py \
  --binary-dir zig-out/bin \
  --fixture-root /path/to/frozen-fixtures \
  --fixture-manifest /path/to/fixture-hashes.sha256 \
  --scratch /path/to/short-owned-scratch \
  --out /path/to/new-evidence \
  --repeats 7
```

Five fixed workloads: 2000 single syncs, 400 batches of 64 syncs, 400
batches of 64 region create/add/destroy operations, 300 batches of 24
SHM pool/buffer lifetimes with duplicated descriptors, and the same SHM
work with moved descriptors. Each region/FD batch ends in a real sync.
Both FD modes use the same live source memfd; move includes identical
caller-side CLOEXEC duplication into an exclusively owned slot before
transfer, and checks each slot was consumed. Duplicate verifies the
original marker remains live. This measures the current equivalent
ownership API, not the historical borrowed-until-flush native API.
The workload measures per-unit CPU and wall cost, not per-system-call
latency or display/frame performance. Verify counts before accepting
measurements, retain raw per-stage process memory and descriptor facts.
Separate discovery, warmup (20 batches), measured work and teardown.

Use `--instrument perf` or `--instrument strace` in distinct evidence
runs. Counter scope includes client startup/warmup/teardown and taskset;
user-mode hardware counts do not measure kernel instructions. Instrumented
wrapper PIDs are not sampled as client memory. `--idle` separately checks
one second of post-work blocking idle. Neither trace timing nor controller
observation is the uninstrumented benchmark result. The fixture validates
exact artifacts and uses the same fixed CPU placement as the live suite.

The immutable scenario uses the shared CPU discovery and reactor, but separate
immutable role/FD ownership. It checks repeated replacement behind an actual
fullscreen application, reveal, physical density/mode change, output disable
/enable and physical replug, exact survivor identity and final descriptor/
allocation retirement. No retained client backing or mutable mappings.
This is diagnostic caller coverage on both transports, not a proper migrated
libwayland application. The socket oracle retains the independent proof of
held server descriptors and compound failure boundaries.
