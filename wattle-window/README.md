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

Pre-release CPU API. The libwayland transport additionally provides a
private WSI ABI seam for the opt-in renderer qualification; the public
GPU API, Zig-owned DMA-BUF presentation and complete Wayland protocol
implementation remain outside the current contract.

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

Run `check` from the source Git checkout; fetched dependency consumers
use `test`, not Git-scoped audits.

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

For the private WSI seam, an explicit external-presentation XDG role
admits no CPU attachment or Wattle-owned viewport. Its actual C proxy
table pins the exact surface stamp and lease serial; direct proxy
destruction and connection close refuse live pins. Foreign turns exclude
prepared reads, dispatch and adapter requests. Ordinary turns flush
tracked requests before admission, then reconcile real libwayland
writable readiness on exit, including foreign bytes outside the adapter
counter. An exclusive retirement turn remains available to the exact
pin on a failed connection. The caller must retire foreign Vulkan
objects before consuming the pin. This adds no Vulkan link dependency
to either window transport.

An exact prepared-frame token identifies one callback under its surface
pin. Retry a refused GPU admission with that token; consume it only
after an accepted enqueue. Abandon after GPU obligations retire is
terminal for the role, preventing unbounded uncommitted callbacks.
Recreate the role rather than silently reuse it. Native Zig transport
refuses the WSI role; it does not fabricate libwayland objects. The
actual private XDG qualification is documented by Zoo.

The opt-in [simulator and benchmark](simulation/README.md) exercise real private
compositor behavior, independent pixel oracles and matched transport cost.
No physical desktop is needed for the normal source/test gates.

## Provenance

MIT-licensed package. See [LICENSE](LICENSE), [modified transport provenance](vendor/zig-wayland-native/UPSTREAM.md),
[upstream MIT license](vendor/zig-wayland-native/LICENSES/MIT.txt), and
[generated protocol notices](protocols/NOTICE.txt). The pinned vendor is a
qualified local fork, not a byte-identical upstream snapshot.
