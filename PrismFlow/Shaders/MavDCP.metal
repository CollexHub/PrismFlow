//
//  MavDCP.metal
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/20.
//

#include <metal_stdlib>
using namespace metal;

// MARK: - DCP dehazing with the dark channel prior
//
// The dark channel prior assumes most non-sky patches in clear outdoor images contain a pixel with
// at least one color channel near zero. For the scattering model I = Jt + A(1-t), estimate global atmospheric
// light A, then estimate and refine transmission t per pixel. Recover scene color J from the hazy image I.
// White walls, snow, sky and bright lights at night can violate this assumption. Estimating A per tile creates seams.
//
// Input and output are SDR textures in linear sRGB with premultiplied alpha. Unpremultiply RGB first.
// Exclude fully transparent pixels when estimating dark channel and airlight. Weight the filter by alpha and retain original alpha.
//
// MavDCPPass runs nine kernels in a total of 11 dispatches on a single command buffer.
// 1. minx → miny (config.z = 0)
//    Take the minimum over RGB along each row, then the vertical minimum to obtain the local dark channel D.
//    miny also bins D for valid pixels into a 1024-bin histogram.
// 2. threshold → select → air
//    Accumulate the brightest 0.1% of valid pixels, including the entire cutoff bin. Set A to the alpha-weighted
//    mean of the candidates' straight RGB values to limit the influence of clipped pixels and color noise.
// 3. minx → miny (config.z = 1)
//    Repeat the minimum filter on I / A for a coarse transmission estimate P = saturate(1 - omega × D).
// 4. statsx → coeffy
//    Guide P with luminance G. Sum G, P, G², GP and weights in separable passes to obtain the local linear coefficients
//    a = cov(G,P) / (var(G) + epsilon), b = mean(P) - a × mean(G).
// 5. meanx → resolve
//    For a nonzero guide radius, estimate base color B with 3×3 bilateral weights. Otherwise B = I. Use its luminance to compute
//    t = clamp(mean(a) × Y(B) + mean(b), tMin, 1) to avoid amplifying pixel noise.
//    Add a bounded correction (B - A) × (1 / t - 1) to I to preserve source detail.
//    Use luminance variance in the guide window and relative luminance to protect smooth bright areas. Limit
//    shadow darkening and chroma amplification, then blend by strength. Both filtering and recovery use linear light.
//
// buffer(0) holds 32 bytes of parameters. Each node has its own 8224-byte MavDCPState in buffer(1).
// Zero it before the first dispatch. The air field starts at byte 4112. Dispatch one thread for threshold and
// full groups of 256 for select and air. Reuse two R32Float and two RGBA32Float textures for intermediate results.

// MARK: - DCP Uniform
struct MavDCPUniform {
    // (darkRadius, guideRadius, normalized, reserved)
    // x: dark channel window radius (suggested initial value 7)
    // y: guided filter window radius (suggested initial value 20)
    // z: normalize by atmospheric light (internal flag, 0 or 1)
    // w: reserved (suggested initial value 0)
    uint4 config;
    // (omega, tMin, epsilon, strength)
    // x: dehazing coefficient (suggested initial value 0.95)
    // y: minimum transmission (suggested initial value 0.15)
    // z: guided filter regularization (suggested initial value 0.001)
    // w: overall dehazing strength (suggested initial value 1.0)
    float4 weight;
};

// MARK: - DCP State
constant constexpr uint mav_dcp_group_size = 256;

struct MavDCPState {
    // Dark channel histogram
    atomic_uint hist[1024];
    // Dark channel cutoff for candidate selection
    uint cutoff;
    // Atmospheric light RGB and luminance
    float4 air;
    // Per-group sums of premultiplied RGB and alpha
    float4 partial[mav_dcp_group_size];
};

// MARK: - Common Function
// Check whether the thread is outside the texture bounds.
static inline bool mav_dcp_outside(texture2d<float, access::read> input, uint2 p) {
    return p.x >= input.get_width() || p.y >= input.get_height();
}

