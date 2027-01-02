# Wattle Platform

Caller-driven graphical application integration mechanisms.

## Win32 Unicode text

Windows x86_64 exports `wattle_platform_win32` independently of Window and
Render. `publish(hwnd, utf8, max_bytes)` validates UTF-8, rejects embedded
NUL, bounds the requested NUL-terminated UTF-16 allocation and transfers ownership to
`SetClipboardData(CF_UNICODETEXT)` only after success. `read(hwnd, output,
max_bytes)` locks the immediate system-owned block, admits its full size,
validates the terminated UTF-16 and checks output capacity before writing.
Busy clipboard admission returns an error for caller-driven retry. Native
clipboard retrieval is synchronous and can involve a delayed-rendering
owner; byte limits do not impose a deadline on the OS call. Caller
buffers are never borrowed after the synchronous call. Win32 requires
`EmptyClipboard` before publishing, so an OS publication failure after
that operation may leave the clipboard empty. No line-ending rewriting,
background polling or application consent policy. Text only.

`transfer.Transfer` provides a separate bounded process lifetime for native text
retrieval and publication. A consumer dispatches the reserved child argument to `transfer.serve`
before starting the graphical runtime. Each request owns an exclusive random
page-file mapping, a suspended child of the same executable and a kill-on-close
job. The process handle is the only completion interest. The caller chooses the
deadline and can cancel without joining a foreign clipboard provider. Keep the
cancelled process handle until signalled before admitting another request.
Collection borrows validated UTF-8 or the exact successfully published source
payload from the mapping only after process exit. Read destinations must remain
foreground. An admitted immutable publication retains its user-granted authority
across focus loss while the consumer's exact HWND remains live.
Closing the owner retires the job and parent mapping without waiting for a
provider. An interrupted publication may already have emptied or changed the
clipboard. A caller applying a cut must wait for successful completion and
revalidate the selection. Immediate `read` and `publish` retain their exact contracts.

The compiler's Windows SDK header supplies the Win32 ABI without a C
runtime dependency. `test-build` cross-builds the native unit proof. The
Zoo integrates actual publication and readback between HWNDs on its own
noninteractive window station, without affecting the user's clipboard.

## Linux

Linux
clipboard pipe mechanics are independent of Window, rendering, text
and foreign libraries. Ordinary and primary selection specialize
on the caller's exact selected Window API; no package-local connection
or seat is created. Both channels have controlled and real compositor
receive/source qualification on both selected transports. See the Window contract for transport-specific bounds.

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

## Focused selection receive

`clipboard.Owner(window)` specializes on the selected input-enabled
Window module (Zig-wire or libwayland). Set `Display.Limits.clipboard = true`
before opening that Display. The selected core data-device manager must
support v3. `clipboard.PrimaryOwner(window)` selects the primary-selection
v1 protocol instead; enable `Display.Limits.primary_selection = true`
independently. Unsupported or disabled primary selection returns
`PrimarySelectionUnavailable`, never an ordinary clipboard fallback.
Attach once discovery and selected-seat admission have completed.
Both owners can coexist on the exact same Window connection and seat,
with one exclusive lease per channel. Display destruction refuses any
live borrow. CPU-only Window rejects either selection channel.
No independent registry, input serial, connection, worker or wait loop.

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

Use the same `open`, `selection`, `inventory`, `receive`, `publish`,
`clear` and exact-job API for either owner. Each has its own device,
offer/source table, transfer slots and byte limits. An offer, read ID
or send ID from one channel cannot authorize work on the other.
Withdrawal or retirement of one channel does not revoke its sibling.
No duplicate semantic owner is maintained. Both channels carry opaque
MIME representations; the application chooses highlight-to-copy,
middle-button paste, explicit copy/paste, and consent policy.

A server-created data offer collects a complete MIME inventory before
the selection event publishes it. Each lazy offer allocation holds at
most 256 distinct names and 4096 bytes including terminators; at most
four offers live at once. Empty, embedded-NUL or excessive metadata
delivered to Platform makes the whole inventory unavailable, not
partially usable. The C ABI does not preserve original encoded string
lengths for malformed wire strings; see Window's transport contract. The
caller can copy an inventory snapshot, with no implicit payload
receive. The owner allocates fixed job state once, admits one to eight
concurrent receivers, and checks the sum of their requested byte caps.
This is admission accounting, not actual kernel or payload memory.

Selection can precede keyboard enter. New reads require the exact
current eligible keyboard focus and selection occurrence. Leave/enter
invalidates old focus tickets, including same-surface re-entry.
Same-client focus moves do not necessarily send a new selection event;
the compositor is responsible for the protocol's fresh selection
event on external focus acquisition. While unfocused the retained
offer cannot be used. Superseding or null selection destroys the
previous offer. A drag offer never becomes a clipboard selection. By default it is
explicitly refused and retired at leave/drop. Incoming copy-only
acceptance is opt-in below; primary selection has no drag lifecycle.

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
its protocol objects retire or the connection is poisoned. The Zig
transport has explicit late-child disposal for independently introduced
offers arriving on a released device before its ordered delete_id.
Libwayland retains the released parent and late children through an
ordered sync fence, without retaining any application callback context.
A compound retirement failure poisons before freeing callback state;
the Display then owns terminal connection retirement. Manager removal
invalidates new requests without implicit rebinding. Seat replacement
requires explicit old-owner retirement and new admission.

