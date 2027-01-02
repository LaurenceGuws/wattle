# wattle-render

The CPU renderer borrows an XRGB8888 physical pixel target and
provides opaque clear/fill and clipped local canvases. It requires only Zig's
standard library, not SDL, fonts, a display, or a GPU. The caller owns the
storage, admitted byte budget, exclusive access and presentation lifetime.

The public root exports the common drawing vocabulary and the CPU renderer.
`geometry.zig`, `pixels.zig`, `sampling_mapping.zig` and
`texture_registry.zig` own the shared geometry, formats, inverse sampling
and resource identity. `dmabuf.zig` owns Linux external image metadata and
descriptor checks. Each GPU implementation owns its own image bindings and
submission state. Under `vulkan/`, the offscreen owner coordinates the
shared device and allocations, raster pipelines, compute tile preparation,
and external image transfers. Window and UI modules consume the selected
renderer at build time.

## D3D12 raster

Select `-Dbackends=d3d12` on the Render child or
`-Drenderer-backends=d3d12` on the distribution root for the private
`wattle_render_d3d12` module on Windows x86_64. One explicitly indexed
physical adapter (Shader Model 6.0), direct queue, pipeline and RTV descriptor
heap serve independently owned targets. Whole-target clear and
painter-ordered clipped solid and sampled draws use Wattle's exact
viewport, child geometry and Q16 inverse mapping. Nearest and alpha-aware
bilinear sampling support alpha8 coverage, straight RGBA8, XRGB8888 and
premultiplied ARGB8888. Circular and continuous rounded fills, inset borders
and sampled clips share the exact 8×8 subpixel coverage contract.

- `Renderer.createTarget` admits a bounded RGBA8 UNORM offscreen resource.
  `presentationHandles` lends the DXGI factory, D3D12 device and direct
  queue for caller-owned swapchains. `adoptTarget` acquires an exact
  same-device RTV backbuffer reference at PRESENT state; the caller retains
  swapchain ownership and queues Present after submit on the same direct
  queue. The receipt and DXGI acquisition govern buffer reuse. Capture
  a backbuffer before presentation. Duplicate resource identities on this
  owner are refused.
- `Renderer.createSwapchain` owns a two-buffer DXGI flip-discard chain
  for a caller-owned live HWND. `Swapchain.begin` uses DXGI's current
  index, waiting only for that target's rendering receipt when needed.
  The ordinary `Frame.submit` publishes one ready image. `present`
  uses the caller's synchronization interval and a nonblocking DXGI
  attempt; busy retains the same ready image for explicit retry. A
  successful native status consumes it. `captureReady` is an explicit
  diagnostic capture before presentation; `discardReady` retires an
  unpresented image. Direct operations on chain-owned targets are refused.
  `resize` and `destroy` fence the queue after earlier Present calls,
  release both old buffer references and consume the exact drain receipt.
  A timeout leaves the drain owned for retry. Replacement preflights
  both driver-reflected allocations. A native replacement failure
  releases the swapchain and all its buffers; the owner can retry
  admission or retire. The renderer admits no automatic window,
  fullscreen or pacing policy.
- `createTexture` admits a tightly packed retained payload into one lazy
  shared upload arena. Its committed capacity is the explicitly selected
  total texture budget rounded down to 64 KiB; sorted, aligned spans reuse
  storage without a native resource per glyph. `usage` counts live and
  deferred payloads; `textureBytes` reports actual committed arena bytes.
  Create textures during recording or while unrelated targets execute.
  Updates require idle recording and completion of that texture's last GPU
  use. Destruction revokes the exact handle immediately; recorded and
  submitted draws retain the span through their fences. The empty arena is
  released.
- `begin`, `Frame.clear`, `Frame.canvas`, its child/fill and retained
  rounded and sample/mask operations record bounded geometry in caller order. A mask
  batch rolls back all record counters on refusal. The CPU prepares exact
  Q16 axes and ordered tile references; one raster shader composes encoded
  RGB exactly once per pixel directly into the RTV. Command, coordinate,
  tile-reference and per-target upload limits bound the work. Each target
  owns its lazily acquired immutable frame upload through the fence;
  `frameBytes` reports actual committed upload bytes.
  `Frame.preserve` admits the completed owned image and resets recorded
  draws. Empty preservation needs no copy. Nonempty preservation copies
  the bounding rectangle of the admitted damage to one temporary row-pitched
  GPU buffer, bounded by the target's actual allocation bytes. The same
  shader reads those prior pixels and writes directly to the target within
  the damage rectangle. `preserveBytes` reports the actual temporary
  allocation until its fence retires. Adopted flip-discard images require a
  clear because their content lifetime belongs to DXGI.
  `submit` consumes the recording and returns an occurrence-scoped submission. A different target can record
  and submit while the earlier target's receipt is held. Each target owns
  its allocator, command list and event; `Submission.wait(timeout_ms)`
  consumes the receipt only after its exact fence completes. A timeout retains
  ownership and can be retried. Adopted buffers return to PRESENT state.
- `capture` acquires one bounded diagnostic readback, converts RGBA to
  the caller's XRGB8888 storage and preserves row padding. Clear-based frames have no readback or intermediate colour resource. A timed-out capture
  retains its resource and resumes on the next capture of the same target.
  Destroy swapchains and idle targets before the renderer. The caller
  retains HWND and presentation scheduling policy.

The SDK ABI is translated by Zig and the runtime imports Windows DLLs.
The checked-in DXIL originates from the single `src/d3d12/draw.hlsl`
source using the official Microsoft DXC v1.8.2505.1 Linux x86_64 release
archive (SHA-256
`f2213da1fc99dc8778c8823078e16ba97c7f80f86a1d4520ab1adf4b462bc48c`).
From the Render package root regenerate and validate with that development
tool:

```sh
dxc -T vs_6_0 -E vertex -O3 -Ges -WX -Fo src/d3d12/draw.vs.dxil src/d3d12/draw.hlsl
dxc -T ps_6_0 -E fragment -O3 -Ges -WX -Fo src/d3d12/draw.ps.dxil src/d3d12/draw.hlsl
dxv src/d3d12/draw.vs.dxil
dxv src/d3d12/draw.ps.dxil
```

Update the recorded source and bytecode digests in the shader identity
proof when regenerating a shader.

`zig build d3d12-test-build -Dtarget=x86_64-windows-gnu -Dbackends=d3d12
-Dd3d12-tests=true` builds the native Zig proof executable. Run it in a
logged-in Windows session to exercise exact CPU geometry/padding, retained
textures, all admitted alpha formats, hostile mappings, rounded coverage,
exact preservation, bounded admission, independent fence retirement/reuse,
and textured drawing directly into a
hidden HWND backbuffer. The flip-chain proof executes actual hidden Present,
rotation, independent chains and post-Present resize without showing a window.
Hardware execution is explicitly enabled with `-Dd3d12-tests=true`.

## Shared drawing contracts

A root canvas defaults to physical pixel coordinates. An explicit Viewport
maps a positive logical extent to a contained physical rectangle; fit
preserves aspect by flooring the unconstrained dimension and centering
(odd spare pixel on right/bottom). A child canvas retains its logical origin
and intersects ancestor clips before projection. Solid coverage is half-open
at pixel centres: both edges use the same rounding rule, so adjacent fills
do not introduce gaps or double coverage. Fractional geometry is finite,
checked binary64; the represented edges are projected exactly rather than
rounded independently as position and width. Ordinary rectangular fills use no antialiasing.
Target clear still covers the whole target, including any viewport bars.
`Geometry` exposes this mapping and nested clipping without borrowing pixel
storage. Project to a compact physical rectangle before issuing GPU fills.
For sampled draws, `samplingProjection` keeps the full translated destination
separate from visible coverage. At unit scale, `integral` holds the unclipped
physical rectangle when all edges are integral and fit the signed pixel range.
Clipping never shifts the source origin. Scaled, fractional and oversized
destinations retain the exact logical mapping.

