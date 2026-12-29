#include <metal_stdlib>
using namespace metal;
kernel void mav_exposure(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]], constant float &ev [[buffer(0)]],
                         uint2 g [[thread_position_in_grid]]) {
    if (g.x >= dst.get_width() || g.y >= dst.get_height())
        return;
    float4 p = src.read(g);
    dst.write(float4(p.rgb * exp2(ev), p.a), g);
}
