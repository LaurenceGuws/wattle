// Direct raster compositor. CPU-admitted tile references, geometry and Q16
// coordinates are immutable for the exact submitted frame.
cbuffer Frame : register(b0) {
    uint clear;
    uint tile_columns;
    uint tiles_offset;
    uint references_offset;
    uint axes_offset;
    uint shapes_offset;
    uint prior_x;
    uint prior_y;
    uint prior_pitch;
};
ByteAddressBuffer frame_bytes : register(t0);
ByteAddressBuffer texture_bytes : register(t1);
ByteAddressBuffer prior_bytes : register(t2);

uint3 rgb_bytes(uint word) {
    return uint3((word >> 16) & 255, (word >> 8) & 255, word & 255);
}

// Premultiplied numerators retain all byte precision until the final blend.
// Format codes follow commands.zig: alpha8, RGBA8, XRGB, premultiplied ARGB.
uint4 weighted_texel(uint4 source, uint2 texel) {
    uint pixel_bytes = source.z == 1 ? 1 : 4;
    uint offset = source.x + texel.y * source.y + texel.x * pixel_bytes;
    uint word = texture_bytes.Load(offset & ~3u);
    if (source.z == 1) {
        uint alpha = (word >> ((offset & 3) * 8)) & 255;
        return uint4(rgb_bytes(source.w) * alpha, alpha);
    }
    if (source.z == 2) {
        uint alpha = word >> 24;
        uint3 rgb = uint3(word & 255, (word >> 8) & 255, (word >> 16) & 255);
        return uint4(rgb * alpha, alpha);
    }
    if (source.z == 3) return uint4(rgb_bytes(word) * 255, 255);
    uint alpha = word >> 24;
    return uint4(min(rgb_bytes(word), alpha) * 255, alpha);
}

uint3 nearest_over(uint3 prior, uint4 weighted, uint opacity) {
    weighted *= opacity;
    return (weighted.rgb + prior * (65025u - weighted.a) + 32512u) / 65025u;
}

// An exact 32-bit by at-most-65536 multiplication, split into two limbs.
// This keeps the Q32 blend portable without a shaderInt64 requirement.
void multiply_small(uint4 a, uint4 b, out uint4 high, out uint4 low) {
    uint4 lower = (a & 65535u) * b;
    uint4 upper = (a >> 16u) * b;
    low = lower + (upper << 16u);
    high = (upper >> 16u) + uint4(low < lower);
}

uint3 linear_over(uint3 prior, uint4 source, uint2 crop, uint2 coordinate, uint opacity) {
    uint2 position = min((crop - 1) * 65536u, coordinate - min(coordinate, 32768u));
    uint2 first = position >> 16;
    uint2 second = min(first + 1, crop - 1);
    uint2 fraction = position & 65535;
    uint4 top = weighted_texel(source, first) * (65536u - fraction.x) +
        weighted_texel(source, uint2(second.x, first.y)) * fraction.x;
    uint4 bottom = weighted_texel(source, uint2(first.x, second.y)) * (65536u - fraction.x) +
        weighted_texel(source, second) * fraction.x;
    uint4 top_hi, top_lo, bottom_hi, bottom_lo;
    multiply_small(top, 65536u - fraction.y, top_hi, top_lo);
    multiply_small(bottom, fraction.y, bottom_hi, bottom_lo);
    uint4 low = top_lo + bottom_lo;
    uint4 high = top_hi + bottom_hi + uint4(low < top_lo);

    uint4 carry, weighted_low;
    multiply_small(low, opacity, carry, weighted_low);
    uint4 weighted_high = high * opacity + carry;
    uint remaining_low = 0u - weighted_low.a;
    uint remaining_high = 65025u - weighted_high.a - uint(weighted_low.a != 0);
    uint4 prior_high, prior_low;
    multiply_small(remaining_low, uint4(prior, 0), prior_high, prior_low);
    prior_high += uint4(prior, 0) * remaining_high;
    uint3 sum_low = prior_low.rgb + weighted_low.rgb;
    uint3 sum_high = prior_high.rgb + weighted_high.rgb +
        uint3(sum_low < prior_low.rgb);
    // D/2 = 32512 * 2^32 + 2^31. One final round-half-up.
    return (sum_high + 32512u + (sum_low >> 31u)) / 65025u;
}

// Exact wide multiplication using 16-bit limbs. The rounded predicates
// compare up to 60 bits with the same integer arithmetic as rounded.zig.
uint2 multiply_wide(uint a, uint b) {
    uint lo = (a & 65535u) * (b & 65535u);
    uint mid_a = (a >> 16u) * (b & 65535u);
    uint mid_b = (a & 65535u) * (b >> 16u);
    uint middle = (lo >> 16u) + (mid_a & 65535u) + (mid_b & 65535u);
    return uint2((lo & 65535u) | (middle << 16u),
        (a >> 16u) * (b >> 16u) + (mid_a >> 16u) + (mid_b >> 16u) + (middle >> 16u));
}