A rejected operation does not write pixels. Successful CPU operations write
immediately; later failure is not a rollback. Row padding and trailing bytes
remain untouched. XRGB8888 words are native endian with the unused byte set
to zero on writes.

Sampled drawing borrows a checked PixelView over alpha8 coverage, straight
RGBA8 bytes (red, green, blue, alpha), native-endian XRGB8888 or
premultiplied ARGB8888 words. Source regions are nonempty and fully
contained. Canvas.drawMask applies a tint; Canvas.drawImage composites
the declared colour representation. Premultiplied ARGB retains its
coverage-weighted colour without applying alpha twice; RGB greater than
alpha clamps to coverage. An XRGB source ignores
the unused high byte. Full-opacity XRGB draws overwrite the destination
without reading it; partial opacity is exact source-over. Filtering
interpolates opaque encoded RGB directly with the same Q16 coordinates
and one final round-half-up. No alpha scan, format conversion or copy is
required for a borrowed wallpaper image.
Both use the same unclipped fractional destination and nearest or bilinear
filtering, plus explicit opacity. Inherited clipping limits writes without
changing sampling coordinates. Source coordinates are rounded half-up to
16 fractional bits after binary64 inverse mapping; nearest selects the texel
at that coordinate, and bilinear interpolates at texel centres. Filtering
clamps to the selected source region, not the surrounding image.

The filter weights alpha and premultiplied RGB together in the encoded byte
domain; source-over to initialized opaque XRGB rounds each output channel
once. Fully transparent contributions leave the target unchanged. This
avoids transparent-colour fringes; it is not linear-light colour processing.
Draws reject overlapping source/target virtual spans before writing. The
caller also excludes aliases through separate mappings and concurrent
mutation. No allocation, retained source pointer or texture ownership is
introduced by a draw.

Aligned sampling, bounded row tiles and exact packed-channel reductions are
implementation optimizations of this same sampling contract. Their admission
conditions and rounding proofs live in `src/sampling.zig` and its tests.
The scalar equivalence reference is test-only.

## Rounded geometry

`Canvas.roundedRect(bounds, RoundedPaint)` draws a rounded fill or an
inset border over the initialized opaque target. The caller supplies a
finite nonnegative uniform logical radius, optional finite positive
stroke width, encoded RGB, and explicit opacity (default 255). The
same exact signed pixel-centre edge mapping snaps the original outer
rectangle independently of its inherited clip. Radii and stroke insets
are rounded to physical pixels on each viewport axis; the radius
clamps to half the snapped side, and a positive border is at least one
physical pixel on each axis. A visible rounded shape admits at most
8192 pixels on either original snapped side and 2048 pixels of physical
corner radius; excess refuses before painting. Empty coverage is a
no-op after ordinary geometry/style validation.

Set `corner_style = .continuous` for a fourth-power superellipse corner,
or omit it for the original quarter-circle (`.circular`). Radius still
controls the size of the corner. The continuous curve has curvature
tending to zero where it meets the straight sides; it is not a larger
radius or an approximation of any platform's undocumented curve. CPU and
Vulkan use the same fixed Q15 normalization for its point samples.

Straight edges use the ordinary snapped rectangle coverage. Rounded
corners use exactly 64 point samples at the odd sixteenth positions
inside a pixel (an 8x8 grid), not a continuous-area or arbitrary-path
contract. The inset border is outer coverage minus inner coverage;
a collapsed inner rectangle means a fill. Multiply that count by
opacity, then apply encoded-domain source-over with denominator
64*255 and one final round-half-up. No separate alpha quantization,
double blending, temporary mask or per-operation allocation. Zero
radius opaque fills use ordinary fill. CPU execution finds disjoint
row spans and evaluates partial corner coverage only where necessary.
No rounded child clip, arbitrary path, per-corner radius or transparent
window-surface guarantee is implied.

After an opaque CPU frame finishes, `Target.finishRounded` applies the
same corner coverage to the entire frame and writes premultiplied ARGB
in place. Its viewport must cover the whole target; callers publish the
result as ARGB and repaint before drawing on it as XRGB again. Use
`Target.finishRoundedBorder` for an inset rim. It partitions the same
coverage between opaque content, rim and transparency before rounding.
`Target.finishRoundedRegion` uses the same finish for an offset viewport
without modifying pixels outside it.

The opt-in private Vulkan frame recorder exposes the same method.
Set `Options.rounded_geometry = true` together with compositing.
A rounded-only owner may reserve zero textures and zero mapping
coordinates; logical texture sampling still requires its own mapping
reservation. A rounded operation consumes one existing command entry,
no texture or coordinate table. Raster uses a dedicated ordered
input-attachment shader with exact integer limb arithmetic; compute
selects a rounded-capable pipeline only for lists containing such
operations. Ordinary lists retain the existing compute shader.
Clear/preserve reset list admission; rounded commands use the same
frame lease, clipping, submission and retained-target ownership.
CPU, GLES and Vulkan composite samples accept an optional `rounded_clip`
with original target-relative physical bounds and the same `corner_style`
as rounded paint (circular by default, or continuous). For visibility,
`try clip.shape()` returns the admitted shape; `shape.rowBounds(y)` gives
half-open nonzero and full spans in original coordinates, and
`shape.coverage(x, y)` counts 0..64 covered samples. The radius clamps
to half the shorter side; the admitted side and radius limits
are 8192 and 2048 pixels. Canvas and physical scissors intersect the bounds
without remapping the source. The 8×8 coverage grid scales byte opacity
(nearest, ties up) before source-over. Each clip covers one sampled image.
Vulkan compute uses the existing `rounded_geometry` admission, including
direct export, and opaque Vulkan owners refuse rounded samples. GLES charges
five coordinate words for a nonzero rounded radius in its existing bounded
coordinate budget. Radius zero is a rectangular scissor. No additional draw
or target is needed.

Overlapping layers at a curved boundary use Vulkan raster
`drawRoundedGroup(region, clip, layers)` on a live physical recording or frame.
Reserve a bounded `Options.group_extent` at owner creation. Each group consumes
one command plus its admitted physical fill and sample layers, and packs its
visible region into the reusable premultiplied scratch image. Layer geometry
remains in output coordinates; the renderer applies the region, preserves
source mapping, and translates the admitted draws into scratch coordinates.
Sample layers may have rectangular clips. The original rounded clip belongs
to the group, so layer `rounded_clip` is refused. Draw ordinary portions and
group regions in painter order, with each region painted once.

The raster command buffer records a transparent scratch pass for all groups,
an image dependency, then the normal output pass sampling each group's result
through its original curve. Imported DMA-BUF layers use the same admitted
source grants and exact submission fence. The scratch image is charged to
`Info.image_bytes`; its capacity is reserved once and reused after retirement.
`GroupBudget` refuses a region or aggregate packing that cannot fit, while
`CommandBudget` and `MappingBudget` retain their normal meaning. Failed group
admission restores the prior list. Ordinary frames skip the scratch pass.
No host capture, upload, wait between passes, or second queue submission is
required. The facility is explicit raster composite admission.

No implicit fallback, application style or retained widget is added.

