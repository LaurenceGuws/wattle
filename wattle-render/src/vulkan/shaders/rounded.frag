#version 450
#extension GL_GOOGLE_include_directive : require
#include "../../shaders/rounded.glsl"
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
layout(constant_id=0) const uint alpha_target=0u;
void main() {
    if(gl_HelperInvocation) return;
    uint coverage=roundCoverage(ivec2(gl_FragCoord.xy),shape.bounds,shape.params,shape.corner_style);
    if(coverage==0u || shape.opacity==0u) discard;
    uvec3 ink=uvec3(shape.tint>>16u,(shape.tint>>8u)&255u,shape.tint&255u);
    uvec3 rgb=ink;
    uint alpha=alpha_target!=0u ? 255u : 0u;
    if(coverage!=64u || shape.opacity!=255u) {
        uvec4 prior=uvec4(round(subpassLoad(prior_image)*255.0));
        rgb=roundBlend(prior.rgb,ink,coverage,shape.opacity);
        if(alpha_target!=0u)
            alpha=roundBlend(uvec3(prior.a),uvec3(255u),coverage,shape.opacity).r;
    }
    pixel=vec4(uvec4(rgb,alpha))/255.0;
}
