# Wattle agent guide

Read README.md and the source-local contracts and tests first. Wattle owns
borrowed CPU drawing, text presentation and concrete UI components, never
application state, Wayland presentation, D-Bus, input injection, or a resident.

Prefer direct Zig values, checked bounds, explicit lifetimes and real pixel
proofs. No mandatory retained tree, per-widget backing store, generic event
system or speculative interfaces. A new abstraction needs a real consumer.
Preserve the CPU-only SDL configuration and the single shared SDL binding.
The independently versioned wattle-render child owns the staged native
physical-pixel renderer; it has no SDL/font/window dependency. Preserve the
legacy UI until qualified migration. Root gates forward child module identity
and compose child check/test/audit; do not duplicate owned source coverage.
Do not silently update vendor snapshots or lose their license notices.

Use `zig build check` for formatting, source audit and tests. Requalify real
consumers after changes to drawing, geometry or resource lifetimes. Use
exact pinned dependencies; never make a consumer resolve to a sibling checkout
as its shipped configuration. Keep unrelated work and live desktops untouched.
