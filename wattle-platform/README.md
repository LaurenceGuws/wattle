# Wattle Platform

Caller-driven graphical application integration mechanisms. The initial
Linux package owns bounded clipboard pipe transfer, not clipboard
protocol ownership or application policy. No Window, renderer, text,
SDL, libc or other foreign library dependency in this slice.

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
higher-level protocol owner will issue exact occurrence-scoped job
identities. This package does not yet expose that owner.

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

## Build and consume

Zig 0.17.0, Linux. `zig build check` or
`zig build check -Doptimize=ReleaseFast` from the child checkout.
Use `test` rather than the Git-scoped `check` in extracted archives.
The root selects `-Dpackages=platform`. A pinned distribution
or standalone child exposes the module `wattle_platform`.
No desktop, external packages or GPU is needed for the tests.
The initial proofs exercise real Linux pipes, exact caps, EOF,
backpressure, deadlines, descriptor refusal/reuse, broken pipes and
shared immutable payloads. No Wayland clipboard provider is implied.

## Integration boundary

Clipboard selection, MIME inventory, data offers/sources, primary
selection, drag-and-drop and attention are subsequent capabilities.
They must borrow one existing Window connection and selected-seat
authority. Platform must not open a competing connection or mint
input serials. Consent, text validation, paste destination, terminal
consequences and scheduling remain with the application. Retained
source payloads will outlive every admitted receiver job; no
per-recipient payload duplication. The Zig-wire and libwayland
protocol mechanisms require their own actual qualification.

MIT source; see LICENSE.
