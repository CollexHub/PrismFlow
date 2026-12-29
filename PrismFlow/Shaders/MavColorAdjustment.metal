//
//  MavColorAdjustment.metal
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/28.
//

#include <metal_stdlib>
using namespace metal;

struct MavColorUniforms {
    float4 light;    // exposureGain, contrast, brightness, inverseGamma
    float4 balance;  // redGain, greenGain, blueGain, intensity
    float4 zones;    // Luminance offsets for blacks, shadows, highlights and whites
    float4 chroma;   // saturation, vibrance, cos(hue), sin(hue)
};

// Define the curve at linear luminance levels 0, 0.18, 0.42, 0.72 and 1.
// Keep the midpoint at 0.42 so shadows and highlights can be adjusted independently.
static float mavToneOffset(float y, float4 z) {
    if (y < 0.18f) {
        return mix(z.x, z.y, saturate(y / 0.18f));
    }
    if (y < 0.42f) {
        return mix(z.y, 0.0f, (y - 0.18f) / 0.24f);
    }
    if (y < 0.72f) {
        return mix(0.0f, z.z, (y - 0.42f) / 0.30f);
    }
    return mix(z.z, z.w, saturate((y - 0.72f) / 0.28f));
}

static float3 mavAdjustChroma(float3 rgb, float4 c) {
    if (all(c == float4(1, 0, 1, 0))) {
        return rgb;
    }

    constexpr float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    float y = dot(rgb, weights);
    float factor = c.x;

    // Vibrance has less effect on already saturated pixels.
    if (c.y != 0.0f) {
        float hi = max(rgb.r, max(rgb.g, rgb.b));
        float lo = min(rgb.r, min(rgb.g, rgb.b));
        float scale = max(max(abs(hi), abs(lo)), 1e-6f);
        float relativeChroma = saturate((hi - lo) / scale);
        factor *= 1.0f + c.y * (1.0f - relativeChroma);
    }

    float3 delta = rgb - y;

    if (c.z != 1.0f || c.w != 0.0f) {
        // Rotate the two chroma components, then recover green from the original luminance.
        float cb = delta.b / 1.8556f;
        float cr = delta.r / 1.5748f;

        float blue = 1.8556f * (c.z * cb - c.w * cr);
        float red = 1.5748f * (c.w * cb + c.z * cr);
        float green = -(weights.r * red + weights.b * blue) / weights.g;

        delta = float3(red, green, blue);
    }

    return y + delta * factor;
}

kernel void mav_color_adjustment(
    texture2d<float, access::read> input [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant MavColorUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }

    float4 src = input.read(gid);

    if (u.balance.w == 0.0f) {
        output.write(src, gid);
        return;
    }

    if (src.a <= 0.0f) {
        output.write(float4(0), gid);
        return;
    }

    // Unpremultiply before nonlinear operations such as gamma correction to preserve translucent edge brightness.
    float3 rgb = (src.rgb / src.a) * u.light.x * u.balance.rgb;

    float bias = 0.18f * (1.0f - u.light.y) + u.light.z;
    rgb = rgb * u.light.y + bias;

    if (any(u.zones != float4(0))) {
        float y = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        rgb += mavToneOffset(y, u.zones);
    }

    if (u.light.w != 1.0f) {
        // Floating-point textures can hold negative values. Preserve the sign and apply fractional powers to the magnitude to avoid NaN.
        rgb = sign(rgb) * pow(abs(rgb), float3(u.light.w));
    }

    rgb = mavAdjustChroma(rgb, u.chroma);

    // Premultiply again, then blend the adjusted color with this node's input.
    float3 adjusted = rgb * src.a;
    float3 mixed = mix(src.rgb, adjusted, u.balance.w);

    // Preserve highlights for downstream nodes such as LUTs. Clamp only to the finite FP16 range.
    output.write(float4(clamp(mixed, -65504.0f, 65504.0f), src.a), gid);
}
