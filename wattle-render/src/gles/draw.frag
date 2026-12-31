uniform sampler2D source_texture;
uniform usampler2D coordinates;
flat in ivec4 rectangle;
flat in ivec4 source_rect;
flat in uvec4 parameters;

#ifdef WATTLE_FETCH
layout(location=0) inout vec4 color;
uvec4 priorBytes() {
    return uvec4(round(color * 255.0));
}
#else
uniform sampler2D previous_image;
layout(location=0) out vec4 color;
uvec4 priorBytes() {
    return uvec4(round(texelFetch(previous_image, ivec2(gl_FragCoord.xy), 0) * 255.0));
}
#endif

uint edge(uint index) {
    return texelFetch(coordinates, ivec2(int(index & 1023u), int(index >> 10u)), 0).r;
}

uvec4 bytesAt(ivec2 position, uint format) {
    uvec4 rgba = uvec4(round(texelFetch(source_texture, source_rect.xy + position, 0) * 255.0));
    return weightedBytes(rgba, format, parameters.w);
}

void main() {
    // Rounded commands retain the original physical shape separately from
    // its visible rectangle. The admitted radii and inset sides fit u16.
    if ((parameters.y & 0x80000000u) != 0u) {
        uvec4 params = uvec4(parameters.x & 65535u, parameters.x >> 16u,
                            parameters.y & 65535u, (parameters.y >> 16u) & 16383u);
        uint style = (parameters.y >> 30u) & 1u;
        uint coverage = roundCoverage(ivec2(gl_FragCoord.xy), source_rect, params, style);
        if (coverage == 0u || parameters.z == 0u) discard;
        uint ink = parameters.w;
        uvec3 rgb = uvec3(ink >> 16u, (ink >> 8u) & 255u, ink & 255u);
        if (coverage != 64u || parameters.z != 255u)
            rgb = roundBlend(priorBytes().rgb, rgb, coverage, parameters.z);
        color = vec4(vec3(rgb) / 255.0, 1.0);
        return;
    }
    // The fourth flag marks a fill. Texture formats share Wattle's existing
    // XRGB, straight RGBA, coverage, premultiplied ARGB byte semantics.
    if ((parameters.y & 8u) != 0u) {
        uint ink = parameters.w;
        color = vec4(vec3(ink >> 16u, (ink >> 8u) & 255u, ink & 255u) / 255.0, 1.0);
        return;
    }
    uint format = parameters.y & 3u;
    uint opacity = parameters.z & 255u;
    uint clip_index = parameters.z >> 8u;
    if (clip_index != 0u) {
        uint start = clip_index - 1u;
        ivec4 bounds = ivec4(edge(start), edge(start + 1u), edge(start + 2u), edge(start + 3u));
        opacity = roundOpacity(ivec2(gl_FragCoord.xy), bounds, edge(start + 4u), opacity);
    }
    uvec2 at = uvec2(ivec2(gl_FragCoord.xy) - rectangle.xy);
    if ((parameters.y & 16u) != 0u) {
        color = vec4(sourceOverNearest(bytesAt(ivec2(at), format), opacity, 0u)) / 255.0;
        return;
    }
    // Bounded integral nearest sampling uses the original destination,
    // not the clipped rectangle, and the same Q16 nearest texel result.
    if ((parameters.y & 32u) != 0u) {
        uvec2 span = uvec2(parameters.x & 65535u, parameters.x >> 16u);
        uvec2 offset = uvec2((parameters.y >> 6u) & 4095u, (parameters.y >> 18u) & 4095u);
        uvec2 nearest = ((2u * (at + offset) + 1u) * uvec2(source_rect.zw)) / (2u * span);
        color = vec4(sourceOverNearest(bytesAt(ivec2(nearest), format), opacity, 0u)) / 255.0;
        return;
    }
    uvec2 value = uvec2(edge(parameters.x + at.x), edge(parameters.x + uint(rectangle.z) + at.y));
    uvec2 side = uvec2(source_rect.zw);
    if ((parameters.y & 4u) == 0u) {
        color = vec4(sourceOverNearest(bytesAt(ivec2(min(value >> 16u, side - 1u)), format), opacity, 0u)) / 255.0;
        return;
    }
    uvec2 q = min(max(value, uvec2(32768u)) - 32768u, (side - 1u) * 65536u);
    ivec2 first = ivec2(q >> 16u);
    ivec2 second = ivec2(min(uvec2(first) + 1u, side - 1u));
    uvec2 fraction = q & 65535u;
    uvec4 top = bytesAt(first, format) * (65536u - fraction.x) + bytesAt(ivec2(second.x, first.y), format) * fraction.x;
    uvec4 bottom = bytesAt(ivec2(first.x, second.y), format) * (65536u - fraction.x) + bytesAt(second, format) * fraction.x;
    uvec4 top_hi, top_lo, bottom_hi, bottom_lo;
    umulExtended(top, uvec4(65536u - fraction.y), top_hi, top_lo);
    umulExtended(bottom, uvec4(fraction.y), bottom_hi, bottom_lo);
    uvec4 low = top_lo + bottom_lo;
    uvec4 high = top_hi + bottom_hi + uvec4(lessThan(low, top_lo));
    color = vec4(sourceOver(high, low, opacity, 0u)) / 255.0;
}