The allocation count and bytes are scoped to Platform metadata, not
the Window transport or actual paste payloads. `metadataBytes` reports
that exact retained object extent.

## Incoming copy drops

Enable `Limits.accept_drops` on the ordinary clipboard owner only.
The primary owner refuses that option. No separate data-device,
connection, input owner, worker or transfer engine. A drag's exact
`DragId` combines the device, offer and entered surface occurrences;
it cannot be used as a clipboard offer. The destination must be an
exact live Window surface, not necessarily keyboard-focused.

`dragHover` snapshots the entered surface, position in signed 1/256
logical pixels, position revision, source copy capability and last
compositor-selected action. `dragInventory` copies its bounded MIME
inventory. No payload read or acceptance occurs on enter. The caller
can invoke `chooseDrag(view, mime)` with an exact advertised MIME
and current revision, or null to reject. Platform queues accept with
the compositor's enter serial, then sets copy-only actions (or none).
No caller-supplied serial, MIME fallback, move or ask negotiation.
Motion invalidates old position decisions; the application decides
whether the accepted representation remains appropriate at the new
position. Only the compositor's real drop event with an accepted MIME
and last selected copy action can create a retained drop. Leave after
drop does not destroy it. One pending drop is admitted; a subsequent
hover cannot be accepted until it retires.

`pendingDrop` provides exact ID, coordinates and phase. `receiveDrop`
admits one bounded read of the negotiated MIME, using the same read
slots, aggregate byte budget, `interest`, `step` and `cancel` as the
ordinary selection. No pre-drop payload acquisition. A successful EOF
marks the drop ready, not finished. The application must consume the
data and explicitly call `finishDrop` to queue finish then destroy.
A failed, cancelled, oversized or incomplete read cannot finish.
A retired target or lost seat/manager cannot authorize new reads or
finish; the caller can discard the known drop or close the owner.
`discardDrop` destroys the offer without finish, cancelling only its
exact live read. Queue refusal leaves that read and drop intact; a
partial finish/destroy or accept/action sequence poisons the connection.
Close refuses outstanding reads and retires any remaining offers
without a successful finish. No interpretation or opening of URI
references, paths, styled text, images or application data is implied.
Outgoing copy sources are separately enabled below. No move/delete
policy or ask resolution.

## Source publication

Enable publication explicitly with `Limits.publication`:
`writers` (1..8), `sources` (1..10), retained payload byte cap,
total and idle send durations. No sender or source state allocation
in receive-only configuration. A publication may retain several
protocol sources until cancellation, including one that the
compositor ignored or has not yet replaced; the source count and
aggregate retained payload budget prevent unbounded growth.

The caller chooses consent and the input action. An ordinary delivered
real key or framed pointer button transition on the keyboard-focused
surface can carry `Event.dataTrigger()`. Window stores the actual
compositor serial, verifies the selected lease and exact delivered
occurrence, then consumes the trigger once per attached channel.
The application must explicitly invoke either or both publications;
neither implicitly updates the sibling. Claim, release and manager
withdrawal revoke only that channel's tickets. Queue membership, enter
serials, synthetic repeats and caller-supplied raw serials are not
authority. A newer eligible delivered transition or a focus/lease
retirement invalidates the older trigger. Pointer-focus loss and
keymap retirement conservatively revoke queued/delivered authority.
Consume the intended gesture during application handling, or retain
its ticket with the caller's pending operation and accept explicit
stale refusal; never reuse authority across revoked input.

```zig
// clip was opened with publication limits.
const trigger = event.dataTrigger() orelse return error.NoTrigger;
try clip.publish(trigger, &.{
    "Wattle",
    "<b>Wattle</b>",
}, &.{
    .{ .mime = "text/plain;charset=utf-8", .blob = 0 },
    .{ .mime = "UTF8_STRING", .blob = 0 },
    .{ .mime = "text/html", .blob = 1 },
});
```

Each advertised representation refers to a captured blob by index;
multiple MIME names can alias one blob. All blobs must be referenced.
Names are exact, unique and subject to the bounded inventory contract.
Each name, including an alias, must also fit one Wayland offer request.
The 4096-byte message leaves 4083 bytes after the header, string length
and terminator. A longer name returns `MimeLimit` before allocation,
trigger consumption or source creation. The previous offer remains live.
Payload bytes are opaque: empty, non-UTF-8, NUL-containing, image,
styled text and application-defined formats need no conversion.
Publication validates and copies the bundle into one exact payload
allocation (plus source metadata and range table). The caller may
release or mutate its original storage after return. Allocation and
budget refusal leave preceding sources and the input trigger intact.
The current capture API deliberately copies once; future consumer
ownership-move admission may be qualified separately.

