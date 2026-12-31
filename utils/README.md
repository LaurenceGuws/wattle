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

The harness uses the pinned debug-mod for requested allocation tracking,
Linux process accounting, clocks, statistical summaries, file identity,
executable snapshots, typed JSON and RGB capture checks. Its allocation
counters track requested Zig bytes; driver heaps and mapped storage have
separate observations. `child_receipts.zig` drives deadline-bounded
process-mod child streams. `affinity.zig` owns benchmark CPU placement.
`measurement.zig` owns the drawing workload lifecycle and comparison
policy. The Window transport and live Zoo controllers use
`snowman_session.zig` for foreground private sessions and verified attachments.
The Zoo dose curve measures SDL reference lanes independently.
The remaining frozen Window simulation and live Zoo callers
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
samples and RSS high-water marks still apply. Opt in to user-mode main-thread
PMU observations with `-Ddrawing-bench-hardware-counters=true`. Raw timing
trials include per-event counts and enabled/running times across the run
command through timing receipt; scaled counts are available when scheduled.
Unavailable hardware events retain the kernel reason. Memory trials use
the ordinary sampling protocol. For a separate native draw-call timeline,
enable `-Ddrawing-bench-frame-trace=true` on the drawing benchmark. The
controller requests one additional trace trial per workload after ordinary
timing and memory results. Each retains up to 4096 pairs of monotonic
timestamps in an exact-sized buffer. The controller exports Perfetto
trace-event JSON after retiring the child and checks its final pixel identity
against the ordinary result. The timeline covers each draw call; final
completion and capture remain measured by the existing workload protocol.
 The Linux scheduler main-task runtime, where available, is sampled at
lifecycle boundaries as an independent cross-check, not whole-process CPU
time. No per-frame latency percentile or actual presentation latency is
implied by average frame time.

Evidence is emitted into fresh output directories, never into maintained
source. Live fixtures require explicit isolation. Python and Linux procfs
are development tools, not runtime or cross-platform library dependencies.
