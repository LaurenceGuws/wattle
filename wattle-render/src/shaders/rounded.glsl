// Same integer 8x8 coverage grid as rounded.zig. A product of two
// squared subpixel radii needs up to 60 bits. Two u32 limbs preserve
// exactness on raster devices without shaderInt64.
bool roundInside(uint x,uint y,uint rx2,uint ry2) {
    uint ah,al,bh,bl,dh,dl;
    umulExtended(x*x,ry2,ah,al);
    umulExtended(y*y,rx2,bh,bl);
    umulExtended(rx2,ry2,dh,dl);
    uint lo=al+bl;
    uint hi=ah+bh+uint(lo<al);
    return hi<dh || (hi==dh && lo<=dl);
}

uint roundFill(ivec2 p,ivec4 bounds,uvec2 radii) {
    ivec2 local=p-bounds.xy;
    if(any(lessThan(local,ivec2(0))) || any(greaterThanEqual(local,bounds.zw))) return 0u;
    uvec2 d=uvec2(min(local,bounds.zw-ivec2(1)-local));
    if(any(greaterThanEqual(d,radii))) return 64u;
    uvec2 near=(radii-uvec2(1)-d)*16u+uvec2(1);
    uvec2 r=radii*16u;
    uvec2 sq=r*r;
    if(roundInside(near.x+14u,near.y+14u,sq.x,sq.y)) return 64u;
    if(!roundInside(near.x,near.y,sq.x,sq.y)) return 0u;
    uint n=8u;
    uint count=0u;
    for(uint row=0u;row<8u;++row) {
        uint sy=near.y+2u*row;
        while(n!=0u && !roundInside(near.x+2u*(n-1u),sy,sq.x,sq.y)) --n;
        count+=n;
    }
    return count;
}

uint roundCoverage(ivec2 p,ivec4 bounds,uvec4 params) {
    uint outer=roundFill(p,bounds,params.xy);
    uvec2 inset=params.zw;
    if(outer==0u || all(equal(inset,uvec2(0))) || any(greaterThanEqual(inset*2u,uvec2(bounds.zw)))) return outer;
    ivec4 inner=ivec4(bounds.xy+ivec2(inset),bounds.zw-ivec2(inset*2u));
    uvec2 radii=params.xy-min(params.xy,inset);
    return outer-roundFill(p,inner,radii);
}

uvec3 roundBlend(uvec3 prior,uvec3 ink,uint coverage,uint opacity) {
    uint a=coverage*opacity;
    const uint d=64u*255u;
    return (ink*a+prior*(d-a)+d/2u)/d;
}
