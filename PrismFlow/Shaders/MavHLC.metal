//
//  MavHLC.metal
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/17.
//

#include <metal_stdlib>
using namespace metal;

// MARK: - HLC highlight compensation
// HLC sets each pixel's attenuation from its luminance and the brightness of its surroundings.
// The algorithm applies adaptive local highlight compression.
//
// Input image
//     ↓
// 1. Luminance                 Measure pixel luminance.
//     ↓
// 2. Local luminance           Estimate average neighborhood luminance.
//     ↓
// 3. Local contrast            Measure the local luminance difference.
//     ↓
// 4. Adaptive threshold        Derive the highlight threshold.
//     ↓
// 5. Highlight coverage        Estimate the fraction of bright samples.
//     ↓
// 6. Soft-knee compression     Compress highlights with a nonlinear curve.
//     ↓
// 7. Color preservation        Apply the same gain to all color channels.
//     ↓
// Output image


// MARK: - HLC Uniform
struct MavHLCUniform {
    // Overall suppression strength
    float intensity;
    // Base threshold for highlight compression
    float threshold;
    // Nonlinear highlight compression coefficient
    float compression;
    // Minimum local luminance difference
    float localContrast;
    // Neighborhood sampling radius
    float radius;
    // Highlight coverage at which protection begins
    float coverageStart;
    // Highlight coverage at which protection reaches full strength
    float coverageEnd;
};

// MARK: - Neighborhood sampling results
struct MavHLCLocal {
    // Mean neighborhood luminance
    float localLuminance;
    // Local highlight coverage
    float coverage;
};

// MARK: - Luminance
static inline float mav_hlc_luminance(float3 rgb) {
    constexpr float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    return max(dot(rgb, weights), 0.0f);
}

// MARK: - Neighborhood Sampling
// Sample two concentric rings in eight directions each.
constant float2 mav_hlc_dirs[8] = {
    float2( 1.0f,       0.0f),
    float2( 0.707107f,  0.707107f),
    float2( 0.0f,       1.0f),
    float2(-0.707107f,  0.707107f),
    float2(-1.0f,       0.0f),
    float2(-0.707107f, -0.707107f),
    float2( 0.0f,      -1.0f),
    float2( 0.707107f, -0.707107f)
};

// MARK: - Local Statistics
// Local luminance is the neighborhood average.
// Highlight coverage measures the fraction of bright samples.
// Compute both from the same samples.
static inline MavHLCLocal mav_hlc_local_statistics(texture2d<float, access::sample> input,
                                            uint2 gid, float radius, float threshold) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 size = float2(input.get_width(), input.get_height());
    float2 center = float2(gid) + 0.5f;
    float outer = max(1.0f, radius * min(size.x, size.y) / 1080.f);
    float brightEnd = min(threshold + 0.15f, 1.0f);
    float sumY = 0.0f;
    float sumBright = 0.0f;
    float sumWeight = 0.0f;
    for (uint ring = 0; ring < 2; ++ring) {
        float r = outer * (ring == 0 ? 0.5f : 1.0f);
        for (uint i = 0; i < 8; ++i) {
            float2 pos = mav_hlc_dirs[i] * r + center;
            if (any(pos < float2(0.5f)) ||
                any(pos > size - float2(0.5f))) {
                continue;
            }
            float2 uv = pos / size;
            float4 p = input.sample(s, uv, level(0));
            if (p.a <= 0.00001f) {
                continue;
            }
            float3 rgb = p.rgb / p.a;
            float y = saturate(mav_hlc_luminance(rgb));
            float bright = smoothstep(threshold, brightEnd, y);
            sumY += y * p.a;
            sumBright += bright * p.a;
            sumWeight += p.a;
        }
    }
    if (sumWeight <= 0.00001f) {
        return MavHLCLocal{1.0f, 1.0f};
    }
    float localLuminance = sumY / sumWeight;
    float coverage = sumBright / sumWeight;
    return MavHLCLocal{localLuminance, coverage};
}

// MARK: - Bright Area Protection
static inline float mav_hlc_area_weight(float coverage, float start, float end) {
    return 1.0f - smoothstep(start, end, coverage);
}

// MARK: - Adaptive highlight threshold
static inline float mav_hlc_adaptive_threshold(float threshold, float localLuminance, float localContrast) {
    return max(threshold, localLuminance + localContrast);
}

// MARK: - Soft-knee highlight compression
static inline float mav_hlc_compress(float y, float threshold, float compression) {
    if (y <= threshold || threshold >= 1.0f || compression <= 0.0f) {
        return y;
    }
    float d = y - threshold;
    float h = 1.0f - threshold;
    return threshold + (d * h) / (h + d * compression);
}

// MARK: - Kernel Compute
kernel void mav_hlc(texture2d<float, access::sample> input [[texture(0)]],
                    texture2d<float, access::write> output [[texture(1)]],
                    constant MavHLCUniform &uniform [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    float4 source = input.read(gid);
    float base = saturate(uniform.threshold);
    if (source.a <= 0.00001f ||
        base >= 1.0f ||
        uniform.intensity <= 0.0f ||
        uniform.compression <= 0.0f ||
        uniform.coverageEnd <= uniform.coverageStart) {
        output.write(source, gid);
        return;
    }
    float3 rgb = source.rgb / source.a;
    float y = mav_hlc_luminance(rgb);
    if (y <= base) {
        output.write(source, gid);
        return;
    }
    MavHLCLocal stats = mav_hlc_local_statistics(input, gid, uniform.radius, base);
    float t = mav_hlc_adaptive_threshold(base, stats.localLuminance, uniform.localContrast);
    if (y <= t || t >= 1.0f) {
        output.write(source, gid);
        return;
    }
    float areaWeight = mav_hlc_area_weight(stats.coverage, uniform.coverageStart, uniform.coverageEnd);
    float targetY = mav_hlc_compress(y, t, uniform.compression);
    float strength = uniform.intensity * areaWeight;
    float gain = mix(1.0f, targetY / y, strength);
    float3 compressed = rgb * gain;
    output.write(float4(compressed * source.a, source.a), gid);
}
