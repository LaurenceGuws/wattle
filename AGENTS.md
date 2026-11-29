# Wattle agent guide

Read README.md and the source-local contracts and tests first.
Read decisionlog.md for the operator's historical decisions; append dated
entries in the operator's words, never rewrite earlier entries or assign
mutable status to them. Wattle owns
borrowed CPU drawing, text presentation and concrete UI components, never
application state, product consent policy, input injection, or a resident.
The project includes independently versioned rendering, image, UI and window
packages; native platform integration (clipboard first) will gain its own
child when qualified. The project owns these mechanisms, not application
policy. Window owns Wayland presentation, input facts and transport; the
renderer and image decoder never acquire window/platform dependencies.

Zero accepted technical debt. Deliver idiomatic, pragmatic Zig: direct
control flow, narrow responsibilities, checked arithmetic, bounded storage,
one explicit owner per lifetime and one semantic implementation. Do not
publish known correctness defects, speculative abstractions, unqualified
fast paths, abandoned experiments, misleading names or follow-up cleanup
obligations. A test-only independent oracle is evidence, not a runtime
fallback. Resolve debt in the affected scope before acceptance; if a known
material defect cannot be resolved, hold that checkpoint and record why.
Unimplemented future capabilities are scope boundaries, not permission
to leave broken behavior. Do not claim
the whole repository is proven debt-free merely because its gates pass.

Prefer direct Zig values, checked bounds, explicit lifetimes and real pixel
proofs. No mandatory retained tree, per-widget backing store, generic event
system or speculative interfaces. A new abstraction needs a real consumer.
The independently versioned wattle-render child owns the native
physical-pixel renderer; it has no SDL/font/window dependency. The native
wattle-ui child uses its exact Canvas and geometry, owns density-specific
Painter and concrete UI, and preserves pinned Howl Text/FreeType/HarfBuzz
and one licensed Noto Sans asset. No second clip engine or runtime font
engine. The qualified native implementation is the sole maintained
rendering path; do not restore retired SDL source or build options.
The distribution root owns build/test/benchmark
coordination, not new runtime implementation. Root gates forward selected child module identity and compose
child check/test/audit; the default graph covers every maintained child.
Renderer and Wayland transport choices are independent. Preserve package
versions, fingerprints and exact child module identity. Use one repository
and coherent small Git checkpoints, not long-lived scratch implementations.
Scratch is for finite experiments, independent evidence and pre-commit
proofs, not a parallel product source of truth. Image
decoding belongs to the independent wattle-image package, not
rendering or UI. The operator selected the exact STB 2.30 vendor snapshot;
qualify each enabled format, keep C private, Zig owns all allocation and
strict admission. Preserve the reversible vendor patch and its notices. Shared icon assets stay optional and outside render.
Do not silently update vendor snapshots or lose their license notices.

With pinned Zig 0.17.0, qualify runtime artifacts with LLVM code generation
and the Zig linker on the current Linux host. Consumers choose their final
executable codegen; require LLVM for production performance qualification.
Keep native rendering, allocation and resource ownership in Zig. Avoid C
interop where Zig-owned mechanisms suffice; existing font-native dependencies, plus the explicitly selected STB decoder
boundary, are not authorization to add unrelated C glue. The independently
qualified libwayland window adapter is an explicit optional transport; it
never becomes a renderer or native-window dependency.
Measure matching CPU time and the full memory spectrum (RSS/PSS, private/
shared, anonymous/file/shmem, virtual/peak/swap, allocation and idle state)
before promoting a runtime change.
The root-owned opt-in bench graph measures native CPU/RAM and accepts
explicit frozen executable references.
Preserve workload and pixel semantics across candidate comparisons; keep
frozen run evidence under the active workstream, not in tracked source.
Run bench with explicit ReleaseFast/native flags and a fresh evidence
directory; benchmark execution is not part of the normal check gate.

Use `zig build check` for formatting, source audit and tests. Requalify real
consumers after changes to drawing, geometry or resource lifetimes. Use
exact pinned dependencies; never make a consumer resolve to a sibling checkout
as its shipped configuration. Keep unrelated work and live desktops untouched.

Use RELEASES.md for source distribution and independent artifact tag streams.
Never publish an unqualified release or rewrite an existing tag.

Child package roots use `src/` for owned implementation and colocated Zig
tests, with build configuration and package documentation at the root. Keep
private ABI/generated protocol inputs in their owning source directories,
opt-in simulation/benchmark code outside runtime imports, and vendor source
under its explicit provenance boundary. Each child owns its complete test,
audit and check graph; root must not know private test-step composition.
