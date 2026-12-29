#include <metal_stdlib>
using namespace metal;
#pragma STDC FP_CONTRACT OFF

// Run once on the original, independent of the current edits and viewport.
// A median cross stops an isolated hot pixel becoming its own edge.
kernel void rangeGuide(device const uchar4 *src [[buffer(0)]], device uchar4 *dst [[buffer(1)]],
                       constant uint &threshold [[buffer(2)]], uint2 p [[thread_position_in_grid]],
                       uint2 size [[threads_per_grid]]) {
    uint i = p.y * size.x + p.x;
    int3 a = int3(src[i - uint(p.x > 0)].rgb);
    int3 b = int3(src[i + uint(p.x + 1 < size.x)].rgb);
    int3 c = int3(src[i - (p.y ? size.x : 0)].rgb);
    int3 d = int3(src[i + (p.y + 1 < size.y ? size.x : 0)].rgb);
    int3 lo = max(min(a,b), min(c,d)), hi = min(max(a,b), max(c,d));
    int3 centre = clamp(int3(src[i].rgb), min(lo,hi), max(lo,hi));
    uint3 sum = 0;
    uint total = 0;
    for (uint y = max(2u,p.y)-2; y < min(p.y+3,size.y); ++y) {
        for (uint x = max(2u,p.x)-2; x < min(p.x+3,size.x); ++x) {
            uint3 colour = uint3(src[y*size.x+x].rgb);
            uint3 diff = uint3(abs(int3(colour) - centre));
            uint w = threshold - min(threshold, max(max(diff.r,diff.g),diff.b));
            sum += w * colour;
            total += w;
        }
    }
    dst[i] = uchar4(uchar3(total ? (sum + total/2)/total : uint3(centre)),255);
}

struct Range {
    float low, high, width;
    uint count;
    packed_float3 picks[5];
};

// Cache as the same 16-bit plane used by Brush. Changing local edits
// or the underlying gradient needs no new comparison with the guide.
kernel void rangeWeights(device const uchar4 *guide [[buffer(0)]], device ushort *dst [[buffer(1)]],
                         constant Range &r [[buffer(2)]], uint i [[thread_position_in_grid]]) {
    float3 rgb = float3(guide[i].rgb);
    const float3 luma = float3(.2126f,.7152f,.0722f);
    float distance;
    if (r.count == 0) {
        float y = dot(rgb,luma) * (100.f/255.f);
        distance = max(r.low-y,y-r.high) / 12.f;
    } else {
        float nearest = INFINITY;
        for (uint j = 0; j < r.count; ++j) {
            float3 delta = rgb - float3(r.picks[j]);
            float3 d = delta - .8f * dot(delta,luma);
            nearest = min(nearest, dot(d,d));
        }
        float radius = 12 + .65f * r.width;
        distance = (sqrt(nearest) - .4f * radius) / (.6f * radius);
    }
    float t = saturate(distance);
    dst[i] = ushort(round((1-t*t*(3-2*t))*65535));
}

// See fit and refine in mask_range.zig. Fit the relationship between
// RGB and the match on overlapping squares before rewriting the plane.
constant uint rangeStep = 16;
kernel void rangeFit(device const uchar4 *guide [[buffer(0)]], device const ushort *weights [[buffer(1)]],
                     device float4 *fits [[buffer(2)]], constant uint2 &size [[buffer(3)]],
                     uint2 p [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]) {
    uint2 centre = p * rangeStep;
    uint2 start = max(centre, uint2(rangeStep)) - rangeStep;
    uint2 end = min(size, centre + rangeStep + 1);
    float3 sum = 0, weighted = 0;
    float square = 0, total = 0;
    for (uint y = start.y; y < end.y; ++y) {
        for (uint x = start.x; x < end.x; ++x) {
            uint i = y * size.x + x;
            float3 rgb = float3(guide[i].rgb);
            float w = float(weights[i]) / 65535.f;
            sum += rgb;
            weighted += rgb * w;
            total += w;
            square += dot(rgb,rgb);
        }
    }
    float n = float((end.x-start.x)*(end.y-start.y));
    float3 mean = sum / n;
    float variance = max(0.f, square - dot(mean,sum));
    float3 covariance = weighted - mean*total;
    float3 slope = covariance / (variance + 3600.f*n);
    float fraction = total/n;
    float3 delta = covariance / (n*max(.1f, fraction*(1.f-fraction)));
    float spread = max(delta.x,max(delta.y,delta.z)) - min(delta.x,min(delta.y,delta.z));
    if (spread > 100.f) {
        float3 axis = delta*delta*delta*delta*delta;
        float3 projection = axis / dot(axis,delta);
        slope = mix(slope,projection,smoothstep(100.f,180.f,spread));
    }
    fits[p.y*grid.x+p.x] = float4(slope,fraction - dot(slope,mean));
}

kernel void rangeRefine(device const uchar4 *guide [[buffer(0)]], device ushort *weights [[buffer(1)]],
                        device const float4 *fits [[buffer(2)]], constant uint2 &grid [[buffer(3)]],
                        uint2 p [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint2 lo = p / rangeStep, hi = min(lo + 1, grid - 1);
    float2 t = float2(p % rangeStep) / float(rangeStep);
    uint a = lo.y*grid.x, b = hi.y*grid.x;
    float4 model = mix(mix(fits[a+lo.x],fits[a+hi.x],t.x),mix(fits[b+lo.x],fits[b+hi.x],t.x),t.y);
    uint i = p.y*size.x+p.x;
    float w = dot(float4(float3(guide[i].rgb),1),model);
    weights[i] = ushort(round(saturate(w)*65535.f));
}
