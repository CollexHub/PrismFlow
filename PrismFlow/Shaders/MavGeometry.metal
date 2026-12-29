#include <metal_stdlib>
using namespace metal;
kernel void mav_geometry(texture2d<float> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant float4 &crop [[buffer(0)]], constant uint2 &flags [[buffer(1)]],
                         uint2 g [[thread_position_in_grid]]) {
    if (g.x >= dst.get_width() || g.y >= dst.get_height())
        return;
    float2 q = (float2(g) + 0.5f) / float2(dst.get_width(), dst.get_height());
    if (flags.y)
        q.x = 1 - q.x;
    q = crop.xy + q * crop.zw;
    float2 uv = q;
    switch (flags.x) {
    case 2:
        uv = float2(1 - q.x, q.y);
        break;
    case 3:
        uv = 1 - q;
        break;
    case 4:
        uv = float2(q.x, 1 - q.y);
        break;
    case 5:
        uv = q.yx;
        break;
    case 6:
        uv = float2(q.y, 1 - q.x);
        break;
    case 7:
        uv = 1 - q.yx;
        break;
    case 8:
        uv = float2(1 - q.y, q.x);
        break;
    }
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    dst.write(src.sample(s, uv), g);
}
