//! Evens the light between overlapping photos and decides which photo each
//! place in a panorama comes from.
//! Ported from opencv modules/stitching/src/seam_finders.cpp e4f78fbcf1a773fbed69e14500e8b734963eb585
//!
//! Copyright (C) 2000-2008, Intel Corporation, all rights reserved.
//! Copyright (C) 2009, Willow Garage Inc., all rights reserved.
//! Third party copyrights are property of their respective owners.
//!
//! Redistribution and use in source and binary forms, with or without modification,
//! are permitted provided that the following conditions are met:
//!   * Redistribution's of source code must retain the above copyright notice,
//!     this list of conditions and the following disclaimer.
//!   * Redistribution's in binary form must reproduce the above copyright notice,
//!     this list of conditions and the following disclaimer in the documentation
//!     and/or other materials provided with the distribution.
//!   * The name of the copyright holders may not be used to endorse or promote products
//!     derived from this software without specific prior written permission.
//!
//! This software is provided by the copyright holders and contributors "as is" and
//! any express or implied warranties, including, but not limited to, the implied
//! warranties of merchantability and fitness for a particular purpose are disclaimed.
//! In no event shall the Intel Corporation or contributors be liable for any direct,
//! indirect, incidental, special, exemplary, or consequential damages
//! (including, but not limited to, procurement of substitute goods or services;
//! loss of use, data, or profits; or business interruption) however caused
//! and on any theory of liability, whether in contract, strict liability,
//! or tort (including negligence or otherwise) arising in any way out of
//! the use of this software, even if advised of the possibility of such damage.
const std = @import("std");
const panorama = @import("panorama.zig");
const align_ = @import("panorama_align.zig");
const max_flow = @import("max_flow.zig");
const strips = @import("develop.zig").strips;
const Allocator = std.mem.Allocator;
const Source = panorama.Source;
const Canvas = panorama.Canvas;
const RGB = panorama.RGB;
/// Outside every photo.
pub const nobody = 255;

fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

fn float(n: anytype) f32 {
    return @floatFromInt(n);
}

fn radius(x: f64, y: f64, s: *const Source) f64 {
    const cx = (number(s.width) - 1) / 2;
    const cy = (number(s.height) - 1) / 2;
    return ((x - cx) * (x - cx) + (y - cy) * (y - cy)) / (cx * cx + cy * cy);
}

fn mean(v: RGB) f64 {
    return @reduce(.Add, v) / 3;
}

fn bilinear(pixels: []const RGB, width: usize, x: f64, y: f64) RGB {
    const u: usize = @intFromFloat(x);
    const v: usize = @intFromFloat(y);
    const fx: RGB = @splat(@floatCast(x - number(u)));
    const fy: RGB = @splat(@floatCast(y - number(v)));
    const p = pixels[v * width + u ..];
    const q = pixels[(v + 1) * width + u ..];
    const above = p[0] + (p[1] - p[0]) * fx;
    const below = q[0] + (q[1] - q[0]) * fx;
    return above + (below - above) * fy;
}

/// Fits one gain per photo and a falloff towards the corners that all share,
/// from the light in the overlaps. Returns the falloff.
pub fn light(arena: Allocator, sources: []Source) !f64 {
    const n = sources.len;
    const seed = try arena.alloc(f64, n);
    var known = true;
    var total: f64 = 0;
    for (sources) |s| {
        known = known and s.exposure > 0;
        total += @log(@max(1e-30, s.exposure));
    }
    for (seed, sources) |*v, s| v.* = if (known) @exp(total / number(n)) / s.exposure else 1;

    const Sample = struct { i: usize, j: usize, spread: f64, target: f64, light: f64 };
    var samples: std.ArrayList(Sample) = .empty;
    for (sources, 0..) |*a, i| for (sources[0..i], 0..) |*b, j| {
        const back = b.view(b.width, b.height);
        const before = samples.items.len;
        var y: usize = 4;
        while (y < a.height) : (y += 10) {
            var x: usize = 4;
            while (x < a.width) : (x += 10) {
                const u, const v = back.at(align_.times(a.camera.turn, a.photo().ray(number(x), number(y), a.camera))) orelse continue;
                if (!(u >= 0 and v >= 0 and u < number(b.width - 1) and v < number(b.height - 1))) continue;
                const p = a.small[y * a.width + x];
                const o = bilinear(b.small, b.width, u, v);
                if (@reduce(.Max, @max(p, o)) >= 0.96 or @min(mean(p), mean(o)) <= 0.004) continue;
                try samples.append(arena, .{ .i = i, .j = j, .spread = radius(number(x), number(y), a) - radius(u, v, b), .target = @log(mean(o) * seed[j] / (mean(p) * seed[i])), .light = @min(mean(p), mean(o)) });
            }
        }
        if (samples.items.len - before < 24) samples.items.len = before;
    };
    const m = n + 1;
    const fit = try arena.alloc(f64, m);
    const left = try arena.alloc(f64, m * m);
    const right = try arena.alloc(f64, m);
    @memset(fit, 0);
    for (0..7) |_| {
        @memset(left, 0);
        @memset(right, 0);
        for (0..m) |k| left[k * m + k] = 2;
        for (samples.items) |s| {
            const gap = fit[s.i] - fit[s.j] + fit[n] * s.spread - s.target;
            // Stray light adds the same everywhere, which changes dark places the most.
            const weight = s.light * 0.04 / @max(0.04, @abs(gap));
            const row = [_]struct { usize, f64 }{ .{ s.i, 1 }, .{ s.j, -1 }, .{ n, s.spread } };
            for (row) |p| {
                right[p[0]] += weight * p[1] * s.target;
                for (row) |q| left[p[0] * m + q[0]] += weight * p[1] * q[1];
            }
        }
        if (!align_.cholesky(left, right)) return error.OutOfMemory;
        @memcpy(fit, right);
    }
    for (sources, seed, fit[0..n]) |*s, k, f| s.gain = @floatCast(k * @exp(f));
    return std.math.clamp(fit[n], 0, 1.2);
}

