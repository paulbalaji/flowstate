#include <metal_stdlib>
using namespace metal;

struct Canvas { uint count, width, height; int left, top; float focal; };
struct Camera { uint width, height, offset; float gain; packed_float3 u,v,w; };

kernel void stitch(device const uchar4 *src [[buffer(0)]],
                   device uchar4 *out [[buffer(1)]],
                   constant Canvas &p [[buffer(2)]],
                   constant Camera *views [[buffer(3)]],
                   constant uint &first [[buffer(4)]],
                   uint2 id [[thread_position_in_grid]]) {
    float a = (float(id.x) + p.left) / p.focal;
    float b = (float(id.y + first) + p.top) / p.focal;
    float3 ray(sin(a)*sin(b), -cos(b), cos(a)*sin(b));
    constant Camera &last = views[p.count-1];
    device const uchar *labels = (device const uchar *)(src+last.offset+last.width*last.height);
    uint i = labels[(first+id.y)*p.width+id.x];
    uchar4 pixel = 0;
    if (i < p.count) {
        constant Camera &c = views[i];
        float z = dot(float3(c.w), ray);

        float2 xy = float2(dot(float3(c.u),ray), dot(float3(c.v),ray)) / z;
        float2 hi = float2(c.width - 1, c.height - 1);
        xy = clamp(xy,0.f,hi-.001f);
        uint base = c.offset + uint(xy.y)*c.width + uint(xy.x);
        float2 t = fract(xy);
        float3 v = mix(mix(float3(src[base].xyz), float3(src[base+1].xyz), t.x),
                       mix(float3(src[base+c.width].xyz), float3(src[base+c.width+1].xyz), t.x), t.y);
        pixel = uchar4(uchar3(round(v)),255);
    }
    out[id.y*p.width+id.x] = pixel;
}
