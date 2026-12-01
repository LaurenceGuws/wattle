# Wattle Platform

Caller-driven graphical application integration mechanisms. Linux
clipboard pipe mechanics are independent of Window, rendering, text
and foreign libraries. Ordinary focused clipboard receive specializes
on the caller's exact selected Window API; no package-local connection
or seat is created. Source publication and other integrations are
not yet admitted.

## Transfer contract

Use the `transfer.Receiver` and `transfer.Sender` concrete owners.
They allocate no Zig heap storage and retain no copied payload.
A receiver creates a CLOEXEC pipe, sets only its read end nonblocking,
and transfers the blocking producer end to the caller. The caller
moves that descriptor into the protocol request or closes it.
A sender consumes an exclusively owned live write-only stream FIFO
descriptor, including on admission failure, and borrows its immutable
payload until retirement. Non-pipe, read-only, packet-mode and
asynchronous-notification descriptors are refused. Descriptor aliases
must not concurrently alter file status flags.

These are unique caller-owned values, not copyable ownership tokens:
do not copy a live transfer, overwrite its fields or retain its
borrowed readiness descriptor after cancellation/retirement. The
clipboard owner below supplies exact occurrence-scoped receive identities.

The caller provides absolute monotonic total deadline, sliding idle
duration and maximum bytes. A single service step performs at most
one nonblocking payload syscall, capped at 64 KiB. Progress refreshes
the idle limit but never the total limit; blocked/interrupted service
does not. The caller polls the borrowed interest and services its
deadline even without readiness. HUP can coexist with readable bytes:
drain through EOF. No worker, blocking poll, retry loop, hidden
scheduler or per-transfer maximum-sized buffer is created.

The receiver writes directly into a caller-owned destination chunk.
Accumulate or stream those bytes under caller policy. Success requires
EOF; reaching the exact size limit requires an extra one-byte probe
to distinguish EOF from oversized input, without delivering excess
bytes. Empty payloads are valid. Timeout, size refusal and I/O failure
retire the local FD; prior partial chunks are not successful complete
clipboard data. A nonempty transfer requires a nonempty destination
chunk (except the exact-limit probe). The sender preserves short-write
offset and closes after the final write, which proves only local pipe
delivery, not consumption by the peer.

Pipe writes have no MSG_NOSIGNAL. The sender temporarily blocks
maskable signals on the calling thread for the nonblocking write
sequence, checks pending SIGPIPE, consumes a newly generated signal
on EPIPE when none was pending, and restores the prior mask.
It never changes the process-wide signal disposition. The caller
serializes transfer service and must not asynchronously inject
SIGPIPE into the process or service thread during that sequence. Ordinary
closed peers are recoverable errors; an impossible signal-mask
restoration failure is terminal. Kernel pipe allocations and caller
payload buffers are outside the zero-Zig-heap transfer claim.

## Focused clipboard receive

`clipboard.Owner(window)` specializes on the input-enabled Zig-wire
Window module. Set `Display.Limits.clipboard = true` before opening
that Display. The selected core data-device manager must support v3.
Attach once discovery and selected-seat admission have completed.
The owner borrows the exact Window connection and seat occurrence;
Display destruction refuses a live borrow. No independent registry,
input serial, connection, worker or wait loop. Libwayland and CPU-only
Window reject clipboard admission until their relevant capabilities
are qualified.

```zig
const window = @import("wattle_window");
const platform = @import("wattle_platform");
const Clipboard = platform.clipboard.Owner(window);
// display is the already-discovered, clipboard-enabled Window Display.
const clip = try Clipboard.open(allocator, display, .{
    .readers = 2,
    .committed_bytes = 32 * 1024 * 1024,
});
```

A server-created data offer collects a complete MIME inventory before
the selection event publishes it. Each lazy offer allocation holds at
most 256 distinct names and 4096 bytes including terminators; at most
four offers live at once. Empty, embedded-NUL or excessive metadata
makes the whole inventory unavailable, not partially usable. The
caller can copy an inventory snapshot, with no implicit payload
receive. The owner allocates fixed job state once, admits one to eight
concurrent receivers, and checks the sum of their requested byte caps.
This is admission accounting, not actual kernel or payload memory.

Selection can precede keyboard enter. New reads require the exact
current eligible keyboard focus and selection occurrence. Leave/enter
invalidates old focus tickets, including same-surface re-entry.
Same-client focus moves do not necessarily send a new selection event;
the compositor is responsible for the core protocol's fresh selection
event on external focus acquisition. While unfocused the retained
offer cannot be used. Superseding or null selection destroys the
previous offer. A drag offer is explicitly refused, never published
as clipboard, and retired at leave/drop. No accepted drag operation
or primary-selection authority is implemented here.

After caller authorization, `receive` checks the exact offer and
offered MIME, available job capacity and byte cap, creates a bounded
pipe and moves its producer descriptor into the one queued request.
Atomic queue refusal closes both local pipe ends, with no job or
byte-cap commitment. The job has an exact device/slot/serial ID,
not a bare FD. Selection/focus/seat replacement cannot retarget
an already admitted pipe. The caller decides whether to cancel it
and owns destination/payload accumulation. Poll `interest` and service
`step` against absolute caller deadlines; EOF completes the job,
terminal errors/cancel retire it, stale IDs refuse. Connection failure
does not prove an empty successful clipboard. No heap allocation in
Platform receive admission/service; transport queues and caller
buffers have separate ownership.

Retire all local reads before `close`; it consumes the owner on either
returned retirement variant. The exact device borrow survives until
its protocol objects retire or the connection is poisoned. The native
transport has explicit late-child disposal for independently introduced
offers arriving on a released device before its ordered delete_id.
A compound retirement failure poisons before freeing callback state;
the Display then owns terminal connection retirement. Manager removal
invalidates new requests without implicit rebinding. Seat replacement
requires explicit old-owner retirement and new admission.

The allocation count and bytes are scoped to Platform metadata, not
the Window transport or actual paste payloads. `metadataBytes` reports
that exact retained object extent. Real display and source publication
qualification are still required; the initial integrated proof is a
controlled Unix socket peer with actual SCM_RIGHTS pipe transfers.

## Build and consume

Zig 0.17.0, Linux. `zig build check` or
`zig build check -Doptimize=ReleaseFast` from the child checkout.
Use `test` rather than the Git-scoped `check` in extracted archives.
The root selects `-Dpackages=platform`. A pinned distribution
or standalone child exposes the module `wattle_platform`.
No desktop, external packages or GPU is needed for the tests.
The child proofs exercise real Linux pipes, exact caps, EOF,
backpressure, deadlines, descriptor refusal/reuse, broken pipes and
shared immutable payloads. The distribution's cross-package
`clipboard-test` runs the integrated controlled wire tests when
Platform and input-enabled Zig-wire Window are selected:
`zig build clipboard-test -Dpackages=platform -Dpackages=window -Dwindow-backends=native`.

## Integration boundary

Source publication needs exact compositor-derived triggering input
authority, not invented serials. Primary selection, drag/drop
acceptance, attention and libwayland parity remain subsequent work.
Consent, text validation, paste destination, terminal consequences
and scheduling remain with the application. Retained source payloads
must outlive every admitted receiver job without per-recipient copies.
No clipboard-manager privilege or hidden scheduler is introduced.

MIT source; see LICENSE.