/// One photo rolled out on the panorama's canvas, with its light evened.
pub const Layer = struct {
    left: usize,
    top: usize,
    width: usize,
    height: usize,
    /// Linear camera values.
    pixels: []RGB,
    /// -1 on the rim, 0 outside the photo, 1 too near its edge for a soft cut, 2 inside.
    cover: []i8,
    /// How sure it is that each channel is at the top of its range.
    cut: []RGB,
    /// Largest for the photo with the least exposure.
    gain: f32 = 1,

    fn at(self: *const Layer, x: usize, y: usize) ?usize {
        if (x < self.left or y < self.top or x >= self.left + self.width or y >= self.top + self.height) return null;
        return (y - self.top) * self.width + x - self.left;
    }
};

/// How sure it is that each channel is cut off, 0 to 1. Averages of a cut off
/// edge lie below 1.
pub fn cutBy(code: RGB) RGB {
    return std.math.clamp((code - @as(RGB, @splat(0.96))) / @as(RGB, @splat(0.03)), @as(RGB, @splat(0)), @as(RGB, @splat(1)));
}

fn blown(cut: RGB) bool {
    return @reduce(.Max, cut) > 0;
}

const Roll = struct {
    source: *const Source,
    shade: f64,
    /// Half the size of the source's own picture, like the canvas.
    half: []const RGB,
    cols: usize,
    lines: usize,
    canvas: Canvas,
    neutral: RGB,
    layer: *Layer,
    corners: []bool,

    // A canvas pixel stands for a whole block in the result. Check each
    // shared corner once, with both sizes since the proof rounds its height.
    fn vertices(self: @This(), first: usize, end: usize) void {
        const s = self.source;
        const full = s.view(s.full[0], s.full[1]);
        const small = s.view(s.width, s.height);
        const stride = self.layer.width + 1;
        for (first..end) |y| for (0..stride) |x| {
            const ray = self.canvas.ray(number(self.layer.left + x) - 0.5, number(self.layer.top + y) - 0.5);
            self.corners[y * stride + x] = full.contains(ray) and small.contains(ray);
        };
    }

    fn rows(self: @This(), first: usize, end: usize) void {
        const view = self.source.view(self.cols, self.lines);
        const right = number(self.cols - 1);
        const bottom = number(self.lines - 1);
        const corner = 1 / ((right * right + bottom * bottom) / 4);
        for (first..end) |y| for (0..self.layer.width) |x| {
            const i = y * self.layer.width + x;
            self.layer.cover[i] = 0;
            self.layer.cut[i] = @splat(0);
            self.layer.pixels[i] = @splat(0);
            const u, const v = view.at(self.canvas.ray(number(self.layer.left + x), number(self.layer.top + y))) orelse continue;
            const inside = @min(u, right - u, v, bottom - v);
            const k = i + y;
            const below = k + self.layer.width + 1;
            const c = self.corners;
            if (!(c[k] and c[k + 1] and c[below] and c[below + 1])) {
                if (c[k] or c[k + 1] or c[below] or c[below + 1]) self.layer.cover[i] = -1;
                continue;
            }
            self.layer.cover[i] = if (inside < 1.5) 1 else 2;
            const cu = std.math.clamp(u, 0, right - 1e-6);
            const cv = std.math.clamp(v, 0, bottom - 1e-6);
            const r = ((u - right / 2) * (u - right / 2) + (v - bottom / 2) * (v - bottom / 2)) * corner;
            const gain: f32 = @floatCast(self.source.gain * @exp(self.shade * r));
            const code = bilinear(self.half, self.cols, cu, cv);
            const sample = self.source.highlight(code, self.neutral);
            self.layer.cut[i] = sample.cut;
            self.layer.pixels[i] = sample.value * @as(RGB, @splat(gain));
        };
    }
};

pub fn roll(arena: Allocator, sources: []const Source, shade: f64, neutral: RGB, canvas: Canvas) ![]Layer {
    const layers = try arena.alloc(Layer, sources.len);
    for (layers, sources) |*layer, *s| {
        const cols = s.width / 2;
        const lines = s.height / 2;
        const half = try arena.alloc(RGB, cols * lines);
        for (0..lines) |y| for (0..cols) |x| {
            const k = 2 * y * s.width + 2 * x;
            half[y * cols + x] = (s.small[k] + s.small[k + 1] + s.small[k + s.width] + s.small[k + s.width + 1]) * @as(RGB, @splat(0.25));
        };
        const box = canvas.bounds(s);
        layer.* = .{ .left = box[0], .top = box[1], .width = box[2] - box[0], .height = box[3] - box[1], .pixels = undefined, .cover = undefined, .cut = undefined, .gain = s.gain };
        layer.pixels = try arena.alloc(RGB, layer.width * layer.height);
        layer.cover = try arena.alloc(i8, layer.width * layer.height);
        layer.cut = try arena.alloc(RGB, layer.width * layer.height);
        const corners = try arena.alloc(bool, (layer.width + 1) * (layer.height + 1));
        defer arena.free(corners);
        const job = Roll{ .corners = corners, .source = s, .shade = shade, .half = half, .cols = cols, .lines = lines, .canvas = canvas, .neutral = neutral, .layer = layer };
        strips(job, layer.height + 1, @min(48, layer.height + 1), Roll.vertices);
        strips(job, layer.height, @min(48, layer.height), Roll.rows);
    }
    return layers;
}

const Shared = struct {
    left: usize,
    top: usize,
    right: usize,
    bottom: usize,

    fn of(a: *const Layer, b: *const Layer) ?Shared {
        const s = Shared{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.left + a.width, b.left + b.width),
            .bottom = @min(a.top + a.height, b.top + b.height),
        };
        return if (s.left + 4 > s.right or s.top + 4 > s.bottom) null else s;
    }
};