// Get a neighboring coordinate with clamp_to_edge addressing.
static inline uint2 mav_dcp_at(texture2d<float, access::read> input, uint2 p, int2 dxy) {
    int2 hi = int2(input.get_width(), input.get_height()) - 1;
    return uint2(clamp(int2(p) + dxy, int2(0), hi));
}

// Convert a linear pixel index to 2D coordinates.
static inline uint2 mav_dcp_point(uint i, uint w) {
    return uint2(i % w, i / w);
}

// Recover straight RGB from premultiplied color.
static inline float3 mav_dcp_rgb(float4 v) {
    return saturate(v.rgb / max(v.a, 1e-5f));
}

// Linear sRGB luminance
static inline float mav_dcp_luminance(float3 rgb) {
    return dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
}

// Map a dark channel value to a histogram bin.
static inline uint mav_dcp_binOf(float d) {
    return min(uint(saturate(d) * 1024.f), 1023u);
}

// MARK: - Pass 1. Horizontal minimum filter for the dark channel
kernel void mav_dcp_minx(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> row [[texture(1)]],
                         constant MavDCPUniform &u [[buffer(0)]],
                         device MavDCPState &s [[buffer(1)]],
                         uint2 p [[thread_position_in_grid]]) {
    if (mav_dcp_outside(src, p)) {
        return;
    }
    int r = int(min(u.config.x, 63u));
    float3 a = u.config.z ? s.air.rgb : float3(1.0f);
    // A is constant across the image and has positive components. Find each channel's row minimum before normalizing once.
    float3 low = 65504.0f;
    for (int x = -r; x <= r; ++x) {
        uint2 q = mav_dcp_at(src, p, int2(x, 0));
        float4 v = src.read(q);
        if (v.a <= 1e-6f) {
            continue;
        }
        low = min(low, mav_dcp_rgb(v));
    }
    float3 c = low / a;
    float d = min(c.r, min(c.g, c.b));
    row.write(float4(d), p);
}

// MARK: - Pass 2. Vertical minimum filter for the dark channel
kernel void mav_dcp_miny(texture2d<float, access::read> row [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         texture2d<float, access::read> src [[texture(2)]],
                         constant MavDCPUniform &u [[buffer(0)]],
                         device MavDCPState &s [[buffer(1)]],
                         uint2 p [[thread_position_in_grid]]) {
    if (mav_dcp_outside(row, p)) {
        return;
    }
    int r = int(min(u.config.x, 63u));
    float d = 65504.0f;
    for (int y = -r; y <= r; ++y) {
        uint2 q = mav_dcp_at(row, p, int2(0, y));
        float v = row.read(q).r;
        d = min(d, v);
    }
    if (u.config.z == 0u) {
        if (src.read(p).a > 1e-6f) {
            uint bin = mav_dcp_binOf(d);
            atomic_fetch_add_explicit(&s.hist[bin], 1u, memory_order_relaxed);
        }
    } else {
        d = saturate(1.0f - saturate(u.weight.x * d));
    }
    dst.write(float4(d), p);
}

// MARK: - Pass 3. Histogram cutoff for the brightest 0.1% of dark channel values
kernel void mav_dcp_threshold(device MavDCPState &s [[buffer(1)]],
                              uint id [[thread_position_in_grid]]) {
    if (id != 0u) {
        return;
    }
    uint n = 0u;
    for (uint i = 0; i < 1024; ++i) {
        n += atomic_load_explicit(&s.hist[i], memory_order_relaxed);
    }
    uint k = max(1u, (n + 999u) / 1000u);
    uint t = 0u;
    s.cutoff = 1023u;
    for (int i = 1023; i >= 0; --i) {
        t += atomic_load_explicit(&s.hist[i], memory_order_relaxed);
        if (t >= k) {
            s.cutoff = uint(i);
            break;
        }
    }
}

// All threads must reach the barriers. Threads without candidates contribute zero and stay active.
static inline void mav_dcp_sum(threadgroup float4 *values, uint lane) {
    for (uint step = mav_dcp_group_size / 2; step > 0; step >>= 1) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane < step) {
            values[lane] += values[lane + step];
        }
    }
}

