//! Estimate chromaticity on the native camera grid, once before reduction.
//! A Bayer cell has one red and one blue measurement. Average 4×4 such
//! cells before comparing their colours, then restore each site's own Y.
const std = @import("std");
const noise = @import("raw_noise.zig");
const lamp = @import("gamut.zig").light;
const strips = @import("develop.zig").strips;
const Pixel = [3]u16;
const RGB = @Vector(3, f32);
const side = 8;

fn all(x: f32) RGB {
    return @splat(x);
}
fn sum(x: RGB) f32 {
    return @reduce(.Add, x);
}

const Guide = struct {
    source: []const Pixel,
    pixels: []Pixel,
    strength: f32,
    tolerance: f32,
    radius: f32,
    w: usize,
    cols: usize,
    cells: []RGB,
    ratios: []RGB,
    weights: RGB,
    neutral: RGB,
    gain: RGB,
    shot: RGB,
    read: RGB,

    // Deep blue lamps have next to no luminance in some camera matrices.
    // Dividing by it, or scaling with it, would turn them black.
    fn lightOf(self: *const Guide, colour: RGB) f32 {
        return lamp(sum(colour * self.weights), @reduce(.Max, colour * self.gain));
    }

    fn means(self: *const Guide, first: usize, end: usize) void {
        for (first..end) |y| {
            const bottom = @min((y + 1) * side, self.pixels.len / self.w);
            for (0..self.cols) |x| {
                const right = @min((x + 1) * side, self.w);
                var s: @Vector(3, u32) = @splat(0);
                for (y * side..bottom) |j| {
                    for (self.source[j * self.w + x * side .. j * self.w + right]) |p| s += @as(@Vector(3, u16), p);
                }
                self.cells[y * self.cols + x] = @as(RGB, @floatFromInt(s)) / all(@floatFromInt((bottom - y * side) * (right - x * side)));
            }
        }
    }

    fn pool(self: *const Guide, first: usize, end: usize) void {
        const rows = self.cells.len / self.cols;
        for (first..end) |y| {
            for (0..self.cols) |x| {
                const pos = y * self.cols + x;
                const centre = self.cells[pos];
                const variance = sum(self.shot * centre + self.read);
                // Two means each have sixteen independent observations
                // per colour. Keep neighbours within three standard errors.
                const limit = 1 + (2.0 * 9 / 16.0) * variance;
                var pooled: RGB = @splat(0);
                var total: f32 = 0;
                const r: usize = @intFromFloat(@ceil(self.radius));
                const edge = self.radius + 1 - @as(f32, @floatFromInt(r));
                for (y -| r..@min(rows, y + r + 1)) |j| {
                    for (x -| r..@min(self.cols, x + r + 1)) |i| {
                        const p = self.cells[j * self.cols + i];
                        const d = p - centre;
                        const distance = sum(d * d) / limit;
                        const outer = i + r == x or i == x + r or j + r == y or j == y + r;
                        const weight = (if (outer) edge else 1) / (1 + distance * distance);
                        pooled += p * all(weight);
                        total += weight;
                    }
                }
                // Invert the black clip on the neighbourhood mean. A
                // zero-mean Gaussian clipped at zero averages 0.399σ.
                // Approximate the falling bias up to two standard deviations.
                const mean = pooled / all(total);
                // Only read noise is present at black. Counting the
                // signal-dependent term here clips real shadow colours.
                const sigma = @sqrt(self.read + all(1));
                const tail = @max(all(0), all(2) - mean / sigma);
                const colour = @max(all(0), mean - all(0.15625) * sigma * tail * tail);
                const light = self.lightOf(colour);
                // Bound division by a noisy estimate of light. The uncertainty
                // falls as the surrounding signal rises. A black surround
                // with no recoverable colour has only the As Shot white.
                const uncertainty = sum(self.read) / @max(1, sum(mean));
                self.ratios[pos] = if (light > 0)
                    (colour + self.neutral * all(uncertainty)) / all(light + uncertainty)
                else
                    self.neutral;
            }
        }
    }

    // Each near estimate covers five cells across. Sample it on a
    // coarser grid to suppress broad colour fluctuations in the shadows.
    // Only combine ratios that agree within the uncertainty of the near
    // estimate. Compare at the centre's light so grain does not form edges.
    fn coarse(self: *const Guide, first: usize, end: usize) void {
        const rows = self.cells.len / self.cols;
        const step = 3;
        for (first..end) |y| {
            for (0..self.cols) |x| {
                const pos = y * self.cols + x;
                const centre = self.cells[pos];
                const variance = sum(self.shot * centre + self.read);
                const near = self.ratios[pos];
                const light = self.lightOf(centre);
                const scale = light * light / (1 + (9.0 / 64.0) * variance);
                var total: f32 = 0;
                var pooled: RGB = @splat(0);
                var j = y % step + (y / step -| 2) * step;
                while (j < @min(rows, y + 2 * step + 1)) : (j += step) {
                    var i = x % step + (x / step -| 2) * step;
                    while (i < @min(self.cols, x + 2 * step + 1)) : (i += step) {
                        const p = self.ratios[j * self.cols + i];
                        const d = p - near;
                        const distance = sum(d * d) * scale;
                        const weight = 1 / (1 + distance * distance);
                        pooled += p * all(weight);
                        total += weight;
                    }
                }
                const mix = variance / @max(1, variance + 0.5 * sum(centre * centre));
                self.cells[pos] = near + all(mix) * (pooled / all(total) - near);
            }
        }
    }

    fn row(self: *const Guide, y: usize) []const RGB {
        // The coarse pass replaces the cell means with final ratios.
        const offset = @min(y * self.cols, self.cells.len - self.cols);
        return self.cells[offset..][0..self.cols];
    }

    fn restore(self: *const Guide, first: usize, end: usize) void {
        for (first..end) |y| {
            const j = (y + side / 2) / side;
            const a = self.row(j -| 1);
            const b = self.row(j);
            const fy = all((@as(f32, @floatFromInt((y + side / 2) % side)) + 0.5) / side);
            var left = a[0] + fy * (b[0] - a[0]);
            var start: usize = 0;
            for (0..self.cols + 1) |i| {
                const k = @min(i, self.cols - 1);
                const right = a[k] + fy * (b[k] - a[k]);
                const stop = @min(self.w, i * side + side / 2);
                const step = (right - left) / all(side);
                var x = start;
                while (x < stop) {
                    const pos = y * self.w + x;
                    if (stop - x >= 4) {
                        self.restoreSites(4, pos, x - start, left, step);
                        x += 4;
                    } else {
                        self.restoreSites(1, pos, x - start, left, step);
                        x += 1;
                    }
                }
                start = stop;
                left = right;
            }
        }
    }

    // Interpolate across a cell in groups of adjacent sites. Sum each
    // site's channels in RGB order, including at a partial right edge.
    fn restoreSites(self: *const Guide, comptime n: usize, pos: usize, offset: usize, left: RGB, step: RGB) void {
        const V = @Vector(n, f32);
        const zero: V = @splat(0);
        const one: V = @splat(1);
        const src = self.source[pos..][0..n];
        var x: V = undefined;
        inline for (0..n) |i| x[i] = @as(f32, @floatFromInt(offset + i)) + 0.5;
        var values: [3]V = undefined;
        var light = zero;
        var peak = zero;
        var variance = zero;
        inline for (0..3) |c| {
            var channel: @Vector(n, u16) = undefined;
            inline for (0..n) |i| channel[i] = src[i][c];
            values[c] = @floatFromInt(channel);
            light += values[c] * @as(V, @splat(self.weights[c]));
            peak = @max(peak, values[c] * @as(V, @splat(self.gain[c])));
            variance += @as(V, @splat(self.shot[c])) * values[c] + @as(V, @splat(self.read[c]));
        }
        light = @max(zero, lamp(light, peak));
        var delta: [3]V = undefined;
        var power = zero;
        inline for (0..3) |c| {
            const ratio = @as(V, @splat(left[c])) + @as(V, @splat(step[c])) * x;
            delta[c] = ratio * light - values[c];
            power += delta[c] * delta[c];
        }
        // Keep isolated saturated lines and lamps narrower than a cell.
        const limit = one + @as(V, @splat(self.tolerance)) * variance;
        const amount = @min(one, limit / @max(one, power));
        const weight = @as(V, @splat(self.strength)) * amount * amount;
        const dst = self.pixels[pos..][0..n];
        inline for (0..3) |c| {
            const out = values[c] + delta[c] * weight;
            const codes: @Vector(n, u16) = @intFromFloat(@min(@as(V, @splat(65535)), @max(zero, out + @as(V, @splat(0.5)))));
            inline for (0..n) |i| dst[i][c] = codes[i];
        }
    }
};

