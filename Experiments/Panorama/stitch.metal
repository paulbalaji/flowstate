#include <metal_stdlib>
using namespace metal;

struct Canvas { uint count, width, height; int left, top; float focal; };
struct Camera { uint width, height, offset; float gain; packed_float3 u,v,w; };

// Rotate each output ray into every source camera. A steep weight near the
// overlap bisector gives a narrow transition without storing warped frames.
kernel void stitch(device const uchar4 *src [[buffer(0)]],
                   device uchar4 *out [[buffer(1)]],
                   constant Canvas &p [[buffer(2)]],
                   constant Camera *views [[buffer(3)]],
                   constant uint &first [[buffer(4)]],
                   uint2 id [[thread_position_in_grid]]) {
    float a = (float(id.x) + p.left) / p.focal;
    float b = (float(id.y + first) + p.top) / p.focal;
    float3 ray(sin(a)*sin(b), -cos(b), cos(a)*sin(b));
    float3 rgb = 0;
    float total = 0;
    for (uint i = 0; i < p.count; ++i) {
        constant Camera &c = views[i];
        float z = dot(float3(c.w), ray);
        if (z <= 0) continue;
        float2 xy = float2(dot(float3(c.u),ray), dot(float3(c.v),ray)) / z;
        float2 hi = float2(c.width - 1, c.height - 1);
        if (!all(xy >= 0 && xy < hi)) continue;
        uint base = c.offset + uint(xy.y)*c.width + uint(xy.x);
        float2 t = fract(xy);
        float3 v = mix(mix(float3(src[base].xyz), float3(src[base+1].xyz), t.x),
                       mix(float3(src[base+c.width].xyz), float3(src[base+c.width+1].xyz), t.x), t.y);
        float2 d = min(xy,hi-xy) / hi;
        float w = 0.01f + min(d.x,d.y);
        w *= w;
        w *= w;
        w *= w;
        rgb += v*v*(c.gain*c.gain*w);
        total += w;
    }
    out[id.y*p.width+id.x] = total > 0 ? uchar4(uchar3(clamp(round(sqrt(rgb/total)),0.f,255.f)),255) : uchar4(0);
}