## Transparent raster preparation

`resizeRgba(source, output, extent, stride_bytes, max_bytes)` resizes a
complete admitted straight-RGBA8 raster into caller-owned straight
RGBA8 storage. This is texture preparation, not rendering into a
retained texture or compositing over a matte. It reuses the Q16
pixel-centre, alpha-weighted bilinear sampler and its bounded two-row
tiles. Quantize alpha with one round-half-up; unpremultiply each RGB
channel using the unrounded weighted alpha, then round once. If the
resulting alpha is zero, RGB is zero. This prevents transparent
coloured fringes. No linear-light transform or area reduction. The
intermediate RGBA8 quantization means later compositing is not claimed
identical to directly sampling the original source over XRGB.

Source and destination must be valid, disjoint borrows including
padding, with the caller excluding separate mappings of the same
storage and concurrent writes. Refuse bad formats, geometry, stride,
storage and byte budget before writing. All output pixels overwritten,
row padding and trailing bytes untouched. No allocation, retained
resource, extra decoder, dependency or implicit output buffer.
Applications can prepare a small density-specific icon in scratch and
upload it once through the existing renderer owner. This does not add
a general renderable RGBA framebuffer backend.

## Retained resources and frame ownership

Renderer.init selects the qualified CPU backend and allocates a bounded slot
table. The caller supplies texture-count, per-texture and aggregate payload
limits. createTexture copies admitted alpha8, RGBA8, XRGB8888 or
premultiplied ARGB8888 pixels into tight owned storage; padding is not retained. updateTexture replaces a contained region
without changing format or identity; destroyTexture immediately retires the
allocation. All operations are serialized by the caller. Upload can allocate;
update, draw and frame operations do not. The usage report counts retained
payload, excluding slot metadata, allocator overhead and borrowed storage.
Texture identities distinguish live owners and allocations, even when a slot
or owner address is reused.

Renderer.begin admits one exclusive Target borrow and optional Viewport.
Frame.canvas yields managed views, whose operations check the exact live
frame identity before accessing pixels. Frame.end and Frame.abort revoke
all copies of the lease and derived canvases; they neither present nor roll
back earlier CPU writes. A failed draw rejects that operation; the caller
must not present an incomplete frame. The owner and allocator must outlive
all operations; target storage must remain alive and exclusively borrowed
until completion. No operation is valid on a destroyed renderer. Texture
uploads, updates and retirement may occur inside a frame. No thread, GPU
submission or compositor release is implied.

A caller may still use a raw Target and Canvas.root/rootMapped for explicit
headless synchronous drawing. Managed and raw canvases share one pixel
implementation. Retained texture drawing requires a live managed frame.
Do not bypass an active frame's exclusive target borrow with a raw canvas.

The child build defaults to `backends=cpu`. `backends=vulkan_raster`
includes the private Vulkan raster module, and `backends=all` includes
both private Vulkan executors. Hardware proofs are selected separately.
The public `Renderer` runtime selects CPU for `.auto` and `.cpu`;
`.vulkan` returns `BackendUnavailable`, and `availableBackends` reports CPU.
The Vulkan modules own their explicit GPU execution and presentation APIs.

Shared-edge coverage and alpha-aware filtering intentionally differ from
legacy SDL behavior.

## Local paired capture and external transfer

A paired capture uses the existing direct raster allocation owner,
not an import of its own exported storage. `createLocalCaptureSource`
admits a fixed local-only role; `Frame.submitLocalExport` returns the
exact produced `ExportWrite`. Producer completion can be exported
for the reservations of sampled inputs, but the local source does not
transfer ownership to FOREIGN, and its memory export and publication
are refused. It stays in transfer-source layout after actual fence
retirement. The caller holds this exact occurrence across presentation
association and capture; retire it with `cancelExport` only after every
capture completes. A superseded write cannot name new pixels. Visible
published scanout remains a separate foreign occurrence and is never
implicitly reacquired for a capture.

The one-shot imported `importCaptureDestination` admits existing
writable packed XR24 or premultiplied AR24 bytes through actual
TRANSFER_DST external capability, allocation and binding. It is not
fresh uninitialized storage. `queueCaptureCopy` requires a real,
signaled borrowed sync-file from the exact destination's read/write
reservation and the caller's exclusive write admission. A pending
or invalid reservation refuses without an enqueue; the renderer does
not block on other consumers. The actual queue transitions FOREIGN to
writable transfer and back to FOREIGN. Only admitted nonoverlapping
damage rectangles (up to 256, equal source/destination extent) are
copied. After the real completion is observed, consume the producer
completion for the caller's destination reservation and retire the
unpublished one-shot imported binding with `cancelExport` and
`destroyExport` before telling the external client it may read or
reuse its allocation. The client owns its original storage.
Unknown enqueue and timeout do not grant a release.

`captureExport` reads a completed local capture to caller-owned typed
packed rows, writes only admitted regions and preserves padding, and
changes no caller bytes until the transfer fence and map succeed.
The shared transfer stores tightly packed admitted regions in a single
GPU copy submission. Sparse damage requires only the sum of their pixel
payloads, so it does not grow transfer storage to the full image extent.
Same-format XR24 or AR24 copies preserve pixel bytes; an AR24 source
may drop alpha into XR24 (the X byte is ignored). XR24 to AR24 is
refused rather than inventing opaque alpha from ignored bits.
For opaque screen or clean capture, use AR24 with an opaque background;
cursor AR24 retains its actual premultiplied fractional alpha. No
additional sampling pass, implicit conversion or scanout borrow.

## Headless GLES

Select the Linux `wattle_render_gles` module with `-Dbackends=gles`
(`-Drenderer-backends=gles` at the distribution root). It links the system
EGL, GLESv2 and GBM ABIs and admits a caller-borrowed DRM render-node
descriptor. One thread-bound surfaceless context owns all of its
independently admitted XRGB8888 DMA-BUF targets and retained textures.
The caller explicitly selects texture-barrier or coherent framebuffer-fetch
destination reads at construction. Both consume the same fragment
compositing math as Vulkan. Device admission requires the actual
corresponding extensions, EGL native fences and a renderable single-plane
modifier for each target.

The renderer admits exact extent, target count/bytes, texture payload,
command and coordinate budgets. Create, select through an exact frame
lease, resize and destroy targets independently. Clear or preserve the
completed local pixels, draw fractional rectangular and rounded fills or
inset borders, and sample retained XRGB, straight RGBA, alpha8 and
premultiplied ARGB with exact nearest/linear mapping. Completed sibling
targets can be sampled while the frame owns the renderer. One-to-one
nearest samples and bounded atlas mask batches use direct texel coordinates.
At unit viewport scale, integral nearest destinations up to 4096 pixels
per side use the exact integer pixel-centre quotient for scaled samples.
Original destination spans and clipped offsets stay in the instance;
fractional geometry, larger destinations and linear filtering retain the
shared Q16 coordinate table. Atlas runs validate the unit viewport once
and clip each contained source crop in integer geometry.
For texture-barrier feedback, eight-pixel tiles track the highest prior
dependency layer. Overlapping operations retain their per-pixel order;
disjoint operations in each layer group by source texture before submission.
A broad operation covering more than 256 tiles orders the entire target,
bounding host tile visits per command. A compact radix order and in-place
permutation preserve the 52-byte instance record. The owner reserves
four bytes per maximum-extent tile and two eight-byte order entries per
admitted command. Coherent framebuffer-fetch uses the direct ordered
submission path. Retired texture identities become stale immediately;
their admitted recorded uses remain pinned through completion. One producer
write occupies the renderer at a time. `Frame.end` submits and waits for
local completion. `Frame.submitExport` queues the selected target and
returns its exact write identity, consuming the recording lease. The owner
holds all admitted resources until `finishExport` observes that write;
a timeout retains ownership for explicit retirement.