pub fn filter(allocator: std.mem.Allocator, source: []const Pixel, w: usize, model: noise.Model, weights: [3]f32, neutral: [3]f64, settings: *const @import("develop.zig").Settings) !?[]Pixel {
    const h = source.len / w;
    const cols = (w + side - 1) / side;
    const rows = (h + side - 1) / side;
    const scaled = model.scaled(@splat(65535), 1);
    // Ignore a profile that claims more than full-scale noise at white.
    for (model.variance(@splat(1))) |v| if (!(v > 0 and v <= 1)) return null;
    const white: RGB = @floatCast(@as(@Vector(3, f64), neutral));
    const light = sum(white * weights);
    if (!(light > 0 and std.math.isFinite(light))) return null;
    // Shot noise at middle grey in 8-bit linear codes. Fade in above
    // the quantisation floor. Higher manual amounts reach quieter files.
    const shot: RGB = @floatCast(@as(@Vector(3, f64), scaled.a));
    const grey = 255 * @sqrt(0.18 * sum(shot) / (3 * 65535));
    const extra = @max(0, (settings.chroma - 25) / 75);
    const visible = std.math.clamp((grey - 1.5) * 4, 0, 1);
    const strength = std.math.lerp(visible * 0.97, 1, extra) * @min(1, settings.chroma / 25);
    if (strength == 0) return null;
    const cells = try allocator.alloc(RGB, 2 * rows * cols);
    defer allocator.free(cells);
    const pixels = try allocator.alloc(Pixel, source.len);
    const guide = Guide{
        .source = source,
        .pixels = pixels,
        .strength = strength,
        .tolerance = 16 * (1.5 - settings.chroma_detail / 100) * (0.75 + settings.chroma / 100),
        .radius = 1 + settings.smoothness / 50 + extra,
        .w = w,
        .cols = cols,
        .cells = cells[0 .. rows * cols],
        .ratios = cells[rows * cols ..],
        .weights = weights,
        .neutral = white / all(light),
        .gain = all(light) / white,
        .shot = shot,
        .read = @floatCast(@as(@Vector(3, f64), scaled.b)),
    };
    const n = @min(48, rows);
    strips(&guide, rows, n, Guide.means);
    strips(&guide, rows, n, Guide.pool);
    strips(&guide, rows, n, Guide.coarse);
    strips(&guide, h, n, Guide.restore);
    return pixels;
}

