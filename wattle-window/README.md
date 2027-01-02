# Wattle Window

Window lifecycle and presentation for Zig 0.17.0, independent of Wattle's
renderer, image decoder and UI components. Windows x86_64 uses Win32 CPU and externally presented toplevels; Linux has one Wayland model with explicit choice of Zig wire
transport or libwayland per connection.

## Win32

The Windows x86_64 build selects `-Dbackends=win32` by default and
exports `wattle_window_win32`. The `input` build option selects Linux
Wayland/XKB support; Win32 includes its own input path. Zig translates the compiler's
Windows SDK header for the ABI; User32/GDI32/Kernel32/IMM32 provide native
mechanisms without linking a C runtime. Handles remain opaque at the ABI,
with a typed borrowed HWND for caller-authorized platform integration.

- `Display.create` owns one registered window class per process and the
  calling UI thread's per-monitor DPI context. `pump` dispatches a bounded
  number of queued messages; `wait` observes queued messages and up to 63
  distinct borrowed event or process handles with a finite timeout or explicit
  indefinite wait. It reports the selected handle index without dispatching
  messages. An auto-reset event is consumed by the wait. A message receipt
  can precede an already signalled handle.
  A borrowed CPU frame excludes dispatch. Destroy surfaces before Display.
- `Surface.create` admits an initially hidden, decorated toplevel. `show`
  presents without taking focus. `setExtent` requests physical client size;
  `status` reports actual client size, DPI, redraw need and close requests.
  Applications own DPI/layout policy and decide when to destroy a closed
  window.
- `Surface.begin` returns one occurrence-scoped `Frame`. `frame.buffer`
  borrows a tightly packed top-down XRGB8888 DIB. Draw the complete buffer,
  then `present` or `cancel` exactly once. A failed size admission preserves
  the old mapping; a newly admitted size releases the old DIB before
  allocating its replacement. Surface and total byte limits bound backing.
  GDI copies committed pixels in `WM_PAINT` and flushes before storage reuse.
  No backend substitution or automatic logical-size policy.
- `Surface.createExternal` admits the same input and geometry owner with
  no DIB backing. `borrowPresentation` grants one exact HWND lifetime;
  duplicate leases and surface destruction while borrowed are refused.
  The caller creates and retires its presentation resources, then calls
  `releasePresentation`. A successful native flip calls
  `PresentationLease.presented` with its actual client extent. A stale
  extent is refused. WM_PAINT validates the region and reports redraw
  need without copying or filling a GDI backing. External leases permit
  message dispatch and resize. `Display.mappedBytes` counts only actual
  CPU backing allocations; external-only callers may set the mapped byte
  budget to zero.
- `Surface.nextInput` delivers ordered, allocation-free Win32 key, focus,
  character and pointer facts. Keys retain virtual key, scan code, extended
  flag, native repeat count, unshifted virtual-key character when available,
  and one actual queued keyboard-state snapshot including both sides of
  the Shift, Control, Alt and Windows keys. The aggregate and side bits
  remain distinct. Win32 may collapse grouped modifier releases. Unicode
  UTF-16 character and committed IME messages combine only complete matching
  surrogate pairs; UTF-32 messages admit valid scalars. System characters
  remain distinct from committed text. A dequeued ordinary keydown in a
  closed IMM context carries the actual layout's unlocked primary/shifted
  identities and its bounded UTF-8 translation. One stateful ToUnicodeEx
  call owns that occurrence, with read-only identity queries outside pending
  dead-key composition. Other queued Alt chords borrow read-only translation
  and retain their actual modifiers. Native window commands and Alt-number
  sequences keep TranslateMessage and default system handling, with an
  explicit system-owned key fact. Unicode packet and open IME input also
  retain TranslateMessage. Independent character messages identify their
  native source. `cancelKeyComposition` retires a directly owned dead key
  on a logical field boundary. A caller with logical fields dispatches and
  routes one message at a time across those boundaries. Native focus and
  layout change retire local dead composition automatically. Pointer coordinates are signed
  physical client pixels, wheel deltas retain Win32 units, and both X buttons and double
  clicks retain their native identities. Capture/release is an explicit
  foreground-window caller gesture; another HWND's capture on the thread is
  refused and capture loss is an ordered event.