The caller exports allocation metadata and an owned DMA-BUF descriptor
independently of rendering. It obtains an owned acquire-fence descriptor
for the queued or completed write, then records publication after queuing
the external commit and before transport flush. `cancelExport` retires
an unpublished write. Each published occurrence accepts one exact signaled
release before its target can be written, replaced or retired. Capture reads
a completed local target into caller-owned XRGB rows. The bounds and
allocation receipts distinguish actual DMA-BUF fd bytes, logical texture
payload, requested GL command/coordinate storage, reserved host scheduling
bytes and driver process memory.

Hardware proofs are explicit with `-Dgles-tests=true`. The Zoo and hardware
proofs take `WATTLE_GLES_RENDER_NODE`, `WATTLE_GLES_MODIFIER`, and
`WATTLE_GLES_READ=texture_barrier|framebuffer_fetch` from their process
environment. Renderer construction itself receives the descriptor and
capability choice.

For the Zig 0.17.0 native AArch64 test compiler issue, the renderer owns an
explicit ReleaseSafe LLVM diagnostic step. From this package root, run
`zig build gles-arm-llvm-proof -Dbackends=gles -Dgles-tests=true`
on AArch64 Linux with the device environment above. Cross-build the same
proof for physical execution using the target's EGL/GLES/GBM headers,
libraries and pkg-config metadata, for example:

```sh
PKG_CONFIG_LIBDIR=/path/to/arm/pkgconfig zig build gles-arm-llvm-proof-build \
  -Dbackends=gles -Dgles-tests=true -Doptimize=ReleaseSafe \
  -Dtarget=aarch64-linux-gnu.2.41 -Dcpu=baseline --search-prefix /path/to/arm
```

The installed executable is `wattle-gles-arm-llvm-proof`. Both steps require
the AArch64 target, GLES hardware proofs and ReleaseSafe. The ordinary test
graph uses Zig codegen.

Hardware proofs cover synchronous offscreen drawing, shared rounded
geometry, sampled sibling targets, exact local capture, queued external
publication, producer and release retirement, and cancellation.

## Vulkan qualification

Packed DMA-BUF admission separates allocation compatibility from the
right to access its contents. The private frame renderer's
`importModifiers` enumerates one-plane modifiers for the exact format and
extent into bounded caller storage, including actual Vulkan external
sampling compatibility; insufficient capacity is an explicit refusal.
`validateImport(DmaBufLayout)` borrows the memory descriptor and validates
the actual driver image, external-memory allocation/bind and sample view.
The transient duplicate binding is charged against the remaining
authored aggregate memory budget and the device allocation-count limit,
then destroyed before return. Temporary pressure is a resource refusal,
not a malformed-layout verdict; no texture, acquire semaphore or storage
alias is retained and no other allocation is evicted. It submits no work and can run independently
of an active frame or pending submission. Neither operation grants
permission to sample the allocation. Use the existing immutable
`importDmaBuf` grant only with an exact signaled acquisition and retire
each read before releasing its backing.


The child build option `-Dbackends=cpu|vulkan_raster|all` selects
CPU only (default), CPU plus the private Vulkan raster module, or CPU
plus both private Vulkan executors. The distribution root spells it
`-Drenderer-backends`. These are module inclusion choices, not a unified
runtime renderer. The common CPU/drawing module remains the exact
shared type owner. Private GPU consumers specialize explicitly.

`zig build check -Dbackends=vulkan_raster -Dvulkan-tests=true`
executes actual offscreen raster hardware proofs; select `all` for both
executors. The separate `vulkan-tests` switch never adds a backend.
When it is false no Wattle Vulkan hardware renderer tests execute. Raster requires a Vulkan 1.1+ graphics device;
compute requires Vulkan 1.2, a graphics/compute queue, shaderInt64,
nonuniform sampled-image indexing, partially bound descriptors and the
admitted descriptor, dispatch, image and buffer limits. Both require the
Vulkan loader, glslangValidator and spirv-val. Linux Vulkan builds link
libc for driver startup. Compute uses Vulkan SPIR-V without a CUDA toolkit.
Wattle host storage uses the caller's allocator. Pinned headers and validated
SPIR-V are acquired only for this opt-in graph. No implicit executor fallback.

The private offscreen owner supports opaque physical fills and bounded
retained XRGB, straight RGBA, premultiplied ARGB and alpha8 images in
one ordered draw list. CPU and GPU
share the owner/slot/generation registry. Allocate a texture identity before
its first complete upload; partial updates require initialization. Draws
may also admit a texture with explicitly staged first-upload bytes.
A timeout leaves the exact upload identity known and prevents mutation or
retirement until the fence completes. The reusable transfer allocation
grows to admitted demand, bounded by the largest of the target, per-texture
payload limit, explicit transfer reservation, and coordinate or compute
work plus the selected upload reservations. Each texture owns an
independent image; raster uses a descriptor set per texture, compute a
shared bounded sampled-image array. The compute layout, descriptor pool
and shader array use the owner's admitted texture and sampled-target
slots, with one unused slot for fill-only owners and an overall limit of
512. The device, pipeline, sampler,
descriptor pool and transfer buffer are shared. The transfer allocation prefers
a host-visible, host-coherent, host-cached memory type admitted by the actual
buffer requirements, with the existing coherent host-visible fallback when
no cached type is eligible. Uploads and readback retain the same synchronization
and allocation budget. Actual aggregate Vulkan allocations are bounded
separately from logical retained pixel bytes.
By default each texture has dedicated device memory. An explicit
`texture_pool_bytes` instead reserves one fixed device-local arena against
the aggregate budget, even before it is allocated. The first successfully
admitted image chooses a memory type from its actual requirements and
commits the arena. All later images must admit that type, size and
alignment and must not require dedicated allocation; refusal does not
grow the arena or fall back. Each image owns one disjoint aligned span.
Only idle retirement returns that span after image destruction. The
allocation stays committed until owner destruction, even with no live
textures. A failed first admission rolls it back. `Info.texture_bytes`
reports actual device allocations, `texture_pool_bytes` the reservation
and `texture_pool_memory_type` the committed type (null if absent).
Fill-only raster owners do not create a sampling pipeline or descriptor pool.
The owner reserves one caller-sized prepared command list (at most 65,536
operations) for both direct borrowed command lists and retained-frame
recording. Raster stores prepared operations. Compute encodes each
operation directly into the command prefix of its cached host work buffer.
Preparation appends mapped coordinates, tile headers and painter-ordered
links. The previous dispatch can still own the separate GPU transfer buffer.
Admission resolves the exact texture identity, crop, clipped
coverage and shader inputs once; no caller geometry borrow survives
admission. A list interleaves opaque fills and sampled textures in
painter order. Invisible operations still validate before becoming
no-ops. Direct lists admit their entire input count; incremental lists
count visible operations. Logical fills use the shared Geometry
projection. Capture is a separate diagnostic transfer.

Vulkan `Canvas.drawTextureMasks` draws an ordered slice of integer alpha8
crops from one texture. Each destination has the crop's logical size.
The frame checks the lease, texture and canvas once for the run and
validates every crop, including invisible ones. At unit scale the visible
rectangle keeps the original sampling origin. Other projections use the
ordinary nearest sampler. Each visible nontransparent mask consumes one
command. A rejected run restores the previous command and coordinate
counts. The slice is borrowed only for the call.

