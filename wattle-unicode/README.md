# Wattle Unicode

Pure Zig Unicode 17.0.0 default extended grapheme segmentation (UAX #29
revision 47). No font, libc, renderer, UI, terminal, allocation, or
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
line layout, bidi, shaping, shortcut, or editing policy is implied.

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
