# wattle-text

`wattle-text` is a bounded reusable Zig text-production module: font loading, metrics,
fallback selection, OpenType shaping, source-cluster identity, glyph lookup, natural
alpha rasterization, and caller-sized generated glyph geometry.

It deliberately stops before presentation. Its optional bounded segment and visual line layouts supply retained
glyph/caret geometry, with independently selected Unicode mechanisms.
Paragraph wrapping and presentation remain separate. Windows, widgets, terminal cells, line wrapping,
clipping, GPU resources and application layout belong to its callers.

## Boundary

The public module is `wattle_text`.

- `FontSet` owns one primary font plus an ordered bounded fallback list.
- `ShapeBuffer` owns reusable bounded HarfBuzz shaping storage.
- `shape` accepts Unicode scalar values plus caller-defined source-cluster IDs
  and returns positioned glyphs borrowing caller storage.
- `shapeDetailed` uses the same face selection and shaping path, with
  optional explicit horizontal segment direction and caller-owned cluster
  span storage. The ordinary `Glyph` and `Run` layouts are unchanged.
- `shapeItem` shapes an explicit scalar range, face, ISO 15924 script
  tag and direction with surrounding paragraph context.
- `ligatureCarets` queries a configured face's actual OpenType GDEF caret
  positions; it does not calculate a text-field caret.
- `faceFor` and `glyphForCodepoint` expose low-level face/glyph lookup when a
  caller does not need shaping.
- `faceCoverage` queries an explicitly chosen face without changing it,
  distinguishing exact variant coverage, nominal variant fallback and absence.
- `rasterize` returns a tightly packed bounded alpha mask at the configured font
  size with the glyph's natural bearings. It does not rescale or crop to fit a
  presentation box.
- `generated` owns the repository's Kitty-derived box/block/Braille/sextant/octant,
  Powerline, progress/spinner, and branch masks from explicit caller-supplied geometry.
  The ordinary `rasterize` API requires only a target width and height; callers may use
  terminal cells, editor cells, or other layout boxes. Kitty/OSC-specific sizing stays
  explicit in the narrower box/Powerline/progress/branch APIs. These are glyph
  production, not a rendering backend.

Retained FreeType and HarfBuzz state is opaque to consumers. Allocation
ownership and shaping/raster ceilings are explicit in the API.

### Detailed shaping facts

For one nonempty horizontal segment, `shapeDetailed` returns its actual
HarfBuzz direction and contiguous monotone cluster spans in glyph-output
order. Each span contains half-open scalar indices into the original
input and glyph indices into the returned run. Caller cluster labels
remain exactly those returned by ordinary shaping, including repeated
or unordered labels; they are not interpreted as scalar indices.
A null direction uses HarfBuzz's existing segment-property guess;
explicit LTR/RTL sets direction before that guess. Reusing the buffer
does not carry the request into a subsequent shape call.

The caller provides disjoint glyph/span output storage; both arrays are
unchanged on admission failure. The detailed path refuses unsupported
direction, empty or incomplete cluster partition, nonmonotone groups,
overlapping input/output or insufficient capacity. It does not allocate
extra retained state or extend ordinary glyph records. These spans
express HarfBuzz shaping groups, not Unicode grapheme boundaries, script
itemization, individual ligature-component positions, or bidi line
ordering. A caller must itemize an actual multi-run line separately.

`FontSet.ligatureCarets(face_index, glyph_id, direction, storage)`
returns the initialized prefix of actual GDEF caret coordinates in
configured 26.6 font units, including the face's bitmap-strike scale.
At most 64 positions are admitted per glyph; missing table entries
return an empty slice. Invalid face/glyph, excessive count or
insufficient storage refuse without changing caller bytes. The
coordinates are unshaped: placement, kerning, direction and component
mapping must be resolved by the later layout owner. No evenly spaced
caret fallback is implied. Drawing, wrapping, hit testing and Unicode
boundary mechanics are separate from this low-level contract.

### Contextual item shaping

