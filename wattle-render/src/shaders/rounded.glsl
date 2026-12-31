// Same integer 8x8 coverage grid as rounded.zig. A product of two
// squared subpixel radii needs up to 60 bits. Two u32 limbs preserve
// exactness on raster devices without shaderInt64.
bool roundSumLe(uint a,uint b,uint c,uint d,uint limit_a,uint limit_b) {
    uint ah,al,bh,bl,dh,dl;
    umulExtended(a,b,ah,al);
    umulExtended(c,d,bh,bl);
    umulExtended(limit_a,limit_b,dh,dl);
    uint lo=al+bl;
    uint hi=ah+bh+uint(lo<al);
    return hi<dh || (hi==dh && lo<=dl);
}

bool roundInside(uint x,uint y,uvec2 r,uvec2 sq,uint corner_style) {
    if(corner_style==1u) {
        uvec2 q=(uvec2(x,y)<<15u)/r;
        uvec2 q2=q*q;
        return roundSumLe(q2.x,q2.x,q2.y,q2.y,1u<<30u,1u<<30u);
    }
    return roundSumLe(x*x,sq.y,y*y,sq.x,sq.x,sq.y);
}

uint roundFill(ivec2 p,ivec4 bounds,uvec2 radii,uint corner_style) {
    ivec2 local=p-bounds.xy;
    if(any(lessThan(local,ivec2(0))) || any(greaterThanEqual(local,bounds.zw))) return 0u;
    uvec2 d=uvec2(min(local,bounds.zw-ivec2(1)-local));
    if(any(greaterThanEqual(d,radii))) return 64u;
    uvec2 near=(radii-uvec2(1)-d)*16u+uvec2(1);
    uvec2 r=radii*16u;
    uvec2 sq=r*r;
    if(roundInside(near.x+14u,near.y+14u,r,sq,corner_style)) return 64u;
    if(!roundInside(near.x,near.y,r,sq,corner_style)) return 0u;
    uint n=8u;
    uint count=0u;
    for(uint row=0u;row<8u;++row) {
        uint sy=near.y+2u*row;
        while(n!=0u && !roundInside(near.x+2u*(n-1u),sy,r,sq,corner_style)) --n;
        count+=n;
    }
    return count;
}

uint roundCoverage(ivec2 p,ivec4 bounds,uvec4 params,uint corner_style) {
    uint outer=roundFill(p,bounds,params.xy,corner_style);
    uvec2 inset=params.zw;
    if(outer==0u || all(equal(inset,uvec2(0))) || any(greaterThanEqual(inset*2u,uvec2(bounds.zw)))) return outer;
    ivec4 inner=ivec4(bounds.xy+ivec2(inset),bounds.zw-ivec2(inset*2u));
    uvec2 radii=params.xy-min(params.xy,inset);
    return outer-roundFill(p,inner,radii,corner_style);
}

uint roundOpacity(ivec2 p,ivec4 bounds,uint curve,uint opacity) {
    return (opacity*roundFill(p,bounds,uvec2(curve & 65535u),curve >> 16u)+32u)/64u;
}

uvec3 roundBlend(uvec3 prior,uvec3 ink,uint coverage,uint opacity) {
    uint a=coverage*opacity;
    const uint d=64u*255u;
    return (ink*a+prior*(d-a)+d/2u)/d;
}
