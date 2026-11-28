# wattle-render

The initial native rendering cut borrows an XRGB8888 physical pixel target and
provides opaque clear/fill and clipped local canvases. It requires only Zig's
standard library, not SDL, fonts, a display, or a GPU. The caller owns the
storage, admitted byte budget, exclusive access and presentation lifetime.

Coordinates are integer physical pixels; rectangles are half-open. Child
origins remain unchanged by clipping. A rejected operation does not write
pixels. Successful CPU operations write immediately; later failure is not a
rollback. Row padding and trailing bytes remain untouched. XRGB8888 words are
native endian with the unused byte set to zero on writes.

This is the first staged render contract, not the complete renderer/backend,
texture, fractional geometry or frame-submission API. The legacy Wattle UI is
unchanged until qualified migration.

Run `zig build check` with the repository's pinned compiler and zig-audit.
