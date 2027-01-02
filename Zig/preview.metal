#include <metal_stdlib>
using namespace metal;
#pragma STDC FP_CONTRACT OFF

constant uint compiled [[function_constant(0)]];
// Most photos have no rebuilt light. Passes that read the whole frame are
// compiled for them without the bend below.
constant bool unbent = (compiled & (1u << 16)) != 0;
constant uint features = compiled & ~(1u << 16);
// The two colour passes share an input, a print table and a B&W wheel.
// Only the edited Monochrome lightness survives into the print pass.
constant bool plainSide = (features & (1u << 22)) != 0;
constant bool partialPrint = (features & (1u << 23)) != 0;
constant bool canvas = (features & (1u << 28)) != 0;
typedef packed_float3 RGB;

// As in sample.zig. In every calculation 65535 is sensor white. A frame
// with rebuilt highlights holds up to four times that, and each of its
// codes above the knee counts for eight.
struct Sample { ushort stored; };
struct Stored { Sample c[3]; };
inline int brightest(uint knee) { return unbent || knee == 65535 ? 65535 : 262135; }
inline int open(Sample v, uint knee) {
    if (unbent) return v.stored;
    return int(v.stored) + 7 * max(0, int(v.stored) - int(knee));
}
inline int3 open(Stored v, uint knee) { return int3(open(v.c[0], knee), open(v.c[1], knee), open(v.c[2], knee)); }
inline Sample close(int light, uint knee) {
    if (unbent) return {ushort(light)};
    return {ushort(min(light, int(knee)) + ((max(0, light - int(knee)) + 4) >> 3))};
}
inline Stored close(int3 v, uint knee) { return {{close(v.x, knee), close(v.y, knee), close(v.z, knee)}}; }

struct Span {
    uint first, last;
    packed_float2 left[3], right[3];
};
struct GainMap {
    uint rows, columns, width, height, left, top, stride, turn;
    int first, dx, dy;
    float exposure, position[4], weights[5];
};
struct Tables {
    float delivery[4097];
    RGB cameraMatrix[3], neutral;
    float red[2];
    uint softenGreen, sonyHues, estimatedCr3, knee;
    RGB nikonBlue;
    float capture, warmCast, dngShoulder, dngWeight, noiseScale, sigma[256], unfiltered[4097], sourceTone[4097], profileTone[4097];
    float contrast[4097], ends[4097], point[4][4097];
    RGB bands[361], grey[361], grade[1025];
    float density[2049];
    Span spans[2][16384][2];
    float filmStrength;
    uint filmMono;
    RGB paper[257];
    uchar rebuilt[128 * 128];
    GainMap map;
};
struct Colour {
    uint width;
    float exposure, vibrance, saturation, tint;
    RGB hues, sat;
    uint count;
    float profileSaturation;
    uint contrast;
    uint spacing;
    int first, dx, dy;
};

float low(float3 v) {
    return min(v.r, min(v.g, v.b));
}
float high(float3 v) {
    return max(v.r, max(v.g, v.b));
}
// The Zig colour operations round once from f64. Retain the low
// parts through cancellation before rounding the resulting f32.
float sumError(float a, float b, float sum) {
    float v = sum - a;
    return (a - (sum - v)) + (b - v);
}
float grey(float3 v) {
    float3 k = float3(.28803704804175090f, .71187731923739372f, .00008563272085539291f);
    float3 residual = float3(-1.36495333e-8f, -2.68014246e-8f, -3.36640289e-12f);
    float3 y = k * v;
    float3 error = fma(k, v, -y) + residual * v;
    float a = y.r + y.g, b = a + y.b;
    return b + (error.x + error.y + error.z + sumError(y.r, y.g, a) + sumError(a, y.b, b));
}

float3 calibrate(float3 v, constant Colour &p) {
    float3 next = float3(p.hues) / 300 - float3(p.sat) / 250;
    float3 prev = -float3(p.hues) / 300 - float3(p.sat) / 250;
    v = v + (v.gbr - v) * prev.gbr + (v.brg - v) * next.brg;
    float3 x = clamp(v, 0.f, 2.f / 3);
    float3 weight = p.tint < 0 ? float3(.033f, .012f, .028f) : float3(.004f, .024f, .008f);
    return v - min(.9f * x, (abs(p.tint) / 100 * weight) * sqrt(x) * (1 - 1.5f * x));
}

float linear(device const float *table, float pos) {
    uint i = min(4095u, uint(pos));
    return table[i] + (pos - float(i)) * (table[i + 1] - table[i]);
}
float lookup(device const float *table, float x, bool delta) {
    if (!delta && x >= 1) return x;
    if (!delta && x <= 0) return x + table[0];
    return (delta ? x : 0.f) + linear(table, sqrt(saturate(x)) * 4096);
}
float3 composite(device const float *table, float3 v, bool delta) {
    float a = low(v), b = high(v);
    float l = lookup(table, a, delta), h = lookup(table, b, delta);
    return l + (v - a) * (b > a ? (h - l) / (b - a) : 0.f);
}

float hue(float3 v, float peak, float span) {
    float sector = peak == v.r   ? (v.g - v.b) / span
                   : peak == v.g ? 2 + (v.b - v.r) / span
                                 : 4 + (v.r - v.g) / span;
    return sector < 0 ? sector + 6 : sector;
}
float hueDegrees(float3 v, float peak, float span) {
    float a = peak == v.r ? v.g : peak == v.g ? v.b : v.r;
    float b = peak == v.r ? v.b : peak == v.g ? v.r : v.g;
    float base = peak == v.r ? (a < b ? 360.f : 0.f) : peak == v.g ? 120.f : 240.f;
    float diff = a - b;
    float ratio = diff / span;
    float residual = fma(-ratio, span, diff) + sumError(a, -b, diff);
    float angle = fma(ratio, 60.f, base);
    return angle + (fma(ratio, 60.f, base - angle) + residual / span * 60);
}
float3 wheel(device const RGB *table, float angle) {
    uint i = min(359u, uint(angle));
    float3 a = table[i], b = table[i + 1];
    return a + (angle - float(i)) * (b - a);
}
float3 mixer(float3 v, device const RGB *table, float localHue) {
    float peak = high(v), span = peak - low(v);
    if (span == 0 || peak <= 0) return v;
    float angle = hueDegrees(v, peak, span);
    float3 band = wheel(table, angle);
    if (localHue != 0) band.x += localHue - 360 * floor((band.x + localHue + 180) / 360);
    if (all(band == 0)) return v;
    float s = min(1.f, span / peak);
    float strength = max(0.f, band.y) * (1 - s);
    float y = grey(v), light = saturate(y), headroom = 1 - light * light;
    float value = min(1.f, peak);
    float amount = 3 * s * abs(band.z) * sqrt(value);
    float gain = band.z < 0 ? 1 / (1 + amount * headroom) : (1 + amount) / (1 + amount * value);
    float cut = min(0.f, band.y);
    float width = span * (1 + strength);
    float fraction = s * (1 + strength);
    float stretch = 2 * abs(band.z) * value;
    float chroma = band.z < 0 ? width * (1 + stretch) / (1 + stretch * fraction)
                              : width / (1 + stretch * (1 - fraction));
    float h = angle + band.x;
    h = h < 0 ? h + 360 : h >= 360 ? h - 360 : h;
    float3 tint =
        saturate(float3(h < 180 ? 120 - h : h - 240, h < 120 ? h : 240 - h, h < 240 ? h - 120 : 360 - h) / 60);
    float centre = grey(tint);
    float shift = fma(chroma, centre - 1, peak - y);
    float room = shift < 0 ? light : 1 - light;
    float keep = room > 0 ? headroom * room / (room + abs(shift)) : 0;
    float top = fma(shift, keep - 1, peak) + 0.5f * chroma * cut;
    return gain * fma(float3(chroma * (1 + cut)), tint - 1, float3(top));
}
float3 monochrome(float3 v, float3 guide, device const RGB *table) {
    float peak = high(guide), span = peak - low(guide);
    if (span == 0 || peak <= 0) return v;
    float amount = wheel(table, hueDegrees(guide, peak, span)).z;
    float s = min(1.f, span / peak), x = min(1.f, peak);
    float y = sqrt(saturate(v.g));
    float x4 = x * x * x * x;
    float base = .9f + s - x - amount * (2.5f * x - .32f - .37f * s);
    float cool = .22f - s + x * (2.85f * s - .45f) + .85f * x4 * x4;
    float response = amount > 0 ? (1.2f - .7f * y) * sqrt(x) / max(y, .1f)
                                : max(0.f, base + (guide.b - low(guide)) / span * cool);
    float gain = max(0.f, 1 + amount * s * response);
    return v * (gain * gain);
}
float3 vibrance(float3 v, float amount) {
    float peak = high(v), span = peak - low(v);
    if (span == 0 || peak <= 0) return v;
    float s = min(1.f, span / peak), x = min(1.f, peak);
    float shadow = max(0.f, 1 - 12.5f * x);
    float light = 1 - shadow * shadow * shadow;
    float s2 = s * s;
    float boost, shift;
    if (amount > 0) {
        float red =
            v.r == peak ? saturate(v.g >= v.b ? (.83f - (v.g - v.b) / span) * 3 : 1 - (v.b - v.g) / span) : 0;
        float gain = amount * light * (1 - (.77f - .18f * s) * x);
        float bend = gain * (1 - .85f * s);
        float cool = (.79f - .16f * s - .54f * s2) / (1 - .77f * bend);
        float warm = (.40f * amount + .30f * s2) * (1 - .90f * s2 * s2) / (1 - .40f * bend);
        boost = gain * (cool + red * (warm - cool));
        float lift = amount * light * (1 - x) * (1 - .95f * s) *
                     (.47f + red * (.44f * amount + .20f * s2 - .47f));
        shift = max(span * lift, boost * (peak - 1.5f * grey(v)));
    } else {
        float retained = light * s * (.24f + .24f * x + (.43f - .2f * x) * s2 * s2);
        float bend = ((.30f + s * (1.25f - .55f * s)) * (1 - s) + .04f * s) * (1 - .60f * x);
        boost = amount * (1 - retained + (1 + amount) * bend);
        shift = span * amount * light * (1 - x) * (1.76f - 1.66f * s);
    }
    return v + ((v - peak) * boost + shift);
}

// D50 Lab rays shared by the profile and delivery.
// Store f(X), f(Y), f(Z) directly to avoid cancelling the offsets at black.
float3 labTransfer(float3 xyz) {
    const float d = 6.f / 29;
    return select(xyz / (3 * d * d) + 4.f / 29, fast::pow(max(xyz, 0.f), float3(1.f / 3)), xyz > d * d * d);
}
float3 labPoint(float3 rgb) {
    return labTransfer(
        float3(.82728283634505184f * rgb.r + .14021189936011946f * rgb.g + .032505264294828674f * rgb.b, grey(rgb),
               rgb.b));
}
float3 fromLab(float3 f) {
    const float d = 6.f / 29;
    float3 xyz = select(3 * d * d * (f - 4.f / 29), f * f * f, f > d);
    return float3(1.297772902585876f * xyz.x - .2556103400015483f * xyz.y - .04216256258432774f * xyz.z,
                  -.5250998532863147f * xyz.x + 1.5081604916604547f * xyz.y + .01693936162585993f * xyz.z, xyz.z);
}
float whiteDrop(float3 f) {
    float gap = 116 * (1 - f.y);
    if (gap >= 2) return 0;
    float knee = min(2.f, .25f * length(float2(500 * (f.x - f.y), 200 * (f.y - f.z))));
    return gap >= knee ? 0 : (knee * knee / (2 * knee - gap) - gap) / 116;
}
template <bool output> bool fits(float3 rgb) {
    if (output) return low(rgb) >= 0 && high(rgb) <= 1;
    float r = rgb.r, g = rgb.g, b = rgb.b;
    return r >= 0 && g >= .0001f * r && b >= .008f * g && .63f * r + .44f * g >= .09f * b
           && .82f * r + .27f * g >= .103f * b && .20f * r + .81f * b >= .041f * g
           && .05f * r + .96f * b >= .025f * g;
}
// Intersect the chord of the last Lab interval with all six faces of
// the ProPhoto cube. Taking the first exit also handles cusps.
float exitFraction(float3 a, float3 b) {
    float3 distance = select(a, 1 - a, b > a);
    return saturate(low(distance / max(abs(b - a), 1e-20f)));
}

float boundary(float origin, float3 ray) {
    // Bound the interval on a coarse grid before the closed-form
    // intersection. Keep the two sampled endpoints for the chord.
    float lower = 0, upper = 1.25f;
    float3 a = fromLab(origin), b = fromLab(origin + ray * upper);
    for (uint i = 0; i < 8; ++i) {
        float mid = (lower + upper) * .5f;
        float3 sample = fromLab(origin + ray * mid);
        if (fits<true>(sample)) {
            lower = mid;
            a = sample;
        } else {
            upper = mid;
            b = sample;
        }
    }
    float f = exitFraction(a, b);
    float x = lower + (upper - lower) * f;
    float3 c = fromLab(origin + ray * x);
    if (fits<true>(c)) return x + (upper - x) * exitFraction(c, b);
    return lower + (x - lower) * exitFraction(a, c);
}
template <bool output> float3 compress(float3 rgb) {
    float3 lab = labPoint(rgb);
    float origin = lab.y - (output ? whiteDrop(lab) : 0);
    float3 ray = lab - origin;
    float knee = output ? .8f : .96f;
    float hi = 1 / knee;
    if (fits<output>(rgb) && fits<output>(fromLab(origin + ray * hi))) return rgb;
    float lo = 0;
    if (output)
        lo = boundary(origin, ray);
    else
        for (uint i = 0; i < 22; ++i) {
            float mid = (lo + hi) * .5f;
            if (fits<output>(fromLab(origin + ray * mid)))
                lo = mid;
            else
                hi = mid;
        }
    float excess = 1 - lo * knee, room = lo * (1 - knee);
    return fromLab(origin + ray * (lo * knee + room * excess / (room + excess)));
}
float3 deliverColour(float3 rgb) {
    if (grey(rgb) <= 0) return 0;
    if (low(rgb) == high(rgb)) return min(rgb, 1.f);
    return saturate(compress<true>(rgb));
}
ushort4 encode(float3 v, device const Tables &t) {
    if (features & (1u << 31)) v = saturate(v);
    else v = deliverColour(v);
    float3 x = sqrt(v) * 4096;
    return ushort4(
        ushort3(round(float3(linear(t.delivery, x.r), linear(t.delivery, x.g), linear(t.delivery, x.b)))), 65535);
}

float3 transform(device const RGB *matrix, float3 v) {
    float3 out;
    for (uint i = 0; i < 3; ++i)
        out[i] = matrix[i][0] * v.r + matrix[i][1] * v.g + matrix[i][2] * v.b;
    return out;
}
// The preparation holds fractional camera averages. Zig folds exposure,
// white and the D50 forward transform into three rows per slider move.
// Same as light in gamut.zig.
float lampLight(float y, float peak) {
    float share = y / max(1e-30f, peak);
    if (peak <= 0 || share >= .0699f) return y;
    float rise = max(0.f, share - .0501f);
    return peak * (.06f + rise * rise / (4 * .0099f));
}
float3 sceneColour(float3 rgb) {
    float plain = grey(rgb), y = lampLight(plain, high(rgb));
    if (y <= 0) return y;
    if (y != plain) rgb += y - plain;
    float lo = low(rgb), knee = .04f * y;
    if (lo >= knee) return rgb;
    float floor = knee * knee / (2 * knee - lo);
    return y + ((y - floor) / (y - lo)) * (rgb - y);
}
float3 holdHue(float3 scene, float3 colour) {
    float hi = high(scene), lo = max(0.f, low(scene));
    if (hi <= 0 || lo >= hi / 3) return colour;
    float3 ray = max(0.f, scene / hi);
    float weight = min(1.f, 2 - 6 * lo / hi);
    if (ray.b == 1 && ray.r > ray.g) {
        float span = 1 - ray.g, violet = (ray.r - ray.g) / span;
        ray.g += max(0.f, min(violet / 2, (.5f - violet) / 3)) * span;
    }
    float3 aim = labPoint(ray), lab = labPoint(colour);
    float2 a = aim.xz - aim.y, b = lab.xz - lab.y;
    float distance = length(a * float2(500, 200));
    if (distance == 0) return colour;
    float scale = length(b * float2(500, 200)) / distance;
    lab.xz = lab.y + b + weight * (scale * a - b);
    return fromLab(lab);
}
float3 skyBlue(float3 rgb) {
    float span = rgb.b - rgb.r;
    if (span <= rgb.b / 8 || span >= 7 * rgb.b / 8) return rgb;
    float distance = 12 * (rgb.g - rgb.r) / span - .5f;
    if (abs(distance) >= 1) return rgb;
    float weight = 1 - distance * distance, s = span / rgb.b;
    float shift = span / 96 * weight * weight * min(1.f, min(4 * s - .5f, 7 - 8 * s));
    return rgb + float3(-shift, shift * .2881226807626063f / .71187731923739372f, -shift);
}
float3 softenWhite(float3 v, float3 colour, float cast) {
    float lo = low(v), y = grey(colour);
    if (lo <= .5f) {
        if (cast == 0 || colour.b >= y) return colour;
        float blue = (y - colour.b) * cast * (1 - 2 * lo) * max(0.f, 1 - 2 * (high(colour) - low(colour)) / y);
        float offset = blue * .00008563272085539291f / .9999143672791446f;
        return colour + float3(-offset, -offset, blue);
    }
    float peak = high(v), spread = peak - lo;
    float fraction = min(1.f, (2 * lo - 1) * max(0.f, 1 - 3 * spread));
    if (peak > 1) {
        float saturation = spread / peak;
        float fade = min(1.f, min(peak - 1, 2 * lo - 1));
        fraction = max(fraction, fade * (1 - saturation * saturation));
    }
    return colour + fraction * (y - colour);
}
// Curve.Projection.node in raw_preview.zig, for noisy reductions only.
float noiseNode(device const Tables &t, uint i, float gain) {
    float x = float(i) / 4096;
    float pos = clamp(sqrt(t.noiseScale / gain * x) - .5f, 0.f, 255.f);
    uint j = min(254u, uint(pos));
    float sd = gain * mix(t.sigma[j], t.sigma[j + 1], pos - float(j));
    return .5f * (linear(t.unfiltered, saturate(x - sd) * 4096) + linear(t.unfiltered, saturate(x + sd) * 4096));
}
float cameraTone(device const Tables &t, float pos, float gain) {
    if (gain == 1 || t.noiseScale == 0) return linear(t.sourceTone, pos);
    uint i = min(4095u, uint(pos));
    return mix(noiseNode(t, i, gain), noiseNode(t, i + 1, gain), pos - float(i));
}
float phoneTone(device const Tables &t, float v) {
    float x = v * 256;
    uint i = min(255u, uint(x));
    float b = x - i, a = 1 - b;
    return a * t.sourceTone[i] + b * t.sourceTone[i+1] +
        (a*a*a-a) * t.sourceTone[257+i] + (b*b*b-b) * t.sourceTone[258+i];
}

// As in iphone_import.zig. Map and curve both belong to the photo.
float3 mappedColour(float3 rgb, device const Tables &t, float gain, uint index) {
    device const GainMap &m = t.map;
    float2 xy = float2(index % m.stride + m.left, index / m.stride + m.top) + .5f;
    xy /= float2(m.width, m.height);
    if (m.turn & 4) xy.x = 1-xy.x;
    if ((m.turn & 3) == 1) xy = float2(xy.y, 1-xy.x);
    if ((m.turn & 3) == 2) xy = 1-xy;
    if ((m.turn & 3) == 3) xy = float2(1-xy.y, xy.x);
    float l = dot(rgb, float3(m.weights[0],m.weights[1],m.weights[2])) + m.weights[4]*high(rgb);
    float3 pos = float3((1-xy.x-m.position[2])/m.position[0], (xy.y-m.position[3])/m.position[1], l*256);
    uint3 last = uint3(m.rows-1,m.columns-1,256);
    pos = clamp(pos, 0.f, float3(last));
    uint3 cell = min(uint3(pos), last-1);
    float3 f = pos - float3(cell);
    device const float *grid = reinterpret_cast<device const float *>(&t + 1) + (cell.x*m.columns+cell.y)*257 + cell.z;
    uint row = 257*m.columns;
    float top = mix(mix(grid[0],grid[1],f.z),mix(grid[257],grid[258],f.z),f.y);
    float bottom = mix(mix(grid[row],grid[row+1],f.z),mix(grid[row+257],grid[row+258],f.z),f.y);
    float3 light = max(rgb * mix(top,bottom,f.x),0.f);
    float exposure = m.exposure * gain;
    float3 v = light*exposure / sqrt(1 + max(0.f,exposure*exposure-1)*saturate(light)*saturate(light));
    float3 straight = (v-.005f)/.995f;
    v = select(saturate(straight-.002f*saturate((straight-.96f)/.04f)), v*v/.0199f, v<.01f);
    float a = low(v), b = high(v);
    float dark = phoneTone(t,a), bright = phoneTone(t,b);
    return a == b ? float3(dark) : select(dark + (bright-dark)*((v-a)/(b-a)),float3(bright),v==b);

}

// See rebuilt_area.zig.
float rebuiltNear(device const Tables &t, uint index) {
    float2 xy = float2(index % t.map.stride + t.map.left, index / t.map.stride + t.map.top) + .5f;
    xy = clamp(xy * 128 / float2(t.map.width, t.map.height) - .5f, 0.f, 127.f);
    uint2 a = uint2(xy), b = min(a + 1, 127u);
    float2 f = xy - float2(a);
    float top = mix(float(t.rebuilt[a.y * 128 + a.x]), float(t.rebuilt[a.y * 128 + b.x]), f.x);
    float bottom = mix(float(t.rebuilt[b.y * 128 + a.x]), float(t.rebuilt[b.y * 128 + b.x]), f.x);
    return mix(top, bottom, f.y) / 255;
}

// Match Render.filmLight before applying the camera matrix.
float3 filmLight(float3 codes, float3 white) {
    float3 src = codes / 65535.f;
    float3 even = max(src / white, 1e-6f);
    float peak = high(even);
    float3 line = min(peak, float3(even.g * even.g / even.b, sqrt(even.r * even.b), even.g * even.g / even.r));
    float second = max(min(src.r, src.g), min(max(src.r, src.g), src.b));
    float unknown = smoothstep(.5f, .99f, second) * smoothstep(.8f, .99f, high(src));
    float3 full = smoothstep(.7f, .99f, src);
    return 65535.f * (src + (1 - unknown) * full * max(0.f, line * white - src) + unknown * max(0.f, peak * white - src));
}

// Walk the same four grid points as film.Table.blend.
float3 filmPrint(float3 light, float3 plain, device const Tables &t, device const RGB *film, bool finished) {
    float3 u = finished ? 48 * pow(saturate(light), 256.f / 461.f) : log2(1 + 512 * clamp(light, 0.f, 8.f)) * (48.f / log2(4097.f));
    uint3 cell = min(uint3(u), 47u);
    float3 f = u - float3(cell);
    uint index = cell.x * 2401 + cell.y * 49 + cell.z;
    uint3 step = uint3(2401, 49, 1);
    if (f.x < f.y) { f.xy = f.yx; step.xy = step.yx; }
    if (f.y < f.z) { f.yz = f.zy; step.yz = step.zy; }
    if (f.x < f.y) { f.xy = f.yx; step.xy = step.yx; }
    float3 v = float3(film[index]) * (1 - f.x) + float3(film[index + step.x]) * (f.x - f.y)
             + float3(film[index + 2451 - step.z]) * (f.y - f.z) + float3(film[index + 2451]) * f.z;
    if (!t.filmMono && t.filmStrength < 1) {
        v = mix(pow(max(plain, 0.f), 1.f / 2.2f), v, t.filmStrength);
    }
    return sign(v) * pow(abs(v), 2.2f);
}

