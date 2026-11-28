# wattle-render

The initial native rendering cut borrows an XRGB8888 physical pixel target and
provides opaque clear/fill and clipped local canvases. It requires only Zig's
standard library, not SDL, fonts, a display, or a GPU. The caller owns the
storage, admitted byte budget, exclusive access and presentation lifetime.

A root canvas defaults to physical pixel coordinates. An explicit Viewport
maps a positive logical extent to a contained physical rectangle; fit
preserves aspect by flooring the unconstrained dimension and centering
(odd spare pixel on right/bottom). A child canvas retains its logical origin
and intersects ancestor clips before projection. Solid coverage is half-open
at pixel centres: both edges use the same rounding rule, so adjacent fills
do not introduce gaps or double coverage. Fractional geometry is finite,
checked binary64; the represented edges are projected exactly rather than
rounded independently as position and width. There is no antialiasing here.
Target clear still covers the whole target, including any viewport bars.

A rejected operation does not write pixels. Successful CPU operations write
immediately; later failure is not a rollback. Row padding and trailing bytes
remain untouched. XRGB8888 words are native endian with the unused byte set
to zero on writes.

Sampled drawing borrows a checked PixelView over alpha8 coverage, straight
RGBA8 bytes (red, green, blue, alpha), or native-endian XRGB8888 words.
Source regions are nonempty and fully contained. Canvas.drawMask applies
a tint; Canvas.drawImage composites RGBA or XRGB. An XRGB source ignores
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

Exact one-to-one sampling avoids reconstruction and interpolation for
integral destination origins at identity-scale viewports within the
documented binary64 bound. Nearest and aligned draws share direct
source-over arithmetic. General linear sampling reuses two exact horizontal
source rows in 128-pixel tiles (5,632 bytes of stack-local array storage
for RGBA or XRGB, 2,560 for alpha masks, plus small local values). A uniform mask
tint is applied only after interpolation of coverage. Its source-over
operation uses an exact signed colour correction; RGBA uses unsigned
weighted sums. Both remove the Q32 weight factor only after adding the
rounding term, and share the final channel division. No cache survives
a draw, no heap storage is added, and the original Q16 weights and final
rounding are preserved.
Opaque full-opacity linear reduction at integral source/destination
ratios can bypass general interpolation: at identity viewport scale
and integral destination origin, an odd reduction factor samples a texel
centre and an even factor samples two equal-weight neighbours. Combining
those exact taps in separate packed RGB lanes and rounding once preserves
the Q16 result, including clipped crops and the zero unused output byte.
The measured exact 3:2 reduction on both axes also has a packed-channel
path at identity viewport scale and integral destination origin. Its
alternating quarter and three-quarter Q16 taps combine as weights
9,3,3,1 with one final rounding, including odd clip starts and tails.
Other nonintegral ratios, mapped viewports and partial opacity keep the
general sampled path. This is bilinear sampling, not a new area-resampling
policy.
The old scalar implementation is compiled only into tests as an
equivalence reference.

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
limits. createTexture copies admitted alpha8, RGBA8 or XRGB8888 pixels into tight owned
storage; padding is not retained. updateTexture replaces a contained region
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

The build option backends=all (default) includes all qualified backends;
backends=cpu selects only CPU. These are currently the same graph.
Runtime .auto and .cpu select CPU, .vulkan returns BackendUnavailable, and
availableBackends reports only CPU. Unsupported build choices are rejected.
No pretend Vulkan implementation or dynamic dispatch is introduced.

Shared-edge coverage and alpha-aware filtering intentionally differ from
legacy SDL behavior. Offscreen renderable textures and GPU synchronization
are not implemented. The legacy Wattle UI is unchanged until qualified
migration.

Run `zig build check` with pinned Zig 0.17.0 and zig-audit. The test graph
uses LLVM code generation and Zig's linker. Consumer executables choose
codegen themselves; use LLVM for qualification. Native storage is allocated
through the caller's Zig allocator, with no libc requirement.