- `Surface.beginIme` admits one focused editable occurrence and physical
  client-pixel caret rectangle. `updateImeCaret` places native composition
  and candidate UI through IMM32; the caller draws preedit, edits text and
  owns focus policy. Composition markers share the ordinary input order.
  `inputPending` reports unread facts even when they arrived in synchronous
  native callbacks. `takeIme` copies each delivered transaction into caller storage or
  explicitly discards it before further delivery. UTF-16 native strings
  are admitted as bounded UTF-8 with checked scalar-boundary cursors.
  Each managed occurrence owns at most eight pending transactions of 1024
  UTF-16 units per preedit or commit. Focus loss or native layout change
  invalidates the field before delivering the corresponding input fact;
  end it after consuming pending transactions. Input failure invalidates
  the whole unread inventory. `endIme` refuses unread transactions and
  cancels a still-focused native composition before freeing the owner.
- The per-surface queue holds 128 events in at most 4 KiB. Overflow or
  malformed input invalidates the unread inventory before delivery, with an
  explicit error and a current `inputSnapshot` for recovery. The caller
  retires its held keys, text and gesture routes on invalidation/focus loss.
  `Display.pump` remains caller-budgeted and no worker runs implicitly.
- `zig build test` runs owned storage, geometry and input proofs on Windows;
  `zig build test-build -Dtarget=x86_64-windows-gnu` cross-builds the exact
  native test executable. The distribution Zoo owns the independent HWND
  readback and cross-package clipboard proof.

## Wayland

The separate Linux module `wattle_data_control` owns one dedicated clipboard
control connection and discovers the exact seat by name. Callers drive
its readiness loop, classify offered MIME types and decide when to receive
or publish. Offers, sources and round-trip fences are separate lifetime
tokens. Callers own every delivered send descriptor and their payload
storage; they never encode or dispatch Wayland requests. Clipboard control
uses the same Wayland transport and checked-in generated bindings as the
direct Window path. Its one-frame pull charges protocol housekeeping to
the caller's budget. MIME names borrow input until the next read or pull.

## Supported scope

- Bounded connection, object/descriptor ownership and typed generated
  requests; a separate C adapter with exact prepared-read retirement.
- XDG toplevel and layer-shell roles, scale and viewport geometry, release-
  fenced mutable XRGB8888 CPU buffers and independent immutable background
  publication. Typed title, maximize, fullscreen, minimize and pointer-
  authorized interactive move/resize requests. Caller owns rendering and
  application policy.
- Optional selected-seat pointer/keyboard, XKB compose/repeat, cursor and
  text-input-v3 transactions, and optional XDG activation v1 requests.
  No application editor or hidden worker.
- Explicit CPU-only and input-enabled module selections. The Zig-only
  link graph excludes libwayland-client; CPU-only excludes XKB runtime.

Pre-release CPU API. The libwayland transport additionally provides a
private WSI ABI seam; the direct Zig transport offers opt-in explicit
DMA-BUF qualification. These are private renderer integration seams,
not a public GPU API or complete Wayland protocol implementation.

### Layer-parented popup

CPU layers use XRGB by default. Set `.layer.alpha = true` to use an
ARGB8888 buffer when the compositor advertises it. The painter must write
native-endian premultiplied pixels before returning; surface size and
input policy do not change.

Use `Window.Surface.create` with `.layer_popup` for one non-grabbing child
of a mapped layer on the same display. The positioner takes a rectangle in
parent-local logical coordinates. The compositor owns final placement;
Window acknowledges the configure before drawing.

The default `.keyboard = .pointer_only` requires a non-keyboard-interactive
parent. Opt in to `.keyboard = .parent` with a mutable parent layer
(`.keyboard_mutable = true`) for an anchored surface that needs typing.
Pointer events still target the child; keyboard enter, leave and key events
target the parent. The caller explicitly enables and releases the parent's
keyboard lease with `setLayerKeyboard`, which is allowed while this child
is live. Popup creation does not request focus, issue an XDG grab, or imply
outside-click dismissal. On dismiss, the caller releases the parent lease.

