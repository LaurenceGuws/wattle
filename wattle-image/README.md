# wattle-image

Independent bounded static image decoding package. The operator selected
stb_image 2.30 after the comparative Zig/C codec shootout. The qualified formats
are static PNG, 8-bit Huffman JPEG, uncompressed BMP, static TGA, binary
PGM/PPM and GIF static first-frame extraction.
Other selected stb raster formats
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
palette bounds and duplicate pixel-gap consumption. All admitted codecs
now dispatch directly from the admitted format; no generic STB probing.
The JPEG cold header parser has one measured noinline boundary to
preserve entropy-kernel code generation when adding codecs.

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

PNG CRC-32 uses a portable eight-slice table (8192 static bytes),
and Adler-32 groups sixteen byte lanes into bounded 4096-byte blocks.
Both compute the same full IEEE CRC and zlib checksum as the standard
library, with independent reference tests, exact bounds and no
allocation. Every admitted PNG chunk and the complete inflated stream
are still checked. These are implementation optimizations, not weaker
admission or alternative codec paths.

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
top-down RGBA8 by default (PNG 16-bit samples retain their high byte;
PNM samples normalize by Maxval); transfer the
unique Image ownership and release exactly once. The original decoder
output allocation is detached without copying, with a hidden aligned
allocation prefix. No renderer-specific output or matte is implicit. compositeXrgb converts
straight RGBA8 in place to native-endian numeric 0x00RRGGBB, with one
round-half-up encoded-channel composition over the supplied opaque matte. Complete
eight-pixel opaque groups use an exact vector byte permutation to native
XRGB; any mixed group and the tail use the same scalar alpha rule.
There is no opacity pre-scan, extra buffer or changed ownership.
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
covers the full PNG, JPEG, BMP, TGA, PNM and GIF corpora and all Zig allocation failure
positions, limits, concurrency, malformed framing/inflation/entropy, and
exact in-place matte composition. BMP fixtures in tests/bmp-valid.bin and
bmp-invalid.bin are generated from original samples and independent
expected pixels by tests/generate-bmp.py, with no external codec needed.
TGA fixtures in tests/tga-valid.bin and tga-invalid.bin are generated
from original samples, packet framing and independent pixel oracles by
tests/generate-tga.py. Binary PGM/PPM fixtures in tests/pnm-valid.bin and
pnm-invalid.bin use original sample values and independent normalization
oracles, reproducible with tests/generate-pnm.py. GIF fixtures in tests/gif-valid.bin and gif-invalid.bin are generated
by tests/generate-gif.py with explicit LZW code packing and independent
pixel oracles, including dictionary saturation and later-frame scope.
The static GIF path has a separate one-allocation proof. The vendor remains
hand-written C; finite sanitizer/fuzz evidence is not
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