// MARK: - Pass 4. Fixed-stride scan of candidates and per-group sums of premultiplied colors and weights
kernel void mav_dcp_select(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<float, access::read> dark [[texture(2)]],
                           device MavDCPState &s [[buffer(1)]],
                           uint id [[thread_position_in_grid]],
                           uint stride [[threads_per_grid]],
                           uint lane [[thread_index_in_threadgroup]],
                           uint group [[threadgroup_position_in_grid]]) {
    threadgroup float4 values[mav_dcp_group_size];
    uint count = src.get_width() * src.get_height();
    float4 sum = 0.0f;
    for (uint i = id; i < count; i += stride) {
        uint2 p = mav_dcp_point(i, src.get_width());
        if (mav_dcp_binOf(dark.read(p).r) < s.cutoff) {
            continue;
        }
        float4 v = src.read(p);
        if (v.a > 1e-6f) {
            sum += float4(mav_dcp_rgb(v) * v.a, v.a);
        }
    }
    values[lane] = sum;
    mav_dcp_sum(values, lane);
    if (lane == 0u) {
        s.partial[group] = values[0];
    }
}

// MARK: - Pass 5. Global atmospheric light from partial sums
kernel void mav_dcp_air(device MavDCPState &s [[buffer(1)]],
                        uint lane [[thread_index_in_threadgroup]]) {
    threadgroup float4 values[mav_dcp_group_size];
    values[lane] = s.partial[lane];
    mav_dcp_sum(values, lane);
    if (lane == 0u) {
        float4 sum = values[0];
        float3 air = sum.a > 1e-6f ? sum.rgb / sum.a : float3(1.0f);
        air = clamp(air, 0.001f, 1.0f);
        s.air = float4(air, mav_dcp_luminance(air));
    }
}

// MARK: - Pass 6. Horizontal sums of G, P, G² and GP for the guided filter
kernel void mav_dcp_statsx(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<float, access::write> sums [[texture(1)]],
                           texture2d<float, access::read> t [[texture(2)]],
                           texture2d<float, access::write> weights [[texture(3)]],
                           constant MavDCPUniform &u [[buffer(0)]],
                           uint2 p [[thread_position_in_grid]]) {
    if (mav_dcp_outside(src, p)) {
        return;
    }
    int r = int(min(u.config.y, 128u));
    float4 m = 0.0f;
    float w = 0.0f;
    for (int x = -r; x <= r; ++x) {
        uint2 q = mav_dcp_at(src, p, int2(x, 0));
        float4 v = src.read(q);
        float g = mav_dcp_luminance(mav_dcp_rgb(v));
        float h = t.read(q).r;
        m += v.a * float4(g, h, g * g, g * h);
        w += v.a;
    }
    sums.write(m, p);
    weights.write(float4(w), p);
}

// MARK: - Pass 7. Vertical means and guided filter coefficients a and b
kernel void mav_dcp_coeffy(texture2d<float, access::read> sums [[texture(0)]],
                           texture2d<float, access::write> coeff [[texture(1)]],
                           texture2d<float, access::read> weights [[texture(2)]],
                           texture2d<float, access::read> src [[texture(3)]],
                           constant MavDCPUniform &u [[buffer(0)]],
                           uint2 p [[thread_position_in_grid]]) {
    if (mav_dcp_outside(sums, p)) {
        return;
    }
    int r = int(min(u.config.y, 128u));
    float4 m = 0.0f;
    float w = 0.0f;
    for (int y = -r; y <= r; ++y) {
        uint2 q = mav_dcp_at(sums, p, int2(0, y));
        m += sums.read(q);
        w += weights.read(q).r;
    }
    m /= max(w, 1e-6f);
    float mg = m.x;
    float mp = m.y;
    float mgg = m.z;
    float mgp = m.w;
    float v = max(mgg - mg * mg, 0.0f);
    float c = mgp - mg * mp;
    float e = max(u.weight.z, 1e-7f);
    float a = c / (v + e);
    float b = mp - a * mg;
    float alpha = src.read(p).a;
    // Store local variance in the unused fourth channel and smooth it with a and b to soften transitions at sky edges.
    coeff.write(alpha * float4(a, b, 1.0f, v), p);
}