An exact owner/serial recording lease controls the prepared list. Clear
selects a complete replacement image; preserve selects the initialized
contents of the exact current target. Both discard earlier queued drawing
and coordinate counts. Abort abandons the list without changing the
completed image. Preserve refuses an uninitialized or replaced target
and an overlap recording. It allocates no second target. Submission checks the aggregate
coordinate capacity before touching the target. Existing resident images
cannot be updated or destroyed while a list is live. Newly allocated
images may receive their first complete upload during admission, or an
explicitly reserved staged initialization. Uninitialized images without
staged bytes cannot be sampled. An explicit compute overlap
lease (below) may record host-only commands and stage a future update while
a previous draw is pending. Resize, another list and readback require
retirement of the current list. No caller-provided
prevalidated metadata or resource pointer can bypass admission.

Retained source images use unsigned integer byte formats:
R8G8B8A8_UINT for RGBA8 and little-endian packed XRGB/ARGB8888,
with an exact B/G/R component swizzle for packed words; R8_UINT for
alpha8 coverage. ARGB retains alpha and uses the shared premultiplied
composition arithmetic on CPU, raster and compute. Image
format support is admitted explicitly. The shader fetches the original
integer bytes directly, without UNORM-to-byte conversion. Raster uses
B8G8R8A8_UNORM for its target, compute R8G8B8A8_UINT with explicit
BGR0 stores. Both capture exact XRGB bytes; these are offscreen formats,
not presentation-format guarantees. Filtering and compositing arithmetic,
source storage, upload and retirement semantics are unchanged.

The raster shader samples nearest and bilinear crops with integer physical
geometry, bounded to 8192 pixels per side. Rational inverse mapping matches
the CPU Q16 rule within those bounds; bilinear uses exact two-axis integer
weights and one final round-half-up, without requiring shaderInt64. Both
filters share one sampling implementation. The low-level GPU Sample
can orient a raw crop through all eight orthogonal transforms; both
executors share the same oriented-texel coordinate helper. Integral
source rectangles retain their existing direct and mapped paths.
An explicit fractional_source selects a mutually exclusive exact Q16
raw rectangle, validated before clipping. The enclosing texel rectangle
is only the address/filter support: oriented fractional edge intervals
feed the existing bounded coordinate tables, with nearest or bilinear
filtering clamped to the centres of texels intersecting the source.
Nonrepresentable, empty, conflicting or out-of-bounds regions refuse.
Fractional source edges require the existing mapping reservation;
integral fractional_source values normalize to the integral path.
No rotated or cropped intermediate image. Destination geometry is
expressed after orientation; clipping never changes the source mapping.
The explicit physical_fractional destination uses physical pixel edges,
independent of the current logical viewport. Integral values normalize
to the original physical command; genuinely fractional edges use the
same bounded mapped-coordinate admission and exact pixel-centre coverage.
Source padding and the unused XRGB byte are not sampled.
Exact source-over compositing is an explicit owner mode. The target is
also an input attachment, in GENERAL layout; framebuffer-local
dependencies order overlapping draws without another target image.
Consecutive clipped operations with disjoint exact physical rectangles
may share one dependency group. The bounded tracker retains up to 64
rectangles, not their enclosing bounding box. Any overlap with an earlier
member or capacity exhaustion closes the group with a dependency; no
command reordering occurs. Leading fills are raster-ordered writes; the
first sampled draw orders those writes before its input read. Subsequent
fills participate in the same dependency tracking, including ordering
prior input reads before overlapping writes. Source premultiplication, opacity, filtering and
prior-pixel contribution use integer limbs with one final rounding.
Transparent contributions leave the prior pixel unchanged. The opaque-only
owner does not acquire the input attachment or composite shader variant.

Logical sampling is an explicitly admitted mode. Geometry retains the
original translated fractional destination and exact visible coverage.
Integral one-to-one crops in unit-scale viewports use the exact physical
mapping, including offset viewports and nested clips, without axis tables.
All other logical samples retain the shared binary64 inverse mapping; the GPU
consumes Q16 axis tables (one entry per visible row or column, not per pixel).
Tables are built into the existing coherent transfer allocation before recording.
Mapped-axis metadata occupies one separate bounded painter-order lane, sized
to the lesser of the command capacity and half the coordinate capacity.
Aligned samples and fills do not occupy that lane. A zero coordinate budget
still disables logical sampling; a budget of one admits aligned logical draws
but cannot admit a visible mapped sample. Aggregate mapping refusal still
precedes submission, and clear resets both lanes.
The shared inverse mapping evaluates the same binary64 operation order
for scalar coordinates and four-coordinate packed batches, with scalar
tails. No reciprocal approximation or reassociation changes Q16 rounding.
A bounded total coordinate count and prepared-command capacity are
admitted before changing the target. The shader bounds its table accesses; raster requires no float64/int64 GPU
feature. Physical integer commands keep their rational shader mapping.
No separate fractional renderer or implicit CPU rasterization.

The private compute executor is explicitly selected with
`Options.compute_tiles` when its graph is enabled. It owns a UINT
storage image, a 16x16 tile grid, bounded painter-ordered CSR command
links (at most 1,048,576), cached host work and reusable exact
viewport-centre tables. Targets are bounded to 4096 per side, resident
textures to 512; sampled source extents retain the 8192-side bound.
Pairs of adjacent output pixels share list traversal and exact sampling
neighbourhoods, preserving independent prior colour and one-round
source-over. No raster pass/framebuffer is used. A preserve list builds a compact
index of exactly the tiles intersected by admitted commands, in the same
bounded work allocation (one additional index per possible tile). Those
tiles load their prior integer pixels and replay the ordered commands;
other tiles are not dispatched. Empty preservation dispatches no compute
work. Clear retains its whole-target dispatch.

The hardware proof suites have independent process lifetimes. On the
qualified NVIDIA driver a minimal instance-only create/destroy probe
fails at the 27th consecutive instance creation in one process; unlimited
owner recreation is not qualified. Successive and independently retained target images can use one persistent
device, as described below. Public Renderer integration remains outside this slice. Offscreen execution
does not acquire a window connection or implicitly fall back to CPU.

The raster executor uses compatible clear and load render passes over
the same target framebuffer. The load pass preserves completed attachment
contents and applies the ordered operations, including alpha composition.
Both executors restore the completed transfer-source layout.

The opt-in qualification graph also exports a private retained-only
frame recorder, `wattle_render_vulkan_frame`. Its initial physical
target, owner-private prepared command capacity and deferred retirement
capacity are admitted at construction. The frame recorder uses the
underlying list's exact serial; it does not retain a second raw command
list or logical destination storage. Frame admission uses the owned GPU extent,
not a host Target; Viewport.fitExtent supplies the shared aspect-fit
mapping. Applications that already own projected integer rectangles may
instead use `Frame.drawPhysical(command)`, using the existing Vulkan
fill/sample vocabulary. These commands address the whole physical target,
independent of the frame's logical viewport or any canvas clip. Sampled
operations supply the original physical destination and optional physical
clip; source coordinates are not reconstructed from the visible area.
Logical destinations are refused by this entrypoint. It uses the same
physical integer sampling, resource admission, painter order, command
budget and retirement as the existing executor. A mixed frame may record
both logical canvas operations and explicit physical commands. Neither
introduces another list, shader or implicit fallback. Callers must select
the appropriate mapping semantics: a scaled physical rational mapping is
not a substitute for the qualified fractional logical mapping.