`FontSet.shapeItem` accepts a complete validated scalar sequence
and a nonempty half-open item range, an explicit configured face
index, canonical four-letter script tag and horizontal direction.
Only the selected range emits glyphs. HarfBuzz receives the supplied
surrounding context via its item-offset API, and paragraph start/end
flags reflect the range. The item uses language-neutral `und`;
language-specific shaping policy is not inferred from the host.
A syntactically invalid tag or invalid face/range refuses.

Glyph source labels preserve their caller-defined full-input
identities; returned scalar spans are relative to the item start.
Input/context and both destination arrays must be disjoint.
Capacity, missing selected-face coverage and invalid glyph/cluster
results refuse without publishing either array. As in existing
coverage selection, explicitly unsupported variation selectors may
use nominal bases on that selected face. No implicit face retry,
font substitution or fabricated glyph. This API does not determine
grapheme-safe or script-safe item ranges; the caller supplies them.
Contextual joining across adjacent face items is preserved where
HarfBuzz supports it; cross-item ligatures or full script-specific
language behavior are not guaranteed. The original shape and
shapeDetailed paths remain independently specialized, without
contextual item work or layout dependencies.

### Retained mixed-direction visual line

The optional `wattle_text_visual` module prepares one bounded, unwrapped
UTF-8 paragraph using the same Text font owner and Unicode 17 grapheme,
bidi and script modules. It retains glyphs, visual runs, logical
grapheme boundaries and visual caret stops in caller-selected arrays.
No layout heap allocation or retained caller text borrow occurs.
The caller provides reusable scratch, live fonts and storage.

```zig
const value = try storage.prepare(font, shaper, &scratch, draft, .{
    .base = .auto_ltr,
    .missing_carets = .interpolate,
});
const drawing = try value.drawing(font);
const caret = try value.caret(byte_offset, .downstream);
const intervals = try value.selection(start, end, interval_storage);
const hit = try value.hitTest(pointer_x_26_6);
```

Maximum 512 source scalars and 2048 bytes, 512 items, 1024 glyphs,
1024 visual stops and 513 logical boundaries. A caller may select
smaller backing capacities. Visual runs and stops are left-to-right
visual order, retaining original logical byte ranges, face identity,
script, level, glyph ranges and physical 26.6 pen positions. The logical
boundary map identifies both affinities; `unavailable_stop` denotes
absence. An endpoint with only one admitted stop serves either
affinity. Equal-x hit testing is deterministic. A selection may yield
multiple disjoint advance intervals; touching spans coalesce. No
font discovery, clipping, keyboard policy, IME or rendering is implied.

The planner preserves extended graphemes and shaping context, including
attached joiners removed from bidi ordering. It intersects concrete
Script_Extensions constraints across each grapheme and selects compatible
neighboring script context within an embedding level. Emoji and
unconstrained private-use glyphs shape as Common, with exact configured
font coverage. Same-level paired Common brackets use the opener's
script. Each grapheme uses ordered configured face selection; compatible
ASCII spaces may reuse an adjacent same-script/level face with exact
coverage. Printable ASCII with full primary coverage has a direct
identity-order plan. Contextual items retain original surrounding text.

The scalar-level `admitsControl` predicate is shared with callers
projecting display text; it does not promise full layout admission.

This is a deliberately bounded field-layout admission, not a claim
of arbitrary paragraph rendering: unresolved/conflicting scripts,
missing whole-grapheme font coverage, unattached controls, explicit
bidi formatting controls, split grapheme levels and excessive bracket
depth refuse. No invisible replacement glyph, arbitrary script choice
or scalar fallback is supplied. Applications must choose how to admit
unsupported input and supply appropriate fonts.

Strict caret geometry is the default. The explicit `interpolate`
policy estimates only missing logical grapheme stops, evenly between
admitted exact visual anchors, in visual order. Every estimated
stop is tagged `interpolated`, and `estimatedCount()` reports the
number. Exact cluster and usable GDEF positions are unchanged.
`complete()` means every logical boundary has geometry, not that
all positions are font-provided. The original segment API remains
strict. Both owners share the same geometry implementation;
`deriveGeometry` also admits structurally validated detailed item
results with caller-supplied exact source offsets and boundaries.
Its destination is unpublished on error and may contain partial
work.