// MARK: - Pass 8. Horizontal sums of a, b and alpha weights for the guided filter
kernel void mav_dcp_meanx(texture2d<float, access::read> coeff [[texture(0)]],
                          texture2d<float, access::write> row [[texture(1)]],
                          constant MavDCPUniform &u [[buffer(0)]],
                          uint2 p [[thread_position_in_grid]]) {
    if (mav_dcp_outside(coeff, p)) {
        return;
    }
    int r = int(min(u.config.y, 128u));
    float4 v = 0.0f;
    for (int x = -r; x <= r; ++x) {
        uint2 q = mav_dcp_at(coeff, p, int2(x, 0));
        v += coeff.read(q);
    }
    row.write(v, p);
}

// Estimate the base color only for the correction to preserve original detail. Downweight samples across luminance edges.
static inline float3 mav_dcp_base(texture2d<float, access::read> src, uint2 p, float4 center) {
    float3 rgb = mav_dcp_rgb(center);
    float g = mav_dcp_luminance(rgb);
    float3 sum = center.a * rgb;
    float weight = center.a;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            if (x == 0 && y == 0) {
                continue;
            }
            float4 sample = src.read(mav_dcp_at(src, p, int2(x, y)));
            float3 c = mav_dcp_rgb(sample);
            float diff = abs(g - mav_dcp_luminance(c));
            float w = sample.a * (1.0f - smoothstep(0.02f, 0.08f, diff));
            sum += c * w;
            weight += w;
        }
    }
    return sum / weight;
}

// MARK: - Pass 9. Guided filter and scene recovery
kernel void mav_dcp_resolve(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            texture2d<float, access::read> row [[texture(2)]],
                            constant MavDCPUniform &u [[buffer(0)]],
                            device MavDCPState &s [[buffer(1)]],
                            uint2 p [[thread_position_in_grid]]) {
    if (mav_dcp_outside(src, p)) {
        return;
    }
    float4 v = src.read(p);
    if (v.a <= 1e-6f ||
        u.weight.w <= 0.0f ||
        u.weight.x <= 0.0f ||
        u.weight.y >= 1.0f) {
        dst.write(v, p);
        return;
    }
    int r = int(min(u.config.y, 128u));
    float4 m = 0.0f;
    for (int y = -r; y <= r; ++y) {
        uint2 q = mav_dcp_at(row, p, int2(0, y));
        m += row.read(q);
    }
    float3 stats = m.xyw / max(m.z, 1e-6f);
    float3 rgb = mav_dcp_rgb(v);
    float g = mav_dcp_luminance(rgb);
    float3 base = r > 0 ? mav_dcp_base(src, p, v) : rgb;
    float baseY = mav_dcp_luminance(base);
    float t = clamp(stats.x * baseY + stats.y, u.weight.y, 1.0f);
    // Skies and white walls can have bright dark channels. Low variance and luminance near airlight make the prior less reliable.
    float airY = s.air.w;
    float flat = 1.0f - smoothstep(0.0001f, 0.0025f, stats.z);
    float bright = smoothstep(0.60f, 0.96f, baseY / airY);
    float confidence = 1.0f - bright * mix(0.60f, 1.0f, flat);
    // Fade out the correction at high transmission so small estimation errors do not darken foreground or clear regions.
    confidence *= smoothstep(0.0f, 0.10f, 1.0f - t);
    float gain = confidence * (1.0f / t - 1.0f);
    // Guided filtering can spread low transmission into dark edges. Reduce the fraction of luminance removed near black.
    float deltaY = baseY - airY;
    float maxDrop = 0.80f * g * g / (g + 0.10f);
    gain = min(gain, maxDrop / max(-deltaY, 1e-6f));
    // Both estimates have equal luminance before clamping. Favor the original RGB ratios at low transmission to limit color casts.
    float3 lumaOnly = rgb * (1.0f + gain * deltaY / max(g, 1e-6f));
    float3 physical = rgb + gain * (base - s.air.rgb);
    float3 restored = mix(lumaOnly, saturate(physical), 0.55f * t);
    float3 res = mix(rgb, saturate(restored), saturate(u.weight.w));
    dst.write(float4(res * v.a, v.a), p);
}
