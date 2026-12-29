#include <metal_stdlib>
using namespace metal;
struct PFVarying {
    float4 position [[position]];
    float2 uv;
};
vertex PFVarying pf_present_vertex(uint id [[vertex_id]]) {
    float2 q = float2((id << 1) & 2u, id & 2u);
    return {float4(2 * q.x - 1, 1 - 2 * q.y, 0, 1), q};
}
fragment half4 pf_present_fragment(PFVarying in [[stage_in]], texture2d<half> image [[texture(0)]],
                                    constant float4 &uvMap [[buffer(0)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return image.sample(s, in.uv * uvMap.xy + uvMap.zw);
}
