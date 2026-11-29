# Wattle Window

A Linux Wayland client foundation for Zig 0.17.0. Independent of Wattle's
renderer, image decoder and UI components. One semantic window model with
explicit native Zig or libwayland transport per connection, no implicit
fallback or live transport switch.

## Supported scope

- Bounded native connection, object/descriptor ownership and typed generated
  requests; a separate C adapter with exact prepared-read retirement.
- XDG toplevel and layer-shell roles, scale and viewport geometry, release-
  fenced mutable XRGB8888 CPU buffers and independent immutable background
  publication. Caller owns rendering and application policy.
- Optional selected-seat pointer/keyboard, XKB compose/repeat, cursor and
  text-input-v3 transactions. No application editor or hidden worker.
- Explicit CPU-only and input-enabled module selections. The native-only
  link graph excludes libwayland-client; CPU-only excludes XKB runtime.

This is a pre-release API. Qualified CPU paths do not establish a complete
Wayland protocol implementation, Vulkan WSI interop or direct GPU presentation.
The vendored transport includes reference mechanisms outside the maintained
CPU scope. Do not infer GPU support from protocol metadata or vendor build
checks. No proper migrated libwayland application consumer is claimed;
its real private compositor simulator exercises the qualified caller paths.

## Source layout

`src/` owns implementation, private ABI headers and colocated Zig tests.
`protocols/` owns the exact generated C metadata, its XML input and notices.
`simulation/` owns opt-in caller scenarios and their shared benchmark harness;
it is never part of a production module. `vendor/` retains the pinned transport
fork and its provenance. Like the other Wattle children, the package root
contains build configuration, documentation and the independent package manifest.
The default child check includes the socket caller tests and vendor compile
check; the root composes that exact graph.

## Build and consume

Zig 0.17.0 on Linux. The input-enabled build requires xkbcommon development
headers/library. The libwayland selection additionally requires the Wayland
client development headers/library (qualified with 1.26.0). Native CPU-only
requires neither. The exact upstream protocol inputs and XML parser are
content-hashed dependencies of the vendored source. Generated protocol
C metadata is included; no system wayland-scanner invocation in normal
builds. Normal build installs no executable and launches no compositor.

```sh
zig build check -Doptimize=ReleaseSafe
zig build check -Doptimize=ReleaseFast
zig build test -Dbackends=native -Dinput=false
```

Run source audit from a Git checkout (zig-audit 0.4.2 or compatible schema-2
checker, minimum ruleset 3). Consumer builds from content-addressed source
use the selected test graph; a fetched source cache is not a Git checkout.

Use an exact commit and Zig package hash in the consumer's dependency
manifest. Example module selection from such a pinned dependency:

```zig
const window = b.dependency("wattle_window", .{
    .target = target,
    .optimize = optimize,
    .backends = .native,
    .input = true,
});
app.addImport("wattle_window", window.module("wattle_window_native"));
```

The four exports are `wattle_window_native`, `wattle_window_libwayland`,
`wattle_window_native_cpu`, and `wattle_window_libwayland_cpu`. The build
option `-Dbackends=native|libwayland|all` selects the transport graph;
`-Dinput=false` excludes input modules and tests. CPU entrypoints export
connection/domain, generated protocols, geometry, Window and Immutable.
Input entrypoints additionally export selected-seat input, IME and cursor
facts. Keep one owning connection/domain; borrow typed APIs, retire exact
readiness interests and preserve buffer/role ownership. A persistent caller
must define its own reopen policy; inherited descriptor adoption is single-use.

The opt-in [simulator and benchmark](simulation/README.md) exercise real private
compositor behavior, independent pixel oracles and matched transport cost.
No physical desktop is needed for the normal source/test gates.

## Provenance

MIT-licensed package. See [LICENSE](LICENSE), [modified transport provenance](vendor/zig-wayland-native/UPSTREAM.md),
[upstream MIT license](vendor/zig-wayland-native/LICENSES/MIT.txt), and
[generated protocol notices](protocols/NOTICE.txt). The pinned vendor is a
qualified local fork, not a byte-identical upstream snapshot. No SDL or
renderer dependency is included.
