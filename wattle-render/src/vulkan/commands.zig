//! Admitted command records and the exact Vulkan shader ABI.
const std = @import("std");
const render = @import("wattle_render");
const Fill = @import("offscreen.zig").Fill;

/// Exact shared shader command mapping.
pub const Mapping = extern struct {
    source: [4]i32,
    destination: [4]i32,
    linear_filter: u32,
    source_format: u32,
    opacity: u32,
    tint: u32,
    clip_bounds: [4]i32 = @splat(0),
    clip_radius: u32 = 0,
};
/// Mapping prefix used by the opaque raster pipeline.
pub const opaque_mapping_bytes = @offsetOf(Mapping, "source_format");

comptime {
    // Matches the GLSL push-constant block's two ivec4 members and uint.
    std.debug.assert(@offsetOf(Mapping, "source") == 0);
    std.debug.assert(@offsetOf(Mapping, "destination") == 16);
    std.debug.assert(@offsetOf(Mapping, "linear_filter") == 32);
    std.debug.assert(opaque_mapping_bytes == 36);
    std.debug.assert(@offsetOf(Mapping, "opacity") == 40);
    std.debug.assert(@offsetOf(Mapping, "tint") == 44);
    std.debug.assert(@offsetOf(Mapping, "clip_bounds") == 48);
    std.debug.assert(@offsetOf(Mapping, "clip_radius") == 64);
    std.debug.assert(@sizeOf(Mapping) == 68);
}

// These records never leave the owning State. Admission resolves identity,
// crop, exact clipped coverage and all shader inputs once.
/// Admitted physical operation shared by both Vulkan executors.
pub const Prepared = union(enum) {
    fill: Fill,
    sample: PreparedSample,
    rounded: PreparedRounded,
    group: PreparedGroup,
};
const PreparedGroup = struct {
    rect: render.Rect,
    layers: u32,
    mapping: Mapping,
};
const PreparedRounded = struct {
    rect: render.Rect,
    mapping: Mapping,
};
/// Admitted sampled rectangle and exact shader mapping.
pub const PreparedSample = struct {
    rect: render.Rect,
    slot: u32,
    mapping: Mapping,
};
comptime {
    std.debug.assert(@sizeOf(Prepared) == 92);
}
/// Shared Q16 axis reservation for one mapped operation.
pub const MappedAxes = struct {
    mapping: render.sampling_mapping.Mapping,
    x: u32,
    y: u32,
};
// A recording chooses how the existing target contents enter its operation.
/// Clear or preserve the existing target contents.
pub const Load = union(enum) { clear: render.Rgb, preserve };
