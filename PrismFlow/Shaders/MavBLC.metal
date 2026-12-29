//
//  MavBLC.metal
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/19.
//

#include <metal_stdlib>
using namespace metal;

// MARK: - BLC backlight compensation
//
// Backlight compensation brightens dark subjects against bright backgrounds. The ROI is an ellipse on the
// cropped, upright canvas. Measure from the top left and normalize the center and radii by width and height.
// BLC adjusts captured pixels only. It cannot change camera exposure or recover clipped or missing detail.
//
// Input and output use linear sRGB with premultiplied alpha. For metering, unpremultiply RGB first.
// Compute luminance as Y = dot(rgb, (0.2126, 0.7152, 0.0722)) and weight it by alpha.
// Apply one gain to all premultiplied RGB channels to preserve their ratios and the original alpha.
//
// 1. mav_blc_meter    4×4 downsampling and regional metering
//    Each thread stores its block's mean luminance and effective coverage in low.rg.
//    Weight the subject and outer ring by normalized distance from the block center to the ellipse center.
//    Count bright pixels before averaging so small highlights survive. Each threadgroup writes one MavMeter.
//
// 2. mav_blc_resolve  Backlight detection and compensation
//    Combine the group statistics for subject luminance S, background luminance B and background highlight coverage Q.
//    Measure the exposure gap as log2((B + ε) / (S + ε)). Use B and Q to exclude dim scenes and isolated
//    highlights. Bypass compensation if either region has an effective weight below 128.
//    For target luminance T, invert the tone curve in step 4 to get G = T(0.5-S) / (S(0.5-T)).
//    Clamp log2(G) and multiply by backlight confidence for the frame EV. Video can smooth EV over source
//    time Δt using 1-exp(-Δt/τ) with separate rise and fall constants. This never blends pixels across frames.
//    Write state = (EV, S, B, Q) for this frame separately. The previous frame's state is read-only.
//
// 3. mav_blc_light    Local illumination estimate
//    Apply a low-resolution 5×5 bilateral filter weighted by distance, luminance difference and coverage.
//    This limits spill from bright windows onto subject edges. Store the smoothed local luminance in light.r.
//
// 4. mav_blc_apply    Full-resolution compensation
//    Sample light bilinearly. Adjust local EV for ROI feathering, shadow weight and noise near black.
//    Let g = 2^localEV and z = saturate(max(Y/0.50, maxRGB/0.65)).
//    Gain g / (1 + (g-1)z) falls smoothly from g in shadows to 1, protecting highlights and saturated colors.
//
// Dispatch full 1D groups of 256 threads for steps 1 and 2. Out-of-range meter threads contribute zero
// and join all barriers. Dispatch one resolve group. Steps 3 and 4 use the output texture's 2D grid.
// MavBLCUniform occupies 48 bytes. MavMeter aligns to float4 with a 32-byte stride.

// MARK: - BLC Uniform
struct MavBLCUniform {
    // x: subject center X
    // y: subject center Y
    // z: horizontal subject radius
    // w: vertical subject radius
    float4 roi;

    // x: intensity
    // y: targetLuminance
    // z: maxExposureEV
    // w: feather
    float4 tone;

    // x: time since the previous frame
    // y: attack time constant
    // z: release time constant
    // w: whether the previous state is valid
    float4 time;
};

// MARK: - BLC Meter Statistics
struct MavMeter {
    // x: weighted sum of subject luminance
    // y: sum of subject weights
    // z: weighted sum of background luminance
    // w: sum of background weights
    float4 sb;

    // Sum of background highlight weights
    float bright;
};

// MARK: - Luminance
static inline float mav_blc_luminance(float3 rgb) {
    constexpr float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    return max(0.0f, dot(rgb, weights));
}

// MARK: - ROI Radius
// Ellipse equation
static inline float mav_blc_roi_radius(float2 uv, float4 roi) {
    return length((uv - roi.xy) / max(roi.zw, 0.00001f));
}

// MARK: - Threadgroup Reduction
// Each threadgroup has exactly 256 threads.
// Sum values across the threadgroup.
static inline void mav_blc_sum(threadgroup MavMeter *m, uint i) {
    for (uint step = 128; step > 0; step >>= 1) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (i < step) {
            m[i].sb += m[i + step].sb;
            m[i].bright += m[i + step].bright;
        }
    }
}

// MARK: - Meter & Downsampling
// Downsampling and regional metering
kernel void mav_blc_meter(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> low [[texture(1)]],
                          constant MavBLCUniform &uniform [[buffer(0)]],
                          device MavMeter *partials [[buffer(1)]],
                          uint n [[thread_position_in_grid]],
                          uint i [[thread_index_in_threadgroup]],
                          uint group [[threadgroup_position_in_grid]]) {
    threadgroup MavMeter m[256];
    uint w = low.get_width();
    MavMeter a = {float4(0), 0.0f};
    if (n < w * low.get_height()) {
        uint2 q = uint2(n % w, n / w);
        uint2 base = 4u * q;
        uint2 size = uint2(src.get_width(), src.get_height());
        uint2 end = min(base + 4u, size);
        float sum = 0.0f;
        float alpha = 0.0f;
        float bright = 0.0f;
        for (uint y = base.y; y < end.y; ++y) {
            for (uint x = base.x; x < end.x; ++x) {
                float4 p = src.read(uint2(x, y));
                if (p.a <= 0.00001f) {
                    continue;
                }
                float3 rgb = p.rgb / p.a;
                float luminance = saturate(mav_blc_luminance(rgb));
                sum += p.a * luminance;
                alpha += p.a;
                bright += p.a * smoothstep(0.30f, 0.50f, luminance);
            }
        }
        float y = sum / max(alpha, 0.00001f);
        low.write(float4(y, alpha / 16.0f, 0, 1), q);
        float2 uv = 0.5f * float2(base + end) / float2(size);
        float r = mav_blc_roi_radius(uv, uniform.roi);
        float s = 1.0f - smoothstep(0.55f, 0.90f, r);
        float b = smoothstep(1.05f, 1.25f, r) * (1.0f - smoothstep(1.85f, 2.20f, r));
        a.sb = float4(sum * s, alpha * s, sum * b, alpha * b);
        a.bright = bright * b;
    }
    m[i] = a;
    mav_blc_sum(m, i);
    if (i == 0) {
        partials[group] = m[0];
    }
}