/// Colours that change slowly across a photo, at the corners of a grid of
/// canvas pixels.
pub const Field = struct {
    pub const step = 8;
    left: usize,
    top: usize,
    cols: usize,
    lines: usize,
    values: []RGB,

    fn over(allocator: Allocator, layer: *const Layer) !Field {
        const cols = (layer.width + step - 1) / step + 1;
        const lines = (layer.height + step - 1) / step + 1;
        const self = Field{ .left = layer.left, .top = layer.top, .cols = cols, .lines = lines, .values = try allocator.alloc(RGB, cols * lines) };
        @memset(self.values, @splat(0));
        return self;
    }

    pub fn at(self: *const Field, x: f64, y: f64) RGB {
        const u = std.math.clamp((x - number(self.left)) / step, 0, number(self.cols - 1) - 1e-6);
        const v = std.math.clamp((y - number(self.top)) / step, 0, number(self.lines - 1) - 1e-6);
        return bilinear(self.values, self.cols, u, v);
    }
};

/// What a photo needs besides its gain and falloff.
pub const Light = struct {
    /// Natural logarithm of a gain.
    gain: Field,
    /// The same for what is estimated in blown out places.
    fill: Field,
};

// Something known about a value, or about the difference between two.
const Tie = struct { a: usize, b: ?usize = null, target: RGB, trust: f32, weight: f32 };

// The smoothest grids that agree with what is known. `robust` is how far a tie
// may be off before it counts as an exception, or 0 to keep all of them.
fn settle(arena: Allocator, grids: []const Field, x: []RGB, ties: []Tie, smooth: f32, calm: f32, robust: f32) !void {
    const r = try arena.alloc(RGB, x.len);
    const p = try arena.alloc(RGB, x.len);
    const q = try arena.alloc(RGB, x.len);
    const z = try arena.alloc(RGB, x.len);
    const diagonal = try arena.alloc(f32, x.len);
    const System = struct {
        grids: []const Field,
        ties: []const Tie,
        smooth: RGB,
        calm: RGB,

        fn apply(self: @This(), in: []const RGB, out: []RGB) void {
            for (out, in) |*o, v| o.* = v * self.calm;
            var start: usize = 0;
            for (self.grids) |g| {
                const u = in[start..][0..g.values.len];
                const o = out[start..][0..g.values.len];
                start += g.values.len;
                for (0..g.lines) |j| for (0..g.cols) |i| {
                    const k = j * g.cols + i;
                    if (i + 1 < g.cols) {
                        const d = (u[k] - u[k + 1]) * self.smooth;
                        o[k] += d;
                        o[k + 1] -= d;
                    }
                    if (j + 1 < g.lines) {
                        const d = (u[k] - u[k + g.cols]) * self.smooth;
                        o[k] += d;
                        o[k + g.cols] -= d;
                    }
                };
            }
            for (self.ties) |t| {
                const other: RGB = if (t.b) |b| in[b] else @splat(0);
                const d = (in[t.a] - other) * @as(RGB, @splat(t.weight));
                out[t.a] += d;
                if (t.b) |b| out[b] -= d;
            }
        }

        fn scalar(a: []const RGB, b: []const RGB) RGB {
            var sum: @Vector(3, f64) = @splat(0);
            for (a, b) |u, v| sum += @as(@Vector(3, f64), u * v);
            return @floatCast(sum);
        }
    };
    const system = System{ .grids = grids, .ties = ties, .smooth = @splat(smooth), .calm = @splat(calm) };
    for (ties) |*t| t.weight = t.trust;
    for (0..if (robust > 0) 4 else 1) |_| {
        @memset(diagonal, calm + 4 * smooth);
        system.apply(x, q);
        for (r, q) |*v, o| v.* = -o;
        for (ties) |t| {
            const push = t.target * @as(RGB, @splat(t.weight));
            r[t.a] += push;
            diagonal[t.a] += t.weight;
            if (t.b) |b| {
                r[b] -= push;
                diagonal[b] += t.weight;
            }
        }
        for (z, r, diagonal) |*v, d, k| v.* = d / @as(RGB, @splat(k));
        @memcpy(p, z);
        var rz = System.scalar(r, z);
        const start = rz;
        const tiny: RGB = @splat(1e-20);
        for (0..200) |_| {
            if (@reduce(.And, rz <= @max(tiny, start * @as(RGB, @splat(1e-7))))) break;
            system.apply(p, q);
            const alpha = rz / @max(tiny, System.scalar(p, q));
            for (x, p) |*v, d| v.* += alpha * d;
            for (r, q) |*v, d| v.* -= alpha * d;
            for (z, r, diagonal) |*v, d, k| v.* = d / @as(RGB, @splat(k));
            const next = System.scalar(r, z);
            const beta = next / @max(tiny, rz);
            for (p, z) |*v, d| v.* = d + beta * v.*;
            rz = next;
        }
        for (ties) |*t| {
            const other: RGB = if (t.b) |b| x[b] else @splat(0);
            const gap = x[t.a] - other - t.target;
            t.weight = t.trust / (1 + @reduce(.Add, gap * gap) / 3 / @max(1e-12, robust * robust));
        }
    }
}

pub fn unchanged(allocator: Allocator, layers: []const Layer) ![]Light {
    const lights = try allocator.alloc(Light, layers.len);
    for (lights, layers) |*l, *layer| l.* = .{ .gain = try .over(allocator, layer), .fill = try .over(allocator, layer) };
    return lights;
}

/// Light that still differs where photos overlap, such as haze, flare or a
/// cloud that moved on, is spread over both photos instead of ending at the
/// cut. Every photo gets the smoothest gains that agree with its neighbours.
/// Then blown out places continue the light around them.
pub fn even(arena: Allocator, layers: []Layer, lights: []Light) !void {
    try agree(arena, layers, lights, null);
    for (layers, lights, 0..) |*layer, *l, i| try fill(arena, layers, layer, i, &l.fill);
    for (layers, lights) |*layer, *l| for (layer.pixels, layer.cut, 0..) |*p, cut, k| {
        if (blown(cut)) p.* *= @exp(l.fill.at(number(layer.left + k % layer.width), number(layer.top + k / layer.width)) * cut);
    };
}

