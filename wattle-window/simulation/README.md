# Window qualification utilities

The simulator and transport benchmark are finite callers of the public
window API. No production module imports these utilities.

## Build

From `wattle-window/`, select `wattle`, `libwayland` and `all` in separate
builds for the complete matrix:

```sh
zig build sim -Dbackends=all -Doptimize=ReleaseFast
zig build sim -Dbackends=all -Dinput=false -Doptimize=ReleaseFast
zig build bench-build -Dbackends=all -Dinput=false -Doptimize=ReleaseFast
```

From the distribution root the equivalent opt-in steps are
`sim` and `window-bench-build`, with `-Dpackages=window`,
`-Dwindow-backends` and `-Dwindow-input`. The ordinary `test` graph already
includes socket caller tests, not the live simulator or benchmark.

Binaries: `zig-out/bin/wattle-sim` (combined), `wattle-sim-native`,
`wattle-sim-libwayland`
(with `-cpu` for input-disabled builds), and
`wattle-window-bench-{native,libwayland}`. Dedicated simulators take a
scenario; the combined simulator first selects a transport, or `mixed`
for two independent connections in one domain. Scenarios: `topology`,
`immutable`, `input` (optional `compose`), `cursor` (`prefer_shape` or
`shm`), `ime`, `activation`, and opt-in `popup`.

## Popup replay on current Snowman

Use Linux with Python 3.11+, bubblewrap, a writable user runtime directory
and an explicit render node. Set `STAGE` to a private absolute staging
prefix. In Snowman run `zig build -Dxwayland=true --prefix "$STAGE" test:cli-stage`;
in snowman-fixtures run `zig build wayland -Doptimize=ReleaseSafe` and set
`ACTOR` to the absolute path of its `zig-out/bin/snowman-fixture-wayland`.
From `wattle-window/`:

```sh
zig build sim -Dbackends=all -Doptimize=ReleaseFast
for backend in native libwayland; do
  python3 -B simulation/controller/popup_live.py \
    --binary zig-out/bin/wattle-sim --backend "$backend" \
    --snowman-stage "$STAGE" --actor "$ACTOR" --render-node "$RENDER_NODE" \
    --out "$STAGE/popup-$backend" || exit 1
done
```

Use fresh output paths. The test-only server supplies two heads and virtual
input on seat0. Both clicks land inside the popup: the first repositions it
from 96×48 to 120×64, the second tells the client to destroy it. The 160×32
parent must survive. This is not click-away dismissal. The controller checks
actual captured pixels and client events, not compositor decision signals.
It records executable identities before launch and writes `popup.json` only
after a clean exit. A failed current run never falls back to the frozen host.

## Frozen simulator fixture

The historical suite and the independent popup reference retain the frozen fixture below.
Their actual virtual input, output-replug and decision receipts require
that compositor contract. The current foreground native Snowman session
qualifies the independent transport benchmark and does not admit those
retired private capability flags. Preserve the historical proofs until
the current compositor has equivalent qualified capabilities.

Use only an explicit frozen Snowman fixture (compositor, CLI, actor,
wlroots library, exact manifest). The controller owns isolated environment
and processes; never use a physical session or inherited `WAYLAND_SOCKET`.
The private marker is a guard, not a sandbox. Requirements: Python,
grim, taskset, Linux procfs, and foot for immutable fullscreen occlusion.
NumPy is needed by the topology, immutable and cursor controllers;
the mixed and IME witnesses compare exact RGB bytes using only Python's standard library.
The qualified affinity layout uses CPUs 3 (server), 4 (controller/actor),
5 (client). Scratch must be owned and short enough for Unix socket paths.

```sh
python simulation/controller/suite.py \
  --binary-dir zig-out/bin \
  --fixture-root /path/to/frozen-fixtures \
  --fixture-manifest /path/to/fixture-hashes.sha256 \
  --scratch /path/to/short-owned-scratch \
  --out /path/to/new-evidence \
  --profile full
```

