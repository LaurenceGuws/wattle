#version 450
#extension GL_GOOGLE_include_directive : require
#include "orthogonal.glsl"
#ifdef WATTLE_SOURCE_UNORM
layout(set = 0, binding = 0) uniform sampler2D source_image;
uvec4 sourceBytes(ivec2 position) {
    // Exact 8-bit normalized texels recover their original byte values.
    // No image conversion or intermediate allocation is involved.
    return uvec4(round(texelFetch(source_image, position, 0) * 255.0));
}
#else
layout(set = 0, binding = 0) uniform usampler2D source_image;
uvec4 sourceBytes(ivec2 position) {
    return texelFetch(source_image, position, 0);
}
#endif
layout(push_constant) uniform Mapping {
    ivec4 source;
    ivec4 destination;
    uint linear_filter;
#ifdef WATTLE_COMPOSITE
    uint source_format;
    uint opacity;
    uint tint;
    ivec4 clip_bounds;
    uint clip_radius;
#endif
} mapping;
layout(location = 0) out vec4 pixel;
#ifdef WATTLE_MAPPED
layout(std430, set = 1, binding = 2) readonly buffer Coordinates {
    uint edge[];
} coordinates;
#endif
#ifdef WATTLE_COMPOSITE
layout(input_attachment_index = 0, set = 1, binding = 1) uniform subpassInput prior_image;
layout(constant_id = 0) const uint alpha_target = 0u;
#define Channels uvec4
#include "../../shaders/composite.glsl"
#else
#define Channels uvec3
#endif

// The admitted source/destination sides are <=8192. Rational inverse
// mapping has denominator <=16384, with no half-Q16 tie. Round the
// remainder separately to avoid overflowing 32 bits. Both paths then
// clamp to the source crop, not the surrounding texture.
uvec2 rationalEdge(uvec2 numerator, uvec2 denominator) {
    uvec2 whole = numerator / denominator;
    uvec2 remainder = numerator - whole * denominator;
    return whole * 65536u + (remainder * 65536u + denominator / 2u) / denominator;
}

Channels bytesAt(ivec2 position) {
    uint transform = (mapping.linear_filter >> 16u) & 7u;
    uvec4 texel = sourceBytes(mapping.source.xy + sourcePosition(position, mapping.source.zw, transform));
#ifdef WATTLE_COMPOSITE
    return weightedBytes(texel, mapping.source_format, mapping.tint);
#else
    return texel.rgb;
#endif
}

#ifdef WATTLE_COMPOSITE
uvec4 priorBytes() {
    return uvec4(round(subpassLoad(prior_image) * 255.0));
}

#endif

#ifdef WATTLE_COMPOSITE
#include "../../shaders/rounded.glsl"
#endif

void main() {
#ifdef WATTLE_COMPOSITE
    uint opacity = mapping.opacity;
    if (mapping.clip_radius != 0u) {
        uint coverage = roundFill(ivec2(gl_FragCoord.xy), mapping.clip_bounds, uvec2(mapping.clip_radius), 0u);
        opacity = (opacity * coverage + 32u) / 64u;
    }
#endif
#ifdef WATTLE_MAPPED
    if (gl_HelperInvocation) return;
#endif
    uvec2 extent = orientedExtent(uvec2(mapping.source.zw), (mapping.linear_filter >> 16u) & 7u);
    uvec2 position = uvec2(ivec2(gl_FragCoord.xy) - mapping.destination.xy);
    uvec2 numerator = (2u * position + 1u) * extent;
    uvec2 denominator = 2u * uvec2(mapping.destination.zw);
    bool linear = (mapping.linear_filter & 1u) != 0u;
    uvec2 edge;
    uvec2 nearest;
#ifdef WATTLE_MAPPED
    if ((mapping.linear_filter & 2u) != 0u) {
        uint packed_extent = uint(mapping.destination.z);
        uvec2 visible = uvec2(packed_extent & 65535u, packed_extent >> 16u);
        if (any(greaterThanEqual(position, visible))) discard;
        uint offset = uint(mapping.destination.w);
        edge = uvec2(coordinates.edge[offset + position.x],
            coordinates.edge[offset + visible.x + position.y]);
        nearest = min(edge >> 16u, extent - 1u);
    } else
#endif
    {
        // Integer physical nearest is exactly equivalent to rounded Q16.
        if (linear) edge = rationalEdge(numerator, denominator);
        else nearest = numerator / denominator;
    }
    if (!linear) {
#ifdef WATTLE_COMPOSITE
        pixel = vec4(sourceOverNearest(bytesAt(ivec2(nearest)), opacity, alpha_target)) / 255.0;
#else
        vec3 rgb = vec3(bytesAt(ivec2(nearest))) / 255.0;
        pixel = vec4(rgb, 0.0);
#endif
        return;
    }

    uvec2 q = min(max(edge, uvec2(32768u)) - 32768u, (extent - 1u) * 65536u);
    ivec2 first = ivec2(q >> 16u);
    ivec2 second = min(first + 1, ivec2(extent) - 1);
    uvec2 fraction = q & 65535u;
    Channels top = bytesAt(first) * (65536u - fraction.x) +
        bytesAt(ivec2(second.x, first.y)) * fraction.x;
    Channels bottom = bytesAt(ivec2(first.x, second.y)) * (65536u - fraction.x) +
        bytesAt(second) * fraction.x;

    // Horizontal sums fit u32 even for premultiplied 255*255 channels.
    // Vertical sums are Q32; retain both limbs until final rounding.
    Channels top_hi, top_lo, bottom_hi, bottom_lo;
    umulExtended(top, Channels(65536u - fraction.y), top_hi, top_lo);
    umulExtended(bottom, Channels(fraction.y), bottom_hi, bottom_lo);
    Channels low = top_lo + bottom_lo;
    Channels high = top_hi + bottom_hi + Channels(lessThan(low, top_lo));
#ifdef WATTLE_COMPOSITE
    pixel = vec4(sourceOver(high, low, opacity, alpha_target)) / 255.0;
#else
    high += low >> 31u;
    pixel = vec4(vec3(high) / 255.0, 0.0);
#endif
}