/// Three photos of one place can contradict each other. Only the two that meet
/// at the cut show, so what is left between those is spread over both.
pub fn meet(arena: Allocator, layers: []Layer, lights: []Light, owner: []const u8, width: usize) !void {
    try agree(arena, layers, lights, .{ .owner = owner, .width = width });
}

const Cut = struct {
    owner: []const u8,
    width: usize,

    fn between(self: Cut, i: usize, j: usize, left: usize, top: usize, right: usize, bottom: usize) bool {
        for (top..bottom) |y| for (left..right) |x| {
            const k = y * self.width + x;
            for ([_]usize{ k + @intFromBool(x + 1 < right), k + self.width * @intFromBool(y + 1 < bottom) }) |m| {
                if (@min(self.owner[k], self.owner[m]) == i and @max(self.owner[k], self.owner[m]) == j) return true;
            }
        };
        return false;
    }
};

// Adds the smoothest gains that agree, everywhere or along a cut.
fn agree(arena: Allocator, layers: []Layer, lights: []Light, cut: ?Cut) !void {
    const step = Field.step;
    const grids = try arena.alloc(Field, layers.len);
    const starts = try arena.alloc(usize, layers.len);
    var count: usize = 0;
    for (grids, starts, lights) |*g, *start, *l| {
        g.* = l.gain;
        start.* = count;
        count += g.values.len;
    }
    var ties: std.ArrayList(Tie) = .empty;
    for (layers, 0..) |*b, j| for (layers[0..j], 0..) |*a, i| {
        const box = Shared.of(a, b) orelse continue;
        // The grids of two photos don't line up, so a tie goes to the nearest
        // corner of each. A window as wide as two cells makes that harmless.
        var cy = box.top;
        while (cy < box.bottom) : (cy += step) {
            var cx = box.left;
            while (cx < box.right) : (cx += step) {
                const top = @max(box.top, cy -| step);
                const left = @max(box.left, cx -| step);
                const bottom = @min(box.bottom, cy + step + 1);
                const right = @min(box.right, cx + step + 1);
                if (cut) |c| if (!c.between(i, j, left, top, right, bottom)) continue;
                var sum_a: RGB = @splat(0);
                var sum_b: RGB = @splat(0);
                var spread: f32 = 0;
                var middle: f32 = 0;
                var total: f32 = 0;
                for (top..bottom) |y| for (left..right) |x| {
                    const k = a.at(x, y).?;
                    const m = b.at(x, y).?;
                    if (a.cover[k] < 2 or b.cover[m] < 2 or (cut == null and (blown(a.cut[k]) or blown(b.cut[m])))) continue;
                    const p = a.pixels[k];
                    const q = b.pixels[m];
                    if (@reduce(.Min, @min(p, q)) <= 1e-4) continue;
                    const w = (1 - @abs(float(x) - float(cx)) / (step + 1)) * (1 - @abs(float(y) - float(cy)) / (step + 1));
                    const ratio = @log(@reduce(.Add, p) / @reduce(.Add, q));
                    sum_a += p * @as(RGB, @splat(w));
                    sum_b += q * @as(RGB, @splat(w));
                    spread += w * ratio * ratio;
                    middle += w * ratio;
                    total += w;
                };
                if (total < 12) continue;
                middle /= total;
                // Something that moved makes the pixels of a cell disagree.
                const noise = @max(0, spread / total - middle * middle);
                try ties.append(arena, .{
                    .a = starts[i] + nearest(&grids[i], cx, cy),
                    .b = starts[j] + nearest(&grids[j], cx, cy),
                    .target = @log(sum_b / sum_a),
                    .trust = 1 / (1 + noise / (0.06 * 0.06)),
                    .weight = 1,
                });
            }
        }
    };
    const x = try arena.alloc(RGB, count);
    @memset(x, @splat(0));
    if (ties.items.len > 0) try settle(arena, grids, x, ties.items, 2, if (cut == null) 2e-3 else 0.02, 0.05);
    for (layers, grids, starts) |*layer, g, start| {
        const more = Field{ .left = g.left, .top = g.top, .cols = g.cols, .lines = g.lines, .values = x[start..][0..g.values.len] };
        for (g.values, more.values) |*v, d| v.* += d;
        for (layer.pixels, 0..) |*p, k| p.* *= @exp(more.at(number(layer.left + k % layer.width), number(layer.top + k / layer.width)));
    }
}

fn nearest(grid: *const Field, x: usize, y: usize) usize {
    return (y - grid.top + Field.step / 2) / Field.step * grid.cols + (x - grid.left + Field.step / 2) / Field.step;
}

// Another photo may show what is blown out in this one. Its light fades into
// what this photo makes of the place further away. As a gain, it leaves the
// detail of the channels that aren't cut off alone.
fn fill(arena: Allocator, layers: []const Layer, layer: *const Layer, index: usize, out: *Field) !void {
    const sums = try arena.alloc([2]RGB, out.values.len);
    const counts = try arena.alloc(f32, out.values.len);
    @memset(sums, @splat(@splat(0)));
    @memset(counts, 0);
    for (0..layer.height) |y| for (0..layer.width) |c| {
        const k = y * layer.width + c;
        if (!blown(layer.cut[k])) continue;
        const node = nearest(out, layer.left + c, layer.top + y);
        for (layers, 0..) |*other, j| {
            if (j == index) continue;
            const m = other.at(layer.left + c, layer.top + y) orelse continue;
            // The shorter exposure knows more about a place that both cut off.
            if (other.cover[m] < 2 or (blown(other.cut[m]) and other.gain <= layer.gain * 1.1)) continue;
            sums[node][0] += other.pixels[m];
            sums[node][1] += layer.pixels[k];
            counts[node] += 1;
        }
    };
    var ties: std.ArrayList(Tie) = .empty;
    for (sums, counts, 0..) |s, n, node| {
        if (n > 0) try ties.append(arena, .{ .a = node, .target = @log(@max(s[0], @as(RGB, @splat(1e-6))) / s[1]), .trust = 0.05 * n, .weight = 1 });
    }
    if (ties.items.len > 0) try settle(arena, &.{out.*}, out.values, ties.items, 2, 0.02, 0);
}