`repositionPopup` requires advertised XDG shell v3. New geometry becomes
drawable only after the latest reposition token and configure are received.
Use `.nested_popup` for one non-grabbing child of a mapped popup on the
same display. It uses the parent's XDG surface and the same parent-local
positioner contract. The original layer keeps any explicit keyboard lease.
Compositor dismissal retires input throughout the popup chain. Destroy
children before parents to consume the local surfaces.

## Build and consume

Zig 0.17.0 on Linux. The input-enabled build requires xkbcommon development
headers/library. The libwayland selection additionally requires the Wayland
client development headers/library (qualified with 1.26.0). Zig CPU-only
requires neither. The exact upstream protocol inputs and XML parser are
content-hashed dependencies of the vendored source. Generated protocol
C metadata is included; no system wayland-scanner invocation in normal
builds. Normal build installs no executable and launches no compositor.

```sh
zig build check -Doptimize=ReleaseSafe
zig build check -Doptimize=ReleaseFast
zig build test -Dbackends=wattle -Dinput=false
```

Run `check` from the source Git checkout; fetched dependency consumers
use `test`, not Git-scoped audits.

Use an exact commit and Zig package hash in the consumer's dependency
manifest. Example module selection from such a pinned dependency:

```zig
const window = b.dependency("wattle_window", .{
    .target = target,
    .optimize = optimize,
    .backends = .wattle,
    .input = true,
});
app.addImport("wattle_window", window.module("wattle_window"));
```

The four exports are `wattle_window`, `wattle_window_libwayland`,
`wattle_window_cpu`, and `wattle_window_libwayland_cpu`. The build
option `-Dbackends=wattle|libwayland|all` selects the transport graph;
`-Dinput=false` excludes input modules and tests. CPU entrypoints export
connection/domain, generated protocols, geometry, `Window`, `LayerSurface` and `StaticBuffer`. A noninteractive
`LayerSurface` binds to one caller-selected output and stacking layer.
`StaticBuffer` prepares single-use XRGB8888 pixels for publication; which
pixels to show and when to replace them remain application policy.
Input entrypoints additionally export selected-seat input, IME and cursor
facts. Keep one owning connection/domain; borrow typed APIs, retire exact
readiness interests and preserve buffer/role ownership. A persistent caller
must define its own reopen policy; inherited descriptor adoption is single-use.

Optional selection integration selects `Display.Limits.clipboard`
(core data-device v3) and/or `Display.Limits.primary_selection`
(primary-selection v1) before discovery on either input-enabled
transport. Window binds at most one manager per enabled channel and
supplies exclusive typed `SelectionLease(channel)` occurrences for
the same selected seat and current keyboard focus. The low-level
data-device seam takes an explicit compile-time `SelectionChannel`;
Platform supplies the caller-facing owner APIs. Display destruction
refuses either live lease. Selection publication consumes one exact
delivered real key or framed pointer transition per channel. Window
retains the actual compositor serial and excludes stale, queued or
synthetic authority. Manager removal invalidates only the selected
binding without accumulating rebinds; seat replacement does not
retarget either lease. Outgoing copy drag and interactive toplevel
move/resize share the active pointer-grab authority described below,
independent of selection publication. Platform owns selection and
drag protocol objects and transfer policy above this seam. See the
[Platform contract](../wattle-platform/README.md).

### Extended keyboard and ordered input facts

The selected-seat owner translates the compositor's admitted XKB
keymap and mask updates. Ordinary key events carry the current keysym,
exact translated text (including local compose), real physical code
and optional serial; repeat carries neither a new serial nor a
timestamp. Effective conventional Shift, Control, Mod1 and Mod4 and
locked Lock and Mod2 states are copied with each key. These are
XKB mask facts, not inferred physical modifier transitions.

