//! Scale-invariant feature transform (Lowe), for finding the same places in
//! two photos.
//! Ported from opencv modules/features/src/sift.simd.hpp e4f78fbcf1a773fbed69e14500e8b734963eb585
//!
//! Copyright (c) 2006-2010, Rob Hess <hess@eecs.oregonstate.edu>
//! Copyright (C) 2009, Willow Garage Inc., all rights reserved.
//! Copyright (C) 2020, Intel Corporation, all rights reserved.
//! OpenCV is distributed under the Apache License 2.0. The code by Rob Hess
//! has the following terms:
//!
//! Redistribution and use in source and binary forms, with or without
//! modification, are permitted provided that the following conditions are met:
//!     * Redistributions of source code must retain the above copyright and
//!       patent notices, this list of conditions and the following disclaimer.
//!     * Redistributions in binary form must reproduce the above copyright
//!       notice, this list of conditions and the following disclaimer in the
//!       documentation and/or other materials provided with the distribution.
//!     * Neither the name of Oregon State University nor the names of its
//!       contributors may be used to endorse or promote products derived from
//!       this software without specific prior written permission.
//!
//! THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
//! AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
//! IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
//! ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER BE LIABLE FOR ANY
//! DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
//! (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
//! LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
//! ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
//! (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF
//! THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//!
//! The patent named there, US 6,711,293, expired in March 2020.
const std = @import("std");
const Allocator = std.mem.Allocator;
const strips = @import("develop.zig").strips;

pub const Descriptor = [128]u8;
pub const Feature = struct {
    x: f32,
    y: f32,
    size: f32,
    angle: f32,
    response: f32,
    octave: u8,
    layer: u8,
};
pub const Features = struct {
    points: []Feature,
    descriptors: []Descriptor,
};

const layers = 3;
const sigma = 1.6;
const edge_limit = 10.0;
const border = 5;
const bins = 36;
const V = @Vector(8, f32);

const Plane = struct {
    w: usize,
    h: usize,
    data: []f32,

    fn init(allocator: Allocator, w: usize, h: usize) !Plane {
        return .{ .w = w, .h = h, .data = try allocator.alloc(f32, w * h) };
    }

    inline fn at(self: Plane, x: usize, y: usize) f32 {
        return self.data[y * self.w + x];
    }
};

fn float(n: anytype) f32 {
    return @floatFromInt(n);
}

fn round(v: f32) i32 {
    return @round(v);
}