// What a viewer sees of a linear value, 0 to 255.
fn shown(v: RGB) RGB {
    return @sqrt(std.math.clamp(v, @as(RGB, @splat(0)), @as(RGB, @splat(1)))) * @as(RGB, @splat(255));
}

fn distance(a: RGB, b: RGB) f32 {
    const d = a - b;
    return @sqrt(@reduce(.Add, d * d));
}

// Splits what two photos share along the cheapest cut. It prefers edges and
// places where both look alike. A photo that is blown out there gives way.
fn split(scratch: Allocator, a: *const Layer, b: *const Layer, mine: []u8, yours: []u8) !void {
    const all = Shared.of(a, b) orelse return;
    // Earlier cuts may have left little or nothing for this one.
    var box = Shared{ .left = all.right, .top = all.bottom, .right = 0, .bottom = 0 };
    for (all.top..all.bottom) |y| for (all.left..all.right) |x| {
        if (mine[a.at(x, y).?] == 0 or yours[b.at(x, y).?] == 0) continue;
        box = .{ .left = @min(box.left, x), .top = @min(box.top, y), .right = @max(box.right, x + 1), .bottom = @max(box.bottom, y + 1) };
    };
    if (box.right == 0) return;
    // Room around the overlap ties the cut to where each photo stands alone.
    const gap = 5;
    const left = @as(isize, @intCast(box.left)) - gap;
    const top = @as(isize, @intCast(box.top)) - gap;
    const w = box.right - box.left + 2 * gap;
    const h = box.bottom - box.top + 2 * gap;
    const Side = struct { pixels: []RGB, across: []f32, down: []f32, held: []bool, blown: []bool };
    var sides: [2]Side = undefined;
    for (&sides, [_]*const Layer{ a, b }, [_][]const u8{ mine, yours }) |*side, layer, held| {
        side.* = .{ .pixels = try scratch.alloc(RGB, w * h), .across = try scratch.alloc(f32, w * h), .down = try scratch.alloc(f32, w * h), .held = try scratch.alloc(bool, w * h), .blown = try scratch.alloc(bool, w * h) };
        for (0..h) |y| for (0..w) |x| {
            const i = y * w + x;
            side.pixels[i] = @splat(0);
            side.across[i] = 0;
            side.down[i] = 0;
            side.held[i] = false;
            side.blown[i] = false;
            const u = left + @as(isize, @intCast(x));
            const v = top + @as(isize, @intCast(y));
            if (u < 0 or v < 0) continue;
            const k = layer.at(@intCast(u), @intCast(v)) orelse continue;
            side.pixels[i] = shown(layer.pixels[k]);
            side.held[i] = held[k] != 0;
            side.blown[i] = blown(layer.cut[k]);
        };
        for (1..h - 1) |y| for (1..w - 1) |x| {
            const i = y * w + x;
            const p = side.pixels;
            const two: RGB = @splat(2);
            const zero: RGB = @splat(0);
            side.across[i] = distance(p[i - w + 1] + two * p[i + 1] + p[i + w + 1] - p[i - w - 1] - two * p[i - 1] - p[i + w - 1], zero);
            side.down[i] = distance(p[i + w - 1] + two * p[i + w] + p[i + w + 1] - p[i - w - 1] - two * p[i - w] - p[i - w + 1], zero);
        };
    }
    const one = &sides[0];
    const two = &sides[1];
    var graph = try max_flow.Graph.init(scratch, w * h, 2 * w * h);
    const difference = try scratch.alloc(f32, w * h);
    for (difference, one.pixels, two.pixels) |*d, p, q| d.* = distance(p, q);
    for (0..h) |y| for (0..w) |x| {
        const i = y * w + x;
        var tie: f32 = 0;
        if (one.held[i] and !two.held[i]) tie = 1e4;
        if (two.held[i] and !one.held[i]) tie = -1e4;
        if (one.held[i] and two.held[i] and one.blown[i] != two.blown[i]) tie = if (one.blown[i]) -3 else 3;
        graph.tie(i, tie);
        const both = one.held[i] and two.held[i];
        for ([_]usize{ i + 1, i + w }, [_]bool{ x + 1 < w, y + 1 < h }, 0..) |k, inside, axis| {
            if (!inside) continue;
            const slopes = if (axis == 0) [_][]const f32{ one.across, two.across } else [_][]const f32{ one.down, two.down };
            const slope = slopes[0][i] + slopes[0][k] + slopes[1][i] + slopes[1][k] + 1;
            var price = (difference[i] + difference[k]) / slope + 1;
            if (!both or !one.held[k] or !two.held[k]) price += 1000;
            graph.connect(i, k, price);
        }
    };
    try graph.cut();
    for (box.top..box.bottom) |y| for (box.left..box.right) |x| {
        const k = a.at(x, y).?;
        const m = b.at(x, y).?;
        if (mine[k] == 0 or yours[m] == 0) continue;
        const i = (y - box.top + gap) * w + x - box.left + gap;
        if (graph.first(i)) yours[m] = 0 else mine[k] = 0;
    };
}

// Spreads (`grow`) or shrinks a mask by `reach` pixels in both directions.
fn stretch(mask: []bool, spare: []bool, w: usize, h: usize, reach: usize, grow: bool) void {
    for ([_]usize{ 1, w }, [_]usize{ w, h }, [_]usize{ h, w }, [_]usize{ w, 1 }) |next, length, count, across| {
        for (0..count) |line| {
            const start = line * across;
            var since: usize = reach + 1;
            // Outside the picture nothing is set.
            if (!grow) since = 0;
            for (0..length + reach) |i| {
                if (i < length and mask[start + i * next] == grow) since = 0 else since += 1;
                const hit = since <= 2 * reach;
                if (i >= reach) spare[start + (i - reach) * next] = if (grow) hit else !(hit or i >= length);
            }
        }
        @memcpy(mask, spare);
    }
}