Select `Display.Limits.extended_keyboard = true` when the consumer
needs printable identities separately from text. One additional XKB
query state is created per admitted keymap, retired on replacement
or keyboard loss, and never mutates the live state or compose machine.
`Key.layout` carries the current printable scalar, primary scalar
and shifted scalar. The latter two query the active group with the
conventional Shift, Lock, Control, Mod1, Mod2 and Mod4 mask bits
removed, preserving the remaining depressed/latched/locked level
selectors; the shifted query additionally sets Shift. This is the
conventional core-modifier convention already used by this input
owner, not a general mapping of arbitrary custom virtual modifiers.
Absent/nonprintable or multi-symbol identities remain null. Named
keys retain their actual XKB keysym, including keypad identity.
No US-position alternate, normalized application shortcut, terminal
key or synthetic commit is invented by Window.

Extended snapshots also carry conventional depressed, latched and
locked components independently, plus the exact count of admitted
logically down keys without an ordinary press in the current focus/
keymap occurrence. These are component and provenance facts, not
an assertion that a particular physical key caused a depressed bit.
A consumer may preserve an independent latch/lock contribution when
retiring a physical key, and distinguish inherited holds without
inventing their presses. Arbitrary key actions and overlapping
external depressed sources cannot be causally attributed from the
aggregate Wayland masks.

The opt-in selection also delivers ordinary ordered
`Event.value.modifiers` facts on the focused keyboard target. A
physical transition can precede its following compositor mask event;
the earlier key keeps its earlier reception snapshot. The consumer
must explicitly account for that order when it needs post-transition
modifier semantics. Mask events carry no repeat, selection, activation
or grab ticket. They participate in the existing bounded ordinary
queue and real-input-before-repeat rule. An inherited key release publishes `inherited_release`, with the
updated count and reception-time mask snapshot. It is not a physical
key event, a new mask update or input authority; a subsequent
compositor mask update remains separate.

An admitted keymap replacement on the focused target publishes one
ordered `keyboard_map` boundary after earlier key/mask facts. The
generation advances, old delivered holds become inherited, old repeat
and data/activation authority retire, and their later releases cannot
reappear as ordinary keys. The consumer retires old application
routes before adopting the new map. The snapshot uses the last
received mask values as interpreted by the newly admitted XKB map,
as in the existing translation contract; a subsequent actual mask
event supplies updated facts. Arbitrary incompatible custom virtual
modifier mappings across keymaps are not a proven attribution
contract. Ordinary focus/capability leave continues to delimit the
old occurrence; enter never fabricates inherited presses.

The default selection does not create the extra XKB state or emit
extended mask/lifecycle events. CPU-only rejects
the extended selection before socket acquisition.

Pointer facts carry `Event.pointer_modifiers` from reception, on
both input selections. Adjacent motion coalescing requires identical
modifier snapshots; a later key or mask update cannot reinterpret an
already staged click, motion or axis event. Pointer frame terminators
do not themselves authorize input or carry a new modifier snapshot.
Button presses carry a consecutive `clicks` count (saturating at 255);
releases carry zero. The selected seat's reception owner counts real
sole-button presses on the same pointer focus occurrence, button and
modifier snapshot, less than 500 ms apart in the wrapping Wayland
clock, within four logical pixels on each axis. Motion beyond the
tolerance (even when coalesced), a chord, scroll, unsupported button
or focus retirement breaks the sequence. Duplicate presses and stray
releases do not create clicks. Counts do not grant new serial or
grab authority. Applications decide what multi-click gestures mean.
The bounded event record is larger even in the default selection;
there is no new timer or background worker.

### Toplevel lifecycle and pointer grabs

A live XDG toplevel supports `Surface.setTitle`, `setMaximized(bool)`,
`setFullscreen(bool)` and `minimize()` on either transport, including
CPU-only selection. Titles are UTF-8, sentinel-terminated, contain no
embedded NUL, and are bounded by `Window.max_title_bytes` (4083 bytes
under the current 4096-byte common message limit). The same admission
applies to the initial title. Requests borrow title bytes only during
admission; no retained title copy, implicit roundtrip or frame commit.
Layer roles, closed roles and unavailable/reentrant connections refuse.

