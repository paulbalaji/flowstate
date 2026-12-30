// Finish the mosaic once, before metering and the shared native noise filter.
// The local ratio pools nine samples, including both phases of green. Recover
// contrast in their common light without sharpening the colour differences.
const std = @import("std");
const Pixel = [3]u16;
const RGB = @Vector(3, f32);

fn all(x: f32) RGB {
    return @splat(x);
}

fn light(v: RGB) f32 {
    return (v[0] + 2 * v[1] + v[2]) * 0.25;
}

pub fn apply(src: []const Pixel, dst: []Pixel, w: usize, noise: [2]f32) void {
    @memcpy(dst, src);
    const h = src.len / w;
    if (w < 3 or h < 3) return;
    for (1..h - 1) |y| {
        for (1..w - 1) |x| {
            const i = y * w + x;
            const value: RGB = @floatFromInt(@as(@Vector(3, u16), src[i]));
            const l = light(value);
            var lo = l;
            var hi = l;
            var sum: RGB = @splat(0);
            for (y - 1..y + 2) |j| {
                for (src[j * w + x - 1 ..][0..3]) |sample| {
                    const s: RGB = @floatFromInt(@as(@Vector(3, u16), sample));
                    sum += s;
                    lo = @min(lo, light(s));
                    hi = @max(hi, light(s));
                }
            }
            const mean = sum * all(1.0 / 9.0);
            const m = light(mean);
            const span = hi - lo;
            const v = span * span;
            const signal = v / (v + 10 * (noise[1] + noise[0] * m) + 1);
            const delta = mean * all(l / @max(1, m)) - value;
            // Keep saturated points and edges that change colour more than light.
            const support = (0.5 * v + 0.05 * l * l) / (1 + @reduce(.Add, delta * delta));
            const keep = @min(1, @reduce(.Min, value) * 10 / @max(1, l));
            const rgb = value + delta * all(@min(1, support) * signal * keep);
            const gain = 2 * l * (l - m) / (l + m + 1);
            const lift = std.math.clamp(gain, @max(-0.16 * l, lo - l), @min(0.32 * l, hi - l + 0.1 * @min(span, @max(0, lo - span))));
            const result = rgb * all(1 + signal * lift / @max(1, l));
            dst[i] = @as(@Vector(3, u16), @intFromFloat(@min(all(65535), @max(all(0), result + all(0.5)))));
        }
    }
}