// Separable, mirrored at the border without repeating the edge.
fn blur(allocator: Allocator, src: Plane, dst: Plane, spread: f32) !void {
    const Blur = struct {
        src: Plane,
        dst: Plane,
        rows: []f32,
        taps: []const f32,

        fn mirror(i: isize, n: usize) usize {
            const last: isize = @intCast(n - 1);
            const k: isize = @intCast(@abs(i));
            return @intCast(if (k > last) @max(0, 2 * last - k) else k);
        }

        fn down(self: @This(), first: usize, end: usize) void {
            const w = self.src.w;
            for (first..end) |y| {
                const out = self.rows[y * w ..][0..w];
                const row = self.src.data[y * w ..][0..w];
                for (out, row) |*o, v| o.* = v * self.taps[0];
                for (self.taps[1..], 1..) |tap, k| {
                    const above = self.src.data[mirror(@as(isize, @intCast(y)) - @as(isize, @intCast(k)), self.src.h) * w ..][0..w];
                    const below = self.src.data[mirror(@intCast(y + k), self.src.h) * w ..][0..w];
                    for (out, above, below) |*o, a, b| o.* += tap * (a + b);
                }
            }
        }

        fn across(self: @This(), first: usize, end: usize) void {
            const w = self.src.w;
            const reach = self.taps.len - 1;
            for (first..end) |y| {
                const row = self.rows[y * w ..][0..w];
                const out = self.dst.data[y * w ..][0..w];
                var x: usize = 0;
                while (x < w) {
                    if (x >= reach and x + 8 + reach <= w) {
                        var sum: V = @as(V, row[x..][0..8].*) * @as(V, @splat(self.taps[0]));
                        for (self.taps[1..], 1..) |tap, k| {
                            sum += @as(V, @splat(tap)) * (@as(V, row[x - k ..][0..8].*) + @as(V, row[x + k ..][0..8].*));
                        }
                        out[x..][0..8].* = sum;
                        x += 8;
                        continue;
                    }
                    var sum = row[x] * self.taps[0];
                    for (self.taps[1..], 1..) |tap, k| {
                        sum += tap * (row[mirror(@as(isize, @intCast(x)) - @as(isize, @intCast(k)), w)] + row[mirror(@intCast(x + k), w)]);
                    }
                    out[x] = sum;
                    x += 1;
                }
            }
        }
    };
    const size: usize = @intCast(round(spread * 8 + 1) | 1);
    const taps = try allocator.alloc(f32, size / 2 + 1);
    defer allocator.free(taps);
    var total: f32 = 0;
    for (taps, 0..) |*t, i| {
        t.* = @exp(-float(i * i) / (2 * spread * spread));
        total += if (i == 0) t.* else 2 * t.*;
    }
    for (taps) |*t| t.* /= total;
    const rows = try allocator.alloc(f32, src.data.len);
    defer allocator.free(rows);
    const job = Blur{ .src = src, .dst = dst, .rows = rows, .taps = taps };
    const count = @min(24, src.h);
    strips(job, src.h, count, Blur.down);
    strips(job, src.h, count, Blur.across);
}

fn double(allocator: Allocator, grey: Plane) !Plane {
    const out = try Plane.init(allocator, grey.w * 2, grey.h * 2);
    for (0..out.h) |y| {
        const above = y / 2;
        const below = @min(above + y % 2, grey.h - 1);
        for (0..out.w) |x| {
            const left = x / 2;
            const right = @min(left + x % 2, grey.w - 1);
            out.data[y * out.w + x] = (grey.at(left, above) + grey.at(right, above) + grey.at(left, below) + grey.at(right, below)) / 4;
        }
    }
    return out;
}

// A gradient orientation histogram around a pixel, with its highest value.
fn orientations(img: Plane, cx: i32, cy: i32, radius: i32, spread: f32, hist: *[bins]f32) f32 {
    var raw: [bins]f32 = @splat(0);
    const scale = -1 / (2 * spread * spread);
    var i = -radius;
    while (i <= radius) : (i += 1) {
        const y = cy + i;
        if (y <= 0 or y >= @as(i32, @intCast(img.h)) - 1) continue;
        var j = -radius;
        while (j <= radius) : (j += 1) {
            const x = cx + j;
            if (x <= 0 or x >= @as(i32, @intCast(img.w)) - 1) continue;
            const k = @as(usize, @intCast(y)) * img.w + @as(usize, @intCast(x));
            const dx = img.data[k + 1] - img.data[k - 1];
            const dy = img.data[k - img.w] - img.data[k + img.w];
            const turn = std.math.atan2(dy, dx) * (@as(f32, bins) / (2.0 * std.math.pi));
            const bin: usize = @intCast(@mod(round(turn), bins));
            raw[bin] += @exp(float(i * i + j * j) * scale) * @sqrt(dx * dx + dy * dy);
        }
    }
    var top: f32 = 0;
    for (hist, 0..) |*v, b| {
        v.* = (raw[(b + bins - 2) % bins] + raw[(b + 2) % bins]) / 16 +
            (raw[(b + bins - 1) % bins] + raw[(b + 1) % bins]) / 4 + raw[b] * 6 / 16;
        top = @max(top, v.*);
    }
    return top;
}