float3 sensorLight(float3 codes, device const Tables &t, float gain, uint index) {
    float3 scene = transform(t.cameraMatrix, codes) * gain;
    if ((t.red[0] != 0 || t.red[1] != 0) && scene.r > max(scene.g, scene.b)) {
        float angle = (scene.g - scene.b) / (scene.r - min(scene.g, scene.b));
        float w = saturate(min(1 + 3 * angle, 2 - 5 * angle));
        float amount = (scene.r - scene.g) * w * w * (3 - 2 * w);
        if (t.sonyHues) amount *= 0.5f + 0.5f * smoothstep(0.0625f, 0.125f, codes.r * t.capture / (65535.f * t.neutral[0]));
        scene.gb += float2(t.red[0], t.red[1]) * amount;
    }
    float3 src = codes / 65535.f, seen = src * t.capture;
    float3 nikon = t.nikonBlue;
    if ((t.sonyHues || nikon.y > 0) && scene.b > max(scene.r, scene.g)) {
        float excess = scene.b - max(scene.r, scene.g);
        float blue = seen.b * nikon.y;
        float strength = t.sonyHues ? smoothstep(0.f, 0.5f, seen.b / t.neutral[2])
            : smoothstep(nikon.z, nikon.z + 0.25f, blue) * smoothstep(0.f, 0.125f, blue - seen.g * nikon.x);
        scene.g += (3.f / 16) * excess * strength;
    }
    if (t.estimatedCr3) {
        float r = scene.r, g = scene.g, b = scene.b;
        float sky = max(0.f, min((b - g) / 8, g - r));
        scene.r -= sky * smoothstep(0.f, 0.5f, seen.g / t.neutral[1]);
        float blue = max(0.f, b - 2 * max(r, g)) / 8 * smoothstep(0.f, 0.25f, seen.b / t.neutral[2]);
        scene.rg += float2(1.5f, 1.f) * blue;
        scene.b += max(0.f, min(r, g) - b - abs(r - g)) / 8;
        float3 balanced = seen / float3(t.neutral);
        float signal = balanced.r - 2 * max(balanced.g, balanced.b);
        float red = max(0.f, min(r - 2.5f * max(g, b), 1.5f * b)) / 4 * smoothstep(0.f, 1.f, 64 * signal - 2);
        scene.gb += float2(red, -red);
    }
    float middle = max(min(src.r, src.g), min(max(src.r, src.g), src.b));
    float level = mix(middle, high(src), t.dngWeight);
    // Rebuilt highlights have the colour that clipping took.
    if (level > 15.f / 16) {
        float weight = saturate(16 * level - 15) * saturate(2 * low(src / float3(t.neutral)) - 1);
        if (t.knee != 65535) weight *= 1 - rebuiltNear(t, index);
        scene += weight * (grey(scene) - scene);
    }
    return sceneColour(scene);
}

float3 cameraResponse(float3 scene, device const Tables &t, float gain) {
    float3 v = saturate(scene);
    float a = low(v), b = high(v);
    float l = cameraTone(t, a * 4096, gain), h = cameraTone(t, b * 4096, gain);
    float3 toned = b == a ? float3(l) : select(l + (h - l) * ((v - a) / (b - a)), float3(h), v == b);
    float y = grey(v);
    if (y != 0) {
        float gain = grey(toned) / y;
        if (high(toned) - low(toned) > gain * (high(v) - low(v))) toned = (gain * v + toned) / 2;
    }
    toned = skyBlue(toned);
    if (t.warmCast >= 0) toned = softenWhite(v, toned, t.warmCast);
    if (t.dngWeight > 0 && high(scene) > 0) {
        float peak = high(scene);
        float root = 1 + sqrt(t.dngShoulder * peak);
        float value = cameraTone(t, saturate(peak / (root * root)) * 4096, gain);
        toned = mix(toned, softenWhite(scene, scene * (value / peak), 0), t.dngWeight);
    }
    float3 colour = holdHue(scene, toned);
    if (high(colour) != low(colour)) colour = compress<false>(colour);
    if (t.softenGreen && colour.g > 0.25f && colour.g > max(colour.r, colour.b)) {
        float excess = colour.g - max(colour.r, colour.b);
        float amount = excess * smoothstep(0.f, colour.g / 8, excess) * smoothstep(0.25f, 0.75f, colour.g);
        colour.rb += float2(0.5f, 0.25f) * amount;
    }
    if (!plainSide && t.filmStrength > 0) return colour;
    if (low(colour) == 1 && low(scene) > 1) return low(scene);
    if (high(colour) == 0 && high(scene) < 0) return high(scene);
    return colour;
}

float3 balanceRounding(float3 v, float3 codes, device const Tables &t) {
    // Integer camera codes can miss the neutral axis by a rounding unit.
    float3 white = t.neutral;
    if (high(white) == 1 && low(white) != 1) {
        float error = high(abs(high(codes) * white - codes));
        if (error < 2) {
            float y = grey(v);
            v = y + max(0.f, error - 1) * (v - y);
        }
    }
    return v;
}

float3 camera(float3 codes, device const Tables &t, float gain, uint index, device const RGB *film, bool native) {
    if (t.knee != 65535 && high(codes) > 65535) codes = min(codes, 65535 * (1 + 3 * rebuiltNear(t, index)));
    float3 plain = 0;
    if (t.map.rows) {
        float3 capture = transform(t.cameraMatrix, codes);
        plain = mappedColour(capture, t, gain, index);
        if (plainSide || t.filmStrength == 0) {
            float3 scene = capture * (gain * t.map.exposure);
            if (low(plain) == 1 && low(scene) > 1) plain = low(scene);
            if (high(plain) == 0 && high(scene) < 0) plain = high(scene);
            return native ? balanceRounding(plain, codes, t) : plain;
        }
        gain *= t.map.exposure;
    }
    if (plainSide || t.filmStrength == 0) {
        plain = cameraResponse(sensorLight(codes, t, gain, index), t, gain);
        return native ? balanceRounding(plain, codes, t) : plain;
    }
    float3 recovered = t.knee == 65535 ? filmLight(codes, t.neutral) : codes;
    float3 scene = sensorLight(recovered, t, gain, index);
    if (!t.filmMono && !t.map.rows && t.filmStrength < 1) {
        float3 original = all(recovered == codes) ? scene : sensorLight(codes, t, gain, index);
        plain = cameraResponse(original, t, gain);
        if (native) plain = balanceRounding(plain, codes, t);
    }
    float peak = max(0.f, high(scene));
    if (t.dngShoulder > 0) {
        float root = 1 + sqrt(t.dngShoulder * peak);
        peak /= root * root;
    }
    float x = clamp(peak, 1.f / 4096, .25f);
    float y = linear(t.filmStrength < 1 ? t.profileTone : t.sourceTone, x * 4096);
    return filmPrint(scene * (y * (1 - x) / (x * (1 - y))), plain, t, film, false);
}

// See mask_preview.zig. The first packet carries orientation, input
// scale and global amounts. Only the last packet in a mask contributes
// edits, so overlapping components cannot apply the same slider twice.
struct BrushSample { uint kind, width, op, flags, reserved[2]; device const ushort *weights; };
struct Selection {
    uint kind, count, op, flags, claritySigns;
    float values[17];
    uint2 origin;
};
enum LocalIndex { Exposure, Temperature, Tint, Contrast, Whites, Blacks, Highlights, Shadows,
                  Hue, Saturation, TextureAmount, Clarity, Dehaze, NoiseAmount, Sharpness };
struct Changes { float value[15]; };
bool varies(device const Selection *s, uint key) { return (s[0].flags & (1u << key)) != 0; }

float radialSlope(float a, float b) {
    return a + b == 0 ? 0 : 2 * a * b / (a + b);
}
float radialWeight(float radius, device const float *p) {
    float x = 5 * (1 + (radius - 1) * p[6]);
    if (x >= 7) return 0;
    if (x <= 0) return 1;
    int i = int(x);
    float t = x - i;
    device const float *k = p + 7;
    float a = k[i], b = k[i+1];
    float left = radialSlope(a - k[max(0, i-1)], b - a);
    float right = radialSlope(b - a, k[min(7, i+2)] - b);
    return a + (b-a)*t*t*(3-2*t) + t*(1-t)*((1-t)*left-t*right);
}

// Pass the bits of the sliders to read. A mask without any of them is skipped.
Changes localChanges(device const Selection *s, uint2 pixel, uint sliders) {
    Changes result = {};
    device const float *g = s[0].values;
    pixel += s[0].origin;
    float2 p = (float2(pixel) + .5f) * g[0];
    uint orientation = s[0].op;
    if (orientation >= 5) p = p.yx;
    if (orientation == 2 || orientation == 3 || orientation == 7 || orientation == 8) p.x = g[1] - p.x;
    if (orientation == 3 || orientation == 4 || orientation == 6 || orientation == 7) p.y = g[2] - p.y;
    float weight = 0, parent = 0;
    for (uint j = 1; j <= s[0].count; ++j) {
        device const Selection &c = s[j];
        if (c.kind == 6) {
            if (!(c.flags & sliders)) j += c.count;
            continue;
        }
        if (c.kind == 3) {
            parent = weight;
            weight = 0;
            continue;
        }
        if (c.kind == 5) {
            float amount = c.flags ? 1 - weight : weight;
            for (uint k = 0; k < 15; ++k) result.value[k] += amount * c.values[k];
            weight = 0;
            continue;
        }
        float v;
        if (c.kind == 7 || c.kind == 8) {
            device const BrushSample &brush = *reinterpret_cast<device const BrushSample *>(&c);
            uint2 q = pixel;
            if (c.values[3] > 0) q = uint2((float2(pixel) + .5f) * float2(c.values[3], c.values[4]));
            uint index = q.y * brush.width + q.x;
            v = c.kind == 8 ? float(reinterpret_cast<device const uchar *>(brush.weights)[index]) * (1.f / 255.f)
                            : float(brush.weights[index]) * (1.f / 65535.f);
        } else if (c.kind == 4) {
            v = weight;
            weight = parent;
        } else {
            device const float *a = c.values;
            float2 delta = p - float2(a[0], a[1]);
            float2 axis = float2(a[2], a[3]);
            float x = dot(delta, axis);
            if (c.kind == 1) {
                float t = saturate(1 - x);
                v = t * t * (2 - t * t);
            }
            else {
                float y = dot(delta, float2(-axis.y, axis.x));
                float r = length(float2(x / a[4], y / a[5]));
                v = radialWeight(r, a);
            }
        }
        if (c.flags == 1) v = 1 - v;
        if (c.flags == 2) weight = 1 - weight;
        if (c.op == 0) weight += (1 - weight) * v;
        else weight *= c.op == 1 ? 1 - v : v;
    }
    return result;
}

float localGain(Changes edits) {
    return exp2(clamp(edits.value[Exposure], -10.f, 10.f));
}

// Packed native samples, before any averaging. The first sensor index
// and signed steps come from the same orientation as the CPU section.
struct NativeProfile {
    int first, dx, dy, start;
    uint gridWidth, gridHeight;
};
uint2 noiseSample(uint2 pos, uint2 last) {
    return min(last, ((pos | 1u) * last) / 64 + (pos & 1u));
}