A live frame requires an explicit `Frame.clear(color)` or
`Frame.preserve()`. Clear/preserve reset the queued operations; preserve
requires an already completed image, not merely a submitted or presented
frame. Abort discards unsubmitted operations, and end submits once and
waits for the exact fence. Capture is explicit and separate. The caller
owns semantic damage, background restoration, intersecting-content
replay, and the validity of its retained-content witness. The renderer
does not infer application changes or choose a damage-density threshold.

Alternatively, Frame.submit consumes the recording lease and returns
one Submission identified by its owner occurrence and frame serial.
Submission.poll observes the fence with zero wait budget;
Submission.wait waits up to five seconds. False/timeout retains the
same pending ownership. Successful observed completion consumes every
copy of the token and drains revoked textures when no live recording
retains them. Ordinary new frame admission, texture creation/update and
capture refuse pending work even if the physical fence has signaled. Logical destruction remains
possible; physical images stay resident until retirement. Idle allocation
admission, including target replacement, external images and transfer
growth, drains revoked textures before calculating the shared budget. No extra
framebuffer, command buffer, transfer allocation, implicit retry or
background thread is introduced. Owner destruction explicitly drains
outstanding work. A failed synchronous frame lease must be aborted;
Renderer.recover can retire its pending work without resubmission, but
cannot consume an asynchronous token.

Either executor may reserve `cold_upload_bytes` for batched first
uploads during recording (zero retains immediate initialization).
The owner reserves one cached byte arena and at most one entry per
admitted texture. Creation copies tight source rows and aligns each
payload to four bytes. New handles are usable in ordered lists, with
all queued initializations recorded before drawing. They are not
reported physically ready until the exact submission completes.
Clear, preserve and abort discard drawing, not the retained texture's owned
initial bytes; idle destruction cancels the exact unsubmitted entry
and recovers its capacity. An explicit idle `flushUploads` initializes
remaining textures without modifying the last target. Updating a
staged texture requires first completing initialization. Reservation
exhaustion refuses creation before allocating the new image; no
automatic synchronous fallback or growth. Initialization outside a
recording lease remains synchronous. Resize retains queued bytes and
identities.

The compute owner may explicitly reserve
`overlap_upload_bytes` (zero disables overlap) for one full-image staged
update and use `beginOverlap`, `Frame.stageTexture` and `Frame.prepare`.
This distinct frame-owned update copies admitted source rows; clear
or abort discards it. Prepare seals the host list while the previous submission is
outstanding. Only after the prior exact token retires may the sealed
list submit its upload and dispatch together. A cold texture creation
may wait for the earlier physical fence without consuming its token;
later upload failure cannot be mistaken for that draw's completion.
Revoked images stay resident until no host list or submission can
reference them. No second GPU flight, implicit queue or worker thread.
This private Zoo/UI specialization is not a public Renderer replacement.

Target ownership and replacement are explicit. The default
`max_targets = 1` retains the single-target contract. An owner may admit
up to 64 targets including its initial target. Each has an exact
owner/slot/generation identity, extent, owned image/view, raster framebuffer
when applicable, and completed-image state. All targets share the device,
pipeline, textures, transfer allocation, command storage and one execution
lane. `currentTarget` and `targetInfo` identify and inspect exact targets;
`createTarget` adds an uninitialized image without changing selection.
`selectTarget` binds the selected view without copying, clearing, drawing
or allocating execution storage. Raster composite descriptor bindings are
updated for live textures; compute rebinds its storage-image descriptor.
There is no implicit scheduling or concurrent GPU flight. The caller must
retire every recording lease and exact submission before any target
lifecycle operation, even when acting on an unselected image.

`resizeTarget` transactionally replaces one exact target while preserving
its identity; `resize` replaces the selected target. Same-size requests
preserve pixels. On success only the resized target becomes uninitialized.
`destroyTarget` retires an unselected target and invalidates its identity;
the caller must explicitly select a different target before retiring the
selected one. The initial slot is reusable. All fallible allocation and
framebuffer admission precedes rebinding or retiring old storage. The
aggregate byte budget and device allocation-count limit include every
retained target and simultaneous old/replacement allocations.
`Info.image_bytes` sums actual target allocations; `target_count` counts
live targets. Ordinary refusal preserves existing images and selection;
device loss is terminal.

Both Vulkan executors start with up to 1 MiB of their admitted transfer
limit. `reserve_transfer_bytes` overrides this initial capacity and sets
the minimum across execution resize. Zero selects the default. A caller
can reserve its full admitted requirement at construction to avoid later
growth. Compute also accepts `reserve_tile_extent` for minimum host tile
work and the corresponding transfer limit. Host tile work retains its
full reservation.
Uploads, mapped draws, compute dispatch and readback grow the shared
transfer buffer only while idle. Growth rounds up to a power of two,
capped at the limit. If rounding would exceed the available budget, the
owner requests the exact payload.
The old buffer stays live and charged until replacement succeeds. A budget
refusal leaves its binding usable. `Info.transfer_bytes` reports actual
allocation bytes. Smaller submissions reuse the current buffer.

Single-target resize may transactionally replace execution
allocations when their required capacities change. Multi-target owners
retain the initial execution limit, including these explicit minima,
until explicit replacement; ordinary create/resize refuse requirements
outside it. `resizeWithExecution` explicitly permits the selected sole
live target and shared execution reservation to resize transactionally,
even when additional target slots are reserved. Actual extent changes
refuse while another target lives. Retire optional cached targets first;
the renderer never evicts them. The same-size operation is a no-op.
All targets share one transfer buffer. Demand growth and execution resize can replace it.
Command and mapping limits remain fixed; callers must admit sufficient
capacity for their extents and scenes.

The compute owner optionally admits direct completed-target sampling with
`sample_targets = true`. This requires at least two targets, logical
sampling capacity, and `max_textures + max_targets <= 512`. Each admitted
target reserves a separate sampled descriptor slot, not a texture handle
or additional image allocation. The default does not reserve these slots
or request sampled target usage.

`Canvas.drawTarget(id, sample)` borrows the current completed backing of
an unselected target into the exact live ordinary recording. It uses the
same XRGB sampling, crop, fractional projection, clipping, opacity and
painter-order command admission as colour textures. The target identity
is not a historical image snapshot: a successful extent-changing resize
makes it uninitialized until a new draw completes, and destruction
invalidates it. Selected, uninitialized, foreign and stale targets
refuse; overlap recordings and non-compute owners do not admit this
operation. Target selection, replacement and destruction remain
excluded until the recording and its submitted fence retire.

Only admitted visible target samples acquire a read obligation. Clear,
preserve and abort discard unsubmitted borrows. The compute executor
binds the source's current sampled-only XRGB view and transitions it for
shader reads in the same ordered submission, restoring its completed
transfer-source layout before the fence retires. No retained texture
alias, CPU readback, image copy or extra copy submission is involved.
The sampled view retires with its target backing. Target bytes remain
in the aggregate target allocation budget; the ordinary per-texture
byte limit does not constrain this source. Callers choose when to repair
and when to replay directly. A read borrow does not establish a WSI
presentation or external release receipt.


### Private Wayland WSI qualification