// People and cars can stand in two places. Gives a region where two photos
// disagree to one of them, so that nobody is cut in half.
fn whole(scratch: Allocator, a: *const Layer, b: *const Layer, owner: [2]u8, labels: []u8, width: usize, scale: f64) !void {
    const box = Shared.of(a, b) orelse return;
    const w = box.right - box.left;
    const h = box.bottom - box.top;
    const mask = try scratch.alloc(bool, w * h);
    const spare = try scratch.alloc(bool, w * h);
    const both = try scratch.alloc(bool, w * h);
    var shared: usize = 0;
    for (0..h) |y| for (0..w) |x| {
        const i = y * w + x;
        both[i] = a.cover[a.at(box.left + x, box.top + y).?] == 2 and b.cover[b.at(box.left + x, box.top + y).?] == 2;
        shared += @intFromBool(both[i]);
        mask[i] = false;
        if (!both[i] or x == 0 or y == 0 or x + 1 == w or y + 1 == h) continue;
        var sum: RGB = @splat(0);
        for (0..3) |v| for (0..3) |u| {
            const weight: f32 = ([_]f32{ 0.25, 0.5, 0.25 })[u] * ([_]f32{ 0.25, 0.5, 0.25 })[v];
            const p = shown(a.pixels[a.at(box.left + x + u - 1, box.top + y + v - 1).?]);
            const q = shown(b.pixels[b.at(box.left + x + u - 1, box.top + y + v - 1).?]);
            sum += (p - q) * @as(RGB, @splat(weight));
        };
        mask[i] = @reduce(.Max, @abs(sum)) > 26;
    };
    stretch(mask, spare, w, h, @max(2, @as(usize, @intFromFloat(scale * 0.025))), true);
    for (mask, both) |*m, v| m.* = m.* and v;
    // Something that moved over an even background leaves two regions with
    // nothing to see in between. Close the gap.
    const closed = try scratch.dupe(bool, mask);
    const span = @min(25, @as(usize, @intFromFloat(scale * 0.045)));
    stretch(closed, spare, w, h, span, true);
    stretch(closed, spare, w, h, span, false);
    for (mask, closed, both) |*m, c, v| m.* = (m.* or c) and v;

    const visited = try scratch.alloc(bool, w * h);
    @memset(visited, false);
    var stack: std.ArrayList(u32) = .empty;
    var region: std.ArrayList(u32) = .empty;
    for (0..w * h) |start| {
        if (!mask[start] or visited[start]) continue;
        region.clearRetainingCapacity();
        try stack.append(scratch, @intCast(start));
        visited[start] = true;
        while (stack.pop()) |i| {
            try region.append(scratch, i);
            const x = i % w;
            const y = i / w;
            for ([_]bool{ x > 0, x + 1 < w, y > 0, y + 1 < h }, [_]i64{ -1, 1, -@as(i64, @intCast(w)), @intCast(w) }) |inside, offset| {
                if (!inside) continue;
                const k: usize = @intCast(@as(i64, i) + offset);
                if (!mask[k] or visited[k]) continue;
                visited[k] = true;
                try stack.append(scratch, @intCast(k));
            }
        }
        // A disagreement over much of the overlap comes from a camera that
        // moved. Moving the cut to the photo's edge would only make it worse.
        if (region.items.len < 6 or region.items.len * 2 > shared) continue;
        var votes = [2]usize{ 0, 0 };
        for (region.items) |i| {
            const label = labels[(box.top + i / w) * width + box.left + i % w];
            for (owner, &votes) |o, *v| v.* += @intFromBool(label == o);
        }
        if (votes[0] == 0 or votes[1] == 0) continue;
        const winner = owner[if (votes[0] >= votes[1]) 0 else 1];
        for (region.items) |i| {
            const label = &labels[(box.top + i / w) * width + box.left + i % w];
            if (label.* == owner[0] or label.* == owner[1]) label.* = winner;
        }
    }
}

pub fn owners(arena: Allocator, layers: []const Layer, canvas: Canvas, cancelled: panorama.Cancelled) ![]u8 {
    const labels = try arena.alloc(u8, canvas.width * canvas.height);
    @memset(labels, nobody);
    const held = try arena.alloc([]u8, layers.len);
    for (layers, held) |*layer, *mine| {
        mine.* = try arena.alloc(u8, layer.cover.len);
        for (mine.*, layer.cover) |*m, c| m.* = @intFromBool(c == 2);
    }
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (0..layers.len) |j| for (0..j) |i| {
        if (cancelled) |f| if (f()) return error.Cancelled;
        defer _ = scratch.reset(.retain_capacity);
        try split(scratch.allocator(), &layers[i], &layers[j], held[i], held[j]);
    };
    // The outermost pixels only count where no other photo reaches.
    for ([_]bool{ false, true }) |cut| for (layers, held, 0..) |*layer, mine, i| {
        for (0..layer.height) |y| for (0..layer.width) |x| {
            const k = y * layer.width + x;
            if (if (cut) mine[k] != 0 else layer.cover[k] > 0) labels[(layer.top + y) * canvas.width + layer.left + x] = @intCast(i);
        };
    };
    for (0..layers.len) |j| for (0..j) |i| {
        if (cancelled) |f| if (f()) return error.Cancelled;
        defer _ = scratch.reset(.retain_capacity);
        try whole(scratch.allocator(), &layers[i], &layers[j], .{ @intCast(i), @intCast(j) }, labels, canvas.width, canvas.scale);
    };
    return labels;
}