kernel void nativeProfile(device const RGB *film [[buffer(8)]],
                   device const Stored *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                          device const Tables &t [[buffer(4)]], constant NativeProfile &p [[buffer(5)]],
                          device const Selection *masks [[buffer(6)]],
                          uint2 pos [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint2 q = pos;
    if (p.gridWidth) q = noiseSample(pos, uint2(p.gridWidth, p.gridHeight));
    uint index = p.first + int(q.x) * p.dx + int(q.y) * p.dy;
    float3 codes = float3(open(src[index], t.knee));
    float gain = 1;
    if (features & 1) gain = localGain(localChanges(masks, pos + uint2(0, uint(p.start) / size.x), 1u << Exposure));
    dst[p.start + pos.x + pos.y * size.x] = camera(codes, t, gain, index, film, true);
}

float localLimit(float delta, float space) {
    if (space == 0) return 0;
    float a = delta * delta, b = space * space;
    return delta * space / sqrt(sqrt(a * a + b * b));
}
// See darken in rgb_develop.zig. Preserve the middle channel's position.
float3 darken(float3 v, float gain) {
    float2 ends = float2(low(v), high(v)), t = saturate(ends);
    float2 room = 1 - t;
    float loss = 1 - gain, cube = loss * loss * loss;
    float2 middle = room * (1 + t / (t + 1.f / 32));
    float2 highlights = t * (1 + 6 * room);
    float2 out = ends * (gain / (gain + loss * middle + cube * cube * highlights));
    float scale = ends.y > ends.x ? (out.y - out.x) / (ends.y - ends.x) : 0;
    return out.x + (v - ends.x) * scale;
}
// Raising Exposure and moving Whites follow the curves of the whole picture on
// finished photos. See brighten in rgb_develop.zig and finishedWhites in develop_tone.zig.
float localBrighten(float x, float ev) {
    if (x <= 0 || x >= 1) return x;
    float toe = x * (165 + 55 * ev), shadows = 1 + .48f * toe * toe / (1 + toe * toe);
    float t = min(1.f, x * (4 + 2 * ev * ev));
    float middle = ev * (shadows + (.19f - .032f * ev) * t * t * (3 - 2 * t));
    float shoulder = ev / (ev + .1f) * pow(x, 5.5f / (1 + .25f * ev * ev));
    return x / (x + (1 - x) * exp2(-middle - shoulder));
}
float localWhites(float x, float whites) {
    if (whites < 0) {
        float s = -whites, middle = 1.29f * pow(x, .6f) / (1 + s * s), shoulder = 1.52f * pow(s, 2.f / 3) * x * x * x;
        return x / (x + (1 - x) * exp2(s * (middle + shoulder)));
    }
    float gain = whites * (.92f + 4.35f * whites * whites);
    return x + localLimit(gain * x * sqrt(x * sqrt(x)) / (1 + 6 * x), .96f * (1 - x));
}
float localEnds(float input, float whites, float blacks, bool finished) {
    if (input >= 1) return input;
    float x = max(0.f, input);
    if (finished && whites != 0) x = localWhites(x, whites);
    else if (whites != 0) {
        float gain = whites * (whites > 0 ? .86f : .56f);
        x += localLimit(gain * x * sqrt(x / (1 + 2 * x * x)), .98f * (1 - x));
    }
    if (blacks != 0) {
        float delta = .20f * blacks * sqrt(x + (blacks > 0 ? .001f : 0.f)) * pow(1 - x, 1.7f);
        x += blacks > 0 ? delta : localLimit(delta, .99f * x);
    }
    return x + min(0.f, input);
}
// See lift in develop_tone.zig.
float localLift(float x, float whites) {
    return x > 0 && x < 1 ? x + localLimit(.74f * whites * x, .98f * (1 - x)) : x;
}
float localContrast(float x, float ev, float s) {
    if (x <= 0 || x >= 1 || s == 0) return x;
    float t = pow(x, 1 / ev), weight = 1 - abs(2 * t - 1);
    float gain = s >= 0 ? 1 + .76f * s * weight : 1 / (1 + (exp2(-s) - 1) * weight);
    return pow(saturate(.5f + (t - .5f) * gain), ev);
}

// Same warm midtone correction as saturation.zig, after combining masks.
float3 saturateColour(float3 rgb, float y, float factor) {
    float3 out = y + (rgb - y) * factor;
    if (!(rgb.r > rgb.g && rgb.g > rgb.b && rgb.b > 0)) return out;
    float gaps = (rgb.r - rgb.g) * ((rgb.g - rgb.b) / rgb.r);
    float weight = clamp(out.b + .5f * rgb.b, 0.f, rgb.b) / rgb.r;
    float offset = factor * (factor - 1) * gaps * weight;
    return out + offset * float3(1, -.40473642435f, 1);
}

kernel void colour(device const RGB *film [[buffer(8)]],
                   device const float *plain [[buffer(2)]],
                   device RGB *src [[buffer(0)]], device void *dst [[buffer(1)]],
                   texture2d<float, access::write> target [[texture(0), function_constant(canvas)]],
                   device const Tables &t [[buffer(4)]], constant Colour &p [[buffer(5)]],
                   device const Selection *masks [[buffer(6)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    uint2 samplePosition = pos;
    // Only the pixels that sceneRows reads.
    if (features & (1u << 19)) pos = min(uint2(p.width, p.count / p.width) - 1, p.spacing / 2) + pos * p.spacing;
    // Native noise samples the same 32 × 32 diagonal pairs as the
    // whole image. Pack their four pixels together before measuring.
    if (features & (1u << 20)) {
        pos = noiseSample(pos, uint2(p.width, p.count / p.width) - 1);
    }
    uint i = pos.y * p.width + pos.x;
    float3 v;
    uint index = 0;
    if (features & (1u << 25)) {
        index = p.first + int(pos.x) * p.dx + int(pos.y) * p.dy;
        v = float3(open(((device const Stored *)src)[index], t.knee));
    } else v = src[(features & (1 << 26)) ? p.count - i - 1 : i];
    Changes edits = {};
    const uint sliders = (features & (1u << 17) ? (1u << Highlights) - 1 : 0) | (features & (1u << 18) ? 1u << Hue | 1u << Saturation : 0);
    if (sliders) edits = localChanges(masks, pos, sliders);
    if (features & 2) {
        if (!(features & (1u << 25))) index = t.map.first + int(pos.x) * t.map.dx + int(pos.y) * t.map.dy;
        v = camera(v, t, localGain(edits), index, film, features & (1u << 25));
    }
    else {
        if (features & (1u << 29)) v = transform(t.cameraMatrix, v);
        if (p.exposure < 1) v = darken(v, p.exposure);
        if (p.exposure > 1) v = composite(t.sourceTone, v, false);
        if (!plainSide && (features & (1u << 21))) v = filmPrint(v, saturate(v), t, film, true);
    }
    if (features & (1u << 30)) {
        for (uint c = 0; c < 3; ++c) v[c] = lookup(t.profileTone, v[c], false);
        float y = grey(v);
        v = y + (v - y) * p.profileSaturation;
    }
    if (features & 4) v = calibrate(v, p);
    device const float *g = masks[0].values;
    bool early = features & (1u << 17), finished = !(features & 2);
    if (early) {
        float ev = clamp(edits.value[Exposure], -10.f, 10.f);
        if (edits.value[Temperature] != 0 || edits.value[Tint] != 0) {
            float temp = clamp(edits.value[Temperature], -100.f, 100.f) / 100;
            float tint = clamp(edits.value[Tint], -100.f, 100.f) / 100;
            float3 strength = temp < 0 ? float3(.93f, .53f, -1.54f) : float3(1.04f, .59f, -1.72f);
            float3 roll = temp < 0 ? float3(.17f, .15f, .25f) : float3(.9f, .5f, .72f);
            float3 gain = exp2(strength * temp / (1 + roll * abs(temp))
                               + tint * float3(.02f - .03f * tint, -.368f, .35f + .022f * tint));
            v = select(v, v * gain / (1 + v * (gain - 1)), (v > 0) & (v < 1));
        }
        if (finished && ev > 0) {
            float strength = min(ev, 5.f), lo = low(v), hi = high(v);
            float dark = localBrighten(lo, strength), bright = localBrighten(hi, strength);
            v = dark + (v - lo) * (hi > lo ? (bright - dark) / (hi - lo) : 0.f);
        } else if (finished && ev < 0) v = darken(v, exp2(ev));
    }
    // Where a mask changes nothing, use the table of the whole picture.
    if (early && edits.value[Contrast] != 0) {
        float a = clamp(g[4] + edits.value[Contrast], -100.f, 100.f) / 100;
        for (uint c = 0; c < 3; ++c) v[c] = localContrast(v[c], g[3], a);
    } else if (p.contrast)
        for (uint c = 0; c < 3; ++c)
            v[c] = lookup(t.contrast, v[c], false);
    if (early && (edits.value[Whites] != 0 || edits.value[Blacks] != 0)) {
        float raised = clamp(edits.value[Whites], 0.f, 100.f) / 100;
        float whites = clamp(g[5] + min(0.f, edits.value[Whites]), -100.f, 100.f) / 100;
        float blacks = clamp(g[6] + edits.value[Blacks], -100.f, 100.f) / 100;
        if (!finished) {
            // Same scene scaling as meterEnds in develop_tone.zig.
            float room = g[15], toe = g[16], w2 = whites * whites, b2 = blacks * blacks;
            whites *= whites > 0 ? room * (.18f + 1.13f * whites + (.5f + 2.2f * room) * w2 * w2)
                                 : 1.27f + 1.15f * whites + .42f * w2;
            blacks *= blacks > 0 ? toe * (.34f + 1.65f * blacks - .86f * b2)
                                 : .85f - .3f * blacks + .63f * b2 * b2;
        }
        if (whites != 0 || blacks != 0 || raised != 0) {
            float lo = low(v), hi = high(v);
            float dark = localLift(localEnds(lo, whites, blacks, finished), raised), bright = localLift(localEnds(hi, whites, blacks, finished), raised);
            v = dark + (v - lo) * (hi > lo ? (bright - dark) / (hi - lo) : 0.f);
        }
    } else if (features & 16) v = composite(t.ends, v, false);
    if (features & 4096) v = vibrance(v, p.vibrance);
    if (features & 32) v = mixer(v, t.bands, edits.value[Hue]);
    if (features & 64) v = composite(t.point[0], v, true);
    for (uint c = 0; c < 3; ++c)
        if (features & (128u << c)) v[c] = lookup(t.point[c + 1], v[c], true);
    if (features & 1024) {
        float3 original = v;
        v = grey(v);
        v = monochrome(v, original, t.grey);
    }
    if (features & 2048) {
        float y = grey(v);
        uint at = features & (1u << 20) ? samplePosition.y * 64 + samplePosition.x : i;
        if (plainSide) {
            ((device float *)dst)[at] = monochrome(float3(y), v, t.grey).g;
            return;
        }
        if (partialPrint) {
            float a = plain[at];
            float light = mix(sign(a) * pow(abs(a), 1.f / 2.2f), sign(y) * pow(abs(y), 1.f / 2.2f), t.filmStrength);
            y = sign(light) * pow(abs(light), 2.2f);
        }
        v = y;
        if (t.filmMono) {
            float u = 256 * sqrt(saturate(y));
            uint k = min(uint(u), 255u);
            v = y * (1 + t.filmStrength * mix(float3(t.paper[k]), float3(t.paper[k + 1]), u - float(k)));
        }
    }
    if (features & 8192) {
        float y = grey(v);
        float factor = clamp(p.saturation + edits.value[Saturation] / 100, 0.f, 2.f);
        if (factor != 1) v = saturateColour(v, y, factor);
    }
    if (features & 16384)
        for (uint c = 0; c < 3; ++c) {
            float x = v[c];
            if (x > 0 && x < 1) {
                float u = x * 1024;
                uint j = uint(u);
                float k = t.grade[j][c] + (u - float(j)) * (t.grade[j + 1][c] - t.grade[j][c]);
                v[c] = x * (1 + k) / (1 + x * k);
            }
        }
    if (features & (1u << 20)) i = samplePosition.y * 64 + samplePosition.x;
    if (canvas)
        target.write(float4(encode(v, t)) / 65535.f, pos);
    else if (features & 1)
        ((device ushort4 *)dst)[i] = encode(v, t);
    else if ((features & (1u << 24)) && (features & (1u << 19))) {
        uint first = min(p.width - 1, p.spacing / 2);
        uint cols = (p.width - 1 - first) / p.spacing + 1;
        ((device RGB *)dst)[samplePosition.y * cols + samplePosition.x] = v;
    } else if (features & (1u << 24))
        src[i] = v;
    else
        ((device RGB *)dst)[i] = v;
}

float light(float3 rgb) {
    return rgb.x * .28804f + rgb.y * .71187f + rgb.z * .00009f;
}
float guideLight(float3 v) {
    return sqrt(saturate(light(v)));
}
float3 relight(float3 rgb, float y, float delta, float sat) {
    if (y <= 0) return rgb;
    float target = max(0.f, y + delta);
    if (y < .01f) {
        float t = y * 100, u = t * t;
        float slope = t * u * (3 - 2 * u), weight = slope * t;
        return rgb + (rgb - y * y) * (sat * target * 100 * slope - weight) + weight * (target * target - y * y);
    }
    return (rgb - y * y) * (sat * target / y) + target * target;
}

// A sparse scene sample sets the key. Only its reduction is serial.
kernel void sceneRows(device const RGB *src [[buffer(0)]], device float4 *rows [[buffer(1)]],
                      constant uint4 &p [[buffer(5)]], uint i [[thread_position_in_grid]]) {
    uint y = min(p.y - 1, p.z / 2) + i * p.z;
    float4 total = 0, correction = 0;
    for (uint x = min(p.x - 1, p.z / 2); x < p.x; x += p.z) {
        float v = guideLight(src[y * p.x + x]);
        float4 add = float4(v, max(0.f, .15f - v), max(0.f, v - .8f), 1) - correction;
        float4 next = total + add;
        correction = (next - total) - add;
        total = next;
    }
    rows[i + 1] = total;
}
struct Reading {
    uint rows;
    float reach;
};
kernel void sceneKey(device float4 *rows [[buffer(0)]], constant Reading &p [[buffer(5)]]) {
    float4 total = 0, correction = 0;
    for (uint i = 1; i <= p.rows; ++i) {
        float4 add = rows[i] - correction;
        float4 next = total + add;
        correction = (next - total) - add;
        total = next;
    }
    float mean = total.x / total.w, dark = total.y / (.15f * total.w), bright = total.z / (.2f * total.w);
    float h = features ? clamp(mean - .38f * dark - .015f, -.035f, .68f) : clamp(mean, .22f, .68f);
    float s = features ? clamp(.88f * mean + .065f + .6f * bright, .215f, .65f)
                       : clamp(mean + .7f * bright - 4 * dark * dark, .18f, .58f);
    float k = s / .42f;
    rows[0] = float4(h, s, features ? .035f + .02f * k * k : .04f * k * k, 0);
    // Reuse a finished row for positive Shadows, including inside masks.
    float lift = max(s, min(sqrt(.18f), s + p.reach));
    float t = lift / .42f;
    rows[1] = features ? float4(h, lift, .035f + .02f * t * t, 0) : rows[0];
}
struct Level {
    uint width, height, offset;
};
struct Pair {
    Level fine, coarse;
    float highlights, shadows;
    uint x, y;
    float mean, shadow, floor, lift, liftFloor;
    float highlightGain, shadowGain, easing;
};
float binomial(device const float *src, uint x, uint last) {
    return (src[max(0, int(x) - 1)] + 3 * (src[x] + src[min(x + 1, last)]) + src[min(x + 2, last)]) * .125f;
}
kernel void reduceGuide(device const RGB *src [[buffer(0)]], device float *levels [[buffer(1)]],
                        constant Pair &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint x = pos.x * 2, y = pos.y * 2, w = p.fine.width, h = p.fine.height;
    uint j = min(x + 1, w - 1), k = min(y + 1, h - 1);
    float value;
    if (features) {
        value = (guideLight(src[y * w + x]) + guideLight(src[y * w + j]) + guideLight(src[k * w + x])
                 + guideLight(src[k * w + j]))
                * .25f;
    } else {
        device const float *a = levels + p.fine.offset;
        value = (binomial(a + max(0, int(y) - 1) * w, x, w - 1)
                 + 3 * (binomial(a + y * w, x, w - 1) + binomial(a + k * w, x, w - 1))
                 + binomial(a + min(y + 2, h - 1) * w, x, w - 1))
                * .125f;
    }
    levels[p.coarse.offset + pos.y * p.coarse.width + pos.x] = value;
}
float moveTone(float v, float amount) {
    if (v <= 0 || v >= 1) return v;
    float g = (1 + amount) / (1 + amount * (2 * sqrt(v) - 1));
    return v * g * g;
}
kernel void expandGuide(device RGB *src [[buffer(0)]], device float *levels [[buffer(1)]],
                        device const float4 *scene [[buffer(2)]], constant Pair &p [[buffer(5)]],
                        device const Selection *masks [[buffer(6)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    uint i = pos.y * p.fine.width + pos.x, w = p.coarse.width;
    pos += uint2(p.x, p.y);
    uint2 a = pos / 2;
    uint2 b = uint2(clamp(int2(a) + int2(pos % 2) * 2 - 1, int2(0), int2(w, p.coarse.height) - 1));
    device const float *base = levels + p.coarse.offset;
    float parent =
        (9 * base[a.y * w + a.x] + 3 * (base[a.y * w + b.x] + base[b.y * w + a.x]) + base[b.y * w + b.x]) * .0625f;
    float y = features ? guideLight(src[i]) : levels[p.fine.offset + i];
    // Match the two-sided plateau check in local_tone_pyramid.zig.
    float left = base[a.y * w + max(0, int(a.x) - 2)];
    float right = base[a.y * w + min(a.x + 2, w - 1)];
    float above = base[max(0, int(a.y) - 2) * w + a.x];
    float below = base[min(a.y + 2, p.coarse.height - 1) * w + a.x];
    float lower = min(min(left, right), min(above, below));
    float upper = max(max(left, right), max(above, below));
    parent = clamp(parent, min(y, 2 * upper - y), max(y, 2 * lower - y));
    float delta = parent - y, t = delta / .28f, remap = y + delta / (1 + t * t);
    if (!features) {
        levels[p.fine.offset + i] = remap;
        return;
    }
    float weight = min(.85f, min(2 * y, max(0.f, 3 - 4 * y)));
    float guide = y + weight * (remap - y);
    float highlights = p.highlights, shadows = p.shadows;
    if (varies(masks, Highlights) || varies(masks, Shadows)) {
        Changes edits = localChanges(masks, pos - uint2(p.x, p.y), 1u << Highlights | 1u << Shadows);
        float h = clamp(masks[0].values[7] + edits.value[Highlights], -100.f, 100.f);
        float s = clamp(masks[0].values[8] + edits.value[Shadows], -100.f, 100.f);
        if (h == 0 && s == 0) return;
        float extra = max(0.f, s - 50);
        highlights = p.highlightGain * h * (h > 0 ? .0105f : .0095f);
        shadows = p.shadowGain * (s - p.easing * extra * extra / (50 + extra)) * (s > 0 ? .0106f : .0093f);
    }
    bool raising = shadows > 0;
    float3 key;
    if (features == 2) key = float3(p.mean, raising ? p.lift : p.shadow, raising ? p.liftFloor : p.floor);
    else key = scene[raising ? 1 : 0].xyz;
    float highlight = highlights * (.012f + .077f * y + 1.14f * max(0.f, guide - key.x - .06f));
    float shadow = shadows * (key.z + 1.08f * max(0.f, key.y - guide));
    // Keep the same local contrast correction as develop_local.zig.
    float lift = max(0.f, shadow);
    shadow += (y - remap) * lift * (1 + lift);
    float amount = clamp(highlight + shadow, -.7f, .7f);
    float3 rgb = src[i];
    float lo = low(rgb), hi = high(rgb), dark = moveTone(lo, amount), bright = moveTone(hi, amount);
    src[i] = dark + (rgb - lo) * (hi > lo ? (bright - dark) / (hi - lo) : 0.f);
}

struct Window {
    uint width, height, radius;
    float trim, factor, remainder, amount, detail, extra;
};

struct Noise {
    uint width, height;
    float scale, chroma, detail, smoothness, luma, lumaDetail, contrast, floor;
};

Window noiseWindow(constant Noise &p, float radius, float amount, float detail, float extra) {
    float r = radius * p.scale;
    float d = 1 + 2 * r, factor = 1 / d;
    float remainder = (fma(-factor, d, 1.f) - factor * sumError(1, 2 * r, d)) * factor;
    return {p.width, p.height, uint(ceil(r)), ceil(r) - r, factor, remainder, amount, detail, extra};
}

// One 32 x 4 group. Each thread samples eight patches, then the group
// sorts their diagonal differences before either noise pass runs.
kernel void noiseFloor(device const Selection *masks [[buffer(6)]], device const RGB *src [[buffer(0)]], device Window *windows [[buffer(1)]],
                       constant Noise &p [[buffer(5)]], uint id [[thread_index_in_threadgroup]]) {
    threadgroup float samples[1024];
    float noise = p.floor;
    if (!features) {
        for (uint k = id; k < 1024; k += 128) {
            float value = 0;
            if (p.width > 1 && p.height > 1) {
                uint y = (2 * (k / 32) + 1) * (p.height - 1) / 64;
                uint x = (2 * (k % 32) + 1) * (p.width - 1) / 64;
                uint i = y * p.width + x, j = i + p.width;
                float dx = sqrt(max(0.f, light(src[i]))) - sqrt(max(0.f, light(src[i + 1])));
                float below = sqrt(max(0.f, light(src[j]))) - sqrt(max(0.f, light(src[j + 1])));
                value = abs(dx - below);
            }
            samples[k] = value;
        }
        for (uint size = 2; size <= 1024; size *= 2) {
            for (uint step = size / 2; step > 0; step /= 2) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                for (uint k = id; k < 512; k += 128) {
                    uint i = 2 * k - (k & (step - 1)), j = i + step;
                    float a = samples[i], b = samples[j];
                    samples[i] = (i & size) ? max(a, b) : min(a, b);
                    samples[j] = (i & size) ? min(a, b) : max(a, b);
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (id != 0) return;
        noise = min(.04f, samples[512] * .74f);
    } else if (id != 0) return;
    float high = saturate(60 * (noise - .003f));
    float sigma = (.027f + .00032f * p.chroma + 7 * noise + .16f * high) * (1.64f - .0128f * p.detail);
    float radius = (3.9f + .046f * p.smoothness) * (1 + 100 * noise);
    windows[0] = noiseWindow(p, radius, 1 - exp(-p.chroma / (8 - 3 * high)), sigma * sigma, noise);
    float amount = p.luma / 100;
    float measured = (.01f + 2 * noise + .055f * high) * (.65f + amount);
    sigma = max(measured, .022f + .006f * amount) * (1.4f - .008f * p.lumaDetail);
    if (varies(masks, NoiseAmount)) {
        windows[1] = noiseWindow(p, 1.75f + 65 * noise + high, min(.95f, .14f + 810 * noise),
                                 (.01f + 2 * noise + .055f * high) * (1.4f - .008f * p.lumaDetail), .001f * p.contrast);
        return;
    }
    windows[1] = noiseWindow(p, 1.75f + 65 * noise + high, min(.95f, .14f + 810 * noise) * sqrt(amount)
                             * (1 + .3f * max(0.f, 1 - 2 * amount)), sigma * sigma, .001f * p.contrast);
}

// Accumulate the discarded bits separately. A small error in the mean
// can dominate local variance on a smooth surface.
template <class T> struct Sum {
    T high = T(0), low = T(0);
    void add(T a) {
        T s = high + a;
        T v = s - high;
        low += (high - (s - v)) + (a - v);
        high = s;
    }
    T mean(T a, T b, thread const Window &p) {
        T v = high * p.factor;
        T tail = fma(high, T(p.factor), -v) + high * p.remainder;
        return v + (tail + (low - (a + b) * p.trim) * p.factor);
    }
};

struct Texture {
    float3 root, product;
    Texture() = default;
    Texture(float3 rgb) {
        root = sqrt(max(rgb, 0.0f));
        product = root * light(root);
    }
    float3 adjust(float3 rgb, thread const Window &p) {
        float y = light(root);
        float3 covariance = product - root * y;
        float variance = max(0.0f, light(covariance));
        float3 signal = sqrt(max(rgb, 0.0f));
        float slope = (light(signal) - y) / (variance + 0.006f);
        float3 residual = signal - root - covariance * slope;
        float3 delta = residual * (p.amount / (1 + 4 * variance));
        return rgb + delta * (signal + max(signal + delta, 0.0f));
    }
};
struct TextureSum {
    Sum<float3> a, b;
    void add(Texture t) {
        a.add(t.root);
        b.add(t.product);
    }
    void remove(Texture t) {
        a.add(-t.root);
        b.add(-t.product);
    }
    Texture mean(Texture x, Texture y, thread const Window &p) {
        Texture t;
        t.root = a.mean(x.root, y.root, p);
        t.product = b.mean(x.product, y.product, p);
        return t;
    }
};

struct Residual {
    float4 value;
    float3 guide;
    Residual() = default;
    Residual(float3 rgb) {
        float y = light(rgb), scale = sqrt(max(.002f, y));
        float red = (rgb.x - y) / scale, blue = (rgb.z - y) / scale;
        value = float4(red, blue, red * red + blue * blue, scale);
        guide = float3(scale * scale, red * scale, blue * scale);
    }
    float3 adjust(float3 rgb, thread const Window &p) {
        float4 point = Residual(rgb).value;
        float variance = max(0.f, value.z - value.x * value.x - value.y * value.y);
        float ratio = variance / p.detail;
        float weight = p.amount * point.w / (1 + ratio * ratio);
        float spread = max(0.f, guide.x - value.w * value.w);
        float slope = (point.w - value.w) / (spread + .002f);
        float2 delta = (value.xy - point.xy + slope * (guide.yz - value.w * value.xy)) * weight;
        return rgb + float3(delta.x, -(.28804f * delta.x + .00009f * delta.y) / .71187f, delta.y);
    }
};
struct ResidualSum {
    Sum<float4> a;
    Sum<float3> b;
    void add(Residual t) {
        a.add(t.value);
        b.add(t.guide);
    }
    void remove(Residual t) {
        a.add(-t.value);
        b.add(-t.guide);
    }
    Residual mean(Residual x, Residual y, thread const Window &p) {
        Residual t;
        t.value = a.mean(x.value, y.value, p);
        t.guide = b.mean(x.guide, y.guide, p);
        return t;
    }
};
// Grain softening has a radius of at most three preview pixels. Give
// each thread its own short window instead of a compensated moving sum.
kernel void soften(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                   constant Window &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    float3 value = 0;
    int radius = int(p.radius);
    for (int j = -radius; j <= radius; ++j) {
        int2 q = int2(pos) + (features ? int2(0, j) : int2(j, 0));
        q = clamp(q, int2(0), int2(p.width, p.height) - 1);
        float3 v = src[q.y * p.width + q.x];
        if (!features) v = copysign(sqrt(abs(v)), v);
        value += v * (abs(j) == radius ? 1 - p.trim : 1.f);
    }
    value *= p.factor;
    if (features) value *= abs(value);
    dst[pos.y * p.width + pos.x] = value;
}

struct Moments {
    float2 value;
    Moments() = default;
    Moments(float3 rgb) {
        float y = max(0.0f, light(rgb));
        value = float2(sqrt(y), y);
    }
    float3 adjust(float3 rgb, thread const Window &p) {
        float y = sqrt(max(0.0f, light(rgb)));
        if (y <= 0) return rgb;
        float mean = value.x;
        float variance = max(0.0f, value.y - mean * mean);
        float smooth = p.amount * p.detail / (p.detail + variance);
        float restore = p.extra * variance / (variance + p.detail);
        float positive = light(max(rgb, 0.f));
        float weight = low(rgb) < 0 && positive > 0 ? y * y / positive : 1;
        float delta = (mean - y) * smooth * (1 - restore) * weight;
        return relight(rgb, y, delta, 1);
    }
};

template <class Field, class T> struct FieldSum {
    Sum<T> sum;
    void add(Field t) { sum.add(t.value); }
    void remove(Field t) { sum.add(-t.value); }
    Field mean(Field x, Field y, thread const Window &p) {
        Field t;
        t.value = sum.mean(x.value, y.value, p);
        return t;
    }
};

constant bool encodeWindow = (features & 16) != 0;
constant bool textureWindow = features == 0 || features == 8 || features == 16;
uint windowRow(uint y) { return features == 8 ? y & 255u : y; }

template <class Field, class S>
void horizontal(device packed_float3 *rgb, device Field *rows, thread const Window &p, uint2 pos) {
    uint x = pos.x * 8, row = pos.y * p.width;
    S sum;
    int r = int(p.radius);
    for (int i = -r; i < r; ++i)
        sum.add(Field(rgb[row + clamp(int(x) + i, 0, int(p.width) - 1)]));
    for (uint end = min(p.width, x + 8); x < end; ++x) {
        Field a(rgb[row + min(p.width - 1, x + p.radius)]);
        Field b(rgb[row + max(0, int(x) - r)]);
        sum.add(a);
        rows[windowRow(pos.y) * p.width + x] = sum.mean(a, b, p);
        sum.remove(b);
    }
}

template <class Field, class S>
void vertical(device RGB *dst, device packed_float3 *rgb, device Field *rows, thread const Window &p, uint2 pos,
              device const Selection *masks, device const Tables &t, uint first) {
    uint y = pos.y * 8;
    S sum;
    int r = int(p.radius);
    for (int i = -r; i < r; ++i)
        sum.add(rows[windowRow(clamp(int(y) + i, 0, int(p.height) - 1)) * p.width + pos.x]);
    for (uint end = min(p.height, y + 8); y < end; ++y) {
        Field a = rows[windowRow(min(p.height - 1, y + p.radius)) * p.width + pos.x];
        Field b = rows[windowRow(max(0, int(y) - r)) * p.width + pos.x];
        sum.add(a);
        uint i = y * p.width + pos.x;
        Window local = p;
        bool skip = false;
        uint key = textureWindow ? TextureAmount : NoiseAmount;
        if ((textureWindow || (features & 4)) && varies(masks, key)) {
            float change = localChanges(masks, uint2(pos.x, y), 1u << key).value[key];
            float v = clamp(masks[0].values[key - 1] + change, -100.f, 100.f);
            skip = textureWindow ? v == 0 : v <= 0;
            if (textureWindow) local.amount = v * (v > 0 ? .013f : .0105f) / (1 + .005f * abs(v));
            else {
                float amount = max(0.f, v / 100);
                float sigma = max(p.detail * (.65f + amount), (.022f + .006f * amount) * masks[0].values[14]);
                local.amount = p.amount * sqrt(amount) * (1 + .3f * max(0.f, 1 - 2 * amount));
                local.detail = sigma * sigma;
            }
        }
        float3 v = skip ? float3(rgb[i]) : sum.mean(a, b, p).adjust(rgb[i], local);
        if (encodeWindow) ((device ushort4 *)dst)[first * p.width + i] = encode(v, t);
        else dst[i] = v;
        sum.remove(b);
    }
}

// Zig stores six and seven component vectors at a stride of eight floats.
// The first product in Texture immediately follows the three root values.
kernel void applyWindow(device const RGB *src [[buffer(0)]], device const float *means [[buffer(1)]],
                        device RGB *dst [[buffer(2)]], device const Window *noise [[buffer(3)]],
                        constant Window &fixed [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * fixed.width + pos.x;
    Window p = fixed;
    if (features == 0) {
        Texture t;
        t.root = *(device const RGB *)(means + 8 * i);
        t.product = *(device const RGB *)(means + 8 * i + 3);
        dst[i] = t.adjust(src[i], p);
    } else if (features == 1) {
        p = noise[0];
        Residual r = ((device const Residual *)means)[i];
        dst[i] = r.adjust(src[i], p);
    } else {
        p = noise[1];
        Moments m = ((device const Moments *)means)[i];
        dst[i] = m.adjust(src[i], p);
    }
}

// A noise sample can describe many bands. The working dimensions
// belong to this pass, including the shorter band at the bottom.
Window windowParameters(device const Window *noise, constant Window &fixed) {
    if (features != 1 && (features & 4) == 0) return fixed;
    Window p = noise[features == 1 ? 0 : 1];
    p.width = fixed.width;
    p.height = fixed.height;
    return p;
}

kernel void across(device packed_float3 *rgb [[buffer(0)]], device void *rows [[buffer(1)]],
                   device const Window *noise [[buffer(3)]], constant Window &fixed [[buffer(5)]],
                   constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    Window p = windowParameters(noise, fixed);
    if (textureWindow)
        horizontal<Texture, TextureSum>(rgb, (device Texture *)rows, p, pos);
    else if (features == 1)
        horizontal<Residual, ResidualSum>(rgb, (device Residual *)rows, p, pos);
    else
        horizontal<Moments, FieldSum<Moments, float2>>(rgb, (device Moments *)rows, p, pos);
}
kernel void down(device RGB *dst [[buffer(2)]], device packed_float3 *rgb [[buffer(0)]],
                 device void *rows [[buffer(1)]], device const Window *noise [[buffer(3)]],
                 device const Tables &t [[buffer(4)]], constant Window &fixed [[buffer(5)]], device const Selection *masks [[buffer(6)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += encodeWindow ? uint2(0, origin.y) : origin;
    Window p = windowParameters(noise, fixed);
    if (textureWindow)
        vertical<Texture, TextureSum>(features == 8 ? rgb : dst, rgb, (device Texture *)rows, p, pos, masks, t, origin.x);
    else if (features == 1)
        vertical<Residual, ResidualSum>(dst, rgb, (device Residual *)rows, p, pos, masks, t, origin.x);
    else
        vertical<Moments, FieldSum<Moments, float2>>(dst, rgb, (device Moments *)rows, p, pos, masks, t, origin.x);
}

struct Sharp {
    uint width, height;
    float spacing, fine, broad, boost, amount, suppress, mask;
};
float3 sharpSample(device const float4 *src, uint i) {
    return src[i].xyz;
}
float3 sharpSample(device const RGB *src, uint i) {
    float y = sqrt(max(0.f, light(src[i])));
    return float3(y, y, y * y);
}
template <class T> float3 sharpTap(device const T *src, int i, int last, int stride, float distance) {
    int step = distance < 0 ? -1 : 1;
    int start = clamp(i + int(distance), 0, last);
    float3 a = sharpSample(src, start * stride);
    float f = fract(abs(distance));
    if (f == 0) return a;
    return a + (sharpSample(src, clamp(start + step, 0, last) * stride) - a) * f;
}
template <bool vertical, class T> float3 sharpBlur(device const T *src, uint2 pos, constant Sharp &p) {
    int i = vertical ? pos.y : pos.x, last = (vertical ? p.height : p.width) - 1;
    int stride = vertical ? p.width : 1;
    src += vertical ? pos.x : pos.y * p.width;
    float3 c = sharpSample(src, i * stride);
    float3 inner =
        sharpTap(src, i, last, stride, -p.spacing) + sharpTap(src, i, last, stride, p.spacing);
    float3 outer = sharpTap(src, i, last, stride, -2 * p.spacing)
                   + sharpTap(src, i, last, stride, 2 * p.spacing);
    return float3((inner.x + 2 * c.x) / 4, (outer.yz + inner.yz * 4 + c.yz * 6) / 16);
}
kernel void sharpenRows(device const RGB *src [[buffer(0)]], device float4 *rows [[buffer(1)]],
                        constant Sharp &p [[buffer(5)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    uint i = pos.y * p.width + pos.x;
    rows[i] = float4(sharpBlur<false>(src, pos, p), sharpSample(src, i).x);
}
kernel void sharpenColumns(device const RGB *src [[buffer(0)]], device const float4 *rows [[buffer(1)]],
                           device const Window *windows [[buffer(3)]],
                           device RGB *dst [[buffer(2)]], constant Sharp &p [[buffer(5)]],
                           device const Selection *masks [[buffer(6)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    uint i = pos.y * p.width + pos.x;
    float3 rgb = src[i];
    float root = sqrt(max(0.f, light(rgb)));
    if (root > .038f && root < 1) {
        float3 mean;
        if (features) mean = rows[i].xyz;
        else mean = sharpBlur<true>(rows, pos, p);
        float variance = max(0.f, mean.z - mean.y * mean.y);
        float square = variance * variance;
        float edge = p.mask > 0 ? square / (square + p.mask * p.mask) : 1;
        float contrast = 1 + .65f * variance * (variance - .004f) / (square + .000009f);
        float small = root - mean.x, large = mean.x - mean.y;
        float fine = p.fine, broad = p.broad, boost = p.boost, a = p.amount, suppress = p.suppress;
        if (varies(masks, Sharpness)) {
            float v = clamp(masks[0].values[13] + localChanges(masks, pos, 1u << Sharpness).value[Sharpness], 0.f, 150.f);
            a = v / 50;
            fine *= a;
            broad *= a;
            boost *= pow(a, 2.79f);
            suppress = 41 * a * a;
        }
        float extra = boost * (small - (.067f + .32f * a) * large);
        float change = contrast * (fine * small + broad * large + extra / sqrt(1 + suppress * variance + 300 * extra * extra));
        float fade = saturate(min((root - .038f) / .267f, (1 - root) / .234f));
        float lift = fade * fade * (3 - 2 * fade) * edge * change / sqrt(1 + 41 * change * change);
        // The colour window leaves its final field for the whole-photo noise level.
        float power = 3 * windows[0].extra;
        power *= power;
        float signal = power > 0 ? square / (square + max(1.e-12f, power * power)) : 1.f;
        float room = 0;
        for (int y = max(0, int(pos.y)-1); y <= min(int(pos.y)+1, int(p.height)-1); ++y)
            for (int x = max(0, int(pos.x)-1); x <= min(int(pos.x)+1, int(p.width)-1); ++x) {
                float delta = rows[y*p.width+x].w - root;
                room = max(room, lift < 0 ? -delta : delta);
            }
        float strength = .217f + .058f * clamp(a - .5f, 0.f, .5f) +
            .041f * saturate(a - 1) + .019f * max(0.f, a - 2);
        float soft = .8f + strength * room / (room + .25f * abs(lift) + 1.e-20f);
        float gain = max(0.f, 1 + lift * signal * soft / root);
        rgb *= gain * gain;
    }
    dst[i] = rgb;
}

struct Map {
    uint width, height, step, cols, rows, radius;
    float amount;
    uint x, y;
};
kernel void textureCache(device RGB *band [[buffer(0)]], device RGB *output [[buffer(1)]],
                         device RGB *spill [[buffer(2)]], constant uint4 &p [[buffer(5)]],
                         uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.x + pos.x;
    uint k = p.y * p.x + i;
    device RGB *pixel = k < p.w ? output + k : spill + (k - p.w);
    if (features) band[i] = *pixel;
    else *pixel = band[p.z * p.x + i];
}

// Collect only the diagonal pairs which lie in this band. Texture
// and the surrounds have already run, including their margins.
kernel void collectNoise(device const RGB *src [[buffer(0)]], device RGB *grid [[buffer(1)]],
                         constant uint *p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint2 last = uint2(p[0], p[1]) - 1;
    uint2 q = noiseSample(pos, last);
    if (q.y >= p[3] && q.y < p[4])
        grid[pos.y * 64 + pos.x] = src[(q.y - p[2]) * p[0] + q.x];
}

kernel void measureMap(device const RGB *src [[buffer(0)]], device float3 *dst [[buffer(1)]],
                       constant Map &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    pos += uint2(0, p.y / p.step);
    uint2 origin = pos * p.step, size = min(uint2(p.step), uint2(p.width, p.height) - origin);
    origin.y -= p.x;
    uint step = features == 1 ? max(1u, (size.x + 2) / 4) : p.step;
    float dark = 1, total = 0;
    for (uint y = 0; y < size.y; y += step)
        for (uint x = 0; x < size.x; x += step) {
            uint2 patch = min(uint2(step), size - uint2(x, y));
            float3 sum = 0;
            for (uint j = 0; j < patch.y; ++j)
                for (uint i = 0; i < patch.x; ++i)
                    sum += float3(src[(origin.y + y + j) * p.width + origin.x + x + i]);
            float3 rgb = sum / float(patch.x * patch.y);
            dark = min(dark, low(rgb));
            total += light(rgb) * float(patch.x * patch.y);
        }
    float y = saturate(total / float(size.x * size.y));
    dst[pos.y * p.cols + pos.x] = features == 1 ? float3(sqrt(max(0.f, dark)), sqrt(y), y)
                                               : float3(features == 2 ? sqrt(y) : y, 0, 0);
}
kernel void clarityDetail(device const float3 *src [[buffer(0)]], device float3 *dst [[buffer(1)]],
                          constant Map &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint x = pos.x, i = min(x + 1, p.cols - 1);
    uint y = pos.y * p.cols, j = min(pos.y + 1, p.rows - 1) * p.cols;
    float top = src[y + x].x - src[y + i].x, bottom = src[j + x].x - src[j + i].x;
    float t = (top - bottom) / .032f;
    float weight = 2 * t / (1 + t * t);
    dst[y + x] = float3(src[y + x].x, weight * weight, 0);
}
kernel void erode(device const float3 *src [[buffer(0)]], device float3 *dst [[buffer(1)]],
                  constant Map &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.cols + pos.x, step = features ? p.cols : 1;
    uint x = features ? pos.y : pos.x, size = features ? p.rows : p.cols;
    float dark = src[i].x;
    for (uint k = max(0, int(x) - int(p.radius)); k < min(x + p.radius + 1, size); ++k)
        dark = min(dark, src[i - x * step + k * step].x);
    dst[i] = float3(dark, src[i].yz);
}
// Preserve the running sum order on the small transposed map.
kernel void blurMap(device const float3 *src [[buffer(0)]], device float3 *dst [[buffer(1)]],
                    constant Map &p [[buffer(5)]], uint j [[thread_position_in_grid]]) {
    uint w = features ? p.rows : p.cols, h = features ? p.cols : p.rows, r = p.radius;
    src += j * w;
    float3 sum = src[0] * float(r);
    float factor = 1.f / float(2 * r + 1);
    for (uint i = 0; i < r; ++i)
        sum += src[min(i, w - 1)];
    for (uint i = 0; i < w; ++i) {
        sum += src[min(i + r, w - 1)];
        dst[i * h + j] = sum * factor;
        sum -= src[max(0, int(i) - int(r))];
    }
}
float3 surround(float3 rgb, float3 base, float a) {
    float y = sqrt(max(0.f, light(rgb)));
    if ((features & 3) == 0) {
        if (y <= .06f || y >= 1) return rgb;
        // The host supplies the same unit-bounded softening as export.
        float gain = min(.77f, min(2.65f * (y - .06f), 1.48f * (1 - y)));
        float difference = base.x - y * y;
        float lift = difference / (1 + .85f * max(0.f, difference));
        return relight(rgb, y, a * gain * lift, 1);
    }
    if ((features & 3) == 2) {
        if (y <= 0 || y >= 1) return rgb;
        float diff = y - base.x;
        float t = 4.6f * base.y * diff;
        float gain = t / sqrt(1 + 1.6f * t * t);
        float contrast = 2 * gain * y * (1 - y) / (1 + gain * (2 * y - 1));
        float fade = min(1.f, 8 * min(y, 1 - y));
        float lift = .2f * fade * diff / (1 + 500 * diff * diff);
        return relight(rgb, y, a * (contrast + lift), 1);
    }
    y = min(1.f, y);
    float v = saturate(base.x), m = saturate(base.y);
    float spread = min(sqrt(max(0.f, base.z - m * m)), 2 * max(0.f, m - v));
    float lo = low(rgb), hi = high(rgb);
    float dark = sqrt(saturate(lo)) - y, bright = sqrt(saturate(hi)) - y;
    float contrast = v * (y - v), gap = m - v;
    float density = a > 0 ? .24f - .59f * y + 1.91f * v - 1.15f * contrast - .24f * gap + 1.34f * spread
                                + .42f * (dark + bright) + a * (.22f + 1.66f * v - y)
                          : .92f - 2.1f * y + 2.51f * v + 3.14f * contrast + 1.59f * gap + spread
                                + .95f * (dark + bright) - a * (.14f + .79f * v - .25f * y);
    float chroma = a > 0 ? .1f + .67f * y + 1.3f * v - .7f * (gap + spread) + 1.3f * dark + .35f * bright
                               + a * (.24f * v - .11f)
                         : -.53f + 2 * y + .08f * v + .34f * gap - 1.68f * spread + 1.8f * (dark + bright)
                               - a * (.34f + 3.6f * v);
    float delta = m - y;
    float guide = a > 0 ? y + delta / (1 + 1000 * delta * delta + 60 * spread * spread) : y;
    float square = guide * guide;
    float headroom = a > 0 ? min(1 - square * square * square, 12 * (1 - y)) : 1;
    float clear = max(0.f, gap - spread);
    float damping = a > 0 ? 48 * clear * clear * max(0.f, delta)
                          : 24 * max(0.f, gap - spread + dark + bright) * (bright - dark);
    float ratio = 1 / (guide + (1 - guide) * exp(a * headroom * max(0.f, density) / (1 + damping)));
    float g = light(rgb);
    float target = g <= 0 || g >= 1 ? g : clamp(g * ratio * ratio, min(g, 1e-7f), max(g, .99997f));
    float gain = ratio * exp(a * clamp(chroma, -1.f, 2.5f));
    if (lo < g) gain = min(gain, (target - min(1e-6f, lo)) / (g - lo));
    if (hi > g) gain = min(gain, (max(.99997f, hi) - target) / (hi - g));
    return target + (rgb - g) * gain;
}
// Section guides use the alignment of their own element type.
float3 mapPoint(device const float *base, uint i) {
    if (features == 4) return float3(base[i], 0, 0);
    if (features == 6) return float3(((device const float2 *)base)[i], 0);
    return ((device const float3 *)base)[i];
}
kernel void adjustMap(device RGB *src [[buffer(0)]], device const float *base [[buffer(1)]],
                      device RGB *dst [[buffer(2)]], constant Map &p [[buffer(5)]],
                      device const Selection *masks [[buffer(6)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    float2 point = max(0.f, (float2(pos + uint2(p.x, p.y)) + .5f) / float(p.step) - .5f);
    uint2 a = uint2(point), b = min(a + 1, uint2(p.cols, p.rows) - 1);
    float2 f = point - float2(a);
    float3 top = mapPoint(base, a.y * p.cols + a.x), bottom = mapPoint(base, b.y * p.cols + a.x);
    top += (mapPoint(base, a.y * p.cols + b.x) - top) * f.x;
    bottom += (mapPoint(base, b.y * p.cols + b.x) - bottom) * f.x;
    uint i = pos.y * p.width + pos.x;
    float amount = p.amount;
    const uint effect = features & 3;
    const bool inPlace = features & 8;
    uint key = effect == 1 ? Dehaze : Clarity;
    if (varies(masks, key)) {
        float v = clamp(masks[0].values[key - 1] + localChanges(masks, pos, 1u << key).value[key], -100.f, 100.f) / 100;
        if (effect == 1 ? v == 0 : effect == 2 ? v <= 0 : v >= 0) {
            if (!inPlace) dst[i] = src[i];
            return;
        }
        amount = effect ? v : -1.68f * v / (1 - .68f * v);
    }
    float3 adjusted = surround(src[i], top + (bottom - top) * f.y, amount);
    if (inPlace) src[i] = adjusted;
    else dst[i] = adjusted;
}

struct AxisMask {
    float offset, scale, weight;
};
struct Effects {
    uint width, height;
    AxisMask x, y;
    float protect;
    uint style, darken;
    packed_float2 amplitude[2];
    float taper[2], slope[2];
    packed_float2 dye[2];
    uint stride, start, left, top;
    uint pitch;
};
float square(AxisMask axis, uint position) {
    float v = max(0.f, 1 - (axis.offset - abs(float(position) + .5f - axis.offset)) * axis.scale);
    return v * v * axis.weight;
}
float exposure(float channel) {
    float x = sqrt(saturate(channel));
    return x * (1 - .9326f * x) / (1 + x * (.669f * x - 1.6574f));
}
float fromExposure(float q) {
    float x = (2 * q) / (1 + 1.6574f * q + sqrt(1 + q * (.07097476f * q - .4156f)));
    return x * x;
}
float scaleExposure(float c, float gain) {
    return gain == 1 || c <= 0 ? c : fromExposure(exposure(c) * gain) + max(0.f, c - 1);
}
float3 vignette(float3 rgb, uint2 pos, constant Effects &p, device const Tables &t) {
    float r = 2048 * sqrt(square(p.y, pos.y) + square(p.x, pos.x));
    uint i = min(2047u, uint(r));
    float d = t.density[i] + (r - float(i)) * (t.density[i + 1] - t.density[i]);
    if (d == 0) return rgb;
    if (p.style == 3) return rgb + d * (p.darken ? -rgb : 1 - rgb);
    float peak = high(rgb);
    float protection = p.protect * saturate((exposure(peak) - .8f) * .28f);
    if (p.darken && p.style == 1) {
        float gain = 1 - d * (1 - protection);
        float lo = low(rgb), dark = scaleExposure(lo, gain);
        if (lo == peak) return dark;
        float bright = scaleExposure(peak, gain);
        return select(dark + (bright - dark) * ((rgb - lo) / (peak - lo)), float3(bright), rgb == peak);
    }
    for (uint j = 0; j < 3; ++j) {
        float c = rgb[j];
        if (p.darken) {
            float density = d * (.976f + .035f * saturate(c));
            rgb[j] = scaleExposure(c, max(0.f, 1 - density * (1 - protection)));
        } else {
            float q = exposure(c);
            rgb[j] = fromExposure(q + min(8.f, d) * (1 - .111f * q)) + (c - saturate(c));
        }
    }
    return rgb;
}
struct Falloff {
    uint width, height, left, top;
    float strength, power;
};
kernel void falloff(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                    constant Falloff &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint i = pos.y * size.x + pos.x;
    float w = p.width, h = p.height;
    float2 uv = 2 * float2(pos + uint2(p.left, p.top)) + 1 - float2(w, h);
    float r2 = (uv.x * uv.x + uv.y * uv.y) * (1.f / (w * w + h * h));
    float gain = 1 + p.strength * (p.power == 3 ? r2 * r2 * r2 : pow(r2, p.power));
    if (features) gain = 1 / gain;
    float3 v = src[i];
    dst[i] = float3(scaleExposure(v.r, gain), scaleExposure(v.g, gain), scaleExposure(v.b, gain));
}
// Coarse grain softens the vignette as well as the photograph.
kernel void shade(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                  device const Tables &t [[buffer(4)]], constant Effects &p [[buffer(5)]],
                  uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.width + pos.x;
    dst[i] = vignette(src[i], pos + uint2(p.left, p.top), p, t);
}

struct Geometry {
    uint width, height, cols, rows, source[4], place[2];
    packed_float2 step, size;
    float distortion, inverseRadius;
    RGB inverse[3];
};
float3 bilinear(device const RGB *src, uint2 size, uint2 a, float2 f) {
    uint2 b = min(a + 1, size - 1);
    float3 tl = src[a.y * size.x + a.x], tr = src[a.y * size.x + b.x];
    float3 bl = src[b.y * size.x + a.x], br = src[b.y * size.x + b.x];
    float3 top = tl + (tr - tl) * f.x;
    return top + (bl + (br - bl) * f.x - top) * f.y;
}
struct Tap { packed_uint2 a; packed_float2 f; };
kernel void resample(device const RGB *src [[buffer(0)]], device const Tap *taps [[buffer(1)]],
                     device RGB *dst [[buffer(2)]], constant uint2 &size [[buffer(5)]],
                     uint2 pos [[thread_position_in_grid]], uint2 shape [[threads_per_grid]]) {
    uint i = pos.y * shape.x + pos.x;
    Tap tap = taps[i];
    dst[i] = tap.a.x == 0xffffffffu ? float3(0) : bilinear(src, size, tap.a, tap.f);
}
float3 sampleFrame(device const RGB *src, float2 point, constant Geometry &p) {
    float3 uvw;
    for (uint j = 0; j < 3; ++j)
        uvw[j] = p.inverse[j][0] * point.x + p.inverse[j][1] * point.y + p.inverse[j][2];
    float2 q = uvw.xy / uvw.z;
    float2 size = float2(p.width, p.height);
    if (features & 1) {
        float2 d = q - size * .5f;
        float radius = min(1.f, sqrt(d.x * d.x + d.y * d.y) * p.inverseRadius);
        q += d * (p.distortion * (1 - radius) * (1 - radius) * (1 + 2 * radius));
    }
    q = clamp(q - .5f, float2(0), size - 1);
    uint2 a = uint2(q), corner = uint2(p.source[0], p.source[1]), room = uint2(p.source[2], p.source[3]);
    float2 f = q - float2(a);
    return bilinear(src, room, clamp(a, corner, corner + room - 1) - corner, f);
}
kernel void geometry(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                     constant Geometry &p [[buffer(5)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    float2 size = p.size;
    float2 footprint = p.step;
    uint2 n = uint2(ceil(min(footprint, size) * .5f));
    float2 step = footprint / float2(n);
    float left = float(pos.x + p.place[0]) * footprint.x, top = size.y - float(p.rows - pos.y - p.place[1]) * footprint.y;
    float3 sum = 0;
    for (uint y = 0; y < n.y; ++y)
        for (uint x = 0; x < n.x; ++x) {
            float2 v = float2(left, top) + (float2(x, y) + .5f) * step;
            sum += sampleFrame(src, float2(min(size.x - .5f, v.x), max(.5f, v.y)), p);
        }
    dst[pos.y * p.cols + pos.x] = sum * (1.f / float(n.x * n.y));
}

// Integrate the same two fields as export. Zig supplies exact coverage
// at both ends of each span, including at fractional crop boundaries.
float noise(uint x, uint y, uint seed) {
    uint z = (x * 0x9e3779b9u) ^ (y * 0x85ebca6bu) ^ seed;
    z = (z ^ (z >> 16)) * 0x7feb352du;
    z = (z ^ (z >> 15)) * 0x846ca68bu;
    z ^= z >> 16;
    uint pairs = (z & 0xff00ffu) + ((z >> 8) & 0xff00ffu);
    return (float((pairs & 0xffffu) + (pairs >> 16)) - 510) * .006766f;
}
float2 weight(Span s, uint i, float2 whole) {
    if (i - s.first < 3) return s.left[i - s.first];
    if (s.last - i < 3) return s.right[s.last - i];
    return whole;
}
float grain(Span xs, Span ys, float2 whole, uint seed) {
    float2 total = 0;
    for (uint y = ys.first; y <= ys.last; ++y) {
        float2 row = 0;
        for (uint x = xs.first; x <= xs.last; ++x)
            row += weight(xs, x, whole) * noise(x, y, seed);
        total += row * weight(ys, y, whole);
    }
    return total.x - total.y;
}
struct Grain {
    uint width, left, top, start, layer;
    packed_float2 whole[2];
    uint seeds[2];
};
kernel void grainField(device float2 *field [[buffer(0)]], device const Tables &t [[buffer(4)]],
                       constant Grain &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    float2 v;
    for (uint i = 0; i < 2; ++i)
        v[i] = grain(t.spans[p.layer][pos.x + p.left][i], t.spans[p.layer][pos.y + p.top][i], p.whole[i], p.seeds[i]);
    field[p.start + pos.y * p.width + pos.x] = v;
}
kernel void deliver(device const RGB *src [[buffer(0)]], device ushort4 *dst [[buffer(1)]],
                    texture2d<float, access::write> target [[texture(0), function_constant(canvas)]],
                    device const float2 *field [[buffer(2)]], device const Tables &t [[buffer(4)]],
                    constant Effects &p [[buffer(5)]], constant uint2 &origin [[buffer(7)]], uint2 pos [[thread_position_in_grid]]) {
    pos += origin;
    uint i = pos.y * p.width + pos.x;
    float3 v = src[p.start + pos.y * p.stride + pos.x];
    if (features & 1) v = vignette(v, pos + uint2(p.left, p.top), p, t);
    if (features & 2) {
        float3 root = sqrt(saturate(v)), delta = 0;
        // Two layers of grain, the panel's and the film's, add up before the tails are compressed once.
        for (uint j = 0; j < ((features & 4) ? 2 : 1); ++j) {
            float2 value = field[j * p.width * p.height + i], amount = value * float2(p.amplitude[j]);
            float3 fade = min(1.f, p.taper[j] * min(root, 1 - root));
            float dye = dot(value, float2(p.dye[j]));
            float density = 1 + p.slope[j] * (sqrt(max(0.f, light(v))) - .45f);
            float3 one = amount.x + amount.y + dye * float3(.48f, -.194f, 1.f);
            one *= density * root * (1 + 1.6f * sqrt(root)) * fade;
            delta += one;
        }
        float3 room = max(0.f, select(1 - v, v, delta < 0));
        float3 excess = max(0.f, abs(delta) - .7f * room);
        v += delta - copysign(excess * excess / max(1e-20f, .3f * room + excess), delta);
    }
    if (canvas) target.write(float4(encode(v, t)) / 65535.f, pos);
    else dst[p.pitch ? pos.y * p.pitch + pos.x : i] = encode(v, t);
}

// Files reach sRGB and Display P3 only here. Each channel is clipped.
// D50 ICC primaries, inverse(destination) * working. Both destinations
// use the sRGB transfer curve. Only JPEG puts transparency on white.
kernel void exportRGB(device const ushort4 *src [[buffer(0)]], device uchar4 *dst [[buffer(1)]],
                      constant uint2 &format [[buffer(5)]], uint i [[thread_position_in_grid]]) {
    bool tiff = format.x, displayP3 = format.y;
    float4 pixel = float4(src[i]);
    float3 straight = pixel.rgb / max(1.f, pixel.a);
    float3 v = tiff ? pow(straight, 461.f / 256.f) : fast::powr(straight, float3(461.f / 256.f));
    float3 rgb = saturate(displayP3
        ? float3(dot(v, float3(1.632446525f, -.379689747f, -.252756778f)),
                 dot(v, float3(-.153690285f, 1.166705034f, -.013014749f)),
                 dot(v, float3(.010402231f, -.062835534f, 1.052433303f)))
        : float3(dot(v, float3(2.034108421f, -.727685457f, -.306646278f)),
                 dot(v, float3(-.228782271f, 1.231842840f, -.002904299f)),
                 dot(v, float3(-.008538517f, -.153279664f, 1.161544874f))));
    float3 power = tiff ? pow(rgb, 1.f / 2.4f) : fast::powr(rgb, float3(1.f / 2.4f));
    float3 code = select(12.92f * rgb, 1.055f * power - .055f, rgb > .0031308f);
    if (tiff) reinterpret_cast<device ushort4 *>(dst)[i] = ushort4(ushort3(round(code * pixel.a)), src[i].a);
    else {
        if (pixel.a != 65535.f) code = mix(float3(1), code, pixel.a / 65535.f);
        dst[i] = uchar4(uchar3(round(255 * code)), 255);
    }
}

// The source texture holds sRGB codes in photo order, top row first.
struct PhotoVertex {
    float4 position [[position]];
    float2 uv;
};

vertex PhotoVertex photoVertex(uint index [[vertex_id]]) {
    float2 p = float2((index << 1) & 2, index & 2);
    return {float4(2 * p.x - 1, 1 - 2 * p.y, 0, 1), p};
}

fragment float4 photoFragment(PhotoVertex point [[stage_in]], texture2d<float> photo [[texture(0)]],
                              texture2d<float> detail [[texture(1)]], constant uint &clipping [[buffer(0)]],
                              constant float4 *coords [[buffer(1)]]) {
    constexpr sampler smooth(filter::linear, address::clamp_to_edge);
    constexpr sampler exact(filter::nearest, address::clamp_to_edge);
    float2 pos = coords[0].xy + point.uv * coords[0].zw;
    float2 tile = pos - coords[1].zw;
    float2 uv = pos / coords[1].xy;
    bool native = all(tile >= 0) && all(tile < coords[2].xy);
    float4 pixel;
    if (native) {
        pixel = detail.read(uint2(tile));
        if (coords[2].z < 1) pixel = mix(photo.sample(smooth, uv), pixel, coords[2].z);
    } else {
        pixel = photo.sample(smooth, uv);
        // Fit covers the same photograph, even when the two crops round
        // to different pixel dimensions. Sample both at the same position.
        if (coords[2].x == 0 && coords[2].z < 1) pixel = mix(pixel, detail.sample(smooth, uv), coords[2].z);
    }
    if (clipping) {
        float4 code = pixel;
        if (!native) code = photo.sample(exact, uv);
        if (code.a > 0) {
            if (all(code.rgb == 0)) return float4(0, 0, 1, 1);
            if (any(code.rgb == code.a)) return float4(1, 0, 0, 1);
        }
    }
    return pixel;
}

// Core Image associates alpha after encoding. Interpolate associated light.
inline float4 pictureLight(texture2d<float, access::read> source, uint2 p) {
    float4 code = source.read(p);
    float3 straight = saturate(code.rgb / max(code.a, 1.f / 65535));
    return float4(powr(straight, float3(461.f / 256)) * code.a, code.a);
}

// The bilinear sample grid in geometry.resample, for a neutral Fit frame.
// Keep the centres as fractions until the final weights, so an offset
// near the far edge has the same precision as one in the first column.
kernel void pictureReduce(texture2d<float, access::read> source [[texture(0)]],
                          device ushort4 *out [[buffer(0)]], constant uint4 &size [[buffer(1)]],
                          constant uint2 &origin [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
    uint2 shape = size.xy, dest = size.zw;
    p.y += origin.y;
    uint2 n = (shape + 2 * dest - 1) / (2 * dest), grid = dest * n;
    float4 sum = 0;
    for (uint j = 0; j < n.y; ++j) for (uint i = 0; i < n.x; ++i) {
        uint2 numerator = (2 * (p * n + uint2(i, j)) + 1) * shape - grid;
        uint2 a = numerator / (2 * grid);
        float2 f = float2(numerator - a * (2 * grid)) / float2(2 * grid);
        uint2 b = min(a + 1, shape - 1);
        a.y -= origin.x;
        b.y -= origin.x;
        float4 top = mix(pictureLight(source, a), pictureLight(source, uint2(b.x, a.y)), f.x);
        float4 bottom = mix(pictureLight(source, uint2(a.x, b.y)), pictureLight(source, b), f.x);
        sum += mix(top, bottom, f.y);
    }
    float4 v = sum / float(n.x * n.y);
    float3 straight = v.a > 0 ? saturate(v.rgb / v.a) : float3(0);
    float3 code = round(65535 * powr(straight, float3(256.f / 461)));
    out[p.y * dest.x + p.x] = ushort4(round(float4(code * v.a, 65535 * v.a)));
}

// Count the unmarked sRGB photo. Each group reduces locally before merging
// its bins, even for large patches of clipped pixels.
kernel void photoHistogram(texture2d<float, access::read> photo [[texture(0)]],
                           device atomic_uint *bins [[buffer(0)]],
                           uint index [[thread_position_in_grid]],
                           uint stride [[threads_per_grid]],
                           uint lane [[thread_index_in_threadgroup]]) {
    threadgroup atomic_uint partial[768];
    for (uint c = 0; c < 768; c += 256)
        atomic_store_explicit(&partial[c + lane], 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint w = photo.get_width();
    for (uint i = index; i < w * photo.get_height(); i += stride) {
        uint3 code = uint3(round(photo.read(uint2(i % w, i / w)).rgb * 255.f));
        for (uint c = 0; c < 3; ++c)
            atomic_fetch_add_explicit(&partial[c * 256 + code[c]], 1u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint c = 0; c < 768; c += 256) {
        uint total = atomic_load_explicit(&partial[c + lane], memory_order_relaxed);
        if (total) atomic_fetch_add_explicit(&bins[c + lane], total, memory_order_relaxed);
    }
}

struct Pass {
    uint width, height, x, y, w, h;
    float noise;
    packed_float3 references[17];
    uint id, count;
    float radius, feather, flow;
    uint follow;
    packed_float3 points[17];
};

// A dense patch suppresses single-pixel grain. Tighten the colour
// tolerance in bright areas where a pale edge would otherwise disappear.
float3 patch(device const uchar4 *source, constant Pass &p, uint2 xy) {
    float3 mean = 0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            uint2 q = uint2(clamp(int2(xy) + int2(x,y), int2(0), int2(p.width, p.height) - 1));
            mean += float3(source[q.y * p.width + q.x].rgb);
        }
    }
    mean /= 9.f;
    float3 centre = float3(source[xy.y * p.width + xy.x].rgb);
    // Preserve a step larger than the expected variation in a flat patch.
    float delta = length(centre - mean);
    return mix(mean, centre, smoothstep(32.f + 3.f * p.noise, 60.f + 3.f * p.noise, delta));
}

float match(float3 rgb, float3 reference, float noise) {
    float tolerance = 1.4f - .8f * smoothstep(150.f, 240.f, reference.g);
    float lo = 20.f * tolerance + noise;
    float hi = 60.f * tolerance + noise;
    return 1.f - smoothstep(lo, hi, length(rgb - reference));
}

// Regress the completed colour selection of each dab on the original
// RGB. Do this before feather and the maximum across dabs, so revisiting
// a pixel can never revise a previous fit or change the pressure profile.
struct Guide {
    float3 samples[9];
    float coefficient[9];
    float noise;

    void prepare(device const uchar4 *source, constant Pass &p, uint2 xy) {
        noise = p.noise;
        float3 centre = float3(source[xy.y * p.width + xy.x].rgb);
        float3 sum = 0, xx = 0, crossMoment = 0;
        uint k = 0;
        for (int y = -4; y <= 4; y += 4) {
            for (int x = -4; x <= 4; x += 4) {
                uint2 q = uint2(clamp(int2(xy) + int2(x,y), int2(0), int2(p.width, p.height) - 1));
                float3 c = patch(source, p, q);
                samples[k++] = c;
                sum += c;
                xx += c * c;
                crossMoment += c * c.yzx;
            }
        }
        float3 mean = sum / 9.f;
        float3 v = xx / 9.f - mean * mean + 100.f + noise * noise;
        float3 u = crossMoment / 9.f - mean * mean.yzx;
        float3 a = float3(v.x, u.x, u.z);
        float3 b = float3(u.x, v.y, u.y);
        float3 c = float3(u.z, u.y, v.z);
        float3x3 adj = float3x3(cross(b,c), cross(c,a), cross(a,b));
        float3 target = mix(centre, samples[4], .35f + .6f * smoothstep(1.f, 12.f, noise));
        float3 slope = adj * (target - mean) / dot(a, adj[0]);
        for (uint i = 0; i < 9; ++i)
            coefficient[i] = (1.f + dot(slope, samples[i] - mean)) / 9.f;
    }

    float weight(float3 reference) {
        float w = 0;
        for (uint i = 0; i < 9; ++i)
            w += coefficient[i] * match(samples[i], reference, noise);
        return saturate((w - .01f) / .98f);
    }
};

// tile.xy is the origin, z marks a newly borrowed tile and w the first
// packet. Snapshot the whole tile before clipping to the packet.
kernel void paint(device const uchar4 *source, device ushort *mask, constant Pass &p,
                  device ushort *base, constant uint4 &tile,
                  uint2 extent [[threads_per_grid]],
                  uint2 offset [[thread_position_in_grid]]) {
    uint2 xy = offset + tile.xy;
    uint i = xy.y * p.width + xy.x;
    uint slot = offset.y * extent.x + offset.x;
    if (tile.z) base[slot] = mask[i];
    if (xy.x < p.x || xy.y < p.y || xy.x >= p.x + p.w || xy.y >= p.y + p.h) return;
    float2 pos = float2(xy) + .5f;
    float soft = max(1.f, p.radius * p.feather);
    float outer = p.radius + .5f * max(0.f, 1.f - p.radius * p.feather);
    Guide guide;
    if (p.follow) guide.prepare(source, p, xy);
    float3 a = p.points[0];
    // Include the initial dab and each endpoint even if pressure falls
    // along the next segment or the pen stays at the same position.
    float endpoint = a.z * (1.f - smoothstep(outer - soft, outer, distance(pos, a.xy)));
    float amount = endpoint;
    if (!tile.w) amount = 0;
    else if (p.follow) amount *= guide.weight(p.references[0]);
    for (uint k = 1; k < p.count; k++) {
        float3 b = p.points[k];
        float2 d = b.xy - a.xy;
        float t = saturate(dot(pos - a.xy, d) / max(dot(d,d), 1e-10f));
        float3 centre = mix(a, b, t);
        float dab = centre.z * (1.f - smoothstep(outer - soft, outer, distance(pos, centre.xy)));
        dab = max(dab, endpoint);
        endpoint = b.z * (1.f - smoothstep(outer - soft, outer, distance(pos, b.xy)));
        dab = max(dab, endpoint);
        if (p.follow && dab > amount) dab *= guide.weight(p.references[k]);
        amount = max(amount, dab);
        a = b;
    }
    if (amount <= 0) return;

    ushort next = ushort(round(clamp(float(base[slot]) + 65535.f * p.flow * amount, 0.f, 65535.f)));
    mask[i] = p.flow < 0 ? min(mask[i], next) : max(mask[i], next);
}

// Glow uses linear light after local tone and before colour and curves.
// All entries read the same image. Only glowFinish changes that image.
struct GlowShape { uint width, height, step, cols, rows; };
struct GlowMask { GlowShape shape; float lo, width, gain, narrow, wide, blue; };
struct GlowLevel { uint width, height, offset; };
struct GlowExpand { GlowLevel level; float weight; uint base, last; };
struct GlowTrail { uint width, height, field, lines, stride; float slope, decay; };
struct GlowLayer { uint width, field, target; RGB tint; float crossing; };
struct Diffusion { RGB tint; float amount, lo, width, wide; };
struct GlowMix { GlowShape shape; float pitch[2]; uint origin[2]; float radial; uint count, added; Diffusion diffuse[5]; };

float glowSmooth(float t) {
    float x = saturate(t);
    return x*x*(3-2*x);
}

float glowBrightness(float3 c) {
    return c.g + .26f*(c.r-c.g) + .17f*(c.b-c.g);
}

kernel void glowSource(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                       constant GlowShape &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint2 start = pos*p.step, end = min(start+p.step, uint2(p.width,p.height));
    float3 sum = 0;
    for (uint y = start.y; y < end.y; ++y)
        for (uint x = start.x; x < end.x; ++x)
            sum += float3(src[y*p.width+x]);
    float scale = 1.f/float((end.x-start.x)*(end.y-start.y));
    dst[pos.y*p.cols+pos.x] = clamp(sum*scale, 0.f, 4.f);
}

kernel void glowGate(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                     constant GlowMask &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint w = p.shape.cols, h = p.shape.rows, i = pos.y*w+pos.x;
    float3 c = src[i];
    if (features == 0) {
        dst[i] = c;
        return;
    }
    float clipped = min(1.f,glowBrightness(c));
    float l2 = clipped*clipped, l4 = l2*l2, l9 = l4*l4*clipped, l12 = l4*l4*l4, l24 = l12*l12;
    float3 power = c*(2.2f+7.7f*l9+8.7f*l24*l24*clipped);
    float3 surround = (float3(src[pos.y ? i-w : i])+float3(src[pos.y+1 < h ? i+w : i])
                     + float3(src[pos.x ? i-1 : i])+float3(src[pos.x+1 < w ? i+1 : i]))*.25f;
    float l = glowBrightness(c), nearby = glowBrightness(surround), peak = glowBrightness(power);
    float hot = glowSmooth((peak-1.5f)/9), neighbour = (nearby-l)*(1-hot);
    float spread = l-min(c.r,min(c.g,c.b)), key = l;
    if (features == 1) {
        key = l+.41f*neighbour-(.034f+.25f*p.narrow)*spread+(1-.3f*p.narrow)*hot*(1-l);
        float3 rim = (surround-nearby)+(c-l);
        float3 a = abs(rim);
        float chroma = 5*glowSmooth((l-.52f)/.32f)/(1+8*max(a.r,max(a.g,a.b)));
        float core = glowSmooth((peak-1.5f)/3)*(1-min(1.f,nearby))*(1-p.wide)*(1-p.narrow);
        power = max(0.f,power+(peak*chroma)*rim)*(1+1.4f*core);
    } else if (features == 2) {
        key = l+(.38f+.12f*p.wide)*neighbour+.48f*hot*(1-l)
            -(1-p.wide)*p.blue*1.5f*max(0.f,c.b-c.r)-(.06f+.17f*p.narrow)*spread;
        float blue = glowSmooth((surround.b-surround.g)/.065f);
        power = peak*(1-.75f*p.blue*(1-p.wide)*blue);
    }
    dst[i] = power*(glowSmooth((key-p.lo)/p.width)*p.gain);
}

float3 glowRow(device const RGB *src, uint x, uint last) {
    return (float3(src[x ? x-1 : 0])+float3(src[min(last,x+2)])
           +3*(float3(src[x])+float3(src[min(last,x+1)])))*.125f;
}

// Adjacent levels occupy disjoint ranges. The expansion has its own
// copy so another Spread or Direction can reuse all the reductions.
kernel void glowReduce(device RGB *grid [[buffer(0)]], constant GlowLevel &p [[buffer(5)]],
                       uint2 pos [[thread_position_in_grid]]) {
    uint w = p.width, x = pos.x*2, y = pos.y*2;
    device RGB *src = grid+p.offset;
    float3 a = glowRow(src+(y ? y-1 : 0)*w,x,w-1);
    float3 b = glowRow(src+y*w,x,w-1);
    float3 c = glowRow(src+min(y+1,p.height-1)*w,x,w-1);
    float3 d = glowRow(src+min(y+2,p.height-1)*w,x,w-1);
    src[w*p.height+pos.y*((w+1)/2)+pos.x] = (a+d+3*(b+c))*.125f;
}

float3 glowSample(device const RGB *grid, uint w, uint h, uint2 pos, float2 step) {
    float2 at = max(0.f,(float2(pos)+.5f)/step-.5f);
    uint2 lo = min(uint2(at),uint2(w-1,h-1)), hi = min(lo+1,uint2(w-1,h-1));
    float2 t = at-floor(at);
    float3 a = grid[lo.y*w+lo.x], b = grid[lo.y*w+hi.x];
    float3 c = grid[hi.y*w+lo.x], d = grid[hi.y*w+hi.x];
    float3 top = a+t.x*(b-a), bottom = c+t.x*(d-c);
    return top+t.y*(bottom-top);
}

kernel void glowExpand(device RGB *grid [[buffer(0)]], constant GlowExpand &p [[buffer(5)]],
                       uint2 pos [[thread_position_in_grid]]) {
    uint w = p.level.width, h = p.level.height;
    uint i = p.level.offset+pos.y*w+pos.x;
    float3 value = float3(grid[i])*p.weight;
    if (!p.last) value += glowSample(grid+p.base+p.level.offset+w*h,(w+1)/2,(h+1)/2,pos,float2(2));
    grid[p.base+i] = value;
}

// One recurrence per sheared scanline. Store adjacent lines together
// so a SIMD group always writes consecutive values.
float glowOffset(constant GlowTrail &p, uint x, uint width) {
    return p.slope < 0 ? -p.slope*float(x) : p.slope*float(width-1-x);
}

float3 glowTap(device const RGB *grid, constant GlowTrail &p, uint x, int y) {
    bool vertical = features & 1;
    if (y < 0 || uint(y) >= (vertical ? p.width : p.height)) return 0;
    return grid[p.field+(vertical ? x*p.width+uint(y) : uint(y)*p.width+x)];
}

kernel void glowTrail(device RGB *grid [[buffer(0)]], constant GlowTrail &p [[buffer(5)]],
                      uint j [[thread_position_in_grid]]) {
    uint width = features & 1 ? p.height : p.width;
    bool both = features & 2, backwards = features & 4;
    device RGB *line = grid+p.lines+j;
    float3 sum = 0;
    for (uint k = 0; k < width; ++k) {
        uint x = (both || backwards) ? width-1-k : k;
        float pos = float(j)-glowOffset(p,x,width);
        int y = int(floor(pos));
        float3 a = glowTap(grid,p,x,y), b = glowTap(grid,p,x,y+1);
        float3 v = a+(b-a)*(pos-floor(pos));
        if (both) line[x*p.stride] = sum;
        sum = v+sum*p.decay;
        if (!both) line[x*p.stride] = sum*(1-p.decay);
    }
    if (both) {
        float3 forward = 0;
        for (uint x = 0; x < width; ++x) {
            float3 next = line[x*p.stride];
            forward = sum+p.decay*(forward-next);
            line[x*p.stride] = (forward+sum)*(1-p.decay);
            sum = next;
        }
    }
}

kernel void glowRestore(device RGB *grid [[buffer(0)]], constant GlowTrail &p [[buffer(5)]],
                        uint2 pos [[thread_position_in_grid]]) {
    uint x = features ? pos.y : pos.x;
    uint width = features ? p.height : p.width;
    float y = float(features ? pos.x : pos.y)+glowOffset(p,x,width);
    uint i = p.lines+x*p.stride+uint(y);
    float3 a = grid[i], b = grid[i+1];
    grid[p.field+pos.y*p.width+pos.x] = a+(y-floor(y))*(b-a);
}

kernel void glowAccumulate(device const RGB *grid [[buffer(0)]], device RGB *dst [[buffer(1)]],
                           device const RGB *source [[buffer(2)]], constant GlowLayer &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y*p.width+pos.x;
    float3 v = float3(grid[p.field+i])*float3(p.tint);
    if (p.crossing>0) v *= 1-.75f*p.crossing*(1-glowSmooth(glowBrightness(source[i])/.12f));
    if (features) v += float3(dst[p.target+i]);
    dst[p.target+i] = v;
}

float3 glowScatter(float3 c, float3 light, float radial) {
    float3 z = clamp(light,0.f,3.34f), root = sqrt(c);
    float3 toe = root*(.9f+root*(2.62f+3*c));
    float3 rise = sqrt(toe+z*(1.28f-2.05f*c));
    float3 headroom = 1+c*(.90f*c-1.86f);
    float3 roll = .74f-.32f*c-.03f*root;
    float3 scale = 1+z*(roll+z*(.32f-.52f*c));
    float3 high = saturate((c-.64f)*5);
    float3 change = z*rise*headroom/scale*(1+.82f*radial*high*high*(3-2*high));
    float3 room = 1-c, knee = (.25f*radial)*room;
    float3 excess = max(0.f,change-(room-knee));
    return min(1.f,c+min(change,room-knee)+excess*(knee/(knee+excess+1e-8f)));
}

kernel void glowFinish(device RGB *pixels [[buffer(0)]], device const RGB *fields [[buffer(1)]],
                       constant GlowMix &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint w = p.shape.cols, h = p.shape.rows, j = pos.y*p.shape.width+pos.x;
    float3 original = pixels[j], c = saturate(original);
    uint2 at = pos+uint2(p.origin[0],p.origin[1]);
    float2 pitch = float2(p.pitch[0],p.pitch[1]);
    float3 change = 0;
    for (uint i = 0; i < p.count; ++i) {
        Diffusion d = p.diffuse[i];
        float3 field = glowSample(fields+i*w*h,w,h,at,pitch);
        float y = glowBrightness(c);
        float mask = glowSmooth((y-d.lo)/d.width);
        float3 blur = sqrt(field)*float3(d.tint);
        float3 contrast = (blur-.51f)*2.5f*c*(1-c);
        float3 soft = (blur-sqrt(c))*.94f*sqrt(c)*(1-.46f*c*c*c*c);
        float shadow = glowSmooth((y-.04f)/.16f);
        float3 delta = max(0.f,soft)*(1-shadow)+shadow*(contrast+soft);
        float toe = .16f+.84f*glowSmooth(y/.04f);
        float3 available = c+.01f+.35f*max(0.f,-delta);
        float light = glowBrightness(field);
        float fill = .08f*d.wide*glowSmooth((light-.07f)/.25f)*glowSmooth((light-y)/.17f);
        float3 lift = max(0.f,blur*blur-c)*fill;
        change += delta*c/available*(d.amount*mask*toe)+lift*(d.amount*mask);
    }
    float3 sharp = min(1.f,max(c*.25f,c+change));
    if (features) sharp = glowScatter(sharp,glowSample(fields+p.count*w*h,w,h,at,pitch),p.radial);
    pixels[j] = original+(sharp-c);
}

namespace xtrans {
struct Sensor {
    int width, height, black, white;
    float neutral[3];
    uchar cfa[36];
    float transmission[9];
    uchar2 neighbours[2][36][9];
    uchar2 sites[2][36][8];
    short stroke_filters[7][25];
};

inline int channel(int2 p, constant Sensor &s) {
    return s.cfa[(p.y % 6) * 6 + p.x % 6];
}

inline float value(device const ushort *raw, int i, int c, constant Sensor &s) {
    return float(int(raw[i]) - s.black) / s.neutral[c];
}

// Match xtrans.zig in neutral green units. At a measured red or blue
// site invert the local ratio to update green. Elsewhere fill that colour.
inline float interpolate(device const ushort *raw, device const float *plane,
                         int2 p, int top, int c, float centre, constant Sensor &s, bool repeat = false, device const float *aligned = nullptr) {
    float measured = 0, green = 0, weight = 0, energy = 0;
    bool inverse = channel(p, s) == c;
    if (c == 1) {
        for (int y = max(0, p.y - 3); y <= min(s.height - 1, p.y + 3); ++y) {
            for (int x = max(0, p.x - 3); x <= min(s.width - 1, p.x + 3); ++x) {
                int dx = x - p.x, dy = y - p.y, d = dx * dx + dy * dy;
                if (d == 0 || d > 10 || channel(int2(x, y), s) != c) continue;
                float w = 1.0f / float(d * d);
                measured += w * value(raw, y * s.width + x, c, s);
                weight += w;
            }
        }
        return weight == 0 ? centre : measured / weight;
    }
    int phase = (p.y % 6) * 6 + p.x % 6;
    for (int i = 0; i < 9; ++i) {
        int2 offset = int2(s.neighbours[c / 2][phase][i]) - 3;
        int2 q = p + offset;
        int d = offset.x * offset.x + offset.y * offset.y;
        if (d > 10 || any(q < 0) || q.x >= s.width || q.y >= s.height) continue;
        float w = 1.0f / float(d);
        float v = aligned ? aligned[(q.y - top) * s.width + q.x] : value(raw, q.y * s.width + q.x, c, s);
        float g = plane[(q.y - top) * s.width + q.x];
        measured += w * v;
        green += w * g;
        if (inverse) energy += w * (v - g) * (v - g);
        weight += w;
    }
    if (weight == 0) return centre;
    float base = (inverse ? measured : green) / weight;
    float target = (inverse ? green : measured) / weight;
    float detail = centre - base;
    float lift = float(s.white - s.black) / 64;
    float gain = 1 + (target - base) / (lift + abs(base) + (inverse ? 0.25f * abs(detail) : 0.f));
    float estimate = target + detail * clamp(gain, 0.0f, 2.0f);
    if (!inverse) return estimate;
    float trust = min(1.0f, (abs(target - base) + lift) / (sqrt(energy / weight) + lift));
    float seed = plane[(p.y - top) * s.width + p.x];
    float result = centre + trust * (0.75f * (estimate - centre) + 0.25f * (seed - centre));
    if (!repeat) return result;
    float amount = min(1.f, abs(detail) / (abs(target - base) + lift));
    return seed + amount * (result - seed);
}

// Canonical patch and slope tensor as in xtrans.zig. Opposite phases
// differ by a rotation or an exchange of red and blue.
inline float stroke(device const ushort *raw, device const float *plane,
                    int2 p, int top, int channelAtCentre, float estimate, constant Sensor &s) {
    if (p.x < 3 || p.y < 3 || p.x + 3 >= s.width || p.y + 3 >= s.height) return estimate;
    int down = channel(p + int2(0,1), s) != 1 ? s.width : channel(p - int2(0,1), s) != 1 ? -s.width :
               channel(p + int2(1,0), s) != 1 ? 1 : -1;
    int across = down == s.width ? 1 : down == -s.width ? -1 : down == 1 ? -s.width : s.width;
    int centre = p.y * s.width + p.x;
    float range = float(s.white - s.black);
    float low = estimate, greenLow = range;
    float3 diff = 0, peak = 0;
    constexpr int tile[] = {0,1,1,2,1,1, 2,1,1,0,1,1, 1,0,2,1,2,0,
                            2,1,1,0,1,1, 0,1,1,2,1,1, 1,2,0,1,0,2};
    #pragma unroll
    for (int j = 0; j < 7; ++j) {
        #pragma unroll
        for (int i = 0; i < 7; ++i) {
            int index = centre + (j - 3) * down + (i - 3) * across;
            int site = tile[j % 6 * 6 + i % 6];
            int c = site == 1 ? 1 : site == 0 ? channelAtCentre : 2 - channelAtCentre;
            float v = value(raw, index, c, s);
            if (c == 1) greenLow = min(greenLow, v);
            else diff[site] += plane[index - top * s.width] - v;
            low = min(low, v);
            peak[site] = max(peak[site], v);
        }
    }
    float margin = .015f * range + .25f * (peak.y - greenLow);
    estimate = clamp(estimate, greenLow - margin, peak.y + margin);
    float high = max(peak.x, max(peak.y, peak.z));
    float spread = high - min(peak.x, min(peak.y, peak.z));
    float chroma = min(spread, max(abs(diff.x) / 12, abs(diff.z) / 11));
    float colourWeight = saturate((chroma / (high - low + .02f * range) - .01f) * 20);
    if (colourWeight == 0) return estimate;
    float xx = 0, xy = 0, yy = 0;
    constexpr int blocks[] = {1, 4, 22, 25, 9, 30};
    #pragma unroll
    for (int j = 0; j < 6; ++j) {
        int k = blocks[j], d = j < 4 ? 1 : 2;
        int corner = centre + (k / 7 - 3) * down + (k % 7 - 3) * across;
        float u = (value(raw, corner + d * (down + across), 1, s) - value(raw, corner, 1, s)) / d;
        float v = (value(raw, corner + d * across, 1, s) - value(raw, corner + d * down, 1, s)) / d;
        float dx = u + v, dy = u - v;
        xx += dx * dx;
        xy += dx * dy;
        yy += dy * dy;
    }
    float a = xx - yy, b = 2 * xy;
    float coherence = sqrt(a * a + b * b) / (.001f * range * range + xx + yy);
    float weight = colourWeight * saturate((coherence - .38f) * 2.25f);
    if (weight == 0) return estimate;
    float angle = min(6.f, atan2(abs(b), a) * (6.f / M_PI_F));
    int bin = min(5, int(angle));
    float u = 0, v = 0;
    #pragma unroll
    for (int j = 0; j < 5; ++j) {
        #pragma unroll
        for (int i = 0; i < 5; ++i) {
            int site = tile[(j + 1) * 6 + (i + 1)];
            int c = site == 1 ? 1 : site == 0 ? channelAtCentre : 2 - channelAtCentre;
            float sample = value(raw, centre + (j - 2) * down + (i - 2) * (b < 0 ? -across : across), c, s);
            u += sample * s.stroke_filters[bin][j * 5 + i];
            v += sample * s.stroke_filters[bin + 1][j * 5 + i];
        }
    }
    float prediction = (u + (v - u) * (angle - bin)) / 8192;
    return clamp(estimate + weight * (prediction - estimate), greenLow - margin, peak.y + margin);
}

struct Axes {
    float4 difference, change;
};

inline Axes candidates(device const ushort *raw, int2 p, float sample, constant Sensor &s, thread float &local) {
    Axes result;
    bool complete = true;
    const int2 axes[] = {int2(1, 0), int2(0, 1), int2(1, 1), int2(1, -1)};
    float sum = 0, weight = 0;
    for (int axis = 0; axis < 4; ++axis) {
        float2 g = 0, dist = 0;
        for (int side = 0; side < 2; ++side) {
            for (int r = 1; r <= 2; ++r) {
                int2 q = p + axes[axis] * (side ? r : -r);
                if (any(q < 0) || q.x >= s.width || q.y >= s.height) break;
                if (channel(q, s) != 1) continue;
                g[side] = value(raw, q.y * s.width + q.x, 1, s);
                dist[side] = r;
                break;
            }
        }
        if (any(dist == 0)) {
            complete = false;
            continue;
        }
        float span = dist.x + dist.y;
        float estimate = (g.x * dist.y + g.y * dist.x) / span;
        result.difference[axis] = estimate - sample;
        result.change[axis] = abs(g.x - g.y);
        float cost = float(s.white - s.black) / 512 * span + result.change[axis];
        float w = 1.0f / (cost * cost);
        sum += w * estimate;
        weight += w;
    }
    local = weight > 0 ? sum / weight : interpolate(raw, nullptr, p, 0, 1, 0, s);
    if (!complete) return {float4(local - sample), float4(0)};
    return result;
}
}

// Match Frame.aligned. Tap q is displaced from the green grid by shift,
// so compare its colour with bilinear green at q - shift.
kernel void xtransAlign(device const ushort *raw [[buffer(0)]], device const float *green [[buffer(3)]],
                        constant xtrans::Sensor &s [[buffer(4)]], constant int2 &origin [[buffer(5)]],
                        device float *aligned [[buffer(6)]], constant float *lens [[buffer(7)]],
                        uint2 pos [[thread_position_in_grid]]) {
    int2 p = int2(pos) + int2(0, origin.x), size = int2(s.width, s.height);
    int c = xtrans::channel(p, s), index = p.y * s.width + p.x;
    int dest = index - origin.y * s.width;
    aligned[dest] = xtrans::value(raw, index, c, s);
    if (c == 1) return;
    float2 d = float2(p) - 0.5f * float2(size - 1);
    float t = max(1.0f, 32 * dot(d, d) / dot(float2(size), float2(size))) - 1;
    int i = int(t) + (c / 2) * 9;
    float delta = mix(lens[i], lens[i + 1], fract(t));
    if (delta == 0) return;
    float2 shift = d * delta;
    int2 start = p + int2(floor(shift)) - 2;
    int2 phase = (start % 6 + 6) % 6;
    float2 f = 1 - fract(shift);
    float3 sum = 0, close = 0;
    for (int j = 0; j < 8; ++j) {
        int2 tap = int2(s.sites[c / 2][phase.y * 6 + phase.x][j]);
        int2 q = start + tap;
        if (any(q < 0) || any(q >= size)) continue;
        int2 base = p + tap - 3;
        int2 a = clamp(base, 0, size - 1), b = clamp(base + 1, 0, size - 1);
        int y0 = (a.y - origin.y) * s.width, y1 = (b.y - origin.y) * s.width;
        float g0 = mix(green[y0 + a.x], green[y0 + b.x], f.x);
        float g1 = mix(green[y1 + a.x], green[y1 + b.x], f.x);
        float3 values = float3(xtrans::value(raw, q.y * s.width + q.x, c, s), max(0.f, mix(g0, g1, f.y)), 1);
        float2 r = float2(tap) - 3 + f;
        float rr = dot(r, r);
        sum += values * (1.f / (1.f + .4f * rr));
        close += values * (exp(-.45f * rr) / (rr + .0001f));
    }
    if (sum.z == 0) return;
    float range = float(s.white - s.black);
    float2 mean = sum.xy / sum.z;
    float keep = saturate((abs(mean.x - mean.y) - .08f * range) / (.1f * range));
    mean = mix(mean, close.xy / close.z, keep);
    float lift = .02f * range;
    float corrected = (mean.x + lift) * (max(green[dest], 0.f) + lift) / (mean.y + lift) - lift;
    aligned[dest] = clamp(corrected, 0.f, range / s.neutral[c]);
}

kernel void xtransAxes(device const ushort *raw [[buffer(0)]], device float *seed [[buffer(2)]],
                       device xtrans::Axes *axes [[buffer(6)]], constant xtrans::Sensor &s [[buffer(4)]],
                       constant int2 &origin [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    int2 p = int2(pos) + int2(0, origin.x);
    int c = xtrans::channel(p, s), i = pos.y * s.width + pos.x;
    float v = xtrans::value(raw, p.y * s.width + p.x, c, s);
    float local = v;
    if (c != 1) axes[i] = xtrans::candidates(raw, p, v, s, local);
    seed[i] = local;
}

// Combine the four directions before the usual green refinements.
// Only compare red with red and blue with blue in the surrounding patch.
kernel void xtransSeed(device const ushort *raw [[buffer(0)]], device float *seed [[buffer(2)]],
                       device const xtrans::Axes *axes [[buffer(6)]], constant xtrans::Sensor &s [[buffer(4)]],
                       constant int2 &origin [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    int2 p = int2(pos) + int2(0, origin.x);
    int c = xtrans::channel(p, s);
    if (c == 1 || any(p < 5) || p.x + 5 >= s.width || p.y + 5 >= s.height) return;
    int i = (p.y - origin.y) * s.width + p.x;
    xtrans::Axes centre = axes[i];
    float4 loss = 0;
    for (int y = -3; y <= 3; ++y) {
        for (int x = -3; x <= 3; ++x) {
            if (xtrans::channel(p + int2(x, y), s) != c) continue;
            xtrans::Axes a = axes[i + y * s.width + x];
            loss += abs(a.difference - centre.difference) + a.change;
        }
    }
    float4 cost = loss + 2.0f * centre.change + float(s.white - s.black) / 64;
    float4 weights = 1.0f / (cost * cost * cost * cost);
    float v = xtrans::value(raw, p.y * s.width + p.x, c, s);
    seed[i] = dot(weights, centre.difference + v) / dot(weights, float4(1));
}

kernel void xtransGreen(device const ushort *raw [[buffer(0)]], device const float *seed [[buffer(2)]],
                        device float *green [[buffer(3)]], constant xtrans::Sensor &s [[buffer(4)]],
                        constant int4 &origin [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    int2 p = int2(pos) + int2(0, origin.x);
    int c = xtrans::channel(p, s), i = (p.y - origin.y) * s.width + p.x;
    float g = seed[i];
    if (c != 1) {
        float sample = xtrans::value(raw, p.y * s.width + p.x, c, s);
        g = xtrans::interpolate(raw, seed, p, origin.y, c, sample, s, origin.z != 0);
        if (origin.w) g = xtrans::stroke(raw, seed, p, origin.y, c, g, s);
    }
    green[i] = g;
}

kernel void xtransColour(device const ushort *raw [[buffer(0)]], device ushort *rgb [[buffer(1)]],
                         device const float *green [[buffer(3)]], constant xtrans::Sensor &s [[buffer(4)]],
                         constant int4 &origin [[buffer(5)]], device const float *samples [[buffer(6)]],
                         uint2 pos [[thread_position_in_grid]]) {
    int2 p = int2(pos) + int2(0, origin.x);
    int measured = xtrans::channel(p, s), i = p.y * s.width + p.x;
    int local = i - origin.y * s.width;
    device const float *aligned = origin.z ? samples : nullptr;
    float g = green[local];
    float scale = 65535.0f / float(s.white - s.black);
    if (s.transmission[0] != 0) {
        float2 size = float2(s.width, s.height);
        float2 d = 2 * float2(p) + 1 - size;
        float t = 8 * dot(d, d) / dot(size, size);
        int j = int(t);
        scale /= mix(s.transmission[j], s.transmission[j + 1], fract(t));
    }
    for (int c = 0; c < 3; ++c) {
        float v = c == 1 ? g : c == measured ? (aligned ? aligned[local] : xtrans::value(raw, i, c, s)) :
            xtrans::interpolate(raw, green, p, origin.y, c, g, s, false, aligned);
        rgb[3 * i + c] = ushort(round(clamp(v * s.neutral[c] * scale, 0.0f, 65535.0f)));
    }
}

// RGGB after each decoder has aligned the four phases. Keep the measured
// channel at full precision. A separate green plane lets all colour sites
// read only finished neighbours, including across threadgroup boundaries.
namespace bayer {
struct Sensor {
    int width, height, black, white;
    float red, blue, iso, strength, chroma;
    uint shared, low, knee;
    int top;
    float shot, readNoise, weight;
    int nearClip;
};

inline int sample(device const Sample *raw, int i, constant Sensor &s) { return open(raw[i], s.knee); }

inline int mirror(int i, int count) {
    if (count == 2) return i & 1;
    return count - 1 - abs(abs(i) - (count - 1));
}

inline int scaled(int value, constant Sensor &s) {
    int span = 16 * (s.white - s.black);
    int a = clamp(value - 16 * s.black, 0, 16 * (s.top - s.black));
    // Round the rational value exactly, even for a full 16-bit sensor.
    // The estimate is at most one code out. Only the difference needs
    // to fit in a signed word, so the products can wrap together.
    int q = int(float(a) * (65535.f / float(span)) + 0.5f);
    int r = int(uint(a) * 65535u + uint(span / 2) - uint(q) * uint(span));
    return min(brightest(s.knee), q + int(r >= span) - int(r < 0));
}

inline int quant(float v, int most) { return int(round(clamp(v, 0.f, float(most)))); }
inline int fade(int a, int b, int w) { return (a * (1024 - w) + b * w + 512) >> 10; }

inline int additive(int c, int4 h, int4 v, float n, bool interior, constant Sensor &s, float gain = 0) {
    int hg = h.x + h.y, vg = v.x + v.y;
    int h2 = 2 * c - h.z - h.w, v2 = 2 * c - v.z - v.w;
    int base = 4 * (hg + vg) + 2 * (h2 + v2) + int(round(gain * (h2 + v2)));
    if (!interior || c == s.top) return scaled(base, s);
    float a = abs(h.x - h.y), b = abs(v.x - v.y);
    float dh = a * n + abs(h2), dv = b * n + abs(v2);
    float noise = sqrt(4 + float(max(0, hg + vg - 4 * s.black)) * n * n + float(max(0, 8 * (c - s.black) - h2 - v2)));
    float excess = abs(dh - dv) - 3 * noise;
    if (excess <= 0) return scaled(base, s);
    float weight = excess / (dh + dv);
    float contrast = min(1.f, (dh < dv ? b : a) / max(1, (dh < dv ? vg : hg) - 2 * s.black));
    float directional = 8 * (dh < dv ? hg : vg) + 2 * (1 + contrast) * (dh < dv ? h2 : v2) / n;
    float value = (1 - weight) * base + weight * directional;
    return scaled(int(round(clamp(value, 0.f, float(16 * s.top)))), s);
}

inline float lift(int x, constant Sensor &s) { return float(max(0, x - s.black) + 192); }

inline float2 estimate(device const Sample *raw, int i, int step, float n, constant Sensor &s) {
    float offset = 192 * (n - 1) * s.strength;
    float centre = lift(sample(raw, i, s), s) + offset;
    float gl = lift(sample(raw, i-step, s), s), gr = lift(sample(raw, i+step, s), s);
    float cl = lift(sample(raw, i-2*step, s), s) + offset, cr = lift(sample(raw, i+2*step, s), s) + offset;
    float green = sqrt(gl * gr), colour = sqrt(cl * cr), delta = centre - colour;
    float signal = green - 192, threshold = s.iso / 4;
    float w = s.iso > 0 ? signal * signal / (signal * signal + threshold * threshold) : 0;
    float q = (n + s.strength * ((1 + 2 * w) / 3) * (1 - n)) / 2 * (1 - s.chroma / 8);
    float gain = 1 + q * delta / (colour + 0.5f * (1 - q) * delta);
    float slope = 2 * (gl - gr) / (gl + gr), mismatch = slope - 2 * (cl - cr) / (cl + cr);
    float bend = 4 * delta / (centre + colour);
    return float2(green * gain, abs(slope) + max(abs(mismatch), abs(bend)));
}

inline float4 direction(device const Sample *raw, int i, int y, constant Sensor &s) {
    float n = y & 1 ? s.blue : (s.low ? max(0.5f, s.red) : s.red);
    float2 a = estimate(raw, i, 1, n, s), b = estimate(raw, i, s.width, n, s);
    float floorWeight = max(0.f, 0.375f - max(a.y, b.y));
    float h = max(floorWeight, b.y), v = max(floorWeight, a.y);
    return float4(a.x, b.x, h*h, v*v);
}

struct Band { int row, green, vote; };

inline int voteIndex(int x, int y, constant Sensor &s) { return y * ((s.width + 1) / 2) + x / 2; }
inline int margin(int x, int y, constant Sensor &s) { return min(min(x, y), min(s.width-1-x, s.height-1-y)); }

// See Green.pull in bayer.zig. Two of the four diagonal greens are
// already in the vertical pair of the red or blue site beside this one.
inline int measuredGreen(device const Sample *raw, int x, int y, int2 vertical, constant Sensor &s) {
    int i = y * s.width + x;
    int c = sample(raw, i, s), g = scaled(16 * c, s);
    if (s.weight == 0 || c >= s.nearClip || margin(x, y, s) < 1) return g;
    int other = i + (x & 1 ? 1 : -1);
    int4 v(vertical, sample(raw, other - s.width, s), sample(raw, other + s.width, s));
    if (any(v >= s.nearClip)) return g;
    float4 d = float4(v - c);
    float4 variance = 2 * s.readNoise + s.shot * float4(max(int4(0), v + c - 2 * s.black));
    float4 weights = saturate((25 - d * d / variance) / 9);
    float base = c < s.black ? float(c - s.black) * 65535 / (s.white - s.black) : float(g);
    return quant(base + s.weight * dot(d, weights), 65535);
}
}

kernel void bayerVotes(device const Sample *raw [[buffer(0)]], device float *votes [[buffer(3)]],
                       constant bayer::Sensor &s [[buffer(4)]], constant bayer::Band &band [[buffer(5)]],
                       uint2 pos [[thread_position_in_grid]]) {
    int y = pos.y + band.row, x = 2 * pos.x + (y & 1);
    if (bayer::margin(x, y, s) < 2) return;
    float4 d = bayer::direction(raw, y * s.width + x, y, s);
    votes[bayer::voteIndex(x, pos.y, s)] = d.z / (d.z + d.w);
}

kernel void bayerGreen(device const Sample *raw [[buffer(0)]], device Sample *green [[buffer(2)]],
                       device const float *votes [[buffer(3)]], constant bayer::Sensor &s [[buffer(4)]],
                       constant bayer::Band &band [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    using namespace bayer;
    // Each thread fills a measured green and its red or blue neighbour.
    int y = pos.y + band.row, x = 2 * pos.x + (y & 1);
    int i = y * s.width + x, adjacent = y * s.width + (x ^ 1);
    const int base = band.green * s.width;
    if (x >= s.width) {
        green[adjacent - base] = close(scaled(16 * sample(raw, adjacent, s), s), s.knee);
        return;
    }
    int c = sample(raw, i, s), measured = scaled(16 * c, s), most = brightest(s.knee);
    int4 h, v;
    for (int j = 0; j < 4; ++j) {
        int offset = (j & 1 ? 1 : -1) * (1 + j / 2);
        h[j] = sample(raw, y * s.width + mirror(x + offset, s.width), s);
        v[j] = sample(raw, mirror(y + offset, s.height) * s.width + x, s);
    }
    if ((x ^ 1) < s.width) green[adjacent - base] = close(measuredGreen(raw, x ^ 1, y, v.xy, s), s.knee);
    if (h.x + h.y + v.x + v.y == 4 * s.top) { green[i - base] = close(most, s.knee); return; }
    int edge = margin(x, y, s);
    float n = y & 1 ? s.blue : s.red;
    if (features == 0 || edge < 2 || c == s.top) {
        green[i - base] = close(additive(c, h, v, n, edge >= 2, s), s.knee);
        return;
    }
    float4 d = direction(raw, i, y, s);
    float dir = (d.x * d.z + d.y * d.w) / (d.z + d.w);
    if (s.shared && edge >= 4) {
        int pitch = (s.width + 1) / 2, j = voteIndex(x, y - band.vote, s), k = voteIndex(x - 1, y - band.vote, s);
        float diag = votes[k-pitch] + votes[k-pitch+1] + votes[k+pitch] + votes[k+pitch+1];
        float axis = votes[j-2*pitch] + votes[j+2*pitch] + votes[j-1] + votes[j+1];
        float corners = votes[j-2*pitch-1] + votes[j-2*pitch+1] + votes[j+2*pitch-1] + votes[j+2*pitch+1];
        float share = (20 * votes[j] + 8 * diag + 2 * axis + corners) / 64;
        dir = d.x * share + d.y * (1 - share);
    }
    float value = dir + 0.875f * s.strength * (0.5f * (d.x + d.y) - dir);
    int code = scaled(int(round(clamp(16 * (value + s.black - 192), 0.f, float(16 * s.top)))), s);
    int original = code;
    if (code < 1024) code = fade(additive(c, h, v, n, true, s), code, code);
    if (measured > most - 1024) code = fade(additive(c, h, v, n, false, s), code, most - measured);
    if (features >= 2) {
        float gradient = max(abs(h.x - h.y), abs(v.x - v.y));
        float signal = max(1, h.x + h.y + v.x + v.y - 4 * s.black);
        float energy = gradient * gradient;
        int weight = int(round(1024 * energy / (energy + 16 * signal)));
        float red = 4 * max(0, c - s.black), expected = signal * n;
        int dist = min(1024, min(min(measured, most - measured), min(original, most - original)));
        float gain = features == 3 && !(y & 1) ? (1/n - 2) * min(red, expected) / max(red, expected) * (dist / 1024.f) : 0;
        code = fade(additive(c, h, v, n, true, s, gain), code, weight);
    }
    green[i - base] = close(code, s.knee);
}

namespace bayer {
struct Site { int g, c, below; };

inline Site site(device const Sample *raw, device const Sample *green, int x, int y, int base, constant Sensor &s) {
    int i = mirror(y, s.height) * s.width + mirror(x, s.width);
    int code = sample(raw, i, s);
    return {open(green[i - base], s.knee), scaled(16 * code, s), max(0, s.black - code)};
}

inline float correction(Site a, Site b, int g, float n, float scale, int most) {
    if ((a.g < b.g) != (a.c < b.c) || min(min(a.g, b.g), min(a.c, b.c)) == 0 ||
        max(max(a.g, b.g), max(a.c, b.c)) >= most || g < min(a.g, b.g) || g > max(a.g, b.g)) return 0;
    float dg = b.g - a.g, dc = b.c - a.c;
    float strength = min(abs(dg) / sqrt(16 + (a.g + b.g) * scale), abs(dc) / sqrt(16 + (a.c + b.c) * scale));
    if (strength <= 3) return 0;
    return (1 - 3 / strength) * (dc / dg - n) * (g - (a.g + b.g) * 0.5f);
}

inline float sumPair(Site a, Site b, int g, float n) {
    return (a.c + n * (g - a.g)) + (b.c + n * (g - b.g));
}

inline int pairCode(Site a, Site b, int g, float n, float strength, bool relative, float scale, int most) {
    float s = a.g + b.g, m = a.c + b.c, d = g - s / 2;
    float base = sumPair(a, b, g, n) * 0.5f + correction(a, b, g, n, scale, most);
    if (!relative) return quant(base, most);
    if (strength > 0 && (!a.c || !b.c)) return quant(base - strength * (a.below + b.below) * (scale / 2), most);
    int lo = min(g, min(min(a.g, b.g), min(a.c, b.c)));
    if (!lo || abs(d) * 4 >= s) return quant(base, most);
    int hi = most - max(g, max(max(a.g, b.g), max(a.c, b.c)));
    float support = min(1.f, min(lo, hi) / 1024.f) * min(1.f, 4 - 16 * abs(d) / s);
    float ratio = m / 2 + d * ((m + 2048 * n) / (s + 2048));
    return quant(base + support * (ratio - base), most);
}

inline int diagonalCode(Site a, Site b, Site c, Site d, int g, int m, float n, float strength, bool relative, float scale, int most) {
    float avg = (sumPair(a, b, g, n) + sumPair(c, d, g, n)) * 0.25f;
    if (!relative) {
        if (m >= most) return quant(avg, most);
        float ja = abs((a.c - b.c) - n * (a.g - b.g)), jb = abs((c.c - d.c) - n * (c.g - d.g));
        float noise = sqrt(16 + (a.c + b.c + c.c + d.c) * scale * (1 + n) / 2);
        float wa = noise + max(0.f, jb - 3 * noise), wb = noise + max(0.f, ja - 3 * noise);
        float ca = correction(a, b, g, n, scale, most), cb = correction(c, d, g, n, scale, most);
        if (wa != wb) return quant((wa * (sumPair(a, b, g, n) / 2 + ca) + wb * (sumPair(c, d, g, n) / 2 + cb)) / (wa + wb), most);
        return quant(avg + (ca + cb) / 2, most);
    }
    float ac = pairCode(a, b, g, n, strength, true, scale, most), bc = pairCode(c, d, g, n, strength, true, scale, most);
    float ga = abs(a.g - b.g), gb = abs(c.g - d.g), t = g / 8.f + 256;
    float mean = (ac + bc) / 2, weighted = (ac * (gb + t) + bc * (ga + t)) / (ga + gb + 2 * t);
    int code = quant(weighted + strength * (mean - weighted), most);
    return m > most - 1024 ? fade(quant(avg, most), code, most - m) : code;
}
}

kernel void bayerColour(device const Sample *raw [[buffer(0)]], device Stored *rgb [[buffer(1)]],
                        device const Sample *green [[buffer(2)]], constant bayer::Sensor &s [[buffer(4)]],
                        constant bayer::Band &band [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    using namespace bayer;
    int x = 4 * pos.x, y = pos.y + band.row, odd = y & 1, row = 2 * odd;
    const int base = band.green * s.width;
    float n = row ? s.blue : s.red, other = row ? s.red : s.blue;
    float scale = 65535.f / (s.white - s.black);
    int most = brightest(s.knee);

    // Two Bayer pairs share the middle column of each row. On blue rows
    // green comes first, so the centre row starts one site to the left.
    Site centre[3], above[3], below[3];
    #pragma unroll
    for (int k = 0; k < 3; ++k) {
        int column = x + 2 * k;
        // Only the first missing column can be needed as a mirror sample.
        int side = min(column + odd - 1, s.width);
        centre[k] = site(raw, green, min(column - odd, s.width), y, base, s);
        above[k] = site(raw, green, side, y - 1, base, s);
        below[k] = site(raw, green, side, y + 1, base, s);
    }

    #pragma unroll
    for (int k = 0; k < 2; ++k) {
        int colourX = x + 2 * k + odd, greenX = x + 2 * k + 1 - odd;
        if (colourX < s.width) {
            Site c = centre[k + odd];
            bool relative = features != 0 && margin(colourX, y, s) >= 2;
            int3 pixel;
            pixel.y = c.g;
            pixel[row] = c.c;
            pixel[2-row] = diagonalCode(above[k], below[k+1], above[k+1], below[k],
                                         c.g, c.c, other, s.chroma, relative, scale, most);
            rgb[y * s.width + colourX] = close(pixel, s.knee);
        }
        if (greenX < s.width) {
            int i = y * s.width + greenX, g = open(green[i - base], s.knee), side = k + 1 - odd;
            bool relative = features != 0 && margin(greenX, y, s) >= 2;
            int3 pixel;
            pixel.y = g;
            pixel[row] = pairCode(centre[k], centre[k+1], g, n, s.chroma, relative, scale, most);
            pixel[2-row] = pairCode(above[side], below[side], g, other, s.chroma, relative, scale, most);
            rgb[i] = close(pixel, s.knee);
        }
    }
}

struct Rectilinear {
    int width, height, stride, first, left, top;
    float cx, cy, invRadiusSq;
    uint rotated, knee, turnLeft;
    float coefficients[3][4];
    float weights[33][4];
};

// Evaluate the displacement from identity before adding integer pixel
// coordinates. Adding early would lose low phase bits near the far edges.
kernel void cameraCrop(device const Stored *source [[buffer(0)]], device Stored *target [[buffer(1)]],
                       constant Rectilinear &p [[buffer(2)]], device atomic_uint *invalid [[buffer(3)]],
                       uint2 pos [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    int x = pos.x + p.left, y = pos.y + p.top;
    float dx = x - p.cx, dy = y - p.cy, r = (dx * dx + dy * dy) * p.invRadiusSq;
    Stored rgb;
    for (int c = 0; c < 3; ++c) {
        constant float *k = p.coefficients[c];
        if (all(float4(k[0], k[1], k[2], k[3]) == 0)) {
            rgb.c[c] = source[p.first + y * p.stride + x].c[c];
            continue;
        }
        float delta = k[0] + r * (k[1] + r * (k[2] + r * k[3]));
        float u = dx * delta, v = dy * delta;
        if (!(delta > -1 && u >= 1 - x && u < p.width - 2 - x && v >= 1 - y && v < p.height - 2 - y)) {
            atomic_store_explicit(invalid, 1u, memory_order_relaxed);
            return;
        }
        int a = int(floor(u * 32)), b = int(floor(v * 32));
        int first = p.first + (y + (b >> 5) - 1) * p.stride + x + (a >> 5) - 1;
        int phase = p.rotated ? int(ceil(v * 32)) - (b & ~31) : b & 31;
        constant float *wx = p.weights[a & 31], *wy = p.weights[phase];
        float value = 0;
        for (int j = 0; j < 4; ++j) {
            float line = 0;
            for (int i = 0; i < 4; ++i)
                line += wx[i] * open(source[first + j * p.stride + i].c[c], p.knee);
            value += line * wy[j];
        }
        rgb.c[c] = close(int(rint(clamp(value, 0.f, float(brightest(p.knee))))), p.knee);
    }
    const uint index = p.turnLeft ? (size.x - 1 - pos.x) * size.y + pos.y : pos.y * size.x + pos.x;
    target[index] = rgb;
}

// Keep in step with bayer_colour.zig.
struct BayerRatios { packed_float3 weights; float shot, read, red, blue; uint knee; };

// A 5×5 window moves down one row at a time. The two sums are exact
// in float, even for a full row of white samples.
struct BayerRow {
    float3 centre, inner, wide;
    float left, middle, right, farLeft, farRight;
};

inline BayerRow bayerRow(device const Stored *src, int i, int x, int w, constant BayerRatios &s) {
    float3 a = float3(open(src[i - min(2, x)], s.knee));
    float3 b = float3(open(src[i - 1], s.knee));
    float3 c = float3(open(src[i], s.knee));
    float3 d = float3(open(src[i + 1], s.knee));
    float3 e = float3(open(src[i + min(2, w - x - 1)], s.knee));
    float3 luma = s.weights;
    float3 sum = b + c + d;
    return { c, sum, (a + e) + 2 * sum, dot(b, luma), dot(c, luma), dot(d, luma), dot(a, luma), dot(e, luma) };
}

inline float reversal(float a, float b, float y, float c, float e) {
    return max((b - y) * (c - y), max((a - b) * (y - b), (e - c) * (y - c)));
}

inline float3 bayerEstimate(BayerRow a, BayerRow b, BayerRow c, BayerRow d, BayerRow e,
                             bool full, constant BayerRatios &s) {
    float3 value = c.centre, luma = s.weights;
    float light = c.middle;
    float3 low = min(float3(b.left, b.middle, b.right), float3(d.left, d.middle, d.right));
    float3 high = max(float3(b.left, b.middle, b.right), float3(d.left, d.middle, d.right));
    // Profile weights can put every neighbour above white or below zero.
    float most = brightest(s.knee);
    float lo = min(most, min(min(c.left, c.right), min(low.x, min(low.y, low.z))));
    float hi = max(0.f, max(max(c.left, c.right), max(high.x, max(high.y, high.z))));
    float3 mean = (b.inner + c.inner + d.inner) / 9;
    float m = dot(mean, luma);
    if (light < 1 || m < 1) return value;
    float3 target = mean * (light / m);
    float variance = s.read + s.shot * m;
    float fine = max(reversal(c.farLeft, c.left, light, c.right, c.farRight),
                     reversal(a.middle, b.middle, light, d.middle, e.middle));
    if (full && fine > 0) {
        float scale = fine / (fine + 6 * variance + 1);
        float3 wide = (a.wide + e.wide) + 2 * (b.wide + c.wide + d.wide);
        float wy = dot(wide, luma);
        if (wy > 64) target += (wide * (light / wy) - target) * scale;
    }
    float3 delta = target - value;
    float spread = (hi - lo) * (hi - lo);
    float weight = spread / (spread + 10 * variance + 1);
    float support = saturate((0.25f * spread + 0.02f * light * light) / (1 + dot(delta, delta)));
    float keep = saturate(8 * min(min(value.x, value.y), value.z) / light - 1);
    float peak = max(mean.x / s.red, mean.z / s.blue);
    float colour = saturate(4 - 2 * peak / max(1.f, mean.y));
    if (any(target > most)) return value;
    return round(value + delta * (weight * support * keep * colour));
}

kernel void bayerRatios(device const Stored *src [[buffer(0)]], device Stored *out [[buffer(1)]],
                        constant BayerRatios &s [[buffer(5)]], constant uint2 &rows [[buffer(7)]],
                        uint2 p [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    int w = size.x, h = rows.y, x = p.x;
    int y = rows.x + p.y * 4;
    int j = (y - int(rows.x)) * w + x;
    if (x == 0 || x == w - 1) {
        for (int k = 0; k < 4 && y + k < h; k++) out[j + k * w] = src[(y + k) * w + x];
        return;
    }
    BayerRow a = bayerRow(src, max(y - 2, 0) * w + x, x, w, s);
    BayerRow b = bayerRow(src, max(y - 1, 0) * w + x, x, w, s);
    BayerRow c = bayerRow(src, y * w + x, x, w, s);
    BayerRow d = bayerRow(src, min(y + 1, h - 1) * w + x, x, w, s);
    #pragma unroll
    for (int k = 0; k < 4; k++, y++, j += w) {
        if (y >= h) break;
        BayerRow e = bayerRow(src, min(y + 2, h - 1) * w + x, x, w, s);
        bool full = min(x, y) >= 2 && x + 2 < w && y + 2 < h;
        out[j] = close(int3(y == 0 || y == h - 1 ? c.centre : bayerEstimate(a, b, c, d, e, full, s)), s.knee);
        a = b;
        b = c;
        c = d;
        d = e;
    }
}

kernel void copyBayer(device const Stored *src [[buffer(0)]], device Stored *out [[buffer(1)]],
                       constant uint &start [[buffer(5)]], uint i [[thread_position_in_grid]]) {
    out[i + start] = src[i];
}

// An 8 x 8 sum has 22 bits. Accumulate the exact histogram once, before
// colour noise reduction. Only the three tone statistics leave the GPU.
struct ExposureBin { uint count; float ev; };

kernel void clearMeter(device uint *bins [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    bins[i] = 0;
}

kernel void sumMeter(device const uint *bins [[buffer(0)]], device ExposureBin *blocks [[buffer(1)]],
                     uint i [[thread_position_in_grid]]) {
    ExposureBin block = {};
    for (uint j = i * 256; j < (i + 1) * 256; ++j) {
        uint n = bins[j];
        if (n) {
            block.count += n;
            block.ev += n * (6.f - log2(float(j)));
        }
    }
    blocks[i] = block;
}

kernel void groupMeter(device const ExposureBin *blocks [[buffer(0)]], device ExposureBin *groups [[buffer(1)]],
                       uint i [[thread_position_in_grid]]) {
    ExposureBin group = {};
    for (uint j = i * 128; j < (i + 1) * 128; ++j) {
        group.count += blocks[j].count;
        group.ev += blocks[j].ev;
    }
    groups[i] = group;
}

float meterRank(uint rank, device const uint *bins, device const ExposureBin *blocks, device const ExposureBin *groups) {
    uint i = 0;
    while (i < 127 && rank >= groups[i].count) rank -= groups[i++].count;
    uint j = i * 128;
    while (j < (i + 1) * 128 - 1 && rank >= blocks[j].count) rank -= blocks[j++].count;
    uint k = j * 256;
    while (k < (j + 1) * 256 - 1 && rank >= bins[k]) rank -= bins[k++];
    return float(k) / 64;
}

kernel void finishMeter(device const uint *bins [[buffer(0)]], device const ExposureBin *blocks [[buffer(1)]],
                        device const ExposureBin *groups [[buffer(2)]], device float *out [[buffer(3)]]) {
    uint count = 0;
    float sum = 0;
    for (uint i = 0; i < 128; ++i) {
        count += groups[i].count;
        sum += groups[i].ev;
    }
    uint last = count - 1;
    float tail = float(last) * .0001f;
    uint r = uint(tail);
    float bright = -mix(log2(meterRank(last-r, bins, blocks, groups)),
                        log2(meterRank(last-r-1, bins, blocks, groups)), fract(tail));
    float dark = -mix(log2(meterRank(r, bins, blocks, groups)),
                      log2(meterRank(r+1, bins, blocks, groups)), fract(tail));
    float pivot = -log2(.18f);
    if (dark > bright) pivot += clamp(4 * (sum / count - bright) / (dark - bright) - 2, -2.f, 2.f);
    out[0] = pivot;
    out[1] = meterRank(last - count / 100, bins, blocks, groups) / 65535;
    out[2] = meterRank(count / 100, bins, blocks, groups) / 65535;
}

// Native camera colour noise. Pool chromaticity on the same 8 x 8 grid
// as raw_chroma, then interpolate it without moving the measured grain.
namespace cameraNoise {
struct Filter {
    uint width, height;
    float strength, tolerance, radius, margin;
    packed_float3 weights, neutral, gain, shot, read, rate;
    uint shadowCols, shadowRows;
    float joint;
    uint stride, left, top, knee;
};

inline float total(float3 v) { return (v.x + v.y) + v.z; }

inline float luminance(float3 rgb, constant Filter &f) {
    float y = total(rgb * f.weights);
    float3 corrected = rgb * f.gain;
    float peak = max(max(corrected.r, corrected.g), corrected.b);
    return lampLight(y, peak);
}

inline float3 variance(float3 mean, constant Filter &f) {
    return (f.shot * mean + float3(f.read) + 1) / float3(16, 32, 16);
}

inline float3 unclipped(float3 mean, device const float2 *table) {
    for (uint c = 0; c < 3; ++c) {
        device const float2 *curve = table + c * 64;
        if (mean[c] >= curve[63].x) continue;
        uint a = 0, b = 63;
        while (b - a > 1) {
            uint centre = (a + b) / 2;
            if (curve[centre].x <= mean[c]) a = centre;
            else b = centre;
        }
        if (!a) b = 4;
        float span = curve[b].x - curve[a].x;
        float t = span > 0 ? (mean[c] - curve[a].x) / span : 0;
        mean[c] = max(0.f, mix(curve[a].y, curve[b].y, t));
    }
    return mean;
}
}

struct CameraCells { uint width, height, stride, first, knee, most; };

kernel void cameraMeans(device const Stored *source [[buffer(0)]], device RGB *cells [[buffer(1)]],
                        device atomic_uint *bins [[buffer(2)]],
                        constant CameraCells &sensor [[buffer(5)]], uint2 p [[thread_position_in_grid]],
                        uint2 size [[threads_per_grid]]) {
    uint2 end = min((p + 1) * 8, uint2(sensor.width, sensor.height));
    uint3 sum = 0;
    uint above = 0;
    for (uint y = p.y * 8; y < end.y; ++y) {
        for (uint x = p.x * 8; x < end.x; ++x) {
            uint3 light = uint3(open(source[sensor.first + y * sensor.stride + x], sensor.knee));
            sum += light;
            above += max(light.y, sensor.most) - sensor.most;
        }
    }
    uint2 span = end - p * 8;
    cells[p.y * size.x + p.x] = float3(sum) / (span.x * span.y);
    // Only complete cells enter the meter. Rebuilt light counts as the code
    // where the sensor stops, site by site, so it never moves the sliders.
    if (features && all(span == 8))
        atomic_fetch_add_explicit(bins + max(256u, sum.y - above), 1u, memory_order_relaxed);
}

kernel void cameraRatios(device const RGB *cells [[buffer(0)]], device RGB *ratios [[buffer(1)]],
                         device const float2 *table [[buffer(4)]], constant cameraNoise::Filter &f [[buffer(5)]],
                         uint2 position [[thread_position_in_grid]], uint2 extent [[threads_per_grid]]) {
    int2 p = int2(position), size = int2(extent);
    using namespace cameraNoise;
    int i = p.y * size.x + p.x;
    float3 centre = cells[i];
    float3 scale = features ? .5f / (3 * (1 + f.margin * sqrt(2.f/3))) / variance(centre, f)
                            : float3(1 / (1 + 1.125f * total(f.shot * centre + float3(f.read))));
    int radius = int(ceil(f.radius));
    float edge = f.radius + 1 - radius;
    float3 pooled = 0;
    float weight = 0;
    for (int y = max(0, p.y-radius); y <= min(size.y-1, p.y+radius); ++y) {
        for (int x = max(0, p.x-radius); x <= min(size.x-1, p.x+radius); ++x) {
            float3 value = cells[y * size.x + x];
            float3 d = value - centre;
            float distance = total(d * d * scale);
            bool outer = abs(x-p.x) == uint(radius) || abs(y-p.y) == uint(radius);
            float w = fast::divide(outer ? edge : 1.f, 1 + distance * distance);
            pooled += w * value;
            weight += w;
        }
    }
    float3 mean = pooled / weight;
    if (features) {
        float3 colour = unclipped(mean, table);
        float y = luminance(colour, f);
        float spread = total(variance(colour, f) * f.weights * f.weights) / weight;
        float doubt = spread / max(y, sqrt(spread));
        ratios[i] = (colour + float3(f.neutral) * doubt) / (max(0.f, y) + doubt);
    } else {
        float3 sigma = sqrt(float3(f.read) + 1);
        float3 tail = max(0.f, 2 - mean / sigma);
        float3 colour = max(0.f, mean - .15625f * sigma * tail * tail);
        float y = luminance(colour, f);
        float doubt = total(f.read) / max(1.f, total(mean));
        ratios[i] = y > 0 ? (colour + float3(f.neutral) * doubt) / (y + doubt) : float3(f.neutral);
    }
}

kernel void cameraCoarse(device const RGB *cells [[buffer(0)]], device const RGB *ratios [[buffer(1)]],
                         device RGB *result [[buffer(2)]],
                         constant cameraNoise::Filter &f [[buffer(5)]], uint2 position [[thread_position_in_grid]], uint2 extent [[threads_per_grid]]) {
    int2 p = int2(position), size = int2(extent);
    using namespace cameraNoise;
    int i = p.y * size.x + p.x;
    float3 centre = cells[i], near = ratios[i];
    float noise = total(f.shot * centre + float3(f.read));
    float y = luminance(centre, f);
    float scale = y * y / (1 + .140625f * noise);
    float3 pooled = 0;
    float weight = 0;
    for (int j = max(p.y % 3, p.y - 6); j <= min(size.y - 1, p.y + 6); j += 3) {
        for (int k = max(p.x % 3, p.x - 6); k <= min(size.x - 1, p.x + 6); k += 3) {
            float3 value = ratios[j * size.x + k];
            float3 d = value - near;
            float distance = total(d * d) * scale;
            float w = 1 / (1 + distance * distance);
            pooled += w * value;
            weight += w;
        }
    }
    float share = noise / max(1.f, noise + .5f * total(centre * centre));
    result[i] = near + share * (pooled / weight - near);
}

kernel void cameraResidual(device const RGB *cells [[buffer(0)]], device const RGB *ratios [[buffer(1)]],
                           device float4 *rest [[buffer(2)]], device float4 *gains [[buffer(3)]],
                           device const float2 *table [[buffer(4)]], constant cameraNoise::Filter &f [[buffer(5)]],
                           uint2 p [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    using namespace cameraNoise;
    uint i = p.y * size.x + p.x;
    float3 colour = ratios[i], weights = f.weights;
    float3 noisy = variance(cells[i], f);
    float3 mean = unclipped(cells[i], table);
    float y = luminance(mean, f);
    float3 own = weights * weights * total(colour * colour);
    float spread = total(noisy * (1 - 2 * colour * weights + own));
    rest[i] = float4(mean - colour * y, spread);
    float3 cell = cells[i];
    float3 power = cell * cell / (noisy * float3(16, 32, 16));
    float peak = max(max(power.x, power.y), power.z);
    float amount = smoothstep(.8f, 2.25f, peak) * (1 - smoothstep(16.f, 36.f, peak));
    float doubt = total(noisy * weights * weights);
    gains[i] = float4(max(0.f, y) / (y * y + doubt), total(cell * weights), doubt, amount * f.joint);
}

kernel void cameraDetail(device const RGB *ratios [[buffer(0)]], device const float4 *rest [[buffer(1)]],
                         device float4 *gains [[buffer(2)]], device RGB *cells [[buffer(3)]],
                         constant cameraNoise::Filter &f [[buffer(5)]], uint2 position [[thread_position_in_grid]], uint2 extent [[threads_per_grid]]) {
    int2 p = int2(position), size = int2(extent);
    int i = p.y * size.x + p.x;
    float4 mean = 0;
    float power = 0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            int2 q = clamp(p + int2(x, y), int2(0), size - 1);
            float4 v = rest[q.y * size.x + q.x];
            float w = (x ? .25f : .5f) * (y ? .25f : .5f);
            mean += v * w;
            power += w * cameraNoise::total(v.xyz * v.xyz);
        }
    }
    float common = (1 + f.margin) * .140625f;
    float single = (1 + f.margin * .375f) * .859375f;
    float energy = cameraNoise::total(mean.xyz * mean.xyz);
    float a = max(0.f, 1 - common * mean.w / max(1e-9f, energy));
    float b = max(0.f, 1 - single * mean.w / max(1e-9f, power - energy));
    float3 back = mean.xyz * a + (rest[i].xyz - mean.xyz) * b;
    cells[i] = max(0.f, float3(ratios[i]) + back * gains[i].x);
    // Replace inverse light with the expected variance of the colour ratio.
    gains[i].x = max(1e-9f, rest[i].w * gains[i].x * gains[i].x);
}

kernel void cameraJoint(device const RGB *ratios [[buffer(0)]], device const RGB *detail [[buffer(1)]],
                        device const float4 *guide [[buffer(2)]], device RGB *out [[buffer(3)]],
                        uint2 p [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint i = p.y * size.x + p.x;
    float4 a = guide[i];
    float3 original = detail[i];
    if (a.w <= 0) { out[i] = original; return; }
    float3 near = ratios[i], pooled = 0;
    float total = 0;
    for (int y = -6; y <= 6; y += 2) {
        int row = int(p.y) + y;
        if (uint(row) >= size.y) continue;
        uint index = row * size.x + p.x;
        #pragma unroll
        for (int x = -6; x <= 6; x += 2) {
            if (p.x + x >= size.x) continue;
            uint k = index + x;
            float4 b = guide[k];
            float3 diff = near - float3(ratios[k]);
            float dl = a.y - b.y;
            float vl = (dl > 0 ? 1.f : 9.f) * (a.z + b.z);
            float vc = 1e-8f + a.x + b.x;
            // Combine the two normalised distances for one division per tap.
            float num = dl * dl * vc + dot(diff, diff) * vl;
            float den = vl * vc;
            float den2 = den * den;
            float w = fast::divide(36.f * den2, (36 + x * x + y * y) * (den2 + num * num));
            pooled += w * float3(detail[k]);
            total += w;
        }
    }
    out[i] = mix(original, pooled / total, a.w);
}

inline Stored restored(device const Stored *src, device const RGB *cells, constant cameraNoise::Filter &f, uint2 p, bool highISO, device const float4 *table) {
    using namespace cameraNoise;
    uint2 grid = (uint2(f.width, f.height) + 7) / 8;
    uint2 q = (p + 4) / 8;
    uint2 lo = min(max(q, 1u) - 1, grid - 1), hi = min(q, grid - 1);
    float2 t = (float2((p + 4) % 8) + .5f) / 8;
    device const RGB *top = cells + lo.y * grid.x, *bottom = cells + hi.y * grid.x;
    float3 left = mix(float3(top[lo.x]), float3(bottom[lo.x]), t.y);
    float3 right = mix(float3(top[hi.x]), float3(bottom[hi.x]), t.y);
    float3 ratio = mix(left, right, t.x);
    uint i = (p.y + f.top) * f.stride + p.x + f.left;
    float3 value = float3(open(src[i], f.knee));
    float most = brightest(f.knee);
    float y = max(0.f, luminance(value, f));
    float3 noise = f.shot * value + float3(f.read);
    float sum = total(noise);
    if (highISO) {
        float3 weights = f.weights;
        float spread = total(weights * weights * noise);
        float trust = clamp(fast::divide(2 * sum, max(1.f, total(ratio * ratio) * spread)) - 1, 0.f, 1.f);
        float estimate = fast::divide(total(value * f.rate), max(1e-9f, total(ratio * f.rate)));
        y += (1 - trust) * (estimate - y);
    }
    float3 delta = ratio * y - value;
    float amount = min(1.f, fast::divide(1 + f.tolerance * sum, max(1.f, total(delta * delta))));
    float strength = f.strength * amount * amount;
    float3 colour = value + delta * strength;
    if (f.shadowCols) {
        uint2 shape(f.shadowCols, f.shadowRows);
        float2 xy = max(0.f, (float2(p + uint2(f.left, f.top)) + .5f) / 16 - .5f);
        uint2 a = uint2(xy), b = min(a + 1, shape - 1);
        float2 offset = fract(xy);
        // Three 64-entry float2 clipping curves precede the float4 cells.
        device const float4 *cellsStart = table + 3 * 64 / 2;
        device const float4 *upper = cellsStart + a.y * shape.x;
        device const float4 *lower = cellsStart + b.y * shape.x;
        // A patch with no loss contributes neither colour nor weight.
        if (all(float4(upper[a.x].w, upper[b.x].w, lower[a.x].w, lower[b.x].w) == 0))
            return close(int3(clamp(colour + .5f, 0.f, most)), f.knee);
        float4 shadow = mix(mix(upper[a.x], upper[b.x], offset.x), mix(lower[a.x], lower[b.x], offset.x), offset.y);
        // Preserve the light of the same bounded pixel as the ordinary filter.
        // Keep bright points and lamps that fall inside a dark cell.
        colour = clamp(colour, 0.f, most);
        float light = luminance(colour, f);
        float3 power = fast::divide(value * value, noise + 1.f);
        float fade = 1 - smoothstep(9.f, 25.f, max(max(power.x, power.y), power.z));
        float3 corrected = colour + strength * fade * (light * shadow.xyz - shadow.w * colour);
        if (light > 0 && all(corrected <= most)) colour = corrected;
    }
    return close(int3(clamp(colour + .5f, 0.f, most)), f.knee);
}

kernel void cameraRestore(device const Stored *src [[buffer(0)]], device const RGB *cells [[buffer(1)]],
                          device Stored *dst [[buffer(2)]], device const float4 *table [[buffer(4)]], constant cameraNoise::Filter &f [[buffer(5)]],
                          constant uint2 &origin [[buffer(7)]], uint2 p [[thread_position_in_grid]]) {
    dst[p.y*f.width + p.x] = restored(src, cells, f, p + origin, features, table);
}

// See clean_mix.zig. A plane can lie turned, masks belong to the upright photo.
struct Upright {
    packed_int2 origin, dx, dy;
    float amount, shares[5];

    uint2 at(uint2 p) constant { return uint2(int2(origin) + int(p.x) * int2(dx) + int(p.y) * int2(dy)); }

    // What is left of the untouched frame.
    float left(uint2 p, device const Selection *masks) constant {
        float noise = amount;
        if (features & 4) noise += localChanges(masks, at(p), 1u << NoiseAmount).value[NoiseAmount];
        float place = clamp(noise, 0.f, 100.f) / 25;
        uint low = min(uint(place), 3u);
        return shares[low] + (shares[low + 1] - shares[low]) * (place - low);
    }
};
struct MixCodes { cameraNoise::Filter filter; Upright upright; };

inline Stored mixed(Stored noisy, Stored quiet, float left, uint knee) {
    float3 root = left * sqrt(float3(open(noisy, knee))) + (1 - left) * sqrt(float3(open(quiet, knee)));
    return close(int3(clamp(root * root + .5f, 0.f, brightest(knee))), knee);
}

kernel void mixCamera(device const Stored *clean [[buffer(0)]], device Stored *out [[buffer(1)]],
                      device const RGB *cells [[buffer(2)]], device const float4 *table [[buffer(4)]],
                      constant MixCodes &m [[buffer(5)]], device const Selection *masks [[buffer(6)]],
                      constant uint2 &origin [[buffer(7)]], uint2 p [[thread_position_in_grid]]) {
    p += origin;
    float left = m.upright.left(p, masks);
    if (left == 1) return;
    constant cameraNoise::Filter &f = m.filter;
    uint i = p.y * f.width + p.x;
    Stored quiet = (features & 2) ? restored(clean, cells, f, p, features & 1, table)
                                  : clean[(p.y + f.top) * f.stride + p.x + f.left];
    out[i] = mixed(out[i], quiet, left, f.knee);
}

// Three stages of Noise for one band of Fit, one after the other. The first
// is there already, unless Colour Noise is off.
struct MixBand { cameraNoise::Filter filter; float middle; uint count; };

kernel void mixBand(device const Stored *clean [[buffer(0)]], device const RGB *cells [[buffer(1)]], device Stored *band [[buffer(2)]],
                    device const Stored *src [[buffer(3)]], device const float4 *table [[buffer(4)]], constant MixBand &m [[buffer(5)]],
                    constant uint2 &origin [[buffer(7)]], uint2 p [[thread_position_in_grid]]) {
    constant cameraNoise::Filter &f = m.filter;
    uint i = p.y * f.width + p.x, j = i + origin.y * f.width;
    if (!(features & 2)) band[i] = src[j];
    Stored quiet = (features & 2) ? restored(clean, cells, f, p + origin, features & 1, table) : clean[j];
    band[m.count + i] = mixed(band[i], quiet, m.middle, f.knee);
    band[2 * m.count + i] = quiet;
}

struct MixStages { uint width, count; float middle; Upright upright; };

kernel void mixStages(device const RGB *in [[buffer(0)]], device RGB *out [[buffer(1)]], constant MixStages &m [[buffer(5)]],
                      device const Selection *masks [[buffer(6)]], uint2 p [[thread_position_in_grid]]) {
    uint i = p.y * m.width + p.x;
    float left = m.upright.left(p, masks), s = m.middle;
    if (left == 1) { out[i] = in[i]; return; }
    float3 a = in[i], b = in[m.count + i], c = in[2 * m.count + i];
    out[i] = max(0.f, a * (left * (left - s) / (1 - s)) + b * (left * (1 - left) / (s * (1 - s))) + c * ((1 - left) * (s - left) / s));
}

// Integer overlap on the native grid. Both moments use the rounded codes
// seen by Develop. Centre each footprint before conversion to float so
// the variance of a nearly uniform bright patch survives subtraction.
struct CameraArea {
    uint width, height, turn;
    RGB shot, read;
    uint rows, knee, band, count, steps;
};
struct CameraSpread {
    RGB diagonal, pairs;
    float count;
};

// Split each brightness bucket 256 ways to limit contention. Each shard
// sees at most 2^24 sites with covariance at most 2^30 in magnitude.
// Eight fractional bits fit in a signed sum. Count the low word's carries
// so the result is independent of the order in which threads finish.
inline void addSpread(device atomic_uint *words, float v) {
    ulong n = as_type<ulong>(long(round(v * 256)));
    uint previous = atomic_fetch_add_explicit(words, uint(n), memory_order_relaxed);
    atomic_fetch_add_explicit(words + 1, uint(n >> 32) + uint(previous + uint(n) < previous), memory_order_relaxed);
}

kernel void cameraReduce(device const Stored *src [[buffer(0)]],
                         device RGB *out [[buffer(1)]], device atomic_uint *spread [[buffer(2)]],
                         constant CameraArea &a [[buffer(5)]], constant uint2 &origin [[buffer(7)]],
                         uint2 p [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    // origin stores the first sensor row and first output row of this band.
    // The stages of Noise lie below each other, here and in what goes in and out.
    uint stage = p.y / a.band;
    src += stage * a.count;
    out += stage * size.x * a.rows;
    spread += stage * 13 * 65536;
    p.y = p.y % a.band + origin.y;
    size.y = a.rows;
    uint2 sensor(a.width, a.height);
    uint2 lo = p * sensor, hi = lo + sensor;
    uint2 first = lo / size, last = (hi - 1) / size;
    uint3 base = 0;
    // Rebuilt light joins the mean apart. The noise is measured without it,
    // so every product below still fits.
    ulong3 sum = 0, squares = 0, pairs = 0, above = 0;
    for (uint y = first.y; y <= last.y; ++y) {
        uint dy = min(hi.y, (y+1)*size.y) - max(lo.y, y*size.y);
        for (uint x = first.x; x <= last.x; ++x) {
            uint dx = min(hi.x, (x+1)*size.x) - max(lo.x, x*size.x);
            uint3 light = uint3(open(src[(y - origin.x) * sensor.x + x], a.knee));
            uint3 v = min(light, 65535u);
            if (x == first.x && y == first.y) base = v;
            uint w = dx * dy;
            sum += ulong3(v) * w;
            if (!unbent) above += ulong3(light - v) * w;
            if (features & 1) {
                squares += ulong3(v * v) * w;
                pairs += ulong3(v.xxy * v.yzz) * w;
            }
        }
    }
    float area = float(sensor.x * sensor.y);
    // Two unsigned 16-bit codes multiply exactly in 32 bits. Centre once
    // per footprint in unsigned arithmetic, interpreting the differences
    // as signed only after the subtractions (including any wrap) are done.
    ulong3 b = ulong3(base);
    if (features & 1) {
        squares -= b * (sum + sum - b * (sensor.x * sensor.y));
        pairs -= b.xxy * (sum.yzz - b.yzz * (sensor.x * sensor.y)) + b.yzz * sum.xxy;
    }
    float3 offset = float3(as_type<long3>(sum - b * (sensor.x * sensor.y))) / area;
    float3 capped = clamp(float3(base) + offset, 0.f, 65535.f), mean = capped + float3(above) / area;
    // A half turn is applied by Develop, just as for the native frame.
    uint2 q = p;
    if (a.turn == 1 || a.turn == 5) q = uint2(size.y - 1 - p.y, p.x);
    if (a.turn == 3 || a.turn == 7) q = uint2(p.y, size.x - 1 - p.x);
    if (a.turn == 6) q = size - 1 - p;
    uint stride = (a.turn & 1) ? size.y : size.x;
    if (a.turn & 4) q.x = stride - 1 - q.x;
    uint index = q.y * stride + q.x;
    // The same light as after reading the saved file, see raw_preview_file.zig.
    // The stages that only serve to mix stay as they are.
    float3 code = min(floor(sqrt(mean / 65535) * a.steps + .5f), 2.f * a.steps) / max(a.steps, 1u);
    out[index] = a.steps && !stage ? code * code * 65535 : mean;
    if (features & 1) {
        float3 diagonal = float3(as_type<long3>(squares)) / area - offset * offset;
        float3 cross = float3(as_type<long3>(pairs)) / area - offset.xxy * offset.yzz;
        float expected = cameraNoise::total(a.shot * capped + float3(a.read));
        float observed = cameraNoise::total(diagonal);
        float scale = observed > expected ? expected / observed : 1.f;
        uint bucket = min(255u, uint(sqrt(cameraNoise::total(mean) / 3)));
        device atomic_uint *bin = spread + 13 * (bucket * 256 + (index % 256));
        for (uint k = 0; k < 3; ++k) {
            addSpread(bin + 2 * k, diagonal[k] * scale);
            addSpread(bin + 6 + 2 * k, cross[k] * scale);
        }
        atomic_fetch_add_explicit(bin + 12, 1u, memory_order_relaxed);
    }
}

inline float readSpread(device const uint *words) {
    return float(as_type<long>(uint2(words[0], words[1]))) / 256;
}

kernel void cameraCurve(device const uint *bins [[buffer(0)]], device CameraSpread *curve [[buffer(4)]],
                        uint i [[thread_position_in_grid]]) {
    float3 diagonal = 0, pairs = 0;
    uint count = 0;
    for (uint j = 0; j < 256; ++j) {
        device const uint *b = bins + 13 * (i * 256 + j);
        for (uint k = 0; k < 3; ++k) {
            diagonal[k] += readSpread(b + 2 * k);
            pairs[k] += readSpread(b + 6 + 2 * k);
        }
        count += b[12];
    }
    curve[i] = {diagonal, pairs, float(count)};
}

// Limits on local corrections.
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

// Keep full precision through the fit. Only the final coverage is packed.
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

kernel void rangeRefine(device const uchar4 *guide [[buffer(0)]], device uchar *weights [[buffer(1)]],
                        device const float4 *fits [[buffer(2)]], constant uint2 &grid [[buffer(3)]],
                        uint2 p [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint2 lo = p / rangeStep, hi = min(lo + 1, grid - 1);
    float2 t = float2(p % rangeStep) / float(rangeStep);
    uint a = lo.y*grid.x, b = hi.y*grid.x;
    float4 model = mix(mix(fits[a+lo.x],fits[a+hi.x],t.x),mix(fits[b+lo.x],fits[b+hi.x],t.x),t.y);
    uint i = p.y*size.x+p.x;
    float w = dot(float4(float3(guide[i].rgb),1),model);
    weights[i] = uchar(round(saturate(w)*255.f));
}

// Cleans a Bayer mosaic, step for step as clean.zig, which explains them.
// A texel is a block of two by two sites. Half floats are fine enough with
// the light stored 16 times larger. The result is compared with the
// reference in parts of the noise, so products may join sums here.
#pragma STDC FP_CONTRACT ON
namespace clean {
constant int margin = 16, reach = 7;
constant float raised = 16;

// Rows are rows of blocks. The strip begins with rows that only support it
// and that the strip above has already changed. Their old codes are kept.
struct Strip {
    uint width, height;
    int black, white;
    float4 a, b;
    uint first, rows, top, core, kept, down;
    uint2 shift;
    uint knee;
    int most;
};
typedef texture2d<half> Read;
typedef texture2d<half, access::write> Write;
typedef texture2d<half, access::read_write> Both;

inline int mirror(int i, int count) { i = abs(i); return i >= count ? 2 * count - 2 - i : i; }
inline float4 sigma(float4 light, constant Strip &s) { return sqrt(s.a * max(light, 0.f) + s.b); }

inline float4 block(device const ushort *raw, device const ushort *kept, int2 p, constant Strip &s) {
    int w = s.width, begin = s.first + s.top;
    device const ushort *at = p.y < begin ? kept + 2 * (p.y - (begin - int(s.kept))) * w : raw + 2 * p.y * w;
    at += 2 * p.x;
    uint4 v = uint4(at[0], at[1], at[w], at[w + 1]);
    return (float4(v + 7 * (max(v, s.knee) - s.knee)) - s.black) / float(s.white - s.black);
}

constant half cosines[16] = {.5h, .5h, .5h, .5h, .653281482h, .270598050h, -.270598050h, -.653281482h,
                             .5h, -.5h, -.5h, .5h, .270598050h, -.653281482h, .653281482h, -.270598050h};
inline half4 apart(half4 v) {
    return half4((v.x + v.y + v.z + v.w) * .5h, (v.x - v.w) * M_SQRT1_2_H, (v.y - v.z) * M_SQRT1_2_H, (v.y + v.z - v.x - v.w) * .5h);
}
inline half4 together(half4 t) {
    return half4(.5h * t.x + M_SQRT1_2_H * t.y - .5h * t.w, .5h * t.x + M_SQRT1_2_H * t.z + .5h * t.w,
                 .5h * t.x - M_SQRT1_2_H * t.z + .5h * t.w, .5h * t.x - M_SQRT1_2_H * t.y - .5h * t.w);
}
inline void turn(thread half4 *v, bool inverse) {
    half4 t[16];
    for (int y = 0; y < 4; ++y) for (int k = 0; k < 4; ++k) {
        t[y * 4 + k] = 0;
        for (int x = 0; x < 4; ++x) t[y * 4 + k] += v[y * 4 + x] * (inverse ? cosines[x * 4 + k] : cosines[k * 4 + x]);
    }
    for (int k = 0; k < 4; ++k) for (int x = 0; x < 4; ++x) {
        v[k * 4 + x] = 0;
        for (int y = 0; y < 4; ++y) v[k * 4 + x] += t[y * 4 + x] * (inverse ? cosines[y * 4 + k] : cosines[k * 4 + y]);
    }
}

inline float uneven(Read t, uint2 p) {
    float4 v = float4(t.read(p));
    float blueSide = (v.z + t.read(p + uint2(1, 0)).z + t.read(p - uint2(0, 1)).z + t.read(uint2(p.x + 1, p.y - 1)).z) * .25f;
    float redSide = (v.y + t.read(p - uint2(1, 0)).y + t.read(p + uint2(0, 1)).y + t.read(uint2(p.x - 1, p.y + 1)).y) * .25f;
    return ((v.y - blueSide) + (redSide - v.z)) * .25f;
}
constant float smooth[4] = {.399050f, .242036f, .054006f, .004433f};
constexpr sampler whole(filter::linear, address::clamp_to_edge, coord::normalized);
}

kernel void cleanRead(device const ushort *raw [[buffer(0)]], device const ushort *kept [[buffer(1)]],
                      constant clean::Strip &s [[buffer(2)]], clean::Write light [[texture(0)]],
                      uint2 pos [[thread_position_in_grid]]) {
    using namespace clean;
    int2 p = int2(pos) - margin + int2(0, s.first);
    float4 v = block(raw, kept, int2(mirror(p.x, s.width / 2), mirror(p.y, s.height / 2)), s);
    light.write(half4(v * raised), pos);
}

// Two by two blocks at once. They share the differences of their patches.
// Along a row of the search only one new column is read per step. It takes
// the place of the oldest, so the columns lie in a ring. Their places are
// fixed when this is compiled, because the GPU is slow to look them up.
struct Search {
    clean::Read light;
    int2 o;
    half4 here[16], there[16], columns[4], sum[4];
    half weights[4], most[4];
    // Thirty-six squares of what noise makes two patches differ by, from
    // the mean light of their blocks.
    float4 rate, own;

    // Each block weighs as much as the patches of three it is in.
    static half4 eased(half4 a, half4 b, half4 c, half4 d) { return a + d + 3 * (b + c); }

    void read(int k, int x, int y) thread {
        for (int t = 0; t < 4; ++t) there[k * 4 + t] = light.read(uint2(o + int2(x, y + t - 1)));
        columns[k] = eased(there[k * 4], there[k * 4 + 1], there[k * 4 + 2], there[k * 4 + 3]);
    }

    template <int k>
    void step(int i, int j) thread {
        read(k, i + 2, j);
        if (!i && !j) return;
        half4 mean = eased(columns[(k + 1) & 3], columns[(k + 2) & 3], columns[(k + 3) & 3], columns[k]);
        half4 scale = half4(fast::rsqrt(own + rate * max(float4(mean), 0.f)));
        half4 apart[16];
        half rows[8];
        for (int y = 0; y < 4; ++y) {
            half d[4];
            for (int x = 0; x < 4; ++x) {
                apart[x * 4 + y] = there[((k + 1 + x) & 3) * 4 + y] - here[x * 4 + y];
                half4 e = apart[x * 4 + y] * scale;
                d[x] = dot(e, e);
            }
            half both = d[1] + d[2];
            rows[y * 2] = d[0] + both;
            rows[y * 2 + 1] = both + d[3];
        }
        for (int x = 0; x < 2; ++x) {
            half both = rows[2 + x] + rows[4 + x];
            for (int y = 0; y < 2; ++y) {
                const int t = y * 2 + x;
                // exp(-4 max(d - 3, 0))
                half weight = exp2(-max(both + rows[y * 6 + x] - 3, 0.h) * 5.77078h);
                most[t] = max(most[t], weight);
                sum[t] += weight * apart[(x + 1) * 4 + y + 1];
                weights[t] += weight;
            }
        }
    }
};

kernel void cleanSearch(clean::Read light [[texture(0)]], clean::Write out [[texture(1)]],
                        constant clean::Strip &s [[buffer(2)]], uint2 pos [[thread_position_in_grid]]) {
    using namespace clean;
    Search f = {};
    f.light = light;
    f.o = int2(pos) * 2 + margin;
    for (int x = 0; x < 4; ++x) f.read(x, x - 1, 0);
    for (int t = 0; t < 16; ++t) f.here[t] = f.there[t];
    f.rate = s.a * (36 * raised / 64);
    f.own = f.rate * max(float4(Search::eased(f.columns[0], f.columns[1], f.columns[2], f.columns[3])), 0.f) + s.b * (72 * raised * raised);
    for (int j = -reach; j <= reach; ++j) {
        for (int x = 1; x < 4; ++x) f.read(x, x - 2 - reach, j);
        for (int i = -reach; ; i += 4) {
            f.step<0>(i, j);
            f.step<1>(i + 1, j);
            f.step<2>(i + 2, j);
            if (i + 3 > reach) break;
            f.step<3>(i + 3, j);
        }
    }
    for (int t = 0; t < 4; ++t) {
        int2 at = int2(t & 1, t >> 1);
        // The block itself has distance zero and would outweigh the rest.
        float mine = max(float(f.most[t]), 1e-3f);
        out.write(half4(float4(f.here[(at.x + 1) * 4 + at.y + 1]) + float4(f.sum[t]) / (float(f.weights[t]) + mine)), uint2(f.o + at));
    }
}

kernel void cleanBorder(clean::Both plane [[texture(0)]], constant clean::Strip &s [[buffer(2)]], uint2 pos [[thread_position_in_grid]]) {
    using namespace clean;
    int2 p = int2(pos) - margin, q = int2(mirror(p.x, s.width / 2), mirror(p.y, s.rows));
    if (any(p != q)) plane.write(plane.read(uint2(q + margin)), pos);
}

kernel void cleanClear(clean::Write plane [[texture(0)]], uint2 pos [[thread_position_in_grid]]) { plane.write(0, pos); }

// Sixteen rounds, so that no two threads add to the same texel.
kernel void cleanDetail(clean::Read light [[texture(0)]], clean::Read out [[texture(1)]], clean::Both back [[texture(2)]],
                        constant clean::Strip &s [[buffer(2)]], uint2 pos [[thread_position_in_grid]]) {
    using namespace clean;
    int2 o = int2(pos * 4 + s.shift) - 3 + margin;
    half4 gone[16];
    float4 mean = 0;
    for (int i = 0; i < 16; ++i) {
        uint2 p = uint2(o + int2(i & 3, i >> 2));
        half4 c = out.read(p);
        gone[i] = light.read(p) - c;
        mean += float4(c);
    }
    float4 noise = sigma(mean / (16 * raised), s) * raised;
    for (int i = 0; i < 16; ++i) gone[i] = apart(half4(float4(gone[i]) / noise));
    turn(gone, false);
    const half4 limit = half4(6.25h, 10.5625h, 10.5625h, 10.5625h);
    bool found = false;
    for (int i = 0; i < 16; ++i) {
        half4 power = gone[i] * gone[i];
        found = found || any(power > limit);
        gone[i] *= max(0.h, 1 - limit / max(power, 1e-4h));
    }
    if (!found) return;
    turn(gone, true);
    half4 back16 = half4(noise / 16);
    for (int i = 0; i < 16; ++i) {
        uint2 p = uint2(o + int2(i & 3, i >> 2));
        back.write(back.read(p) + together(gone[i]) * back16, p);
    }
}

kernel void cleanAdd(clean::Both back [[texture(0)]], clean::Read out [[texture(1)]], uint2 pos [[thread_position_in_grid]]) {
    back.write(back.read(pos) + out.read(pos), pos);
}

kernel void cleanDown(clean::Read light [[texture(0)]], clean::Read out [[texture(1)]], clean::Write low [[texture(2)]],
                      uint2 pos [[thread_position_in_grid]]) {
    float4 sum = 0;
    for (int y = 0; y < 4; ++y) for (int x = 0; x < 4; ++x) {
        uint2 p = pos * 4 + uint2(x, y);
        sum += float4(light.read(p)) - float4(out.read(p));
    }
    low.write(half4(sum / 16), pos);
}

kernel void cleanBlur(clean::Read from [[texture(0)]], clean::Write to [[texture(1)]], constant clean::Strip &s [[buffer(2)]],
                      uint2 pos [[thread_position_in_grid]]) {
    int2 last = int2(from.get_width(), (s.rows + 2 * clean::margin + 3) / 4) - 1;
    float4 sum = 0;
    float total = 0;
    for (int i = -5; i <= 5; ++i) {
        float weight = exp(-.5f * i * i / (1.416f * 1.416f));
        sum += weight * float4(from.read(uint2(clamp(int2(pos) + (s.down ? int2(0, i) : int2(i, 0)), int2(0), last))));
        total += weight;
    }
    to.write(half4(sum / total), pos);
}

kernel void cleanGreens(clean::Read back [[texture(0)]], clean::Write across [[texture(1)]], uint2 pos [[thread_position_in_grid]]) {
    using namespace clean;
    if (any(pos < 4) || any(pos + 4 >= uint2(back.get_width(), back.get_height()))) return across.write(0, pos);
    float sum = 0;
    for (int i = -3; i <= 3; ++i) sum += smooth[abs(i)] * uneven(back, uint2(int2(pos) + int2(i, 0)));
    across.write(half4(half(sum)), pos);
}

kernel void cleanWrite(device ushort *raw [[buffer(0)]], constant clean::Strip &s [[buffer(2)]], clean::Read back [[texture(0)]],
                       clean::Read across [[texture(1)]], clean::Read low [[texture(2)]], uint2 pos [[thread_position_in_grid]]) {
    using namespace clean;
    uint2 p = pos + uint2(margin, margin + s.top);
    float2 step = 1 / float2(back.get_width(), back.get_height()), at = (float2(p) + .5f) * step;
    float4 tone = float4(low.sample(whole, at)), v = (float4(back.read(p)) + tone) / raised;
    float c = .25f * (tone.y - float(low.sample(whole, at + float2(.5f, -.5f) * step).z) + float(low.sample(whole, at + float2(-.5f, .5f) * step).y) - tone.z);
    for (int i = -3; i <= 3; ++i) c += smooth[abs(i)] * float(across.read(uint2(int2(p) + int2(0, i))).x);
    c /= raised;
    float green = max((v.y + v.z) * .5f, 0.f);
    float limit = .5f * sqrt((s.a.y + s.a.z) * .5f * green + (s.b.y + s.b.z) * .5f) + .02f * green + 1e-9f;
    c *= clamp(2 - abs(c) / limit, 0.f, 1.f);
    v.y -= c;
    v.z += c;
    int w = s.width, x0 = 2 * pos.x, y0 = 2 * (pos.y + s.first + s.top);
    v = round(s.black + float(s.white - s.black) * v);
    for (int k = 0; k < 4; ++k) {
        int x = x0 + (k & 1), y = y0 + (k >> 1);
        device ushort *site = raw + y * w + x;
        if (*site == 0 && s.black > 0) continue;
        uint light = uint(clamp(v[k], s.black > 0 ? 1.f : 0.f, float(s.most)));
        *site = ushort(min(light, s.knee) + (max(light, s.knee) - s.knee + 4) / 8);
    }
}
#pragma STDC FP_CONTRACT OFF
