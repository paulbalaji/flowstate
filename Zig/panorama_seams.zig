//! Evens the light between overlapping photos and decides which photo each
//! place in a panorama comes from.
const std = @import("std");
const panorama = @import("panorama.zig");
const align_ = @import("panorama_align.zig");
const perspective = @import("perspective.zig");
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

fn radius(x: f64, y: f64, s: *const Source) f64 {
    const cx = (number(s.width) - 1) / 2;
    const cy = (number(s.height) - 1) / 2;
    return ((x - cx) * (x - cx) + (y - cy) * (y - cy)) / (cx * cx + cy * cy);
}

fn mean(v: RGB) f64 {
    return @reduce(.Add, v) / 3;
}

fn bilinear(s: *const Source, x: f64, y: f64) RGB {
    const u: usize = @intFromFloat(x);
    const v: usize = @intFromFloat(y);
    const fx: RGB = @splat(@floatCast(x - number(u)));
    const fy: RGB = @splat(@floatCast(y - number(v)));
    const p = s.small[v * s.width + u ..];
    const q = s.small[(v + 1) * s.width + u ..];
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

    const Sample = struct { i: usize, j: usize, spread: f64, target: f64 };
    var samples: std.ArrayList(Sample) = .empty;
    for (sources, 0..) |*a, i| for (sources[0..i], 0..) |*b, j| {
        const back = perspective.product(b.view(b.width, b.height), a.camera.turn);
        const before = samples.items.len;
        var y: usize = 4;
        while (y < a.height) : (y += 10) {
            var x: usize = 4;
            while (x < a.width) : (x += 10) {
                const q = align_.times(back, a.photo().ray(number(x), number(y), a.camera.focal));
                if (q[2] <= 0) continue;
                const u = q[0] / q[2];
                const v = q[1] / q[2];
                if (!(u >= 0 and v >= 0 and u < number(b.width - 1) and v < number(b.height - 1))) continue;
                const p = a.small[y * a.width + x];
                const o = bilinear(b, u, v);
                if (@reduce(.Max, @max(p, o)) >= 0.96 or @min(mean(p), mean(o)) <= 0.004) continue;
                try samples.append(arena, .{ .i = i, .j = j, .spread = radius(number(x), number(y), a) - radius(u, v, b), .target = @log(mean(o) * seed[j] / (mean(p) * seed[i])) });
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
            const weight = 0.04 / @max(0.04, @abs(gap));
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

const Claim = struct {
    sources: []const Source,
    canvas: Canvas,
    out: []u8,

    // The photo whose edge is farthest away.
    fn rows(self: @This(), first: usize, end: usize) void {
        var views: [panorama.most]perspective.Matrix = undefined;
        for (self.sources, views[0..self.sources.len]) |*s, *v| v.* = s.view(s.width, s.height);
        for (first..end) |y| for (0..self.canvas.width) |x| {
            const ray = self.canvas.ray(number(x), number(y));
            var best: f64 = -1e-9;
            var owner: u8 = nobody;
            for (self.sources, views[0..self.sources.len], 0..) |*s, *view, i| {
                const q = align_.times(view.*, ray);
                if (q[2] <= 0) continue;
                const u = q[0] / q[2] / (number(s.width) - 1);
                const v = q[1] / q[2] / (number(s.height) - 1);
                const inside = @min(u, 1 - u, v, 1 - v);
                if (inside > best) {
                    best = inside;
                    owner = @intCast(i);
                }
            }
            self.out[y * self.canvas.width + x] = owner;
        };
    }
};

pub fn owners(arena: Allocator, sources: []const Source, canvas: Canvas) ![]u8 {
    const out = try arena.alloc(u8, canvas.width * canvas.height);
    strips(Claim{ .sources = sources, .canvas = canvas, .out = out }, canvas.height, @min(48, canvas.height), Claim.rows);
    return out;
}

/// The largest rectangle that some photo covers everywhere: left, top, right, bottom.
pub fn rectangle(arena: Allocator, labels: []const u8, width: usize) ![4]usize {
    const heights = try arena.alloc(usize, width + 1);
    @memset(heights, 0);
    const Start = struct { x: usize, height: usize };
    const stack = try arena.alloc(Start, width + 1);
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

/// How much of a place a photo gives, 0 to 1. The shares of all photos add up
/// to 1. A smooth curve through the owners rounds their steps, and the change
/// from one photo to the next is kept to about a proof pixel.
pub fn share(labels: []const u8, width: usize, height: usize, x: f64, y: f64, index: u8) f32 {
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
    if (same) return if (around[0] == index) 1 else 0;
    const wx = spline(@floatCast(x - fx));
    const wy = spline(@floatCast(y - fy));
    var own: f32 = 0;
    var all: f32 = 0;
    for (around, 0..) |label, k| {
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
    return own / all;
}

fn spline(t: f32) [4]f32 {
    const s = 1 - t;
    return .{ s * s * s / 6, (3 * t * t * t - 6 * t * t + 4) / 6, (3 * s * s * s - 6 * s * s + 4) / 6, t * t * t / 6 };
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
        for ([_]u8{ 0, 1, 2, 255 }) |i| sum += share(&labels, 5, 4, p[0], p[1], i);
        try t.expectApproxEqAbs(@as(f32, 1), sum, 1e-5);
    }
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqual([4]usize{ 0, 0, 4, 3 }, try rectangle(arena.allocator(), &labels, 5));
}