/// For a first look. Every place comes from the photo whose middle is nearest.
pub fn closest(arena: Allocator, layers: []const Layer, canvas: Canvas) ![]u8 {
    const labels = try arena.alloc(u8, canvas.width * canvas.height);
    @memset(labels, nobody);
    const far = try arena.alloc(f32, labels.len);
    @memset(far, std.math.inf(f32));
    for (layers, 0..) |*layer, i| for (0..layer.height) |y| for (0..layer.width) |x| {
        const cover = layer.cover[y * layer.width + x];
        if (cover <= 0) continue;
        const across = float(x) / float(layer.width) - 0.5;
        const down = float(y) / float(layer.height) - 0.5;
        const at = (layer.top + y) * canvas.width + layer.left + x;
        const way = across * across + down * down + @as(f32, if (cover == 2) 0 else 1);
        if (way >= far[at]) continue;
        far[at] = way;
        labels[at] = @intCast(i);
    };
    return labels;
}

/// The largest rectangle that some photo covers everywhere: left, top, right, bottom.
pub fn rectangle(arena: Allocator, labels: []const u8, width: usize) ![4]usize {
    const heights = try arena.alloc(usize, width + 1);
    defer arena.free(heights);
    @memset(heights, 0);
    const Start = struct { x: usize, height: usize };
    const stack = try arena.alloc(Start, width + 1);
    defer arena.free(stack);
    var area: usize = 0;
    var box: [4]usize = undefined;
    for (0..labels.len / width) |y| {
        var depth: usize = 0;
        for (heights, 0..) |*h, x| {
            if (x < width) h.* = if (labels[y * width + x] == nobody) 0 else h.* + 1;
            var first = x;
            while (depth > 0 and stack[depth - 1].height > h.*) {
                depth -= 1;
                const old = stack[depth];
                first = old.x;
                if (old.height * (x - first) > area) {
                    area = old.height * (x - first);
                    box = .{ first, y + 1 - old.height, x, y + 1 };
                }
            }
            if (h.* > 0 and (depth == 0 or stack[depth - 1].height < h.*)) {
                stack[depth] = .{ .x = first, .height = h.* };
                depth += 1;
            }
        }
    }
    if (area == 0) return error.Empty;
    return box;
}

// At least one photo ends within this cell. If all 32 cover it,
// testing the rays individually gives the same answer.
pub const rim = std.math.maxInt(u32);

pub fn holding(sources: []const Source, ray: align_.Vec, small: bool) u32 {
    var mask: u32 = 0;
    for (sources, 0..) |*s, i| {
        const view = if (small) s.view(s.width, s.height) else s.view(s.full[0], s.full[1]);
        if (view.contains(ray)) mask |= align_.bit(i);
    }
    return mask;
}

/// A neighbouring owner need not cover this pixel. Keep the eligible
/// photos in one bit per source, only inside the final crop.
pub fn coverage(arena: Allocator, layers: []const Layer, box: [4]usize) ![]u32 {
    const left, const top, const right, const bottom = box;
    const w = right - left;
    const masks = try arena.alloc(u32, w * (bottom - top));
    @memset(masks, 0);
    for (layers, 0..) |layer, i| {
        const bit = align_.bit(i);
        for (0..layer.height) |y| {
            const v = layer.top + y;
            if (v < top or v >= bottom) continue;
            for (0..layer.width) |x| {
                const u = layer.left + x;
                if (u < left or u >= right) continue;
                const cover = layer.cover[y * layer.width + x];
                if (cover != 0) masks[(v - top) * w + u - left] |= if (cover < 0) rim else bit;
            }
        }
    }
    return masks;
}

/// How much of a place a photo gives, 0 to 1. The shares of all photos add up
/// to 1. A smooth curve through the owners rounds their steps, and the change
/// from one photo to the next is kept to about a proof pixel.
pub fn share(labels: []const u8, mask: u32, width: usize, height: usize, x: f64, y: f64, index: u8) f32 {
    if (mask & align_.bit(index) == 0) return 0;
    if (@popCount(mask) == 1) return 1;
    const fx = @floor(x);
    const fy = @floor(y);
    const cx: isize = @intFromFloat(fx);
    const cy: isize = @intFromFloat(fy);
    var around: [16]u8 = undefined;
    var same = true;
    for (0..4) |j| {
        const v: usize = @intCast(std.math.clamp(cy + @as(isize, @intCast(j)) - 1, 0, @as(isize, @intCast(height - 1))));
        for (0..4) |i| {
            const u: usize = @intCast(std.math.clamp(cx + @as(isize, @intCast(i)) - 1, 0, @as(isize, @intCast(width - 1))));
            around[j * 4 + i] = labels[v * width + u];
            same = same and around[j * 4 + i] == around[0];
        }
    }
    if (same and around[0] != nobody and mask & align_.bit(around[0]) != 0) return if (around[0] == index) 1 else 0;
    const wx = spline(@floatCast(x - fx));
    const wy = spline(@floatCast(y - fy));
    var own: f32 = 0;
    var all: f32 = 0;
    for (around, 0..) |label, k| {
        if (label == nobody or mask & align_.bit(label) == 0) continue;
        const seen = for (around[0..k]) |earlier| {
            if (earlier == label) break true;
        } else false;
        if (seen) continue;
        var part: f32 = 0;
        for (around, 0..) |other, m| {
            if (other == label) part += wx[m % 4] * wy[m / 4];
        }
        part *= part;
        part *= part;
        all += part;
        if (label == index) own = part;
    }
    // A sliver of a photo can reach this pixel without owning any nearby cell.
    if (all == 0) return if (index == @ctz(mask)) 1 else 0;
    return own / all;
}

fn spline(t: f32) [4]f32 {
    const s = 1 - t;
    return .{ s * s * s / 6, (3 * t * t * t - 6 * t * t + 4) / 6, (3 * s * s * s - 6 * s * s + 4) / 6, t * t * t / 6 };
}

