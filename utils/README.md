# Qualification utilities

One development-only harness for renderer benchmarks, Window simulation and
Zoo. No production package imports it. The renderer owns isolated draw
workloads, Window owns wire/lifetime scenarios, Zoo owns application scenes.
Standalone render and window archives contain the exact committed utilities.

## Calibration

TigerBeetle's TigerStyle and VOPR (local dev_references revision 0aeb30656)
inform the following rules:

- Exercise the actual library, not a simulator-only implementation.
  Seed finite workloads and preserve parameters, binary identities, exact
  inputs and failed receipts so a failure can be replayed.
- Bound work, queues, allocations, waits and resource lifetimes. Inject
  failures at owned boundaries; test positive and negative space. An
  expected rejection is not an assertion failure.
- Independent checkers observe pixels, protocol state and retirement.
  A deterministic input sequence is not deterministic GPU, kernel or
  compositor scheduling. Model those nondeterministic boundaries for
  replay where practical; keep real-system evidence separate.
- Keep correctness and timed measurement separate. ReleaseSafe exercises
  assertions; ReleaseFast is a measured implementation, not a safety proof.

## Measurement

`harness.zig` supplies explicit caller-selected allocator tracking,
monotonic/process CPU clocks and bounded-work receipt I/O. Its counters
track requested Zig allocations, not driver heaps or mapped storage.
The Zig renderer controller uses `child_receipts.zig` for deadline-bounded
process-mod child streams, `proc_sample.zig` for Linux /proc observations
and `evidence.zig` for typed evidence, file identities and executable
snapshots. `measurement.zig` owns the drawing workload lifecycle and pixel
comparison. The native Window transport benchmark also uses the shared process and
evidence helpers and `snowman_session.zig`, which owns the foreground private
session and verified attachment. The native Zoo dose-curve benchmark reuses the same lifecycle and measures
SDL reference lanes independently. The native live Zoo WSI benchmark uses
the same private Snowman session owner and `ppm.zig` for independent capture
verification. The remaining frozen Window simulation and live Zoo callers
use `controller.py` until their native lifecycle migration.
Controllers may add domain-specific checkers.

The drawing lifecycle is cold, ready, warm, measured work, post, released.
It separates timing repetitions from active-memory and idle samples.
Any workload finish hook drains pending work before warm and post receipts;
the final timed completion is included in the measured interval. Final
raster capture is outside timed work. Reports retain binary identities,
workload parameters, raw samples, min/median/max and pixel hashes; comparison
is valid only for equivalent work. Exact Wattle gates remain distinct from
explicit foreign-reference pixel differences. Multi-lane Zoo runs rotate
competitor order and preserve the shared-library identity of SDL lanes.
PSS/USS/RSS are host memory, not GPU
allocation totals. Short runs can have no periodic active sample; boundary
samples and RSS high-water marks still apply. The Linux scheduler main-task runtime, where available, is sampled at
lifecycle boundaries as an independent cross-check, not whole-process CPU
time. No per-frame latency percentile or actual presentation latency is
implied by average frame time.

Evidence is emitted into fresh output directories, never into maintained
source. Live fixtures require explicit isolation. Python and Linux procfs
are development tools, not runtime or cross-platform library dependencies.
