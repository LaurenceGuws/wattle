# Wattle agent guide

Start at README.md for current package scope and routing, then the selected
child README and source contracts. The root owns distribution and coordination,
not application policy or runtime implementations. Never infer project scope
from the first package implemented. New capabilities need a real consumer;
introduce an independent child when the ownership boundary warrants it.

## Engineering

Zero accepted debt. Prefer direct idiomatic Zig, checked bounds, explicit
ownership, local control flow and meaningful names. TigerStyle informs safety;
do not multiply helpers merely to shorten functions. No speculative fast paths,
duplicated semantic owners, hidden fallbacks or unresolved known defects.
Application state, consent, editing and scheduling stay with the caller.
Prefer Zig-owned mechanisms and Zig implementations. Name the actual
implementation and ownership boundary rather than relying on an ambiguous
umbrella term. Keep qualified foreign interfaces narrow, explicit and
replaceable. Preserve vendor versions, local deltas and license notices.
Consumer requirements determine scope; an alternative implementation is a
qualification reference, not a feature checklist. Measure correctness,
CPU, GPU, memory, idle cost and lifecycle behaviour where applicable.

## Repository

Use one repository with independently versioned children. A child owns
`src/`, its manifest, README and full `test`, `audit`, `check` graph; colocate
Zig tests with source. Keep generated metadata, benchmarks and simulations with their owner.
`zoo/` owns integrated workloads, `utils/` shared development-only mechanisms,
`tools/` repository operations. Follow utils/README.md for qualification. Root forwards exact module and gate identities.
Keep optional graphs independent; no window/font/decoder dependency in render.

Document each fact once at its owner: README is the project map, child README
is the public contract, source/tests define implementation invariants,
utility documentation belongs beside the utility, RELEASES.md owns release
procedures. Delete stale instructions instead of adding contradictory caveats.
Append dated operator words to decisionlog.md without rewriting earlier entries.

## Delivery

Use `.zigversion` and the Zig linker. Use Zig codegen for tests and Debug executables, LLVM for optimized executables.
Run affected checks and the full root Safe/Fast gates; audit all owned source.
For runtime changes qualify actual consumers, negative space, and matched
CPU/memory/idle/pixel evidence where applicable. Keep real desktop and other
workers untouched. Commit and push coherent green checkpoints; use scratch
for bounded experiments and evidence, not a parallel maintained subsystem.
Follow RELEASES.md for exact dependency pins, publication and cutover.
