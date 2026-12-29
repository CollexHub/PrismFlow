#include <metal_stdlib>
using namespace metal;
kernel void mav_composite(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          texture2d<float> layer [[texture(2)]], texture2d<float> mask [[texture(3)]],
                          constant float4 &rect [[buffer(0)]], constant float2 &factors [[buffer(1)]],
                          uint2 g [[thread_position_in_grid]]) {
    if (g.x >= dst.get_width() || g.y >= dst.get_height())
        return;
    float4 base = src.read(g);
    float2 canvas = (float2(g) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float2 uv = (canvas - rect.xy) / rect.zw;
    if (any(uv < 0.0f) || any(uv >= 1.0f)) {
        dst.write(base, g);
        return;
    }
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float k = factors.x * (factors.y > 0 ? saturate(mask.sample(s, uv).r) : 1.0f);
    float4 top = layer.sample(s, uv) * k;
    dst.write(top + base * (1 - top.a), g);
}