// MARK: - Resolve Statistics
kernel void mav_blc_resolve(constant MavBLCUniform &uniform [[buffer(0)]],
                            device const MavMeter *partials [[buffer(1)]],
                            constant uint &count [[buffer(2)]],
                            device float4 *state [[buffer(3)]],
                            device const float4 *previous [[buffer(4)]],
                            uint i [[thread_index_in_threadgroup]]) {
    threadgroup MavMeter m[256];
    MavMeter a = {float4(0), 0.0f};
    for (uint j = i; j < count; j += 256u) {
        a.sb += partials[j].sb;
        a.bright += partials[j].bright;
    }
    m[i] = a;
    mav_blc_sum(m, i);
    if (i != 0) {
        return;
    }
    float4 v = m[0].sb;
    if (min(v.y, v.w) < 128.0f) {
        state[0] = float4(0);
        return;
    }
    float s = v.x / v.y;
    float b = v.z / v.w;
    float q = m[0].bright / v.w;
    float d = log2((b + 1e-4f) / (s + 1e-4f));
    float c = smoothstep(0.8f, 2.5f, d) * smoothstep(0.15f, 0.45f, b) * smoothstep(0.05f, 0.25f, q);
    float t = clamp(uniform.tone.y, 0.01f, 0.45f);
    float g = t * max(0.50f - s, 0.0f) / (max(s, 1e-4f) * (0.50f - t));
    float cap = clamp(uniform.tone.z, 0.0f, 2.0f);
    float e = c * min(log2(max(g, 1.0f)), cap);
    if (uniform.time.w > 0.5f && uniform.time.x > 0.0f) {
        float o = previous[0].x;
        float tau = e > o ? uniform.time.y : uniform.time.z;
        float k = 1.0f - exp(-uniform.time.x / max(tau, 1e-4f));
        e = mix(o, e, k);
    }
    state[0] = float4(clamp(e, 0.0f, cap), s, b, q);
}

// MARK: - Local Illumination Estimation
kernel void mav_blc_light(texture2d<float, access::read> low [[texture(0)]],
                          texture2d<float, access::write> light [[texture(1)]],
                          uint2 q [[thread_position_in_grid]]) {
    if (q.x >= light.get_width() || q.y >= light.get_height()) {
        return;
    }
    float center = low.read(q).r;
    int2 size = int2(low.get_width(), low.get_height());
    float sum = 0.0f;
    float weights = 0.0f;
    for (int y = -2; y <= 2; ++y) {
        for (int x = -2; x <= 2; ++x) {
            int2 p = int2(q) + int2(x, y);
            if (any(p < int2(0)) || any(p >= size)) {
                continue;
            }
            float2 t = low.read(uint2(p)).rg;
            float d = (t.x - center) / 0.10f;
            float ds = float(x * x + y * y);
            float w = t.y * exp(-0.5f * (ds / 2.25f + d * d));
            sum += t.x * w;
            weights += w;
        }
    }
    float l = weights > 1e-5f ? sum / weights : center;
    light.write(float4(l, 0, 0, 1), q);
}

// MARK: - Apply Backlight Compensation
kernel void mav_blc_apply(texture2d<float, access::read> input [[texture(0)]],
                          texture2d<float, access::write> output [[texture(1)]],
                          texture2d<float, access::sample> light [[texture(2)]],
                          constant MavBLCUniform &uniform [[buffer(0)]],
                          device const float4 *stats [[buffer(3)]],
                          uint2 p [[thread_position_in_grid]]) {
    if (p.x >= output.get_width() || p.y >= output.get_height()) {
        return;
    }
    float4 c = input.read(p);
    float e = stats[0].x * saturate(uniform.tone.x);
    if (c.a <= 1e-5f || e <= 0.0f) {
        output.write(c, p);
        return;
    }
    float2 xy = float2(p) + 0.5f;
    float2 uv = xy / float2(input.get_width(), input.get_height());
    float r = mav_blc_roi_radius(uv, uniform.roi);
    float f = clamp(uniform.tone.w, 0.01f, 1.0f);
    float ms = 1.0f - smoothstep(1.0f - f, 1.0f, r);
    float3 rgb = c.rgb / c.a;
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    float z = saturate(max(mav_blc_luminance(rgb) / 0.50f, peak / 0.65f));
    if (ms <= 0.0f || z >= 1.0f) {
        output.write(c, p);
        return;
    }
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    float l = light.sample(s, xy * 0.25f, level(0)).r;
    float sd = 1.0f - smoothstep(0.18f, 0.46f, l);
    float ns = smoothstep(0.002f, 0.015f, l);
    float g = exp2(e * ms * sd * ns);
    float gain = g / (1.0f + (g - 1.0f) * z);
    output.write(float4(c.rgb * gain, c.a), p);
}
