# Wattle Window agent guide

Read README.md and the implementation/test contracts first. This independent
package owns qualified Linux Wayland transport, presentation and input
mechanisms, not rendering, application data, editing, focus policy or a
resident. Native Zig and libwayland are explicit alternatives on separate
connections. No implicit fallback or live backend switching. CPU-only
entrypoints do not require XKB; native-only does not link libwayland-client.

Prefer explicit lifetimes, bounded storage and waits, narrow typed interfaces,
checked arithmetic and direct control flow. Do not publish known correctness
defects or speculative fast paths. Distinguish real qualified capabilities
from future GPU/WSI scope. Preserve the exact vendored fork, original MIT
notices, generated protocol notices and pinned upstream inputs. The vendor
source is modified, not pristine upstream; see vendor/zig-wayland-native/UPSTREAM.md.

Use pinned Zig 0.17.0 and LLVM for qualified consumer builds. Run `zig build
check vendor-check sim-test` from the Git source checkout with zig-audit
available. The opt-in simulator and benchmark require explicit private
fixture artifacts and never control a physical desktop. Use fresh evidence
roots, preserve exact workload/ownership and binary identity, and requalify
actual consumers after runtime changes. Keep measurements outside Git.