test "the crop and every share of a seam stay inside the photo at both sizes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pixels = try a.alloc(RGB, 96 * 65);
    @memset(pixels, @splat(0.2));
    var sources: [2]Source = undefined;
    for (&sources, [_]f64{ -0.44, 0.44 }) |*s, yaw| s.* = .{
        .width = 96,
        .height = 65,
        .small = pixels,
        .full = .{ 962, 648 },
        .camera = .{ .focal = 92, .turn = align_.rotation(.{ 0, yaw, yaw * 0.1 }) },
    };
    const canvas = Canvas{ .width = 100, .height = 40, .left = -50, .top = -20, .scale = 46 };
    const layers = try roll(a, &sources, 0, @splat(1), canvas);
    for ([_]bool{ false, true }) |sketch| {
        const labels = if (sketch) try closest(a, layers, canvas) else try owners(a, layers, canvas, null);
        const l, const top, const r, const bottom = try rectangle(a, labels, canvas.width);
        const w = r - l;
        const h = bottom - top;
        try t.expect(w > 70 and h > 20);
        const covered = try coverage(a, layers, .{ l, top, r, bottom });
        const cropped = try a.alloc(u8, w * h);
        for (0..h) |y| @memcpy(cropped[y * w ..][0..w], labels[(top + y) * canvas.width + l ..][0..w]);
        const scale: usize = if (sketch) 2 else 20;
        for (0..h * scale) |row| for (0..w * scale) |col| {
            const x = (number(col) + 0.5) / number(scale) - 0.5;
            const y = (number(row) + 0.5) / number(scale) - 0.5;
            const ray = canvas.ray(number(l) + x, number(top) + y);
            const mask = covered[row / scale * w + col / scale];
            const held = if (mask == rim) holding(&sources, ray, sketch) else mask;
            var sum: f32 = 0;
            for (&sources, 0..) |*s, i| {
                const part = share(cropped, held, w, h, x, y, @intCast(i));
                if (part == 0) continue;
                sum += part;
                const size = if (sketch) [2]usize{ s.width, s.height } else s.full;
                const u, const v = s.view(size[0], size[1]).at(ray) orelse return error.Outside;
                try t.expect(@min(u, v, number(size[0] - 1) - u, number(size[1] - 1) - v) >= -0.5);
            }
            try t.expectApproxEqAbs(@as(f32, 1), sum, 1e-5);
        };
    }
}

test "the shares of a cut add up and the largest rectangle avoids the gaps" {
    const t = std.testing;
    const labels = [_]u8{
        0,   0, 1, 1, 255,
        0,   0, 1, 1, 1,
        0,   2, 2, 1, 1,
        255, 2, 2, 1, 1,
    };
    for ([_][2]f64{ .{ 1.2, 1.4 }, .{ 2, 2.5 }, .{ 0.1, 0 }, .{ 3.9, 3 } }) |p| {
        var sum: f32 = 0;
        for ([_]u8{ 0, 1, 2 }) |i| sum += share(&labels, 7, 5, 4, p[0], p[1], i);
        try t.expectApproxEqAbs(@as(f32, 1), sum, 1e-5);
    }
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqual([4]usize{ 0, 0, 4, 3 }, try rectangle(arena.allocator(), &labels, 5));
}

fn plain(a: Allocator, left: usize, value: f32, cut: f32) !Layer {
    const n = 120 * 60;
    const layer = Layer{ .left = left, .top = 0, .width = 120, .height = 60, .pixels = try a.alloc(RGB, n), .cover = try a.alloc(i8, n), .cut = try a.alloc(RGB, n) };
    @memset(layer.pixels, @splat(value));
    @memset(layer.cover, 2);
    @memset(layer.cut, @splat(cut));
    return layer;
}

test "the last pass takes at least a third off the step at a cut" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The only photo that knows how bright the sky is ends after 16 columns.
    var layers = [_]Layer{ try plain(a, 0, 0.4, 0), try plain(a, 104, 0.25, 1) };
    const lights = try unchanged(a, &layers);
    try even(a, &layers, lights);
    const canvas = Canvas{ .scale = 200, .left = 0, .top = 0, .width = 224, .height = 60 };
    const labels = try owners(a, &layers, canvas, null);
    var steps: [2][60]f32 = undefined;
    for (&steps, 0..) |*rows, pass| {
        if (pass == 1) try meet(a, &layers, lights, labels, canvas.width);
        for (rows, 0..) |*step, y| {
            const x = std.mem.findScalar(u8, labels[y * 224 ..][0..224], 1).?;
            const one = layers[0].pixels[layers[0].at(x, y).?][1];
            const two = layers[1].pixels[layers[1].at(x, y).?][1];
            step.* = @abs(@log(two / one));
        }
    }
    for (steps[0], steps[1]) |before, after| {
        try t.expect(before > 0.02);
        try t.expect(after < before * 2 / 3);
    }
}

test "someone who walked on between two photos stays whole" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var random = std.Random.DefaultPrng.init(3);
    // Both photos see columns 40 to 119. The person covers ten from here.
    const stood = [_]usize{ 72, 84 };
    var layers: [2]Layer = undefined;
    for (&layers, stood, [_]usize{ 0, 40 }) |*layer, at, left| {
        layer.* = try plain(a, left, 0.2, 0);
        for (layer.pixels, 0..) |*p, i| {
            const x = left + i % 120;
            const y = i / 120;
            const person = x >= at and x < at + 10 and y >= 8 and y < 52;
            // The photos agree best between the two places, where a cut would show the person twice.
            const between = x >= stood[0] and x < stood[1] + 10;
            p.* = @splat(if (person) 0.7 else if (between) 0.2 else 0.2 + 0.02 * random.random().float(f32));
        }
    }
    const labels = try owners(a, &layers, .{ .scale = 200, .left = 0, .top = 0, .width = 160, .height = 60 }, null);
    const first = labels[8 * 160 + stood[0]];
    for (8..52) |y| for (stood[0]..stood[1] + 10) |x| try t.expectEqual(first, labels[y * 160 + x]);
}
