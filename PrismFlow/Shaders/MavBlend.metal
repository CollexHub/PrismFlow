#include <metal_stdlib>
using namespace metal;

kernel void mav_blend(texture2d<float, access::read> base [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      texture2d<float, access::read> layer [[texture(2)]],
                      constant float &opacity [[buffer(0)]],
                      uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;
    float4 front = layer.read(p) * opacity;
    dst.write(front + base.read(p) * (1.0f - front.a), p);
}
