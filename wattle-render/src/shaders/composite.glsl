// Exact source-over in encoded RGB, shared by both fragment executors.
// All texels and weights are admitted bytes; the denominator is 255*255.
uvec4 priorBytes();

uvec4 weightedBytes(uvec4 rgba, uint source_format, uint tint) {
    if (source_format == 3u) {
        return uvec4(min(rgba.rgb, uvec3(rgba.a)) * 255u, rgba.a);
    }
    if (source_format == 0u) {
        rgba.a = 255u;
    } else if (source_format == 2u) {
        rgba.a = rgba.r;
        rgba.rgb = uvec3(tint >> 16u, (tint >> 8u) & 255u, tint & 255u);
    }
    return uvec4(rgba.rgb * rgba.a, rgba.a);
}

uvec4 sourceOverNearest(uvec4 source, uint opacity, uint alpha_target) {
    uvec4 weighted = source * opacity;
    if (weighted.a == 0u) discard;
    uvec4 prior = priorBytes();
    uint remaining = 65025u - weighted.a;
    uvec3 rgb = (weighted.rgb + prior.rgb * remaining + 32512u) / 65025u;
    uint alpha = alpha_target != 0u
        ? (weighted.a * 255u + prior.a * remaining + 32512u) / 65025u : 0u;
    return uvec4(rgb, alpha);
}

// Weighted premultiplied colour and coverage are Q32 integers split into
// two limbs. Always use denominator 255*255, including opacity 255;
// cancelling the common factor gives the same single round-half-up.
uvec4 sourceOver(uvec4 high, uvec4 low, uint opacity, uint alpha_target) {
    uvec4 carry, weighted_low;
    umulExtended(low, uvec4(opacity), carry, weighted_low);
    uvec4 weighted_high = high * opacity + carry;
    if ((weighted_high.a | weighted_low.a) == 0u) discard;

    // Background contribution: D - alpha, where D = 65025 * 2^32.
    uint remaining_low = 0u - weighted_low.a;
    uint remaining_high = 65025u - weighted_high.a - uint(weighted_low.a != 0u);
    uvec4 prior = priorBytes();
    uvec3 prior_high, prior_low;
    umulExtended(prior.rgb, uvec3(remaining_low), prior_high, prior_low);
    prior_high += prior.rgb * remaining_high;

    uvec3 combined_low = prior_low + weighted_low.rgb;
    uvec3 combined_high = prior_high + weighted_high.rgb + uvec3(lessThan(combined_low, prior_low));
    // Add D/2 = 32512 * 2^32 + 2^31 before discarding the low limb.
    combined_high += 32512u + (combined_low >> 31u);
    uint alpha = 0u;
    if (alpha_target != 0u) {
        // Alpha has the same denominator as RGB after lifting coverage by 255.
        uint source_high, source_low, dest_high, dest_low;
        umulExtended(weighted_low.a, 255u, source_high, source_low);
        source_high += weighted_high.a * 255u;
        umulExtended(prior.a, remaining_low, dest_high, dest_low);
        dest_high += prior.a * remaining_high;
        uint sum_low = source_low + dest_low;
        uint sum_high = source_high + dest_high + uint(sum_low < dest_low);
        alpha = (sum_high + 32512u + (sum_low >> 31u)) / 65025u;
    }
    return uvec4(combined_high / 65025u, alpha);
}