`full`: topology, immutable, input with compose, cursor shape, cursor
SHM, IME and independent provider feedback (using the IME scenario) in
both transports and dedicated/combined selections (28 runs), plus mixed.
Activation and popup are separate witnesses. `cpu`: topology, immutable and mixed
on CPU-only builds. `immutable`: four CPU-only immutable lanes.
`ime-ab --repeats 3`: three balanced pairs per selection with exact editor
receipts. The controller owns independent raster/editor oracles. Immutable
covers repeated replacement while fullscreen-occluded, reveal, density,
output retirement/replug and exact backing/FD retirement.

To rerun only the input-enabled popup witness, from `wattle-window/`
use the same frozen fixture identities and an unused evidence directory:

```sh
WATTLE_SIM_FIXTURE_ROOT=/path/to/frozen-fixtures \
WATTLE_SIM_FIXTURE_MANIFEST=/path/to/fixture-hashes.sha256 \
WATTLE_SIM_SCRATCH=/path/to/short-owned-scratch \
PYTHONDONTWRITEBYTECODE=1 \
python simulation/controller/popup_live.py \
  --binary zig-out/bin/wattle-sim \
  --backend native \
  --out /path/to/new-evidence
```

For the combined binary select `native` or `libwayland` explicitly;
for a dedicated binary omit `--backend`. The popup witness checks
actual popup pixels and pointer clicks before and after reposition, then
checks that only the popup disappears. The individual controllers in
`simulation/controller/` accept the same fixture environment; the
`SCENARIOS` table in `suite.py` records each suite case's controller
and additional arguments for an exact rerun.

The shared reactor services one display or a Zig/libwayland pair,
alongside unrelated readiness and absolute deadlines. Retire every C preparation before unrelated work;
no general multi-C claim. Socket tests cover interrupted waits, timeout,
peer closure and resource retirement. These transport scenarios are diagnostic consumers, not proof of a
migrated C application. The separate single-output, explicit render-node
GPU fixture is used by the [Zoo live WSI benchmark](../../zoo/README.md#private-live-wsi).

## Activation witness

The input-enabled combined simulator also supports
`activation`. Run `simulation/controller/activation_live.py` with
the same explicit fixture environment, `--binary`, `--backend`
and a fresh `--out`. It maps two actual windows, focuses the origin
with private pointer input, verifies a serial-free attention submission
without focus change, then supplies a genuine held pointer press.
Both the client's keyboard-focus delivery and the frozen Snowman
compositor's grant diagnostics must confirm the target focus.
The serial-free denial is intentional compositor policy, not a
visible urgency indication. Allocation, idle and retirement receipts
are retained. This separate scenario requires the frozen activation
policy; it is not silently added to the older suite's 29-run profile.

## Transport benchmark

Build the matched CPU binaries and native controller with `bench-build`.
The controller launches the supplied Snowman executable through its current
foreground `session run` command, verifies the private attachment through
`--session`, and retires the private session before completing the receipt.
It records the exact compositor executable, configuration and workload hashes.

```sh
zig-out/bin/wattle-window-measure \
  --binary-dir zig-out/bin \
  --snowman /absolute/path/to/snowman \
  --render-node /dev/dri/renderD128 \
  --out /path/to/new-evidence \
  --repeats 7
```

Repeat `--scenario NAME` to select a subset of the five workloads. The default
logical CPU assignment is controller 4, compositor 3 and client 5; override
with `--controller-cpu`, `--compositor-cpu` and `--cpu` as needed.

Five workloads: 2000 single syncs; 400 batches of 64 syncs; 400 batches
of 64 region lifetimes; 300 batches of 24 SHM pool/buffer lifetimes with
FD duplication or the same work with FD moves. Each region/FD batch ends
in sync. Moves include equal caller-side CLOEXEC duplication and verify
consumed slots; duplicate preserves the original marker FD. Both lanes use
identical generated requests and caller policy, with discovery, 20 warmup
batches, timed work and teardown separated. Measures per-unit CPU and wall
cost, not display/frame latency or pure syscall cost.

`--instrument perf|strace` is a separate run; counters include startup,
warmup, teardown and taskset (user-mode counters omit kernel instructions).
Wrapper PIDs are not sampled as client memory. `--idle` checks one second of
post-work idle. Preserve raw receipts and exact identities; trace timings
are not the uninstrumented benchmark.