Maximize and fullscreen requests do not mutate observed state or
geometry. Those facts become current only at the existing acknowledged
`xdg_surface.configure` fence. Fullscreen requests let the compositor
choose the output. Minimize is best-effort: XDG v1 exposes neither a
minimized-state event nor an inverse unminimize request. Observe actual
focus/configure and use frame callbacks for pacing, rather than inventing
a minimized flag or assuming a requested state is accepted.

On input-enabled selections, `Event.toplevelTrigger()` supplies a
candidate for `Surface.requestMove` or `requestResize(trigger, edge)`
from a real first left-button press. The exact configured live toplevel,
selected seat, current pointer focus and sole held button must match the
retained active press. The candidate becomes usable only after ordinary
pointer-frame publication and event delivery. Release, chord, untracked
button, pointer/target/seat retirement revoke the press. Keyboard focus
and a clipboard lease are not required. CPU-only interactive requests
refuse. Eight concrete resize edges/corners are admitted; none and
unknown enum values refuse before emission.

A single checked request is queued with the internally retained serial.
On successful queue admission the shared press is consumed. Invalid
requests or capacity refusal leave an otherwise valid press available.
No raw caller serial, position mutation, synthetic drag, or second grab
owner. The compositor may still decline the request or end the grab.

`Event.dragTrigger()` additionally requires a live ordinary selection
lease at reception and at use. Ordinary lease retirement revokes only
drag eligibility, not toplevel chrome. A drag, move or resize consumes
the same press, so the caller cannot start competing implicit-grab
operations from one gesture. Activation and selection publication retain
their separate existing authority. No new compositor policy is implied.

### Attention and activation

Set `Display.Limits.activation = true` on an input-enabled Display
before discovery. The optional v1 XDG activation binding is independent
of clipboard/primary leases. `activationAvailable` reports protocol
availability, not compositor policy; absent/disabled/removed managers
explicitly refuse new requests without fallback or implicit rebinding.

`requestAttention(target)` implements a best-effort **serial-free**
XDG activation hint, equivalent to the mechanism used by SDL's Wayland
flash operation. It provides neither requesting surface nor input serial.
A focused target is suppressed, including if it gains focus before the
token arrives. This protocol has no attention-only guarantee or urgency
acknowledgement: the compositor can ignore it, indicate urgency or
activate. Do not claim an actual flash from the local receipt, and do
not use the authorized activation path as a fallback for a bell.
The application owns bell coalescing/urgency policy.

`requestActivation(target, event.activationTrigger())` instead requires
an exact delivered real key/button press on the currently keyboard-
focused toplevel. The latest candidate is captured at event reception,
becomes usable only through ordinary delivery, and is valid for at
most five seconds from local reception. Releases, repeats, stale,
foreign or undelivered occurrences cannot authorize it. Focus/input
retirement or newer real transitions revoke the candidate. This
authority is independent of clipboard and drag authorization; Window
retains the real serial/seat, consumes once, and supplies the source
surface. The origin's exact keyboard focus occurrence and selected
seat must remain live until submission. The compositor independently
validates serial provenance, recency, focus and target eligibility.
A compositor may deny keyboard gestures even when locally admitted.

Only exact live toplevel targets on the same Display are accepted.
One token request is pending per Display; a repeated attention request
to the same pending target coalesces without extending its deadline.
Other requests refuse while pending. Token replies are consumed
directly in the callback, without exporting/logging the opaque value;
empty or over-512-byte values are refused. Original encoded string
length limitations of the C transport still apply. No external
activation-token import/export is implemented. `activationStatus`
copies the latest exact local receipt; submitted means activate and
token destruction queued, not focus or urgency success. Observe real
keyboard focus/configure independently. `activationDeadline` belongs
in the existing poll wait; `serviceActivation` expires or retires
invalidated pending requests without a hidden timer. Exact
`cancelActivation(id)` withdraws only a pending request. Surface or
manager retirement cancels related requests; late done cannot resurrect
them. Queue refusal before a constructor preserves authority; partial
constructor/submission failure is terminal. No second connection,
raw caller serial, privileged focus call or hidden activation policy.

The frozen Snowman live witness demonstrates that serial-free attention
is denied without switching focus, while a genuine pointer press grants
activation to another visible toplevel. That fixture only authorizes
pointer gestures, not keys. Visible urgency on Snowman is not qualified.

