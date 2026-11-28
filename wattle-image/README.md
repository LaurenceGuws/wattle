# wattle-image

Independent bounded static image decoding package. The operator selected
stb_image 2.30 after the comparative Zig/C codec shootout. The qualified formats
are static PNG and 8-bit Huffman JPEG. Other selected stb raster formats
will earn their own format gates. No SDL, renderer, UI, font, window,
filesystem, application-discovery or image encoder dependency.

The exact existing Wayspot vendor pin is retained under vendor/stb with
its original license and provenance, and the complete local WATTLE.patch.
One private C translation unit, compiled with the consumer's target and
optimization mode, no separate codec library or translate-C step.
The narrow patch retains stb's DEFLATE, filtering and pixel reconstruction.
It admits only exact inflated scanline length, rejects artificial EOF and
incorrect zlib window/footer/checksum, validates palette indices before
lookup, handles zero-length IDAT and fixes the 16-to-8 OOM cleanup.
The Zig framing validator checks the whole container, every chunk CRC,
static IHDR/PLTE/tRNS/IDAT/IEND ordering and geometry before allocation.
JPEG uses the same allocation owner and geometry admission. Its separate
bounded marker/scan validator checks a single SOF0/SOF1/SOF2 frame,
1/3/4 components, integral sampling, table definitions/references, unique
scan components, sequential/progressive spectral and refinement ordering,
restart sequence and exact EOI. Metadata is bounded but not interpreted
for ICC or EXIF orientation. The narrow vendor changes refuse synthesized
entropy bits, incomplete MCU/restart intervals, excess scan data and
invalid marker recovery; coefficient storage narrowing is checked and
the existing scalar IDCT uses widened intermediates. JPEG output retains
STB's existing color conversion, including its supported grayscale and
CMYK/YCCK paths. Arithmetic-coded, lossless, hierarchical, delayed-height,
12-bit, fractional sampling and quantization-table redefinition after
scans are not admitted. Coefficient products outside the vendor's signed
short storage are refused. This is an explicit supported subset, not a
universal JPEG validity proof. JPEG has no general integrity checksum;
a changed but decodable stream is not necessarily invalid.

There is no second decode or checksum bypass. Unknown critical chunks
and CgBI are refused. Ancillary metadata is ignored (but CRC-checked);
PNG output is the static default image of APNG, not animation. This is
not an ICC/color-management or all-ancillary-semantics validator.

```zig
const image = @import("wattle_image");

var decoded = try image.decode(allocator, .png, encoded_bytes, .{
    .max_encoded_bytes = 4 * 1024 * 1024,
    .max_side = 1024,
    .max_pixels = 1024 * 1024,
    .max_output_bytes = 4 * 1024 * 1024,
    .max_allocated_bytes = 32 * 1024 * 1024,
    .max_chunks = 4096,
});
defer decoded.deinit();
// decoded.width, decoded.height, decoded.pixels (tight straight RGBA8)
// Optional explicit matte composition, in the same allocation:
try decoded.compositeXrgb(.{ .red = 0, .green = 0, .blue = 0 });
```

The encoded slice is borrowed throughout the synchronous call and must
remain immutable. Every returned allocation is Zig-owned, tight
top-down RGBA8 by default (16-bit samples retain their high byte); transfer the
unique Image ownership and release exactly once. The original decoder
output allocation is detached without copying, with a hidden aligned
allocation prefix. No renderer-specific output or matte is implicit. compositeXrgb converts
straight RGBA8 in place to native-endian numeric 0x00RRGGBB, with one
round-half-up encoded-channel composition over the supplied opaque matte.
The Image format records the conversion, repeated conversion is refused.
Opaque pixels use the identity-composition fast path. The caller may
modify pixels but must preserve the admitted geometry and ownership.

Caller budgets cover encoded length, side, pixels, final output, maximum
simultaneous decoder allocation bytes and PNG chunk/JPEG marker count
(including restart markers). The allocation
cap includes intermediate buffers, output and metadata, including both
old and new allocations during realloc; excludes caller input, stack,
allocator overhead and unrelated memory. Hard implementation ceilings
are 64 MiB encoded, 16384 side and 67108864 pixels. A smaller caller cap
wins. There is no ambient fallback. The private STB allocation callbacks
borrow a per-call stack owner through thread-local state; independent
threads are independent, same-thread reentry is refused. Allocator
failure/limit errors are explicit; residual vendor allocations cause a
DecoderContract error and the complete temporary owner is retired.
The caller owns cancellation/scheduling and the output lifetime; there
is no resident or implicit asynchronous work.

The static PNG contract covers all 15 legal color-type/bit-depth pairs,
all five filters, transparency, Adam7 and arbitrary consecutive IDAT
split/empty chunks. Exact current fixture bytes and independent expected
pixels are in tests/valid.bin, negative cases in tests/invalid.bin,
with reproducible original generator tests/generate.py (Python zlib
only for explicit regeneration, never needed by ordinary builds).
JPEG fixtures in tests/jpeg-valid.bin and jpeg-invalid.bin are generated
from original small PPM/PGM data via cjpeg and ImageMagick; the exact
original pinned STB reference produces the frozen RGBA oracles. Explicit
offline regeneration uses generate-jpeg.py and generate-jpeg-negative.py,
with jpeg-reference.c; none are normal build dependencies. Child check
covers the full PNG and JPEG corpora and all Zig allocation failure
positions, limits, concurrency, malformed framing/inflation/entropy, and
exact in-place matte composition. The
vendor remains hand-written C; finite sanitizer/fuzz evidence is not
a blanket memory-safety claim. Strict verification costs CPU versus
unmodified permissive STB; measured references and current scope are
recorded in the workstream. Further codec work is not authorized to
remove validation to improve benchmark numbers.

Build independently within the complete distribution with
`zig build check -Doptimize=ReleaseSafe`, or consume the exact
`wattle_image` module exported by Wattle's root. Only importing/linking
this module introduces its private C decoder. The native renderer and UI
do not depend on it. Future native replacements must match behavior and
bounds, improve the measured cost and simplify ownership; no dual runtime
backend or hidden fallback is introduced.