fn solve3(m: [3][3]f32, b: [3]f32) ?[3]f32 {
    const cross = [3][3]f32{
        .{ m[1][1] * m[2][2] - m[1][2] * m[2][1], m[0][2] * m[2][1] - m[0][1] * m[2][2], m[0][1] * m[1][2] - m[0][2] * m[1][1] },
        .{ m[1][2] * m[2][0] - m[1][0] * m[2][2], m[0][0] * m[2][2] - m[0][2] * m[2][0], m[0][2] * m[1][0] - m[0][0] * m[1][2] },
        .{ m[1][0] * m[2][1] - m[1][1] * m[2][0], m[0][1] * m[2][0] - m[0][0] * m[2][1], m[0][0] * m[1][1] - m[0][1] * m[1][0] },
    };
    const det = m[0][0] * cross[0][0] + m[0][1] * cross[1][0] + m[0][2] * cross[2][0];
    if (det == 0 or !std.math.isFinite(det)) return null;
    var out: [3]f32 = undefined;
    for (&out, cross) |*v, row| v.* = (row[0] * b[0] + row[1] * b[1] + row[2] * b[2]) / det;
    return out;
}

const Octave = struct {
    blurred: [layers + 3]Plane,
    difference: [layers + 2]Plane,

    // Interpolates an extremum to a fraction of a pixel and scale. Drops low
    // contrast and points along an edge. Section 4 of Lowe's paper.
    fn adjust(self: *const Octave, octave: usize, layer_: usize, x_: usize, y_: usize, contrast: f32) ?struct { Feature, i32, i32 } {
        var layer: i32 = @intCast(layer_);
        var c: i32 = @intCast(x_);
        var r: i32 = @intCast(y_);
        const w: i32 = @intCast(self.difference[0].w);
        const h: i32 = @intCast(self.difference[0].h);
        const unit = 1.0 / 255.0;
        for (0..5) |_| {
            const l: usize = @intCast(layer);
            const k = @as(usize, @intCast(r)) * self.difference[0].w + @as(usize, @intCast(c));
            const s = self.difference[0].w;
            const img = self.difference[l].data;
            const prev = self.difference[l - 1].data;
            const next = self.difference[l + 1].data;
            const slope = [3]f32{
                (img[k + 1] - img[k - 1]) * unit / 2,
                (img[k + s] - img[k - s]) * unit / 2,
                (next[k] - prev[k]) * unit / 2,
            };
            const v2 = img[k] * 2;
            const dxx = (img[k + 1] + img[k - 1] - v2) * unit;
            const dyy = (img[k + s] + img[k - s] - v2) * unit;
            const dss = (next[k] + prev[k] - v2) * unit;
            const dxy = (img[k + s + 1] - img[k + s - 1] - img[k - s + 1] + img[k - s - 1]) * unit / 4;
            const dxs = (next[k + 1] - next[k - 1] - prev[k + 1] + prev[k - 1]) * unit / 4;
            const dys = (next[k + s] - next[k - s] - prev[k + s] + prev[k - s]) * unit / 4;
            const x = solve3(.{ .{ dxx, dxy, dxs }, .{ dxy, dyy, dys }, .{ dxs, dys, dss } }, slope) orelse return null;
            const xc = -x[0];
            const xr = -x[1];
            const xi = -x[2];
            if (@abs(xi) < 0.5 and @abs(xr) < 0.5 and @abs(xc) < 0.5) {
                const value = img[k] * unit + (slope[0] * xc + slope[1] * xr + slope[2] * xi) / 2;
                if (@abs(value) * layers < contrast) return null;
                const trace = dxx + dyy;
                const det = dxx * dyy - dxy * dxy;
                if (det <= 0 or trace * trace * edge_limit >= (edge_limit + 1) * (edge_limit + 1) * det) return null;
                const pixel = std.math.scalbn(@as(f32, 1), @intCast(octave));
                return .{ .{
                    .x = (float(c) + xc) * pixel,
                    .y = (float(r) + xr) * pixel,
                    .size = sigma * std.math.pow(f32, 2, (float(layer) + xi) / layers) * pixel * 2,
                    .angle = 0,
                    .response = @abs(value),
                    .octave = @intCast(octave),
                    .layer = @intCast(layer),
                }, c, r };
            }
            if (!(@max(@abs(xi), @abs(xr), @abs(xc)) < 1e6)) return null;
            c += round(xc);
            r += round(xr);
            layer += round(xi);
            if (layer < 1 or layer > layers or c < border or c >= w - border or r < border or r >= h - border) return null;
        }
        return null;
    }
};