Borrowed line handles require stable storage and a live font owner.
Every admitted prepare attempt retires the previous occurrence;
alias refusal occurs before retirement. Scratch reuse cannot retire
a different line. Queries do not reshape. Source matching includes
exact font identity, original bytes and layout options; callers
invalidate on font fallback-policy changes.

At the distribution root, `-Dtext-visual-layout=true` selects this
layout and the exact segment/bidi/script dependencies. The full
default distribution qualifies it. Text/UI-only default selection
retains segment-only layout; standalone Text may explicitly use
`-Dvisual-layout=true` (the immutable Unicode 0.1.3-dev dependency).
The low-level-only and editor-only graphs remain independent.
Advanced callers use Text's `addVisualModule` and `addVisualProof`
factories over their already selected module identities. The advanced
`addLineModuleCapacity` factory accepts a compile-time scalar bound
from 512 through 8192, returning a module without global export.
Compose it with `unicode_build.addBidiModule` at the same capacity.
Glyph/stop bounds scale at two per scalar; byte capacity at four.
The default stays 512, and the caller owns the larger scratch and
retention storage. Proof factories qualify the exact chosen variant.

### Bounded horizontal segment layout

The optional `wattle_text_line` module prepares one caller-itemized
horizontal segment with explicit LTR or RTL direction. It does not guess
mixed-direction/script runs, replace missing glyphs, wrap paragraphs or
choose application editing policy. Input is strict UTF-8, at most 512
scalars and 2048 bytes; C0/C1, line/paragraph separators and bidi controls
requiring itemization refuse. No silent truncation.

A caller provides disjoint retained byte, Glyph and Caret buffers to
`Storage.init`, and reuses one `Scratch` across preparations. At most
1024 glyphs and 513 grapheme boundaries are admitted. The retained
metadata does not allocate; buffer capacity is caller-selected. The
storage and live font must outlive borrowed line handles and not be
copied, reinitialized or externally mutated during a borrow. Successful
preparation copies exact input bytes and binds the font occurrence,
direction and generation. Aliasing refuses before retirement; every
other preparation attempt retires the prior generation, even on error.
Scratch reuse and unrelated shaping do not retire another line.

```zig
var storage = try line.Storage.init(&source, &glyphs, &carets);
const value = try storage.prepare(font, shaper, &scratch, draft, .left_to_right);
const run = try value.run(font);
const caret = try value.caret(byte_offset);
const selection = try value.selection(start, end);
const hit = try value.hitTest(pointer_x_26_6);
```

Advance and visual positions are physical signed 26.6 integer units
(with nonnegative bounded horizontal extent). A single shaped glyph
result supplies both drawing and advance geometry. Unicode 17 default
grapheme boundaries constrain the admitted caret stops. Shaped cluster
edges inside one grapheme are not exposed. Interior font carets are
admitted only for a single-glyph cluster with one grapheme per scalar,
the exact matching caret count, unchanged nominal glyph advance and
origin, and strictly ordered positions inside the actual shaped
advance. `glyphHorizontalAdvance` supplies the unadjusted font advance
for that check. No synthetic interior positions. Missing/ambiguous
positions produce an explicitly incomplete result, and requests for
unavailable boundaries refuse. `complete()` is required before using
this result as an unrestricted editable segment. Selection intervals
describe advance geometry, not ink boxes. A complete bidi line can
need multiple intervals and caret affinity; those are not supplied.

Queries use retained visual-order stops and binary search. Source
matching includes font identity and direction; callers must invalidate
on fallback-policy changes. `run` refuses a foreign font or retired
generation. Borrowed slices expire on storage reuse; no extra shape
is performed by geometry queries.

