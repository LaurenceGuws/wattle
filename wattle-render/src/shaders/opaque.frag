#version 450
layout(set = 0, binding = 0) uniform sampler2D source_image;
layout(push_constant) uniform Mapping {
    ivec4 source;
    ivec4 destination;
} mapping;
layout(location = 0) out vec4 pixel;

// Integer physical geometry, admitted sides <= 8192. The smallest
// nonzero distance to a texel edge is >= 1/16384, larger than half a
// Q16 step. Thus exact rational floor equals CPU's rounded Q16 nearest.
void main() {
    ivec2 position = ivec2(gl_FragCoord.xy) - mapping.destination.xy;
    ivec2 sample_position = ((2 * position + 1) * mapping.source.zw) /
        (2 * mapping.destination.zw);
    vec3 rgb = texelFetch(source_image, mapping.source.xy + sample_position, 0).rgb;
    pixel = vec4(rgb, 0.0);
}