const Search = struct {
    octave: *const Octave,
    index: usize,
    layer: usize,
    contrast: f32,
    found: []std.ArrayList(Feature),
    failed: *std.atomic.Value(bool),

    fn run(self: @This(), first: usize, end: usize) void {
        self.rows(first, end) catch self.failed.store(true, .monotonic);
    }

    fn rows(self: @This(), first: usize, end: usize) !void {
        const threshold = @floor(0.5 * self.contrast / layers * 255);
        const planes = self.octave.difference[self.layer - 1 ..][0..3];
        const w = planes[0].w;
        const h = planes[0].h;
        for (first..end) |job| {
            const list = &self.found[job];
            const y = job + border;
            if (y >= h - border) continue;
            for (border..w - border) |x| {
                const k = y * w + x;
                const value = planes[1].data[k];
                if (@abs(value) <= threshold) continue;
                const sign: f32 = if (value > 0) 1 else -1;
                const extreme = for (planes) |plane| {
                    var top: @Vector(3, f32) = @splat(-std.math.inf(f32));
                    for ([_]usize{ k - w, k, k + w }) |m| top = @max(top, @as(@Vector(3, f32), plane.data[m - 1 ..][0..3].*) * @as(@Vector(3, f32), @splat(sign)));
                    if (@reduce(.Max, top) > value * sign) break false;
                } else true;
                if (!extreme) continue;
                var point, const c, const r = self.octave.adjust(self.index, self.layer, x, y, self.contrast) orelse continue;
                const scale = point.size * 0.5 / std.math.scalbn(@as(f32, 1), @intCast(self.index));
                var hist: [bins]f32 = undefined;
                const top = orientations(self.octave.blurred[point.layer], c, r, round(4.5 * scale), 1.5 * scale, &hist);
                for (hist, 0..) |v, b| {
                    const before = hist[(b + bins - 1) % bins];
                    const after = hist[(b + 1) % bins];
                    if (v <= before or v <= after or v < top * 0.8) continue;
                    const bin = float(b) + 0.5 * (before - after) / (before - 2 * v + after);
                    point.angle = @mod(bin * (360.0 / @as(f32, bins)), 360);
                    try list.append(std.heap.c_allocator, point);
                }
            }
        }
    }
};

