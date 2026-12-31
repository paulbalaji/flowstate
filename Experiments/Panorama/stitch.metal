#include <metal_stdlib>
using namespace metal;

struct Canvas {
    uint count, width, height, cols, rows;
    int left, top;
    float focal, shade, ev;
    uint profile;
    packed_float3 neutral;
};
struct Camera { uint width, height, index; float gain; packed_float3 u, v, w; };

kernel void stitch(device const packed_ushort3 *src [[buffer(0)]],
                   device packed_ushort3 *out [[buffer(1)]],
                   device const uchar *labels [[buffer(2)]],
                   constant Canvas &p [[buffer(3)]],
                   constant Camera &c [[buffer(4)]],
                   constant uint2 *tiles [[buffer(5)]],
                   uint3 id [[thread_position_in_grid]]) {
    uint2 pos = tiles[id.z]+id.xy;
    if (pos.x >= p.width || pos.y >= p.height) return;
    uint2 label = pos*uint2(p.cols,p.rows)/uint2(p.width,p.height);
    if (labels[label.y*p.cols+label.x] != c.index) return;
    float2 proof = (float2(pos)+.5f)*float2(p.cols,p.rows)/float2(p.width,p.height)-.5f;
    float2 angle = (proof+float2(p.left,p.top))/p.focal;
    float3 ray(sin(angle.x)*sin(angle.y),-cos(angle.y),cos(angle.x)*sin(angle.y));
    float2 hi(c.width-1,c.height-1);
    float2 xy = float2(dot(float3(c.u),ray),dot(float3(c.v),ray))/dot(float3(c.w),ray);
    xy = clamp(xy,0.f,hi);
    uint2 ij = min(uint2(xy),uint2(c.width-2,c.height-2));
    uint base = ij.y*c.width+ij.x;
    float2 t = xy-float2(ij);
    float3 rgb = mix(mix(float3(src[base]),float3(src[base+1]),t.x),
                     mix(float3(src[base+c.width]),float3(src[base+c.width+1]),t.x),t.y);
    float2 delta = 2.f*xy-hi;
    float gain = c.gain*exp(p.shade*dot(delta,delta)/dot(hi+1.f,hi+1.f))*exp2(-p.ev);
    out[(id.z*256+id.y)*256+id.x] = ushort3(round(clamp(rgb*gain,0.f,65535.f)));
}
