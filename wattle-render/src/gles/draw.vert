#version 310 es
precision highp float;
precision highp int;

layout(location=0) in ivec4 visible;
layout(location=1) in ivec4 crop;
layout(location=2) in uvec4 metadata;
uniform vec2 target_size;
flat out ivec4 rectangle;
flat out ivec4 source_rect;
flat out uvec4 parameters;

void main() {
    rectangle = visible;
    source_rect = crop;
    parameters = metadata;
    vec2 corner = vec2(float(gl_VertexID & 1), float((gl_VertexID >> 1) & 1));
    vec2 pixel = vec2(visible.xy) + corner * vec2(visible.zw);
    gl_Position = vec4(2.0 * pixel / target_size - 1.0, 0.0, 1.0);
}