Standalone Text includes the line module and proof graph by default,
using the immutable standalone Unicode release. Select
`-Dline-layout=false` for only low-level Text, without acquiring
Unicode. Distribution selection uses the exact local Unicode child
for line layout, including full UI. At the distribution root,
`-Dtext-line-layout=false` excludes the optional composition.
Advanced embedders may call the Text build owner's `addLineModule`
factory (also exposed as `wattle.text_build` by the distribution build)
with their exact Text and Unicode module objects, such as the
Unicode identity already selected by canonical VT. This constructs
one layout module, not a second font or Unicode owner.

### Generated geometry

Generated glyphs are not coupled to a VT or terminal renderer. Their geometry is
explicit because box drawing, block elements, Braille, Powerline separators, and
similar symbols often need to meet the edges of the layout box exactly. A terminal
cell is one caller-owned box; a fixed-column editor, dashboard, code block, or other
text layout can supply different geometry.

The generic generated path remains:

```zig
const family = wattle_text.generated.classify(codepoint);
try wattle_text.generated.rasterize(
    pixels,
    width_px,
    height_px,
    codepoint,
);
```

Some families additionally expose Kitty-derived stroke/DPI/multicell controls for
terminal consumers. Those controls are optional specialization rather than a
requirement of generated glyph production.

## Current scope