const Describe = struct {
    octaves: []const Octave,
    points: []const Feature,
    out: []Descriptor,

    fn run(self: @This(), first: usize, end: usize) void {
        for (self.points[first..end], self.out[first..end]) |p, *out| {
            const pixel = std.math.scalbn(@as(f32, 1), @intCast(p.octave));
            one(self.octaves[p.octave].blurred[p.layer], p.x / pixel, p.y / pixel, p.angle, p.size / pixel * 0.5, out);
        }
    }

    fn one(img: Plane, px: f32, py: f32, angle: f32, scale: f32, out: *Descriptor) void {
        const d = 4;
        const n = 8;
        const width = 3 * scale;
        const turn = angle * (std.math.pi / 180.0);
        const cos = @cos(turn) / width;
        const sin = -@sin(turn) / width;
        const cx = round(px);
        const cy = round(py);
        const radius = @min(round(width * std.math.sqrt2 * (d + 1) * 0.5), @as(i32, @intCast(img.w + img.h)));
        var hist: [(d + 2) * (d + 2) * (n + 2)]f32 = @splat(0);
        var i = -radius;
        while (i <= radius) : (i += 1) {
            const y = cy + i;
            if (y <= 0 or y >= @as(i32, @intCast(img.h)) - 1) continue;
            var j = -radius;
            while (j <= radius) : (j += 1) {
                const x = cx + j;
                if (x <= 0 or x >= @as(i32, @intCast(img.w)) - 1) continue;
                const across = float(j) * cos - float(i) * sin;
                const down = float(j) * sin + float(i) * cos;
                const rbin = down + d / 2 - 0.5;
                const cbin = across + d / 2 - 0.5;
                if (rbin <= -1 or rbin >= d or cbin <= -1 or cbin >= d) continue;
                const k = @as(usize, @intCast(y)) * img.w + @as(usize, @intCast(x));
                const dx = img.data[k + 1] - img.data[k - 1];
                const dy = img.data[k - img.w] - img.data[k + img.w];
                const mag = @sqrt(dx * dx + dy * dy) * @exp(-(across * across + down * down) / (d * d * 0.5));
                const obin = (std.math.atan2(dy, dx) + turn) * (@as(f32, n) / (2.0 * std.math.pi));
                const r0 = @floor(rbin);
                const c0 = @floor(cbin);
                const o0 = @floor(obin);
                const row: usize = @intFromFloat(r0 + 1);
                const col: usize = @intFromFloat(c0 + 1);
                const bin: usize = @intCast(@mod(@as(i32, @intFromFloat(o0)), n));
                for ([_]f32{ 1 - (rbin - r0), rbin - r0 }, 0..) |a, u| {
                    for ([_]f32{ 1 - (cbin - c0), cbin - c0 }, 0..) |b, v| {
                        const at = ((row + u) * (d + 2) + col + v) * (n + 2) + bin;
                        hist[at] += mag * a * b * (1 - (obin - o0));
                        hist[at + 1] += mag * a * b * (obin - o0);
                    }
                }
            }
        }
        var raw: [128]f32 = undefined;
        for (0..d) |r| for (0..d) |c| {
            const at = ((r + 1) * (d + 2) + c + 1) * (n + 2);
            hist[at] += hist[at + n];
            hist[at + 1] += hist[at + n + 1];
            raw[(r * d + c) * n ..][0..n].* = hist[at..][0..n].*;
        };
        var sum: f32 = 0;
        for (raw) |v| sum += v * v;
        const limit = @sqrt(sum) * 0.2;
        sum = 0;
        for (&raw) |*v| {
            v.* = @min(v.*, limit);
            sum += v.* * v.*;
        }
        const gain = 512 / @max(@sqrt(sum), std.math.floatEps(f32));
        for (out, raw) |*o, v| o.* = @intFromFloat(@min(255, @round(v * gain)));
    }
};

