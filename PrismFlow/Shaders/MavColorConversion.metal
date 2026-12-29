#include <metal_stdlib>
using namespace metal;

// t: 0 sRGB, 1 linear, 2 BT.709; signed extension preserves out-of-gamut working values.
static float3 transfer(float3 v, uint t, bool decode) {
    if (t == 1)
        return v;
    float3 x = abs(v), y;
    if (t == 0 && decode)
        y = select(pow((x + 0.055f) / 1.055f, float3(2.4f)), x / 12.92f, x <= 0.04045f);
    else if (t == 0)
        y = select(1.055f * pow(x, float3(1.0f / 2.4f)) - 0.055f, 12.92f * x, x <= 0.0031308f);
    else if (decode)
        y = select(pow((x + 0.099f) / 1.099f, float3(1.0f / 0.45f)), x / 4.5f, x < 0.081f);
    else
        y = select(1.099f * pow(x, float3(0.45f)) - 0.099f, 4.5f * x, x < 0.018f);
    return sign(v) * y;
}

kernel void mav_decode(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       texture2d<float> chroma [[texture(2)]], constant uint4 &p [[buffer(0)]],
                       uint2 g [[thread_position_in_grid]]) {
    if (g.x >= dst.get_width() || g.y >= dst.get_height())
        return;
    float4 v = src.read(g);
    if (p.w & 1u) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        uint site = p.w >> 2;
        float dx = (site == 1 || site == 2 || site == 4) ? 0.5f : 0.0f;
        float dy = (site == 2 || site == 3) ? 0.5f : ((site == 4 || site == 5) ? -0.5f : 0.0f);
        float2 uv =
            (float2(g) + 0.5f + float2(dx, dy)) / (2.0f * float2(chroma.get_width(), chroma.get_height()));
        float2 c = chroma.sample(s, uv).rg - 128.0f / 255.0f;
        float y = v.r;
        if (p.w & 2u) {
            y = (y * 255.0f - 16.0f) / 219.0f;
            c *= 255.0f / 224.0f;
        }
        float kr = p.z == 0 ? 0.299f : 0.2126f, kb = p.z == 0 ? 0.114f : 0.0722f;
        float r = y + 2 * (1 - kr) * c.y, b = y + 2 * (1 - kb) * c.x;
        v = float4(r, (y - kr * r - kb * b) / (1 - kr - kb), b, 1);
    }
    float a = p.y == 2 ? 1 : clamp(v.a, 0.0f, 1.0f);
    float3 rgb = p.y == 0 && a > 0 ? v.rgb / a : v.rgb;
    dst.write(a > 0 ? float4(transfer(rgb, p.x, true) * a, a) : float4(0), g);
}

kernel void mav_encode(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]], constant uint4 &p [[buffer(0)]],
                       uint2 g [[thread_position_in_grid]]) {
    if (g.x >= dst.get_width() || g.y >= dst.get_height())
        return;
    uint2 q = uint2(p.z ? src.get_width() - 1 - g.x : g.x, g.y);
    float4 v = src.read(q);
    float srcAlpha = clamp(v.a, 0.0f, 1.0f);
    float3 rgb = srcAlpha > 0 ? saturate(transfer(v.rgb / srcAlpha, p.x, false)) : float3(0);
    float a = p.y == 2 ? 1.0f : srcAlpha;
    dst.write(float4(p.y == 0 ? rgb * a : rgb, a), g);
}
