#include <metal_stdlib>
using namespace metal;

// Filter premultiplied RGB and alpha together. Repeat the nearest valid pixel at the edges.
kernel void mav_gaussian(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant float *weights [[buffer(0)]],
                         constant uint2 &config [[buffer(1)]],
                         uint2 p [[thread_position_in_grid]]) {
    uint2 size(dst.get_width(), dst.get_height());
    if (any(p >= size)) return;
    int2 hi = int2(size) - 1;
    int2 axis = config.y == 0 ? int2(1, 0) : int2(0, 1);
    float4 sum = weights[0] * src.read(p);
    for (int i = 1; i <= int(config.x); ++i) {
        uint2 a = uint2(max(int2(p) - axis * i, int2(0)));
        uint2 b = uint2(min(int2(p) + axis * i, hi));
        sum += (src.read(a) + src.read(b)) * weights[i];
    }
    dst.write(sum, p);
}
