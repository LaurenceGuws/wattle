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

Sampled drawing borrows a checked PixelView over alpha8 coverage or straight
RGBA8 bytes (red, green, blue, alpha). Source regions are nonempty and fully
contained. Canvas.drawMask applies a tint; Canvas.drawImage composites RGBA.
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

This is a staged CPU drawing contract, not the complete renderer/backend,
owned-texture or frame-submission API. Shared-edge coverage and alpha-aware
filtering intentionally differ from legacy SDL behavior. The legacy Wattle UI
is unchanged until qualified migration.

Run `zig build check` with the repository's pinned compiler and zig-audit.
