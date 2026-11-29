#version 450
layout(set = 0, binding = 0) uniform sampler2D source_image;
layout(push_constant) uniform Mapping {
    ivec4 source;
    ivec4 destination;
    uint linear_filter;
} mapping;
layout(location = 0) out vec4 pixel;

// The admitted source/destination sides are <=8192. Rational inverse
// mapping has denominator <=16384, with no half-Q16 tie. Round the
// remainder separately to avoid overflowing 32 bits. Subtract half a
// texel and clamp to the source crop, not the surrounding texture.
uvec2 linearPosition(uvec2 numerator, uvec2 denominator, uvec2 extent) {
    uvec2 whole = numerator / denominator;
    uvec2 remainder = numerator - whole * denominator;
    uvec2 edge = whole * 65536u + (remainder * 65536u + denominator / 2u) / denominator;
    return min(max(edge, uvec2(32768u)) - 32768u, (extent - 1u) * 65536u);
}

uvec3 bytesAt(ivec2 position) {
    // UNORM conversion error is far below half a byte.
    return uvec3(round(texelFetch(source_image, mapping.source.xy + position, 0).rgb * 255.0));
}

void main() {
    uvec2 extent = uvec2(mapping.source.zw);
    uvec2 position = uvec2(ivec2(gl_FragCoord.xy) - mapping.destination.xy);
    uvec2 numerator = (2u * position + 1u) * extent;
    uvec2 denominator = 2u * uvec2(mapping.destination.zw);

    // Nearest agrees with rounded Q16 within the same bounded domain.
    if (mapping.linear_filter == 0u) {
        vec3 rgb = texelFetch(source_image, mapping.source.xy + ivec2(numerator / denominator), 0).rgb;
        pixel = vec4(rgb, 0.0);
        return;
    }

    uvec2 q = linearPosition(numerator, denominator, extent);
    ivec2 first = ivec2(q >> 16u);
    ivec2 second = min(first + 1, mapping.source.zw - 1);
    uvec2 fraction = q & 65535u;
    uvec3 top = bytesAt(first) * (65536u - fraction.x) +
        bytesAt(ivec2(second.x, first.y)) * fraction.x;
    uvec3 bottom = bytesAt(ivec2(first.x, second.y)) * (65536u - fraction.x) +
        bytesAt(second) * fraction.x;

    // Horizontal sums fit 24 bits. Vertical sums need 40; use the
    // high/low halves of 32-bit multiplication instead of shaderInt64.
    // Round once after both axes, exactly matching the CPU Q32 result.
    uvec3 top_hi, top_lo, bottom_hi, bottom_lo;
    umulExtended(top, uvec3(65536u - fraction.y), top_hi, top_lo);
    umulExtended(bottom, uvec3(fraction.y), bottom_hi, bottom_lo);
    uvec3 low = top_lo + bottom_lo;
    uvec3 high = top_hi + bottom_hi + uvec3(lessThan(low, top_lo));
    high += low >> 31u;
    pixel = vec4(vec3(high) / 255.0, 0.0);
}
