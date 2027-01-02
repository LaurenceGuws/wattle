//! Shared drawing contracts and the dependency-free synchronous CPU renderer.
const sampling = @import("sampling.zig");
const cpu = @import("cpu.zig");
const geometry = @import("geometry.zig");
const pixels = @import("pixels.zig");

/// Opaque rendering and retained resource renderer.
pub const Renderer = cpu.Renderer;
/// One synchronous drawing lease.
pub const Frame = cpu.Frame;
/// Exact renderer-scoped retained resource identity.
pub const Texture = texture_registry.Texture;
/// Backend-internal identity machinery; not an application resource API.
pub const texture_registry = @import("texture_registry.zig");
/// Backend-internal exact byte-span suballocation.
pub const byte_spans = @import("byte_spans.zig");
/// Backend-internal exact inverse sampling coordinates.
pub const sampling_mapping = @import("sampling_mapping.zig");
/// Shared Linux external image metadata and descriptor operations.
pub const dmabuf = @import("dmabuf.zig");
/// Runtime backend identity.
pub const Backend = cpu.Backend;
/// Runtime backend selection.
pub const BackendChoice = cpu.BackendChoice;
/// Renderer creation options.
pub const RendererOptions = cpu.Options;
/// Explicit admission limits for retained texture payloads and slot metadata.
pub const Limits = struct {
    max_textures: u32,
    max_texture_bytes: usize,
    max_total_texture_bytes: usize,
};

/// Observable retained payload and occupied-slot accounting (not allocator overhead).
pub const Usage = struct {
    textures: u32,
    texture_bytes: usize,
};

/// Pixel origin for a texture subregion update.
pub const Offset = struct { x: u32, y: u32 };

/// Backends actually included in this build.
pub const availableBackends = cpu.availableBackends;

/// Explicit target admission and geometry failures.
pub const Error = error{
    InvalidExtent,
    InvalidStride,
    InvalidStorage,
    TargetTooLarge,
    ArithmeticOverflow,
    InvalidGeometry,
    SourceTooLarge,
    FormatMismatch,
    InvalidSourceRegion,
    AliasedStorage,
    BackendUnavailable,
    IdentityExhausted,
    IdentityBusy,
    WrongOwner,
    StaleTexture,
    TextureLimit,
    TextureBudget,
    FrameActive,
    StaleFrame,
    FrameRequired,
};

/// Half-open integer bounds.
pub const Rect = geometry.Rect;
/// Positive representable extent.
pub const Extent = geometry.Extent;
/// Finite logical edges.
pub const FractionalRect = geometry.FractionalRect;
/// Logical-to-physical mapping.
pub const Viewport = geometry.Viewport;
/// Storage-independent checked drawing geometry.
pub const Geometry = geometry.Geometry;
/// Bounded coverage grouping for ordered render execution.
pub const CoverageGroup = geometry.CoverageGroup;
/// Analytic corner shape.
pub const CornerStyle = geometry.CornerStyle;
/// Rounded fill or inset border.
pub const RoundedPaint = geometry.RoundedPaint;
/// Original target-relative rounded sample clip.
pub const RoundedClip = geometry.RoundedClip;
/// Backend-internal admitted rounded geometry.
pub const RoundedShape = @import("rounded.zig").Shape;
/// Backend-internal shape and distinct visible bounds.
pub const RoundedProjection = @import("rounded.zig").Projection;
/// Exact visible and unclipped sample geometry.
pub const SamplingProjection = geometry.SamplingProjection;

/// Encoded opaque RGB ink.
pub const Rgb = pixels.Rgb;
/// Admitted sampled pixel formats.
pub const PixelFormat = pixels.PixelFormat;
/// Borrowed validated source rows.
pub const PixelView = pixels.PixelView;
/// Nearest or alpha-aware bilinear filtering.
pub const Filter = pixels.Filter;
/// Logical sampled draw parameters.
pub const Sample = pixels.Sample;
/// One nearest one-to-one retained coverage sample.
pub const Mask = pixels.Mask;
/// Allocation-free exact straight RGBA resize.
pub const resizeRgba = pixels.resizeRgba;
/// Checked virtual storage span overlap.
pub const spansOverlap = pixels.spansOverlap;

/// Caller-owned packed CPU pixel target.
pub const Target = cpu.Target;
/// Borrowed synchronous CPU drawing view.
pub const Canvas = cpu.Canvas;

test {
    // zig-audit: acknowledge discard
    // reason: Discover the independent Linux descriptor ABI proof.
    _ = dmabuf;
    // zig-audit: acknowledge discard
    // reason: Discover the separate pixel proof root, not a runtime value.
    _ = @import("drawing_tests.zig");
    // zig-audit: acknowledge discard
    // reason: Include internal sampling-kernel equivalence proofs.
    _ = sampling;
    // zig-audit: acknowledge discard
    // reason: Discover the independent public ownership and lifetime proofs.
    _ = @import("renderer_tests.zig");
    // zig-audit: acknowledge discard
    // reason: Discover independent rounded coverage and span proofs.
    _ = @import("rounded_tests.zig");
}