The library currently uses the system FreeType and HarfBuzz libraries and libc.
Fallback selection is intentionally simple: one complete input sequence is
shaped with the first configured face that covers the complete sequence,
including explicit variation mappings. If no face covers all requested variants,
a second ordered pass accepts nominal base glyphs for unsupported selectors.
The original input and source clusters still reach HarfBuzz; selectors do not
turn a supported base into a missing glyph. Missing bases remain errors.
This follows [Unicode's unsupported-variation guidance](https://www.unicode.org/faq/vs.html).
Rich script-itemization and per-span fallback are not hidden behind a
pretend-generic abstraction; they can be added when a real consumer earns that
requirement.

Font discovery is also caller-owned. `Config` takes explicit font paths;
`MemoryConfig` takes bytes copied into the font owner. An on-demand face
admitted for missing coverage is considered only after the configured cascade
has no usable face. Within each cascade, exact variation mappings precede
nominal coverage and explicit text/colour preference applies to nominal
variants. Loading a discovered face cannot change configured glyph selection.

## Build

Windows x86_64 qualifies the pinned bundled libraries using
`zig build test -Dbundled=true -Dvisual-layout=true` on a Windows host.
Cross-build the same proofs with `zig build test-build -Dtarget=x86_64-windows-gnu
-Dbundled=true -Dvisual-layout=true` and execute in the installed `bin/`
directory with its `testdata/` fixtures. Zig 0.17.0's native COFF linker
rejects the MinGW CRT `NAME_EXPORTAS` import records; for the actual linked
font proofs (including UI proofs linked to them) only, Windows uses LLVM
codegen and LLD. The pure generated
glyph proof keeps native Zig codegen and linker.


The package is pinned to the Zig version in `build.zig.zon` and expects
FreeType and HarfBuzz development files to be available through the system
toolchain.

```sh
zig build check
zig build test
```

Deterministic redistributed font assets and proof fixtures are documented in
`LICENSES/test-fonts.txt`. `primary.ttf` and `symbols.ttf` are also canonical shared
assets consumed by maintained hosts; downstream product copies must remain byte-identical.
The `testdata/generate-*-font-fixtures.py` files are offline FontTools authoring
tools for the original geometric caret, colour and Arabic shaping test fonts.
Zig proofs use the checked-in font bytes directly.
Generated-glyph provenance is documented in `LICENSES/generated-glyphs.txt`.

## Intrinsic colour glyphs

The alpha-only rasterize API keeps its byte contract. rasterizeGlyph returns an
explicit alpha8 or straight-RGBA raster. FreeType premultiplied BGRA is filtered
before conversion, so translucent edges keep their colour. Both source bitmap
extents and output byte counts are validated before copying.

Non-scalable bitmap fonts select the nearest available strike when the requested
size is unavailable. Shaping positions, raster dimensions and bearings share the
same scale. Terminal allocation and clipping remain caller/output policy. rasterizeGlyphFitted can
re-rasterize scalable outlines to a caller-supplied width and overflow allowance;
a temporary FreeType size restores the exact original shaping size on every exit. Colour format
availability follows the configured FreeType build: COLRv0 needs no image codec;
CBDT/PNG fonts additionally require FreeType PNG support.

## Owned font bytes

`FontSet.initMemory(allocator, MemoryConfig)` complements the existing path-based
constructor. It copies the primary and ordered fallback font bytes into the
opaque owner; callers may release or overwrite their input immediately after
construction. FreeType faces close before their copied font storage is released,
on both successful teardown and partial-construction failure.

For compiled-in assets, `FontSet.initEmbedded(allocator, primary, fallbacks, size)`
requires the primary font contents at compile time and uses immutable static
storage. Independent font sets share those primary bytes while owning their
face state, sizes and copied runtime fallbacks.

Memory input is bounded before any allocation or library access: one required
nonempty primary, at most 24 fallbacks, at most 32 MiB per font and 64 MiB total
font data. Those limits do not include the separate external library
allocations. All constructors use the same sizing, metrics, fallback selection,
shaping and natural rasterization implementation.

Font proofs compare path/memory metrics, source clusters, glyphs, variation
fallback and alpha masks after destroying the caller's input. They exercise
configuration limits and every Zig allocation-failure point, including cleanup
of already-opened fallback faces. C-library allocation failure is not exhaustively
injected by those tests.

## Target-built dependencies

The ordinary module build still uses system FreeType/HarfBuzz and libc. It does
not download the optional upstream dependencies. A consuming build can request
`bundled = true` to build the exact content-pinned upstream sources recorded in
`build.zig.zon`. `bundled.zig` owns their configuration and linkage. No caller
passes machine-local source mirrors or modifies a dependency cache.

Bundled Wasm is **memory-only** and uses `FontSet.initMemory`; FreeType
filesystem streams are disabled there. Bundled host builds also support
`FontSet.init` with caller-selected filesystem paths, matching the ordinary
system-backed module. Environment configuration and HarfBuzz file/mmap loading
and threading remain disabled. Both configurations retain the actual
FreeType/HarfBuzz shaping and rasterization implementations.

Run the path/memory ownership proofs against both dependency selections:

```sh
zig build check test -Doptimize=ReleaseSafe
zig build check test -Dbundled=true -Doptimize=ReleaseSafe
```

The current Web target is `wasm32-wasi` with exception handling plus reference types, not the
zero-import freestanding wire canary. The exact pinned compiler's C nonlocal-jump
path needs LLVM SjLj lowering, a matching declaration macro during C translation,
and the narrow exception-tag definition in `config/wasi-exception-tag.c`. That
file defines the missing tag only; the real jump implementation comes from the
compiler's libc. A C regression probe tests both nonzero and zero longjmp values.
Reassess this compatibility detail when the tracked compiler changes.

The maintained target proof is owned by the Web consumer:

```sh
cd ../howl-web
zig build text-check
zig build text-web
```

`text-check` builds the same upstream revisions for the host and Wasm, then
compares metadata and every raster byte. `text-web` creates a **local-only**
font/raster test site at `text/zig-out/text-web/`. It is not the terminal client,
an installed PWA or a public font distribution.

The text canary's browser runtime admits exactly four WASI functions:
`fd_close`, `fd_seek`, `fd_write` and `random_get`. It provides bounded console
output, explicit bad-descriptor/nonseekable errors and real host entropy, but no
filesystem. It recreates memory views after Wasm calls because libc can grow
linear memory. The proof uses 64 MiB initial memory and a 96 MiB maximum; these
are coarse canary budgets, not a finished terminal footprint or an
allocation-free promise. Fifty repeated font lifetimes must reproduce the host
result without increasing warmed-up linear memory.

Dependency notices are retained in `LICENSES/bundled-dependencies.txt` and copied
into the local browser proof alongside the existing fixture licences.