The libwayland adapter admits the pinned core data-device and
primary-selection v1 interfaces, server-created offer proxies and
exact single-descriptor keymap and source.send events. Local occurrence IDs are not wire IDs.
Adapter client/server slot budgets are separately enforced, including
the server ID range. On refusal, callback-visible rejected proxies
remain alive only through the terminal C dispatch batch; their local
retirement requires no extra allocation. Incoming FDs are transferred
once to a typed consumer or closed on refusal. A released data device
or destroyed surface loses application authority immediately, while
its C proxy remains until an ordered display.sync callback. In-flight
offers referencing the released parent are retained as nonoperable
children through that fence and receive independent destroy requests.
Queued focus and data-device enter references to a retired surface
are delivered only as nonoperable null handles. The read-only
dataTargetLive check admits only exact live Window surface occurrences,
including during data-device event dispatch. This avoids destroying C proxies before
their queued reference closures have retired.

The C adapter relies on libwayland's public decoding ABI. Its slot
bounds apply to admitted adapter ownership, not all private allocations
the C parser makes before dispatch. Original encoded string lengths
are unavailable through its C-string callback arguments; rejection
of embedded-NUL malformed wire strings is a Zig-wire-only guarantee.
The C qualification covers conforming protocol input and the exercised
refusal/retirement cases, not equivalent arbitrary hostile wire
decoding, private parser OOM or every fatal pre-dispatch C failure.

For the private WSI seam, an explicit external-presentation XDG role
admits no CPU attachment. When both viewporter and fractional-scale are
available, Window owns the same logical-to-physical layout as CPU. WSI
uses the exact checked `wsiLayout` extent; `prepareWsi` refuses a different
physical extent before queueing a viewport destination, geometry and
callback. Without that viewport the external role admits scale-one only.
Its actual C proxy
table pins the exact surface stamp and lease serial; direct proxy
destruction and connection close refuse live pins. Foreign turns exclude
prepared reads, dispatch and adapter requests. Ordinary turns flush
tracked requests before admission, then reconcile real libwayland
writable readiness on exit, including foreign bytes outside the adapter
counter. An exclusive retirement turn remains available to the exact
pin on a failed connection. The caller must retire foreign Vulkan
objects before consuming the pin. This adds no Vulkan link dependency
to either window transport.

An exact prepared-frame token identifies one callback under its surface
pin. Retry a refused GPU admission with that token; consume it only
after an accepted enqueue. The owner retains the admitted geometry
until settlement; a later configure or scale change remains dirty.
Abandon after GPU obligations retire is
terminal for the role, preventing unbounded uncommitted callbacks.
Recreate the role rather than silently reuse it. Direct Zig transport
refuses the WSI role; it does not fabricate libwayland objects. The
actual private XDG qualification is documented by Zoo.

### Private explicit DMA-BUF

Select `-Ddmabuf=true` in this child (`-Dwindow-dmabuf=true` at
the distribution root). This is independent of renderer selection. This adds linux-dmabuf v4
and linux-drm-syncobj v1 on the direct Zig transport. It adds no
libdrm, libwayland or Vulkan link dependency to that transport.
The caller supplies an explicit DRM render node, chooses the transfer
bridge (temporary binary syncobj) or the timeline-point FD bridge
(actual kernel admission required), and bounds live import bytes.
There is no node search or silent bridge fallback.

The admitted role is opaque XRGB8888, one explicit modifier and one
plane, scale-one XDG toplevel. Default and surface feedback publish
independent complete generations at done. The decoder assumes the
protocol's immutable format-table file contract; malicious concurrent
file truncation is not covered. A fresh offer identifies the exact
surface and both generations; admission intersects same-device
explicit modifiers. Withdrawal refuses new imports and presents,
not retirement of an existing import. Pending and failed asynchronous
imports retain their exact identity and budget until explicit retirement;
creation status becomes final only after queuing params destruction.
Memory descriptors remain caller-owned; the wire queue duplicates them.
Descriptor extent accounting is not physical VRAM accounting.

