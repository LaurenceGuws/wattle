# wattle-image

Bounded static image decoding using pinned stb_image 2.30. The qualified formats
are static PNG, 8-bit Huffman JPEG, uncompressed BMP, static TGA, binary
PGM/PPM and GIF static first-frame extraction.
Other formats are unsupported. No SDL, renderer, UI, font, window,
filesystem, application-discovery or image encoder dependency.

`Image.alphaBounds()` measures the smallest visible rectangle from the
current pixels without allocating or mutating the image. Only zero alpha
is excluded; fully transparent RGBA returns no rectangle. Callers decide
whether to use the bounds. Decode does not scan for them automatically.

## Decoder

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
## JPEG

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

## BMP

BMP admits 12-byte CORE (1/4/8/24 bpp), 40-byte INFO, 56-byte V3,
108-byte V4 and 124-byte V5 headers (1/4/8/16/24/32 bpp). Signed
nonzero INFO height permits top-down storage. BI_RGB and 16/32-bit
BI_BITFIELDS are supported, with contiguous disjoint nonzero RGB masks
and optional alpha, each at most 8 bits and within the pixel depth.
Indexed palette extent and optional colors-used agree; every consumed
index is checked. Row padding, exact file/row extent, and the optional
raster-size declaration are validated before allocation. Direct-color
pixel offsets can include up to 1024 gap bytes, ignored. Indexed palettes
have no implicit gap. Explicit bitfield alpha is preserved; BI_RGB32
retains STB's all-zero-alpha-is-opaque convention, otherwise its stored
alpha bytes are preserved. RLE, embedded compressed data, unsupported
DIB variants, embedded ICC profiles and trailing data are refused.
No metadata/color-space transforms are performed. Vendor corrections
fix CORE palette offsets, V3 inline mask handling, unused BI_RGB16 alpha,
palette bounds and duplicate pixel-gap consumption. All admitted codecs dispatch directly from the admitted format; no generic
STB probing.

## TGA

TGA admits raw and RLE indexed, truecolor and grayscale images (types
1/2/3 and 9/10/11). Indexed samples are 8/16-bit with a bounded palette
origin/range; palette entries may be 8-bit gray or 15/16/24/32-bit
color. Truecolor 15/16/24/32-bit and gray8/gray-alpha16 are supported.
All four storage orientations become top-down left-to-right. RGB555
samples retain STB's floor(sample*255/31) conversion; 16-bit color with
one declared attribute bit preserves one-bit alpha, and 32-bit color
preserves stored alpha with descriptor attribute count zero or eight
for compatibility. Gray-alpha16 requires eight alpha bits. Packet
framing and exact decoded sample count are validated before allocation;
the structural count limit bounds RLE packets, not raw pixels. Both
literal and repeated packets are supported, including across row
boundaries. A nonzero palette origin is an index, not a byte offset,
and every lookup is bounded. A standard 26-byte TGA2 footer without
extension/developer areas is optional; those areas, unsupported
interleaving/attribute counts, and other trailing data are refused.
Image placement offsets and ID bytes have no pixel semantics here.
The existing vendor decoder reconstructs pixels; no second decoder.

## PNM

PNM admits exactly one binary P5 grayscale or P6 RGB image. Positive
decimal geometry, Maxval 1..65535, whitespace and comments between
header tokens, and exactly one whitespace byte after Maxval precede the
exact raster span. A whitespace or '#' sample is not a header token.
CRLF is supported within the header but no extra delimiter byte is
consumed after Maxval. Two-byte samples are big-endian. Samples above
Maxval are refused; values normalize in encoded space to the nearest
8-bit value (half up). Gray replicates to RGB, alpha is opaque. No gamma
transform. Plain PGM/PPM, PBM, PAM, multiple images and trailing data
are not admitted. The STB patch retains its bulk sample loading and
channel conversion, corrects Maxval and endian handling, normalizes
within the original input allocation before RGBA expansion, and avoids
an extra full 16-bit RGBA allocation. Maxval255 needs no normalization.
See the Netpbm PGM/PPM specifications for the binary container grammar.

## GIF

GIF admits GIF87a/GIF89a and returns the first image on its logical
screen. Global/local palettes, frame offsets, transparency and all four
interlace passes are supported. The entire block envelope, image
rectangles, palettes, graphics control, comment/application extensions,
subblocks and exact trailer are validated before allocation; the
structural count limit bounds top-level blocks and variable subblocks.
Only the first frame's LZW stream is semantically decoded. Later image
payloads are skipped after structural validation, not certified as
valid LZW. No playback, animation frames, disposal rendering or timing
API. Plain Text and unknown extensions are refused. The first image
starts on transparent black if it declares transparency or has no
global palette; otherwise a partial image uses the global background
color (including index zero). Transparent samples leave the canvas
unchanged. Pixel aspect ratio and metadata are not applied.

The selected STB LZW implementation now uses a bounded 4096-entry
dictionary (frozen when full until clear), iterative prefix expansion,
strict initial clear/EOI and exact output sample count, bounded palette
indices and no invented EOF bytes or extra whole compressed bytes after
EOI. This is a strict first-frame subset, not a universal GIF validator.
The static path allocates only the returned canvas, with bounded local
dictionary/expansion scratch and no animation history/background
allocation or extra image copy.

## PNG

PNG admission verifies every chunk CRC and the complete inflated stream.
Unknown critical chunks and CgBI are refused. Ancillary metadata is ignored
but CRC-checked; APNG returns its static default image, not animation.

## Ownership and budgets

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
top-down RGBA8 by default (PNG 16-bit samples retain their high byte;
PNM samples normalize by Maxval); transfer the
unique Image ownership and release exactly once. The original decoder
output allocation is detached without copying, with a hidden aligned
allocation prefix. No renderer-specific output or matte is implicit. compositeXrgb converts
straight RGBA8 in place to native-endian numeric 0x00RRGGBB, with one
round-half-up encoded-channel composition over the supplied opaque matte. No extra buffer or changed ownership.
The Image format records the conversion, repeated conversion is refused.
Opaque pixels use the identity-composition fast path. The caller may
modify pixels but must preserve the admitted geometry and ownership.

Caller budgets cover encoded length, side, pixels, final output, maximum
simultaneous decoder allocation bytes and PNG chunk/JPEG marker/TGA RLE
packet/GIF block and variable sub-block count (including JPEG restart
markers); BMP, raw TGA and PNM have fixed framing, so that particular count limit is not used. The allocation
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

## Qualification

The static PNG contract includes all 15 legal color-type/bit-depth pairs,
all five filters, transparency, Adam7 and consecutive split/empty IDAT.
The child check covers all six format corpora, exact pixels, malformed
framing, allocation failure/limits, concurrency and in-place matte conversion.
[`fixtures/`](fixtures/) holds the frozen format-specific positive and negative
corpora consumed by the Zig tests in `src/tests.zig`. The accompanying
`generate-*-fixtures.py` files are offline fixture authoring tools. PNG, BMP,
GIF, PNM and TGA generation uses original samples and explicit format encodings.
JPEG generation uses cjpeg, ImageMagick and `stb-jpeg-fixture-reference.c`
compiled against the original pinned STB snapshot. Run
`generate-jpeg-positive-fixtures.py` with a fresh scratch directory and original STB
directory, then `generate-jpeg-negative-fixtures.py` with that scratch directory.
The resulting `jpeg-valid.bin` and `jpeg-invalid.bin` are the reviewed corpora.
Ordinary package checks consume the committed bytes. The vendor is C;
finite tests are not a blanket memory-safety claim.

Build with `zig build check` or import `wattle_image` from the distribution.