bool round_sum_le(uint a, uint b, uint c, uint d, uint limit_a, uint limit_b) {
    uint2 first = multiply_wide(a, b);
    uint2 second = multiply_wide(c, d);
    uint2 limit = multiply_wide(limit_a, limit_b);
    uint lo = first.x + second.x;
    uint hi = first.y + second.y + uint(lo < first.x);
    return hi < limit.y || (hi == limit.y && lo <= limit.x);
}

bool round_inside(uint2 p, uint2 r, uint2 squared, uint style) {
    if (style == 1u) {
        uint2 q = (p << 15u) / r;
        uint2 q2 = q * q;
        return round_sum_le(q2.x, q2.x, q2.y, q2.y, 1u << 30u, 1u << 30u);
    }
    return round_sum_le(p.x * p.x, squared.y, p.y * p.y, squared.x, squared.x, squared.y);
}

uint round_fill(int2 p, int4 bounds, uint2 radii, uint style) {
    int2 local = p - bounds.xy;
    if (any(local < 0) || any(local >= bounds.zw)) return 0u;
    uint2 d = uint2(min(local, bounds.zw - 1 - local));
    if (any(d >= radii)) return 64u;
    uint2 near = (radii - 1u - d) * 16u + 1u;
    uint2 r = radii * 16u;
    uint2 squared = r * r;
    if (round_inside(near + 14u, r, squared, style)) return 64u;
    if (!round_inside(near, r, squared, style)) return 0u;
    uint n = 8u;
    uint count = 0u;
    for (uint row = 0u; row < 8u; ++row) {
        uint sy = near.y + 2u * row;
        while (n != 0u && !round_inside(uint2(near.x + 2u * (n - 1u), sy), r, squared, style)) --n;
        count += n;
    }
    return count;
}

uint round_coverage(int2 p, uint shape) {
    uint offset = shapes_offset + (shape - 1u) * 36u;
    int4 bounds = asint(frame_bytes.Load4(offset));
    uint4 params = frame_bytes.Load4(offset + 16u);
    uint style = frame_bytes.Load(offset + 32u);
    uint outer = round_fill(p, bounds, params.xy, style);
    uint2 inset = params.zw;
    if (outer == 0u || all(inset == 0u) || any(inset * 2u >= uint2(bounds.zw))) return outer;
    int4 inner = int4(bounds.xy + int2(inset), bounds.zw - int2(inset * 2u));
    return outer - round_fill(p, inner, params.xy - min(params.xy, inset), style);
}

float4 fragment(float4 position : SV_Position) : SV_Target {
    uint2 pixel = uint2(position.xy);
    uint tile = (pixel.y / 32) * tile_columns + pixel.x / 32;
    uint2 range = frame_bytes.Load2(tiles_offset + tile * 8);
    uint3 prior = rgb_bytes(clear);
    if (prior_pitch != 0u) {
        uint2 relative = pixel - uint2(prior_x, prior_y);
        uint word = prior_bytes.Load(relative.y * prior_pitch + relative.x * 4u);
        prior = uint3(word & 255u, (word >> 8u) & 255u, (word >> 16u) & 255u);
    }
    for (uint i = 0; i < range.y; ++i) {
        uint command = frame_bytes.Load(references_offset + (range.x + i) * 4) * 60;
        uint4 rect = frame_bytes.Load4(command);
        if (any(pixel < rect.xy) || any(pixel - rect.xy >= rect.zw)) continue;
        uint4 source = frame_bytes.Load4(command + 16);
        uint3 flags = frame_bytes.Load3(command + 48);
        uint coverage = 64u;
        if (flags.z != 0u) coverage = round_coverage(int2(pixel), flags.z);
        if (coverage == 0u) continue;
        if (source.z == 0) {
            uint amount = coverage * flags.x;
            uint denom = 64u * 255u;
            prior = amount == denom ? rgb_bytes(source.w) :
                (rgb_bytes(source.w) * amount + prior * (denom - amount) + denom / 2u) / denom;
        } else {
            uint4 axes = frame_bytes.Load4(command + 32);
            uint opacity = (flags.x * coverage + 32u) / 64u;
            uint2 relative = pixel - rect.xy;
            uint2 coordinate = uint2(
                frame_bytes.Load(axes_offset + (axes.x + relative.x) * 4),
                frame_bytes.Load(axes_offset + (axes.y + relative.y) * 4));
            if (flags.y == 0) {
                uint2 texel = min(coordinate >> 16, axes.zw - 1);
                prior = nearest_over(prior, weighted_texel(source, texel), opacity);
            } else {
                prior = linear_over(prior, source, axes.zw, coordinate, opacity);
            }
        }
    }
    return float4(float3(prior) / 255.0, 1.0);
}

// One full target triangle. The compositor never samples the backbuffer.
float4 vertex(uint index : SV_VertexID) : SV_Position {
    float2 corner = float2((index << 1) & 2, index & 2);
    return float4(corner * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}