The explicitly selected Linux graph `-Dbackends=all -Dvulkan-wsi=true`
admits independent opaque XDG surfaces on one GPU owner, with caller-owned
physical extents and presentation geometry. It requires
Vulkan KHR Wayland surface, surface maintenance1, swapchain and swapchain
maintenance1 support, including present fences. The caller supplies actual
libwayland ABI objects with a lifetime pin and exclusive foreign-call
turns; the renderer neither owns the connection nor depends on the window
package. The selected ready retained image is copied on-GPU into an
admitted BGRA FIFO swapchain image. No CPU image upload, implicit
fallback or alpha presentation are implied. Window's opt-in fractional
WSI role negotiates density and supplies the physical image extent; the
renderer owns no viewport or scale policy. Without
this build selection the offscreen graph includes no Wayland WSI imports
or per-surface presentation storage.

Each admitted presentation binding owns its VkSurfaceKHR, swapchain,
semaphores and presentation fence on the exact retained target. The
initial surface bootstraps device/queue selection. Added surfaces must
support that same selected queue and belong to the same live libwayland
connection as the other bindings. Duplicate proxy and target bindings
refuse. `attachWsi` does not select or draw the target. Its exact
`PresentationId` combines the target occurrence and a monotonic binding
serial; detach/rebind never revives an older receipt, even if the target
is retained. `detachWsi` retires a binding without altering its target
or texture resources; destroyTarget refuses a bound target. The caller
holds the corresponding exact surface pin and foreign-call turn until
the binding is retired. For terminal whole-owner teardown all its live
surface pins must remain valid and the shared connection's exclusive
retirement turn must cover destruction.

Only the selected binding can submit or recover work. No selection,
target mutation or binding lifecycle operation is admitted while the
shared command lane has outstanding GPU obligations. A parked binding
is idle in that lane even if the compositor has not sent its frame
callback. Applications may maintain independent frame callbacks and
cadence; this is not concurrent GPU flight or implicit scheduling.
`presentSurface` and `recoverSurface` require the exact selected binding;
accepted/rejected enqueue receipts identify it. `currentPresentation`,
`presentWsi`, `recoverWsi` and `swapchainInfo` operate on the selected
binding; `presentationInfo` also inspects a parked occurrence. Surface
loss is a terminal binding fact, not automatic device loss; a failed
shared Wayland connection is terminal for every role on it.

`WaylandSurface.limits` explicitly admits a maximum image count (1..8)
and maximum combined logical BGRA payload of the current and candidate
swapchain. The owner-wide `Options.max_wsi_payload_bytes` bounds the sum
of live bindings' entire reservations (null admits only the initial
surface's reservation). Attach refuses before creating a Vulkan surface
if the sum would exceed the limit. Detach returns the reservation.
`presentationUsage` reports aggregate binding count, reserved bytes
and currently admitted payload, separate from explicit allocation sizes.
Before replacement, reserve the old admitted image payload
plus the maximum accepted new image count times its tight extent.
A budget refusal does not retire the old swapchain. Vulkan may allocate
more images than requested; an inadmissible returned count refuses and
destroys the replacement, and the previous chain is already retired by
the create attempt. `swapchainInfo` reports current admitted generation,
count, logical bytes, limits and peak reservation. These are **not**
physical device-memory commitments: Vulkan owns swapchain allocations,
padding and old displayed-generation retention. `Info` and
`max_allocation_bytes` continue to describe only Wattle's explicit
device-memory allocations and reservations, not driver-owned storage.