/// Up to `limit` of the strongest features of a grey picture on a 0 to 255
/// scale. Positions are pixel centres. Everything is allocated from the arena.
pub fn detect(arena: Allocator, grey: []const f32, w: usize, h: usize, limit: usize, contrast: f32) !Features {
    if (@min(w, h) < 16) return .{ .points = &.{}, .descriptors = &.{} };
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    var steps: [layers + 3]f32 = undefined;
    steps[0] = @sqrt(sigma * sigma - 1.0);
    for (steps[1..], 0..) |*s, i| {
        const before = std.math.pow(f32, 2, float(i) / layers) * sigma;
        const after = std.math.pow(f32, 2, float(i + 1) / layers) * sigma;
        s.* = @sqrt(after * after - before * before);
    }
    const base = try double(temporary, .{ .w = w, .h = h, .data = @constCast(grey) });
    const count: usize = @intCast(@max(1, round(@log2(float(@min(base.w, base.h))) - 2)));
    const octaves = try temporary.alloc(Octave, count);
    var points: std.ArrayList(Feature) = .empty;
    for (octaves, 0..) |*octave, o| {
        const first = if (o == 0) base else blk: {
            const src = octaves[o - 1].blurred[layers];
            const half = try Plane.init(temporary, src.w / 2, src.h / 2);
            for (0..half.h) |y| for (0..half.w) |x| {
                half.data[y * half.w + x] = src.at(x * 2, y * 2);
            };
            break :blk half;
        };
        octave.blurred[0] = if (o == 0) try Plane.init(temporary, first.w, first.h) else first;
        if (o == 0) try blur(temporary, first, octave.blurred[0], steps[0]);
        for (1..layers + 3) |i| {
            octave.blurred[i] = try Plane.init(temporary, first.w, first.h);
            try blur(temporary, octave.blurred[i - 1], octave.blurred[i], steps[i]);
        }
        for (&octave.difference, 0..) |*plane, i| {
            plane.* = try Plane.init(temporary, first.w, first.h);
            for (plane.data, octave.blurred[i + 1].data, octave.blurred[i].data) |*d, a, b| d.* = a - b;
        }
        if (@min(first.w, first.h) <= 2 * border) continue;
        const rows = first.h - 2 * border;
        for (1..layers + 1) |layer| {
            // A list per row keeps the order, and so the result, independent of
            // which core finishes first.
            const found = try temporary.alloc(std.ArrayList(Feature), rows);
            @memset(found, .empty);
            var failed = std.atomic.Value(bool).init(false);
            defer for (found) |*list| list.deinit(std.heap.c_allocator);
            strips(Search{ .octave = octave, .index = o, .layer = layer, .contrast = contrast, .found = found, .failed = &failed }, rows, @min(24, rows), Search.run);
            if (failed.load(.monotonic)) return error.OutOfMemory;
            for (found) |list| try points.appendSlice(temporary, list.items);
        }
    }
    std.mem.sort(Feature, points.items, {}, struct {
        fn stronger(_: void, a: Feature, b: Feature) bool {
            return a.response > b.response;
        }
    }.stronger);
    const kept = try arena.dupe(Feature, points.items[0..@min(limit, points.items.len)]);
    const descriptors = try arena.alloc(Descriptor, kept.len);
    if (kept.len > 0) strips(Describe{ .octaves = octaves, .points = kept, .out = descriptors }, kept.len, @min(24, kept.len), Describe.run);
    // The first octave is twice the size of the picture.
    for (kept) |*p| {
        p.x /= 2;
        p.y /= 2;
        p.size /= 2;
    }
    return .{ .points = kept, .descriptors = descriptors };
}

test "a feature keeps its description when the picture turns by a quarter" {
    const t = std.testing;
    const n = 96;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var a: [n * n]f32 = undefined;
    var b: [n * n]f32 = undefined;
    for (0..n) |y| for (0..n) |x| {
        var v: f32 = 60;
        for ([_][4]f32{ .{ 30, 34, 5, 90 }, .{ 62, 40, 4, 120 }, .{ 45, 66, 6, 70 }, .{ 70, 70, 3, 150 } }) |spot| {
            const dx = (float(x) - spot[0]) / spot[2];
            const dy = (float(y) - spot[1]) / (spot[2] * 1.4);
            v += spot[3] * @exp(-(dx * dx + dy * dy) / 2);
        }
        a[y * n + x] = v;
        b[x * n + (n - 1 - y)] = v;
    };
    const p = try detect(arena.allocator(), &a, n, n, 100, 0.012);
    const q = try detect(arena.allocator(), &b, n, n, 100, 0.012);
    try t.expect(p.points.len >= 4);
    for (p.points[0..4], p.descriptors[0..4]) |u, du| {
        var best: u64 = std.math.maxInt(u64);
        var at: usize = 0;
        for (q.descriptors, 0..) |dv, i| {
            var sum: u64 = 0;
            for (du, dv) |x, y| sum += @intCast(@as(i32, @intCast(@abs(@as(i32, x) - y))) * @as(i32, @intCast(@abs(@as(i32, x) - y))));
            if (sum < best) {
                best = sum;
                at = i;
            }
        }
        try t.expectApproxEqAbs(@as(f32, n - 1) - u.y, q.points[at].x, 0.3);
        try t.expectApproxEqAbs(u.x, q.points[at].y, 0.3);
    }
}
