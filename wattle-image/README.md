# wattle-image

Independent bounded static image decoding package. The operator selected
stb_image 2.30 after the comparative Zig/C codec shootout. This first
qualified cut is PNG only; JPEG and other selected stb raster formats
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
```

The encoded slice is borrowed throughout the synchronous call and must
remain immutable. Every returned allocation is Zig-owned, tight
top-down RGBA8 (16-bit samples retain their high byte); transfer the
unique Image ownership and release exactly once. The original decoder
output allocation is detached without copying, with a hidden aligned
allocation prefix. No renderer-specific output or matte is implicit.

Caller budgets cover encoded length, side, pixels, final output, maximum
simultaneous decoder allocation bytes and chunk count. The allocation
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
Child check covers the full corpus and all Zig allocation failure
positions, limits, concurrency and malformed framing/inflation. The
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
