#include <metal_stdlib>
using namespace metal;
kernel void mav_lut(texture2d<float, access::read> src [[texture(0)]],
                    texture2d<float, access::write> dst [[texture(1)]], texture3d<float> table [[texture(2)]],
                    constant float4 &lo [[buffer(0)]], constant float4 &hi [[buffer(1)]],
                    uint2 g [[thread_position_in_grid]]) {
    if (g.x >= dst.get_width() || g.y >= dst.get_height())
        return;
    float4 p = src.read(g);
    if (p.a <= 0 || lo.w == 0) {
        dst.write(p, g);
        return;
    }
    float3 linear = p.rgb / p.a, x = abs(linear);
    float3 code =
        sign(linear) * select(1.055f * pow(x, float3(1.0f / 2.4f)) - 0.055f, 12.92f * x, x <= 0.0031308f);
    float3 q = clamp((code - lo.xyz) / (hi.xyz - lo.xyz), 0.0f, 1.0f);
    float n = float(table.get_width());
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float3 value = table.sample(s, (q * (n - 1) + 0.5f) / n).rgb, v = abs(value);
    float3 result = sign(value) * select(pow((v + 0.055f) / 1.055f, float3(2.4f)), v / 12.92f, v <= 0.04045f);
    dst.write(float4(mix(p.rgb, result * p.a, lo.w), p.a), g);
}