A fresh source is created, advertises its exact inventory, then queues
set_selection with the internally consumed serial. Success is only
local queue admission, not confirmation by the compositor. Once
constructor admission consumes the trigger, a fresh gesture is
required for another attempt. A partial publication prefix poisons
the connection. `clear` queues null selection with a fresh trigger.
Neither new publication nor clear is evidence that an older source
has been cancelled. Only cancellation (or owner retirement) ends
protocol source authority. Active admitted sends retain the captured
bytes independently until their exact local retirement.

Every actual source.send event transfers an owned FD. Unsupported
MIME, writer-capacity or descriptor refusal closes it; no fallback
to another representation. `sendSlots` and `sendInterest` expose
the bounded borrowed interests, including exact device/slot/serial
identities. The caller includes these in its own reactor; `stepSend`
and `cancelSend` consume terminal jobs. A send starts with the
monotonic clock at admission; total/idle durations bound it. No
per-send allocation, hidden worker or duplicate payload. Source
cancellation destroys the wire object but retains its payload until
the last admitted job ends. Late FD events on its retired object
are closed by the transport. Close refuses outstanding read or
send jobs; retire them first. `retainedBytes` counts captured payload
bytes independently of read-cap commitments and metadata.

The integrated proof uses a controlled Unix socket peer with actual
SCM_RIGHTS for receive and source-send, including real key/pointer
protocol input and exact independent kernel-reader byte comparisons.
The separate Zoo Clipboard Lab verifies actual compositor acceptance
and independent client interoperability on both transport selections.

## Outgoing copy drags

Enable `Limits.start_drags` on the ordinary owner, with explicit
publication limits. Primary selection refuses the capability.
An exact `Event.dragTrigger()` identifies a delivered first left-button
press on the origin, separate from selection publication authority.
The initiating button must remain the sole known held button in the
same pointer-focus occurrence. A subsequent release, chord, pointer
retirement, surface retirement or ordinary lease change revokes the
candidate. An untracked button conservatively disables new grab
admission until fresh pointer focus. Keyboard focus is not required.
The caller chooses whether the press starts a drag; delayed actions
must still qualify the exact active grab. No caller-supplied serial.

`startDrag(trigger, blobs, representations)` captures the same immutable
source bundle as selection publication, consuming the press exactly
once after preparation. It creates a fresh source, advertises the
exact MIME inventory, sets copy-only actions and queues start_drag
with the original surface and internally retained serial. No icon
surface or selection mutation. At most one outgoing drag occurrence
is active or draining; it shares the existing source/writer limits,
retained byte cap and reactor. Preparation failure leaves the trigger
intact; a partial queued source prefix poisons the connection.
Success of the call is only local queue admission.

`dragSource` returns bounded feedback for the most recent occurrence:
exact source/origin identity, current action, target MIME index,
queued/dropped/finished/cancelled/aborted/connection-failed phase,
pending sends, completed sends and failed sends. The target index
refers to the originally advertised representation order. Null
target feedback means rejection; the observed KWin empty-string
rejection convention is normalized to the same nonauthorizing state.
Nonempty unadvertised target feedback or non-copy chosen actions
fail closed. A physical drop is not success. Only the compositor's
dnd_finished after performed and copy action records finished.
That notification does not prove independent byte delivery; send
counters report local delivery/failure separately.

The explicitly offered immutable bytes may be requested by the
destination before or after drop. Service exact admitted send jobs
through the existing APIs. Remote cancellation/finish retires the
source object but does not invalidate an already admitted pipe.
The bundle survives until the last admitted send retires, including
after terminal notification. Local `cancelDrag(id)` destroys the
exact active source and then cancels only its admitted jobs. Queue
refusal leaves source and jobs intact. A terminal connection allows
local retirement without pretending the compositor accepted a
cancellation. No new drag can replace an active or draining source;
once terminal with no pending sends, the next admitted drag replaces
the bounded feedback snapshot. No move, ask, touch, drag icon or
source-side file-deletion policy. Applications own intent, consent,
feedback rendering and the interpretation of payloads.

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
Platform and input-enabled Window are selected:
`zig build clipboard-test -Dpackages=platform -Dpackages=window -Dwindow-backends=all`.
Select either individual transport to run only its instantiation.

## Integration boundary

Move/ask actions, touch drags and drag icons remain subsequent
work. Window owns the separate XDG activation/attention mechanism;
the application decides whether terminal bells should request attention.
Consent, text validation, paste
destination, payload interpretation, terminal consequences and
scheduling remain with the application. No clipboard-manager
privilege or hidden scheduler is introduced.

MIT source; see LICENSE.