The caller owns GPU storage and exact write identities. The window
owns the imported buffer and its DRM timeline. Reuse requires the
previous exact signalled release; `dmabufRelease` returns an owned
sync-file. The borrowed release interest is poll-only, valid until
the corresponding committed write is replaced or retired; observe
revalidates identity and the kernel point. `presentDmaBuf` queues a
complete commit with fresh acquire/release points and a frame callback.
The caller must record renderer publication before dispatch/flush.
A partially queued compound request poisons the connection.

Detach, connection failure and shutdown do not establish release.
`terminateDmaBuf` stops wire traffic while preserving local import
and timeline obligations. Destroying a committed import refuses
until its actual release is observed. An unresolved release holds
the import, role and display; there is no fabricated fence or forced
destruction. The caller must supervise terminal lifetime. No
automatic recovery from arbitrary peer death is promised.
Retire all imports and their role before destroying the surface
and display.

Controlled actual socket/SCM_RIGHTS feedback, import rejection and
terminal hold tests use an explicitly selected real DRM node:
`WATTLE_TEST_DRM_NODE=/dev/dri/renderD128 zig build check -Ddmabuf=true`.
Without that environment selection those hardware cases skip; other
tests do not search for a node. Actual GPU-backed compositor proofs
use the private Zoo fixture, not the physical desktop.

The opt-in [simulator and benchmark](simulation/README.md) exercise real private
compositor behavior, independent pixel oracles and matched transport cost.
No physical desktop is needed for the normal source/test gates.

## Provenance

MIT-licensed package. See [LICENSE](LICENSE), [shared native transport provenance](https://github.com/LaurenceGuws/zig-wayland-native/blob/980eccded7e34ac34775f135e8f456380bd30882/UPSTREAM.md),
[upstream MIT license and retained notices](https://github.com/LaurenceGuws/zig-wayland-native/blob/980eccded7e34ac34775f135e8f456380bd30882/LICENSES/MIT.txt), and
[generated protocol notices](protocols/NOTICE.txt). The pinned transport is the shared maintained fork, not a separate vendored copy.

### Native monitor capture

Opt in with `.output_capture = true` on the native Window display. Start with
the selected live `OutputId`, not a connector-name fallback. The caller drives
display dispatch and requests one SHM copy at a time. A completed frame borrows
the mapping until the next request or dispatch. Output removal or new buffer
constraints end this fixed-size session. The caller owns consent, pacing,
pixel conversion, and publishing. No capture runs merely by enabling discovery.

The input-enabled native display also offers beginCaptureWithCursor(id):
one clean output capture and a separate cursor-image session for its exact
selected pointer. The caller requests cursor frames independently and reads
capturedCursor() after dispatch. Observations retain at most one AR24
bitmap (up to 1024×1024) separately from the writable capture mapping.
Signed hotspot position is in transformed output pixels; the bitmap hotspot
latches only at image-ready. Position can change while a new image is pending.
A leave, new constraints, or canceled image withdraws old pixels; the cursor
may remain hidden until a valid image is available. Pointer/manager/output
retirement ends the exact capture. No pointer or image is invented and no
second display is opened. The caller still owns consent and transport.


### Reading and refreshing Zig bindings

[`protocols/bindings.zig`](protocols/bindings.zig) is the single checked-in
scanner snapshot, including the optional DMA-BUF and DRM syncobj declarations.
Ordinary builds read it directly. The default Window export reuses the same
declarations without the optional GPU protocol names. Neither selection
changes the pinned patched transport or the exported `xdg-shell.xml` path.

From `wattle-window/`, run `zig build regenerate-bindings` to update the
snapshot, or `zig build verify-bindings` to compare it byte for byte without
editing the tree. The separate `zig build vendor-check` runs the fork’s own upstream suite.
The two binding maintenance steps use the vendored scanner, pinned Wayland
1.26.0 and wayland-protocols 1.49, and the local layer-shell XML. Keep
[upstream notices](protocols/NOTICE.txt) with the snapshot.

A non-grabbing layer popup can opt into `pointer_passthrough`. Its initial
commit installs an empty input region, so passive labels do not intercept taps
or pointer motion. It does not acquire a keyboard lease.