`presentWsi` consumes the idle execution lane and a completed target.
It observes the exact copy and presentation-resource fences before
returning an accepted or rejected enqueue receipt; neither receipt
asserts scanout or presentation time. An admission error can retain an
acquired image, queued copy or enqueued present. `recoverWsi` explicitly
retires the outstanding phase; null indicates no completed enqueue.
Cancellation drains the owned semaphore on the queue and waits for
its fence before releasing the exact image. Unknown release results
retire the fully synchronized chain rather than issue a second release.
A timeout preserves the exact outstanding phase and refuses mutation.
An unresolved enqueue does not admit unsafe destruction. Surface loss
is terminal for this presentation surface; device loss is terminal
for the GPU owner. The finite private diagnostic controller bounds
process lifetime; individual foreign WSI calls may block. No
queue/device-wide idle fallback or implicit scheduling. See the
[Zoo live benchmark](../zoo/README.md#private-live-wsi) and its
independent-surface qualification for actual proofs. Genuine device loss and other driver families are not
yet physically qualified.

### Private explicit DMA-BUF image import and export

The opt-in Linux graph `-Dbackends=all -Dvulkan-dmabuf=true`
admits an explicit physical DRM render-node identity and a bounded
export-image count (1..32). An owner selects export or driver WSI,
not both. Admission requires Vulkan 1.2, the selected external
memory/semaphore and DRM modifier extensions, and actual
single-plane explicit-modifier export capability for the selected usage. No opaque
Vulkan timeline FD is assumed to be a DRM syncobj. The renderer
has no Wayland transport dependency.

`createExport` owns dedicated allocation and reusable copy recording
under the same allocation budget as other renderer resources.
Pass `.{ .modifier = modifier }` for device-local memory. Set
`.memory = .host_coherent_nonlocal` to require host-visible, coherent
memory outside device-local heaps. Placement does not select a modifier.
An incompatible memory request returns `MemoryTypeUnavailable`.
`ExportId` identifies an exact allocation occurrence; `ExportWrite`
identifies one producer submission. `exportMemory` transfers an
owned duplicate of the allocation's retained DMA-BUF descriptor,
with checked layout and extent. Export memory only once per allocation;
subsequent descriptors preserve that kernel object's identity. Caller
retains the allocation while any external import references it. `queueExport`
copies the selected completed target on the GPU, with explicit
FOREIGN ownership transitions. The copy recording is reused only
for the exact live source image and layout history; source retirement
invalidates it. The copy path requires no CPU image transfer.
The prior published write requires its exact external release
sync-file; Vulkan consumes only a duplicate of that fd.

Both executors admit direct external rendering with
`supportsRenderExport`, `createRenderExport` and
an exact `beginExportList` / `Renderer.beginExport` lease followed by
`Recording.submitExport` (also `Frame.submitExport`). Compute requires
an exportable RGBA8 UNORM storage image. The tile shader keeps integer
color arithmetic through blending and writes normalized B, G, R, zero
channels for XRGB8888 memory order. Only full redraws are admitted.
Reserve tile workspace with `reserve_tile_extent` when the export can
exceed the internal target. A 1×1 internal target then suffices for
an export-only scene. The compute path allocates no framebuffer or
copy command for the export.

Raster allocates the image as a color attachment, with input-attachment usage
when source-over is selected. Its own extent controls clipping, canvas
geometry and command recording, independently of the selected internal
target. A direct-export lease cannot submit to another export or the
ordinary target. The selected internal image is not resized, written
or copied by this submission. The same admitted painter-order commands
render directly into the exported allocation, and the same export
receipt and fence owner governs its lifetime. The shared output
descriptor is restored to the internal target after the exact producer
fence. Copy and direct-render destinations remain distinct explicit
capabilities; neither operation silently substitutes the other.

Direct exports default to XRGB8888, with a zero ignored X byte.
`supportsRenderExportFormat` and `createRenderExportFormat` also admit
explicit premultiplied ARGB8888 on a composite raster owner. The exact
format accompanies the extent and layout in `ExportInfo`. A normal RGB
clear or fill is opaque in ARGB; `clearTransparent` starts a full redraw
from transparent black and is refused on ordinary or XRGB targets.
Sampling, opacity and rounded coverage retain premultiplied source-over
alpha in that same attachment. The existing raster pipelines specialize
for alpha only when the first ARGB export is admitted; ordinary raster
execution does not branch on the destination format. No separate export
owner, copy or consumer-side alpha repair is required. Copy exports and imported writable
destinations remain XRGB; ABGR output is not admitted.

`renderExportModifiers(format, extent, destination)` enumerates the same actual
single-plane exportable raster attachment capabilities as
`supportsRenderExportFormat`, without requiring sampling import capability or
allocating storage. The caller supplies bounded modifier storage; insufficient
capacity refuses without modifying it. Consumer-specific modifier intersection
remains the caller's decision. Unsupported output formats return an empty list.

A caller that owns fresh, uninitialized packed XRGB8888 DMA-BUF
storage may instead use `supportsRenderImport` and
`importRenderExport(DmaBufDestination)`. The caller attests the exact
render-device identity, single-plane layout and exclusive writable
grant, with no prior foreign access in flight. No allocation policy
or window-system dependency enters this module. Import binds a dedicated
Vulkan memory object to a duplicate of the original descriptor, retaining
the same kernel backing identity for all subsequent `exportMemory`
duplicates. Validate actual modifier, plane layout, FD size, memory
requirements, import capability and memory-type intersection. Charge
the full backing size to the existing export budget; reject live aliases
against both exported images and sampled imports. First use discards
uninitialized contents; later writes use the same FOREIGN transitions,
exact release and full-redraw contract. No source upload, image copy,
new export object identity, implicit fallback or consumer authority.
The caller may retire its original allocation only after the imported
destination's exact destruction and every foreign read have retired.

This direct-render lane requires a complete clear/redraw at the export
extent, initialized owned or admitted imported textures and a compatible
explicit DRM modifier. It refuses preserve, pending cold uploads and
the compute executor. A pending external release returns
`ExportBusy` instead of queueing an indefinite consumer wait.
`releaseReady` inspects the exact published write's borrowed release
sync-file without waiting, transferring ownership or changing the
allocation. The caller can monitor readiness through its existing
event loop. Submission and destruction still validate the receipt. A
refused recording may be aborted or retried; an accepted submission
consumes it. Compute's integer storage-image export compatibility is
not established. No arbitrary application buffer import or physical
display ownership is implied.

Explicit raster source import is opt-in through `DmaBufOptions.max_imports`
(default zero, at most 64 and no more than `max_textures`). It is not
admitted with compute tiles or the shared texture memory arena.
`supportsImport` queries actual modifier-specific sampled-image import
capability for the selected packed source format. `importDmaBuf` borrows
one explicit single-plane XRGB8888 or premultiplied ARGB8888/ABGR8888 DMA-BUF
descriptor, caller-attested matching render-device identity,
extent, modifier, stride, offset and completed acquire sync-file. The
-1 acquire sentinel requires the caller's proof of completion. Pending
acquires are refused, never waited on by admission. The caller must
serialize the descriptor borrows and grant immutable exclusive GPU
access in FOREIGN/GENERAL ownership until explicit retirement.

Import binds the original storage with a dedicated Vulkan memory import
and the declared packed format's matching UNORM view: BGRA for XRGB
and ARGB, RGBA for ABGR. Modifier admission queries that exact format.
XRGB ignores the X byte; ARGB and ABGR retain premultiplied alpha
and require composite execution. GPU texture metadata distinguishes these
external formats from uploaded pixel formats. The raster pipeline
decodes normalized samples to byte values and lifts premultiplied colour
into the existing integer composition/filter denominator without
multiplying by alpha twice. Invalid RGB greater than alpha clamps to
coverage. There is no upload, image-copy or conversion pass. Only a duplicate
of the borrowed memory/acquire descriptor is consumed by Vulkan.
Import uses the existing texture registry; the full backing byte charge
is separate in `Info.import_bytes` and included in the aggregate memory
budget. Imported texture count is reported by `Info.import_count`.
Duplicate live kernel backing identities and exact owned-export aliases
are refused. This is not general detection of independently minted
driver aliases or proof of exporter provenance.

Each submission acquires each admitted sampled source once, waits on its
first-use binary acquire semaphore, then returns it to FOREIGN/GENERAL
after the recorded reads. Subsequent submissions may sample the same
exclusive immutable grant without consuming its acquire twice. The
ordinary target and direct export both use this source contract.
The raw owner's `releaseImportedTexture` and the frame owner's
`retireTexture` succeed only after the last exact GPU fence has been
observed and no recording is live. Retirement revokes the texture and
returns the completed grant. By default it also destroys the image.
Deferred `destroyTexture` remains a
distinct logical revocation of owned textures. Neither aborting a
frame nor generic texture destruction releases an import. Imported
texture updates and owner destruction with outstanding imports are
refused. Failed or unknown GPU work retains the obligation.

For recurring packed buffers, supply a zero-initialized `DmaBufBinding`
in `DmaBufSource.binding`. Keep its address stable and its original backing
alive until `binding.deinit()`. An active grant makes deinit return
`ImportBusy`. After retirement only an idle image, memory and view can
survive. The producer may write again. Reuse requires the same renderer,
kernel backing, size, format, extent, modifier, stride and offset. Each
grant validates its own acquire and receives a new semaphore, descriptor
set and texture generation. A failed admission can discard idle storage
but cannot consume the caller's grant.

`Info.idle_import_bytes` and `idle_import_count` report this separate
charge. Active and idle images share the allocation, texture and import
limits. New imports evict idle images for aliases and capacity. Target,
export, owned texture allocations and transfer-buffer growth reclaim idle bindings before reserving
memory. Renderer teardown clears remaining idle bindings. No idle image
keeps a protocol read active or grants permission to sample its contents.

The source retirement receipt is CPU-observed completion, not a Wayland
release event or an exported asynchronous source-release fence. The
caller must own the surface occurrence, all readers and release merger.
Concurrent foreign readers, incomplete acquire fences, arbitrary
multi-plane formats, cross-device import and physical compositor
integration remain unqualified. Same-device external source admission
is exercised by the colocated GPU tests; actual client composition
and protocol release ownership are Snowman's consumer qualification.

Extract the exact binary producer completion with `exportCompletion`
(owned sync-file or -1 already-signalled sentinel). On known
allocation refusal the extraction can be retried; a consumed
signal cannot be extracted twice. Record `publishExport` only after
the caller has queued the entire external commit and before
dispatch or flush. `pollExport` observes the corresponding producer
fence without waiting; `finishExport` uses the bounded fence deadline. The caller may cancel a write only while unpublished,
with no queued external commit referring to it, and after exact
producer retirement. Cancellation timeout retains the obligation.
Retiring an export requires its producer retired, all external
imports retired and its exact published release signalled (or no
external use for a locally cancelled/unused image). The owner
refuses deinit with live exports. No general recovery from actual
device loss or unknown enqueue is promised; the finite controller
supervises terminal process lifetime. No private vendor ioctl
dependency or implicit scheduling.

The retained renderer uses independent texture and shared frame
descriptor sets for raster sampling; changing a target does not
rewrite every texture descriptor. Compute ownership is unchanged.
Actual private opaque scale-one XDG copy qualification and independent
surface comparisons are described in [Zoo](../zoo/README.md).
Direct raster export also has a source-colocated hardware lifecycle
proof, and independent same-storage GPU import qualification on NVIDIA
with opaque and straight-alpha composition. These are private
qualification seams, not a public GPU API.
Other device families, fractional/alpha/layer-shell GPU presentation,
physical scanout and arbitrary device/peer loss remain unqualified.

Build with `zig build check` or consume `wattle_render` from the distribution.
See [drawing benchmarks](bench/README.md) for isolated measurements.
