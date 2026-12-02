# Wattle Unicode

Pure Zig Unicode 17.0.0 default extended grapheme segmentation (UAX #29
revision 47) and independently selected bidirectional ordering (UAX #9
revision 51). No font, libc, renderer, UI, terminal, allocation, or
foreign-library dependency.

The independent `wattle_unicode` module exports checked scalar
classification, a copyable streaming `State`, validated UTF-8 cluster
`Iterator`, and a bounded caller-storage `boundaries` operation.
A state transition returns true for a boundary before the admitted
scalar; a new state returns true before the first scalar. Invalid
scalars leave the state unchanged. `State.pushProperty` accepts the
exact finite `Property` value from this version's classification
without repeating the property lookup. Generated consumers can retain
this ID alongside their own properties, provided their generation and
proofs verify the complete mapping against the exact package version.
IDs are not a cross-Unicode-version wire ABI.

The UTF-8 iterator borrows immutable, validated input for its lifetime.
It retains only streaming state and one lookahead. Its public state
must not be modified by callers. Boundaries returns sorted half-open
byte offsets including zero and the end (one zero for empty input).
Invalid UTF-8, aliased output, and insufficient storage refuse
atomically. A supplied maximum output capacity avoids a count pass.
Printable ASCII has a direct one-offset-per-byte path; CR/LF and
other controls retain full rule behavior.

No terminal width, grapheme storage limit, normalization, word break,
line layout, shaping, shortcut, or editing policy is implied. The
grapheme module does not import bidirectional ordering.

## Data and proof

The two-level property lookup (29,696 bytes) and minimized 12-state,
18-property transition table (216 bytes) are generated from official
Unicode 17.0.0 UCD data. The full UCD property inventory digest and
official 766-case conformance corpus are retained for proofs; neither
is a runtime table. All ASCII pairs, invalid input, long joined
sequences, exact capacity and overlapping storage are independently
tested. Unicode data licence is in LICENSES/unicode.txt. Wattle source
is MIT.

Generator inputs, exact SHA-256 and output identities are recorded in
src/data/manifest.json. Acquire the named files from
https://www.unicode.org/Public/17.0.0/ucd/ (auxiliary/ for
GraphemeBreakProperty.txt and GraphemeBreakTest.txt; emoji/ for
emoji-data.txt) and the pinned Unicode License V3. The generator
refuses input drift before interpreting data. It requires only Python's
standard library. Generate into an empty separate directory, then
compare the outputs before replacing owned data:

```sh
python tools/generate.py /path/to/pinned-ucd /path/to/new-output
zig build check
```

Use the pinned Wattle Zig compiler. The distribution selection
`-Dpackages=unicode` and independent child source release both expose
this mechanism without configuring any other Wattle package.

## Bidirectional ordering

The optional `wattle_unicode_bidi` module resolves one paragraph on one
unwrapped line through UAX #9 revision 51, rules P2/P3, X1-X10, W1-W7,
N0-N2, I1/I2 and L1/L2. It admits at most 512 Unicode scalars, optionally
ending in one paragraph separator. It does not split paragraphs or
apply per-wrapped-line reordering. No heap allocation or foreign
runtime dependency occurs in the resolver.

```zig
var scratch: bidi.Scratch = undefined;
const resolved = try bidi.resolve(scalars, .auto_ltr, &scratch);
const levels = resolved.levels;
const visual = resolved.visual_to_logical;
const logical = resolved.logical_to_visual;
```

Input is validated before directional resolution. The caller selects
automatic-LTR, explicit LTR or explicit RTL paragraph direction and
keeps the scratch exclusive. Results borrow the scratch until reuse;
they are not retained line-layout handles. Invalid scalars, excess
length, multiple paragraphs and aliased input refuse. Result arrays
are unchanged on admission failure. Level 255 and visual index 65535
identify X9-removed positions. Isolate formatting and directional
marks may have visual indices without corresponding visible glyphs.
In particular, joiners removed by X9 must still be supplied to a
subsequent shaping algorithm in their original context. The resolver
does not erase or mutate the input.

This is scalar-level ordering, not glyph placement or visual caret
navigation. L3/L4 combining/mirroring presentation, script itemization,
font fallback, shaping, selection intervals, caret affinity and IME
policy are separate from this owner. Printable ASCII with automatic
or LTR base direction admits identity ordering without the full rule
engine. Explicit RTL requests use the complete algorithm.

The runtime bidi lookup contains 32,256 property bytes and 1,152
paired-bracket bytes, with exact Unicode 17 default property values.
The official `BidiTest.txt` (490,846 records, 770,241 resolutions)
and `BidiCharacterTest.txt` (91,707 records) conformance suites are
encoded and compressed in proof-only fixtures. Exact decoded extent
and SHA-256 are verified before interpretation. The complete property
inventory, all printable ASCII pairs, bounded explicit depth, long
hostile sequences, inverse mapping and admission failures are also
qualified. The generator pins official inputs:
`extracted/DerivedBidiClass.txt`, `BidiBrackets.txt`, `BidiTest.txt`
and `BidiCharacterTest.txt` from the Unicode 17 UCD directory above.
See `src/data/bidi-manifest.json` and `tools/generate-bidi.py`.
The same Unicode License V3 applies.

Standalone Unicode includes both proof graphs by default; use
`-Dbidi=false` to configure only grapheme boundaries. Distribution
`-Dpackages=unicode` includes both by default, and
`-Dunicode-bidi=false` selects grapheme-only. Text/UI segment-layout
selection alone does not configure bidi unless `-Dunicode-bidi=true`
is requested. Neither grapheme nor low-level Text imports bidi.
Historical standalone grapheme-only archives remain immutable.