test "native colour noise reduction keeps luminance grain and a one-pixel coloured line" {
    const w = 73;
    var original: [w * 39]Pixel = undefined;
    var gen = std.Random.DefaultPrng.init(121);
    for (&original, 0..) |*p, i| {
        const grey: u16 = gen.random().intRangeAtMost(u16, 12000, 14000);
        const red: u16 = gen.random().intRangeAtMost(u16, 0, 1600);
        p.* = if (i % w == 34) .{ 38000, 5500, 3000 } else .{ grey + red - 800, grey, grey + 800 - red };
    }
    const pixels = (try filter(std.testing.allocator, &original, w, .{ .a = @splat(0.0003), .b = @splat(0) }, .{ 0.25, 0.5, 0.25 }, @splat(1), &.{ .chroma = 25 })).?;
    defer std.testing.allocator.free(pixels);
    for (pixels, original, 0..) |p, before, i| {
        const y = @as(u32, p[0]) + 2 * @as(u32, p[1]) + p[2];
        const old = @as(u32, before[0]) + 2 * @as(u32, before[1]) + before[2];
        try std.testing.expect(@max(y, old) - @min(y, old) <= 2);
        if (i % w == 34) {
            try std.testing.expect(p[0] > 37000 and p[2] < 4000);
        } else if (i % w < 20 or i % w > 50) {
            try std.testing.expect(@max(p[0], p[2]) - @min(p[0], p[2]) < 500);
        }
    }
}

test "adjacent Auto ISO values preserve the colour of a dark patch across gain changes" {
    const original: [32 * 32]Pixel = @splat(.{ 256, 480, 192 });
    inline for (.{ .{ .q3, 25000 }, .{ .gr3, 25600 }, .{ .gr3, 51200 } }) |pair| {
        var previous: ?Pixel = null;
        for (pair[1] - 1..pair[1] + 1) |iso| {
            const model = noise.measured(pair[0], @intCast(iso)).?;
            const pixels = (try filter(std.testing.allocator, &original, 32, model, .{ 0.25, 0.5, 0.25 }, .{ 0.5, 1, 0.75 }, &.{ .chroma = 25 })).?;
            defer std.testing.allocator.free(pixels);
            if (previous) |before| {
                for (before, pixels[0]) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 2);
            }
            previous = pixels[0];
        }
    }
}

test "a violet lamp keeps its light through colour noise reduction at low and high ISO" {
    // Row of luminance from a camera matrix that puts this lamp below zero.
    const weights = [3]f32{ 0.62, 0.9, -0.38 };
    const white = [3]f64{ 0.5, 1, 0.625 };
    var original: [64 * 64]Pixel = undefined;
    for ([_]noise.Model{ .{ .a = @splat(0.0003), .b = @splat(0) }, .{ .a = @splat(0.004), .b = @splat(0.000001) } }) |model| {
        var gen = std.Random.DefaultPrng.init(7);
        const lamp_colour = [3]f64{ 3000, 1000, 24000 };
        var clean: [3]f64 = @splat(0);
        for (&original) |*p| for (p, lamp_colour, model.a, 0..) |*v, c, a, k| {
            const sample = std.math.clamp(c + gen.random().floatNorm(f64) * @sqrt(c * 65535 * a), 0, 65535);
            v.* = @intFromFloat(sample);
            clean[k] += sample / @as(f64, original.len);
        };
        const pixels = (try filter(std.testing.allocator, &original, 64, model, weights, white, &.{ .chroma = 25 })).?;
        defer std.testing.allocator.free(pixels);
        var mean: [3]f64 = @splat(0);
        for (pixels) |p| for (&mean, p) |*m, v| {
            m.* += @as(f64, @floatFromInt(v)) / @as(f64, original.len);
        };
        // It used to end at zero in every channel.
        for (mean, clean) |m, c| try std.testing.expect(m > 0.98 * c and m < 1.02 * c);
    }
}
