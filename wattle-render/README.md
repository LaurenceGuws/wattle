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

This is a staged solid-drawing contract, not the complete renderer/backend,
texture, sampled-pixel or frame-submission API. Shared-edge fractional
coverage intentionally differs from the old SDL truncation rule. The legacy
Wattle UI is unchanged until qualified migration.

Run `zig build check` with the repository's pinned compiler and zig-audit.
