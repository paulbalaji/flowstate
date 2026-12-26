#include <metal_stdlib>
using namespace metal;
#pragma STDC FP_CONTRACT OFF

constant uint features [[function_constant(0)]];
typedef packed_float3 RGB;
struct Span {
    uint first, last;
    float start, finish;
};
struct Axis {
    uint lo;
    float fraction;
};
struct Tables {
    float delivery[4097];
    Axis axis[65536];
    uint offsets[129 * 129 * 129];
    float contrast[4097], ends[4097], point[4][4097];
    RGB bands[361], grey[361], grade[1025];
    float profilePoint[4][4097], encodeRGB[4097], decodeRGB[4097];
    RGB matrices[2][3], grid[32768];
    Span spans[4096][2];
    RGB hsv[349525];
};
struct Colour {
    uint width;
    float exposure, vibrance, saturation, tint;
    RGB hues, sat;
    uint huesCount, satsCount, valsCount, grid, vertices;
    float blend;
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
float3 mixer(float3 v, device const RGB *table) {
    float peak = high(v), span = peak - low(v);
    if (span == 0 || peak <= 0) return v;
    float angle = hueDegrees(v, peak, span);
    float3 band = wheel(table, angle);
    if (all(band == 0)) return v;
    float s = min(1.f, span / peak), x = min(1.f, peak);
    float strength = band.y > 0 ? band.y * (1 - s) : band.y;
    float level = peak + span * min(0.f, band.y) * .5f;
    float change = band.z * min(2.65f * sqrt(x), band.z < 0 ? 1.7f : 5 * (1 - x));
    float gain = max(0.f, 1 + s * change);
    float chroma = span * (1 + strength) * gain * max(0.f, 1 - change * x * x * .65f);
    float h = angle + band.x;
    h = h < 0 ? h + 360 : h >= 360 ? h - 360 : h;
    float3 tint =
        saturate(float3(h < 180 ? 120 - h : h - 240, h < 120 ? h : 240 - h, h < 240 ? h - 120 : 360 - h) / 60);
    return level * gain + chroma * (tint - 1);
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
    float light = min(1.f, 1.35f * x / (x + .038f)) * (1 - .64f * x);
    float boost, shift;
    if (amount > 0) {
        float red =
            v.r == peak ? saturate(v.g >= v.b ? (.83f - (v.g - v.b) / span) * 3 : 1 - (v.b - v.g) / span) : 0;
        float protect = red * red * (3 - 2 * red);
        boost = amount * light * (1.38f - 1.12f * s) * (1 - .8f * protect);
        shift = boost * (.42f - .23f * x + .39f * protect);
    } else {
        boost = amount * (1 + (1 + amount) * (.30f - .65f * s * s - .7f * s * x));
        shift = amount * light * (1.90f - 1.48f * s);
    }
    return v + ((v - peak) * boost + span * shift);
}

// Use exactly the same strict ordering at ties as raw_preview.zig.
// The camera picture holds integer codes represented exactly in f32.
float3 camera(float3 rgb, device const RGB *vertices, device const Tables &t) {
    Axis r = t.axis[uint(rgb.r)], g = t.axis[uint(rgb.g)], b = t.axis[uint(rgb.b)];
    uint base = r.lo + 129 * g.lo + 129 * 129 * b.lo;
    float3 f = float3(r.fraction, g.fraction, b.fraction);
    uint3 step = uint3(1, 129, 129 * 129);
    if (f.x < f.y) {
        f.xy = f.yx;
        step.xy = step.yx;
    }
    if (f.y < f.z) {
        f.yz = f.zy;
        step.yz = step.zy;
    }
    if (f.x < f.y) {
        f.xy = f.yx;
        step.xy = step.yx;
    }
    float3 v = float3(vertices[t.offsets[base]]) * (1 - f.x);
    v += float3(vertices[t.offsets[base + step.x]]) * (f.x - f.y);
    v += float3(vertices[t.offsets[base + step.x + step.y]]) * (f.y - f.z);
    return v + float3(vertices[t.offsets[base + 1 + 129 + 129 * 129]]) * f.z;
}
ushort4 encode(float3 v, device const Tables &t) {
    float3 x = sqrt(saturate(v)) * 4096;
    return ushort4(
        ushort3(round(float3(linear(t.delivery, x.r), linear(t.delivery, x.g), linear(t.delivery, x.b)))), 65535);
}

float3 sampleHSV(device const Tables &t, constant Colour &p, float3 pos, uint z) {
    uint x = min(uint(pos.x), p.huesCount - 1), y = min(uint(pos.y), p.satsCount - 2);
    uint i = (z * p.huesCount + x) * p.satsCount + y;
    uint j = (z * p.huesCount + (x + 1) % p.huesCount) * p.satsCount + y;
    float3 a = t.hsv[i], b = t.hsv[j];
    a += (float3(t.hsv[i + 1]) - a) * (pos.y - y);
    b += (float3(t.hsv[j + 1]) - b) * (pos.y - y);
    return a + (b - a) * (pos.x - x);
}
float3 profileHSV(float3 v, device const Tables &t, constant Colour &p) {
    float3 rgb = saturate(v);
    float peak = high(rgb), span = peak - low(rgb);
    if (span == 0) return v;
    float h = hue(rgb, peak, span), s = span / peak;
    if (features & (1 << 16)) peak = peak <= .0031308f ? 12.92f * peak : 1.055f * pow(peak, 1.f / 2.4f) - .055f;
    float3 pos = float3(h / 6 * p.huesCount, s * (p.satsCount - 1), peak * (p.valsCount - 1));
    uint z = min(uint(pos.z), p.valsCount - 1);
    float3 a = sampleHSV(t, p, pos, z);
    if (z + 1 < p.valsCount) a += (sampleHSV(t, p, pos, z + 1) - a) * (pos.z - z);
    h += a.x / 60;
    h -= 6 * floor(h / 6);
    s = saturate(s * a.y);
    peak = saturate(peak * a.z);
    if (features & (1 << 16)) peak = peak <= .04045f ? peak / 12.92f : pow((peak + .055f) / 1.055f, 2.4f);
    float3 mask = saturate(float3(2 - abs(h - 3), abs(h - 2) - 1, abs(h - 4) - 1));
    return v + (peak * (1 - s * mask) - rgb);
}

float3 transform(device const RGB *matrix, float3 v) {
    float3 out;
    for (uint i = 0; i < 3; ++i)
        out[i] = matrix[i][0] * v.r + matrix[i][1] * v.g + matrix[i][2] * v.b;
    return out;
}
float3 profileRGB(float3 v, device const Tables &t, uint n) {
    if (features & (1 << 23)) v = transform(t.matrices[0], v);
    float3 f, result;
    for (uint i = 0; i < 3; ++i)
        f[i] = linear(t.encodeRGB, saturate(v[i]) * 4096) * (n - 1);
    uint3 base = min(uint3(f), n - 2);
    f -= float3(base);
    if (features & (1 << 22)) {
        for (uint i = 0; i < 3; ++i) {
            float a = t.grid[base[i]][i];
            result[i] = a + f[i] * (t.grid[base[i] + 1][i] - a);
        }
    } else {
        uint3 order = uint3(0, 1, 2);
        if (f.x < f.y) order.xy = order.yx;
        if (f[order.y] < f.z) order.yz = order.zy;
        if (f[order.x] < f[order.y]) order.xy = order.yx;
        uint3 stride = uint3(n * n, n, 1);
        uint j = (base.x * n + base.y) * n + base.z;
        result = t.grid[j];
        for (uint i = 0; i < 3; ++i) {
            uint k = j + stride[order[i]];
            result += f[order[i]] * (float3(t.grid[k]) - float3(t.grid[j]));
            j = k;
        }
    }
    for (uint i = 0; i < 3; ++i)
        result[i] = linear(t.decodeRGB, saturate(result[i]) * 4096);
    if (features & (1 << 24)) result += v - saturate(v);
    return (features & (1 << 23)) ? transform(t.matrices[1], result) : result;
}

kernel void colour(device const RGB *src [[buffer(0)]], device void *dst [[buffer(1)]],
                   device const RGB *guide [[buffer(2)]], device const RGB *vertices [[buffer(3)]],
                   device const Tables &t [[buffer(4)]],
                   constant Colour &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.width + pos.x;
    float3 v = src[i];
    if (features & 2) {
        v = camera(v, vertices, t);
        if (features & (1 << 25)) {
            float3 upper = camera(src[i], vertices + p.vertices, t);
            v += (upper - v) * p.blend;
        }
    } else {
        v *= p.exposure;
    }
    if (features & 4) v = calibrate(v, p);
    if (features & (1 << 15)) v = profileHSV(v, t, p);
    if (features & (1 << 17)) v = composite(t.profilePoint[0], v, true);
    for (uint c = 0; c < 3; ++c)
        if (features & (1u << (18 + c))) v[c] = lookup(t.profilePoint[c + 1], v[c], true);
    if (features & (1 << 21)) v = profileRGB(v, t, p.grid);
    if (features & 8)
        for (uint c = 0; c < 3; ++c)
            v[c] = lookup(t.contrast, v[c], false);
    if (features & 16) v = composite(t.ends, v, false);
    if (features & 32) v = mixer(v, t.bands);
    if (features & 64) v = composite(t.point[0], v, true);
    for (uint c = 0; c < 3; ++c)
        if (features & (128u << c)) v[c] = lookup(t.point[c + 1], v[c], true);
    if (features & 1024) {
        float3 original = v;
        if (features & 2048) {
            float3 codes = (features & 2) ? src[i] : guide[i];
            original = camera(codes, vertices + 2 * p.vertices, t);
        } else {
            v = grey(v);
        }
        v = monochrome(v, original, t.grey);
    }
    if (features & 4096) v = vibrance(v, p.vibrance);
    if (features & 8192) {
        float y = grey(v);
        v = y + (v - y) * p.saturation;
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
    if (features & 1)
        ((device ushort4 *)dst)[i] = encode(v, t);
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
kernel void sceneKey(device float4 *rows [[buffer(0)]], constant uint4 &p [[buffer(5)]]) {
    float4 total = 0, correction = 0;
    for (uint i = 1; i <= p.w; ++i) {
        float4 add = rows[i] - correction;
        float4 next = total + add;
        correction = (next - total) - add;
        total = next;
    }
    float mean = total.x / total.w, dark = total.y / (.15f * total.w), bright = total.z / (.2f * total.w);
    rows[0] = float4(clamp(mean, .22f, .68f), clamp(mean + .7f * bright - 4 * dark * dark, .18f, .58f), 0, 0);
}
struct Level {
    uint width, height, offset;
};
struct Pair {
    Level fine, coarse;
    float highlights, shadows;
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
                        uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.fine.width + pos.x, w = p.coarse.width;
    uint2 a = pos / 2;
    uint2 b = uint2(clamp(int2(a) + int2(pos % 2) * 2 - 1, int2(0), int2(w, p.coarse.height) - 1));
    device const float *base = levels + p.coarse.offset;
    float parent =
        (9 * base[a.y * w + a.x] + 3 * (base[a.y * w + b.x] + base[b.y * w + a.x]) + base[b.y * w + b.x]) * .0625f;
    float y = features ? guideLight(src[i]) : levels[p.fine.offset + i];
    float delta = parent - y, t = delta / .28f, remap = y + delta / (1 + t * t);
    if (!features) {
        levels[p.fine.offset + i] = remap;
        return;
    }
    float weight = min(.85f, min(2 * y, max(0.f, 3 - 4 * y)));
    float guide = y + weight * (remap - y);
    float2 key = scene[0].xy;
    float highlight = p.highlights * (.012f + .077f * y + 1.14f * max(0.f, guide - key.x - .06f));
    float k = key.y / .42f;
    float shadow = p.shadows * (.04f * k * k + 1.08f * max(0.f, key.y - guide));
    float amount = clamp(highlight + shadow, -.7f, .7f);
    float3 rgb = src[i];
    float lo = low(rgb), hi = high(rgb), dark = moveTone(lo, amount), bright = moveTone(hi, amount);
    src[i] = dark + (rgb - lo) * (hi > lo ? (bright - dark) / (hi - lo) : 0.f);
}

struct Window {
    uint width, height, radius;
    float trim, factor, remainder, amount, detail, extra;
};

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
    T mean(T a, T b, constant Window &p) {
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
    float3 adjust(float3 rgb, constant Window &p) {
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
    Texture mean(Texture x, Texture y, constant Window &p) {
        Texture t;
        t.root = a.mean(x.root, y.root, p);
        t.product = b.mean(x.product, y.product, p);
        return t;
    }
};

struct Residual {
    float4 value;
    Residual() = default;
    Residual(float3 rgb) {
        float y = light(rgb);
        float red = rgb.x - y, blue = rgb.z - y;
        value = float4(red, blue, red * red + blue * blue, y * y);
    }
    float3 adjust(float3 rgb, constant Window &p) {
        float variance = max(0.0f, value.z - value.x * value.x - value.y * value.y);
        float threshold = 0.00005f + 0.01f * value.w;
        float weight = p.amount * threshold / (threshold + variance * p.detail);
        float2 delta = (value.xy - Residual(rgb).value.xy) * weight;
        return rgb + float3(delta.x, -(0.28804f * delta.x + 0.00009f * delta.y) / 0.71187f, delta.y);
    }
};

struct Moments {
    float2 value;
    Moments() = default;
    Moments(float3 rgb) {
        float y = max(0.0f, light(rgb));
        value = float2(sqrt(y), y);
    }
    float3 adjust(float3 rgb, constant Window &p) {
        float y = sqrt(max(0.0f, light(rgb)));
        if (y <= 0) return rgb;
        float mean = value.x;
        float variance = max(0.0f, value.y - mean * mean);
        float spread = sqrt(variance);
        float fade = clamp(8 * min(y, 1 - y), 0.0f, 1.0f);
        float difference = y - mean;
        float delta, saturation = 1;
        switch (features) {
        case 2: {
            float lift = difference * 1.4f / (1 + 10 * spread);
            delta = p.amount * fade * lift;
            break;
        }
        case 3: {
            saturation = 1 + p.amount * 1.5f * min(1.f, y);
            delta = -p.amount * max(0.f, 1 - y) * (2 * y + .6f * (mean - y)) / (1 + 1.25f * y);
            break;
        }
        case 4: {
            float sigma = 0.001f + p.amount * 0.1f;
            float noise = sigma * sigma;
            float smooth = p.amount * noise / (noise + variance * (1 + 12 * p.detail));
            float restore = p.extra * variance / (variance + noise);
            float positive = light(max(rgb, 0.f));
            float weight = low(rgb) < 0 && positive > 0 ? y * y / positive : 1;
            delta = -difference * smooth * (1 - restore) * weight;
            break;
        }
        default: {
            float edge = variance / (variance + p.extra * p.extra + 1e-9f);
            float texture = 1 + p.detail / (1 + 400 * variance);
            float lift = p.amount * edge * texture * difference / sqrt(1 + 100 * difference * difference);
            delta = lift * fade;
            break;
        }
        }
        return relight(rgb, y, delta, saturation);
    }
};

template <class Field, class T> struct FieldSum {
    Sum<T> sum;
    void add(Field t) { sum.add(t.value); }
    void remove(Field t) { sum.add(-t.value); }
    Field mean(Field x, Field y, constant Window &p) {
        Field t;
        t.value = sum.mean(x.value, y.value, p);
        return t;
    }
};

template <class Field, class S>
void horizontal(device packed_float3 *rgb, device Field *rows, constant Window &p, uint2 pos) {
    uint x = pos.x * 8, row = pos.y * p.width;
    S sum;
    int r = int(p.radius);
    for (int i = -r; i < r; ++i)
        sum.add(Field(rgb[row + clamp(int(x) + i, 0, int(p.width) - 1)]));
    for (uint end = min(p.width, x + 8); x < end; ++x) {
        Field a(rgb[row + min(p.width - 1, x + p.radius)]);
        Field b(rgb[row + max(0, int(x) - r)]);
        sum.add(a);
        rows[row + x] = sum.mean(a, b, p);
        sum.remove(b);
    }
}

template <class Field, class S>
void vertical(device RGB *dst, device packed_float3 *rgb, device Field *rows, constant Window &p, uint2 pos) {
    uint y = pos.y * 8;
    S sum;
    int r = int(p.radius);
    for (int i = -r; i < r; ++i)
        sum.add(rows[clamp(int(y) + i, 0, int(p.height) - 1) * p.width + pos.x]);
    for (uint end = min(p.height, y + 8); y < end; ++y) {
        Field a = rows[min(p.height - 1, y + p.radius) * p.width + pos.x];
        Field b = rows[max(0, int(y) - r) * p.width + pos.x];
        sum.add(a);
        uint i = y * p.width + pos.x;
        dst[i] = sum.mean(a, b, p).adjust(rgb[i], p);
        sum.remove(b);
    }
}

kernel void across(device packed_float3 *rgb [[buffer(0)]], device void *rows [[buffer(1)]],
                   constant Window &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    if (features == 0)
        horizontal<Texture, TextureSum>(rgb, (device Texture *)rows, p, pos);
    else if (features == 1)
        horizontal<Residual, FieldSum<Residual, float4>>(rgb, (device Residual *)rows, p, pos);
    else
        horizontal<Moments, FieldSum<Moments, float2>>(rgb, (device Moments *)rows, p, pos);
}

kernel void down(device RGB *dst [[buffer(2)]], device packed_float3 *rgb [[buffer(0)]],
                 device void *rows [[buffer(1)]], constant Window &p [[buffer(5)]],
                 uint2 pos [[thread_position_in_grid]]) {
    if (features == 0)
        vertical<Texture, TextureSum>(dst, rgb, (device Texture *)rows, p, pos);
    else if (features == 1)
        vertical<Residual, FieldSum<Residual, float4>>(dst, rgb, (device Residual *)rows, p, pos);
    else
        vertical<Moments, FieldSum<Moments, float2>>(dst, rgb, (device Moments *)rows, p, pos);
}

struct Map {
    uint width, height, step, cols, rows, radius;
    float amount;
};
kernel void measureMap(device const RGB *src [[buffer(0)]], device float2 *dst [[buffer(1)]],
                       constant Map &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint2 origin = pos * p.step, size = min(uint2(p.step), uint2(p.width, p.height) - origin);
    uint step = features ? max(1u, (size.x + 2) / 4) : p.step;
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
    dst[pos.y * p.cols + pos.x] = features ? float2(sqrt(max(0.f, dark)), sqrt(y)) : float2(y, 0);
}
kernel void erode(device const float2 *src [[buffer(0)]], device float2 *dst [[buffer(1)]],
                  constant Map &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.cols + pos.x, step = features ? p.cols : 1;
    uint x = features ? pos.y : pos.x, size = features ? p.rows : p.cols;
    float dark = src[i].x;
    for (uint k = max(0, int(x) - int(p.radius)); k < min(x + p.radius + 1, size); ++k)
        dark = min(dark, src[i - x * step + k * step].x);
    dst[i] = float2(dark, src[i].y);
}
// Preserve the running sum order on the small transposed map.
kernel void blurMap(device const float2 *src [[buffer(0)]], device float2 *dst [[buffer(1)]],
                    constant Map &p [[buffer(5)]], uint j [[thread_position_in_grid]]) {
    uint w = features ? p.rows : p.cols, h = features ? p.cols : p.rows, r = p.radius;
    src += j * w;
    float2 sum = src[0] * float(r);
    float factor = 1.f / float(2 * r + 1);
    for (uint i = 0; i < r; ++i)
        sum += src[min(i, w - 1)];
    for (uint i = 0; i < w; ++i) {
        sum += src[min(i + r, w - 1)];
        dst[i * h + j] = sum * factor;
        sum -= src[max(0, int(i) - int(r))];
    }
}
float3 surround(float3 rgb, float2 base, float a) {
    float y = sqrt(max(0.f, light(rgb)));
    if (!features) {
        if (y <= .06f || y >= 1) return rgb;
        float gain = min(.69f, min(2.23f * (y - .06f), 1.48f * (1 - y)));
        float difference = base.x - y * y;
        float lift = difference / (1 + .85f * max(0.f, difference));
        return relight(rgb, y, a * gain * lift, 1);
    }
    y = min(1.f, y);
    float v = saturate(base.x), l = saturate(base.y);
    float dark = sqrt(max(0.f, low(rgb)));
    float density = .3f + v * (3.65f * (1 - y) + .86f * v + .56f * a) + y * (1.28f * y - 1.66f) + .5f * l;
    float chroma = .48f + 2 * (v - l) + 1.44f * v * v + .53f * y + 1.42f * (dark - y);
    float divisor = y + (1 - y) * exp(a * max(0.f, density));
    float sat = exp(a * clamp(chroma, 0.f, 2.f));
    if (y == 1) {
        float g = light(rgb);
        return g + (rgb - g) * (sat / divisor);
    }
    return relight(rgb, y, y / divisor - y, sat);
}
kernel void adjustMap(device const RGB *src [[buffer(0)]], device const float2 *base [[buffer(1)]],
                      device RGB *dst [[buffer(2)]], constant Map &p [[buffer(5)]],
                      uint2 pos [[thread_position_in_grid]]) {
    float2 point = max(0.f, (float2(pos) + .5f) / float(p.step) - .5f);
    uint2 a = uint2(point), b = min(a + 1, uint2(p.cols, p.rows) - 1);
    float2 f = point - float2(a);
    float2 top = base[a.y * p.cols + a.x], bottom = base[b.y * p.cols + a.x];
    top += (base[a.y * p.cols + b.x] - top) * f.x;
    bottom += (base[b.y * p.cols + b.x] - bottom) * f.x;
    uint i = pos.y * p.width + pos.x;
    dst[i] = surround(src[i], top + (bottom - top) * f.y, p.amount);
}

struct Mask {
    float gain, radius, spread, roundness, protect;
};
struct Effects {
    uint width, height;
    Mask mask;
    packed_float2 amplitude;
};
float3 vignette(float3 rgb, uint2 pos, float2 size, constant Mask &m) {
    float2 scale = 2000 / (size + (min(size.x, size.y) - size) * max(0.f, m.roundness));
    float2 point = (float2(pos) + .5f - size / 2) * scale;
    float inner = max(0.f, m.radius - m.spread);
    float radial = saturate((sqrt(point.x * point.x + point.y * point.y) - inner) / (m.radius + m.spread - inner));
    if (m.roundness < 0) {
        float2 d = abs(point) - .9f * m.radius, a = max(d, 0.f);
        float distance = min(0.f, max(d.x, d.y)) + sqrt(a.x * a.x + a.y * a.y) - m.radius * .1f;
        float t = saturate(.5f + .35f * distance / m.spread);
        radial += (radial - t * t * (3 - 2 * t)) * m.roundness;
    }
    return rgb * (1 + m.gain * radial * (1 - m.protect * saturate(light(rgb))));
}
kernel void falloff(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                    constant Effects &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.width + pos.x;
    dst[i] = vignette(src[i], pos, float2(p.width, p.height), p.mask);
}

struct Geometry {
    uint width, height, cols, rows, turns;
    float step;
    packed_float2 origin, size, centre, offset, scale, rotation, frame, stretch, straighten;
    float distortion, inverseRadius;
    RGB inverse[3];
};
float2 rotatePoint(float2 v, float2 cs) {
    return float2(cs.x * v.x - cs.y * v.y, cs.y * v.x + cs.x * v.y);
}
float3 sampleFrame(device const RGB *src, float2 point, constant Geometry &p) {
    float2 r = float2(p.origin) + point - float2(p.centre);
    if (features & 1) {
        r = rotatePoint(r - float2(p.offset), p.rotation) * float2(p.scale) / float2(p.centre);
        float3 uvw;
        for (uint j = 0; j < 3; ++j)
            uvw[j] = p.inverse[j][0] * r.x + p.inverse[j][1] * r.y + p.inverse[j][2];
        if (any(abs(uvw.xy) > uvw.z) || uvw.z <= 0) return 0;
        r = uvw.xy / uvw.z * float2(p.centre);
    }
    if (p.turns & 1) r = float2(r.y, -r.x);
    if (p.turns & 2) r = -r;
    float2 q = float2(p.frame) + rotatePoint(r * float2(p.stretch), p.straighten);
    float2 size = float2(p.width, p.height);
    if (features & 2) {
        float2 d = q - size * .5f;
        float radius = min(1.f, sqrt(d.x * d.x + d.y * d.y) * p.inverseRadius);
        q += d * (p.distortion * (1 - radius) * (1 - radius) * (1 + 2 * radius));
        if (any(abs(q - size * .5f) > size * .5f)) return 0;
    }
    q = clamp(q - .5f, float2(0), size - 1);
    uint2 a = uint2(q), b = min(a + 1, uint2(p.width, p.height) - 1);
    float2 f = q - float2(a);
    float3 tl = src[a.y * p.width + a.x], tr = src[a.y * p.width + b.x];
    float3 bl = src[b.y * p.width + a.x], br = src[b.y * p.width + b.x];
    float3 top = tl + (tr - tl) * f.x;
    return top + (bl + (br - bl) * f.x - top) * f.y;
}
kernel void geometry(device const RGB *src [[buffer(0)]], device RGB *dst [[buffer(1)]],
                     constant Geometry &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    float2 size = p.size;
    uint2 n = uint2(ceil(min(p.step, size) * .5f));
    float2 step = p.step / float2(n);
    float left = float(pos.x) * p.step, top = size.y - float(p.rows - pos.y) * p.step;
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
float noise(uint x, uint y) {
    uint z = (x * 0x9e3779b9u) ^ (y * 0x85ebca6bu) ^ 0x73696c76u;
    z = (z ^ (z >> 16)) * 0x7feb352du;
    z = (z ^ (z >> 15)) * 0x846ca68bu;
    return float(z >> 8) / 8388608 - 1;
}
float coverage(Span s, uint i, float whole) {
    if (s.first == s.last) return 1;
    return i == s.first ? s.start : i == s.last ? s.finish : whole;
}
float grain(Span xs, Span ys, float whole) {
    float total = 0;
    for (uint y = ys.first; y <= ys.last; ++y) {
        float row = 0;
        for (uint x = xs.first; x <= xs.last; ++x)
            row += coverage(xs, x, whole) * noise(x, y);
        total += row * coverage(ys, y, whole);
    }
    return total;
}
struct Grain {
    uint width;
    float smooth, rough;
};
kernel void grainField(device float2 *field [[buffer(0)]], device const Tables &t [[buffer(4)]],
                       constant Grain &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    field[pos.y * p.width + pos.x] = float2(grain(t.spans[pos.x][0], t.spans[pos.y][0], p.smooth),
                                            grain(t.spans[pos.x][1], t.spans[pos.y][1], p.rough));
}
kernel void deliver(device const RGB *src [[buffer(0)]], device ushort4 *dst [[buffer(1)]],
                    device const float2 *field [[buffer(2)]], device const Tables &t [[buffer(4)]],
                    constant Effects &p [[buffer(5)]], uint2 pos [[thread_position_in_grid]]) {
    uint i = pos.y * p.width + pos.x;
    float3 v = src[i];
    if (features & 1) v = vignette(v, pos, float2(p.width, p.height), p.mask);
    if (features & 2) {
        float2 amount = field[i] * float2(p.amplitude);
        v += (amount.x + amount.y) * max(0.f, min(v, 1 - v));
    }
    dst[i] = encode(v, t);
}
