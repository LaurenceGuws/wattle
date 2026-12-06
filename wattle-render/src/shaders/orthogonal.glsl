// SourceTransform, from a raw crop to the oriented destination.
// Every sample arrives as a crop-relative oriented texel.
uvec2 orientedExtent(uvec2 raw_extent, uint transform) {
    return (transform & 1u) != 0u ? raw_extent.yx : raw_extent;
}
ivec2 sourcePosition(ivec2 position, ivec2 raw_extent, uint transform) {
    ivec2 last = raw_extent - 1;
    switch (transform) {
        case 1u: return ivec2(position.y, last.y - position.x);
        case 2u: return last - position;
        case 3u: return ivec2(last.x - position.y, position.x);
        case 4u: return ivec2(last.x - position.x, position.y);
        case 5u: return position.yx;
        case 6u: return ivec2(position.x, last.y - position.y);
        case 7u: return last - position.yx;
        default: return position;
    }
}
