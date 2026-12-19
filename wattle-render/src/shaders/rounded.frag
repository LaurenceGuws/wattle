#version 450
#extension GL_GOOGLE_include_directive : require
#include "rounded.glsl"
layout(input_attachment_index=0,set=1,binding=1) uniform subpassInput prior_image;
layout(push_constant) uniform Mapping {
    ivec4 bounds;
    uvec4 params;
    uint corner_style;
    uint reserved1;
    uint opacity;
    uint tint;
} shape;
layout(location=0) out vec4 pixel;
void main() {
    if(gl_HelperInvocation) return;
    uint coverage=roundCoverage(ivec2(gl_FragCoord.xy),shape.bounds,shape.params,shape.corner_style);
    if(coverage==0u || shape.opacity==0u) discard;
    uvec3 ink=uvec3(shape.tint>>16u,(shape.tint>>8u)&255u,shape.tint&255u);
    uvec3 rgb=ink;
    if(coverage!=64u || shape.opacity!=255u) {
        uvec3 prior=uvec3(round(subpassLoad(prior_image).rgb*255.0));
        rgb=roundBlend(prior,ink,coverage,shape.opacity);
    }
    pixel=vec4(vec3(rgb)/255.0,0.0);
}
