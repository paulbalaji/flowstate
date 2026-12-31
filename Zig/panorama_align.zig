//! Finds where the camera pointed for each photo of a panorama. The camera
//! turns about one place, so a photo is a rotation and a focal length. One lens
//! took them all, so they share its bend.
//! Ported from opencv modules/stitching/src/matchers.cpp e4f78fbcf1a773fbed69e14500e8b734963eb585
//! Ported from opencv modules/stitching/src/autocalib.cpp e4f78fbcf1a773fbed69e14500e8b734963eb585
//! Ported from opencv modules/stitching/src/motion_estimators.cpp e4f78fbcf1a773fbed69e14500e8b734963eb585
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
const Allocator = std.mem.Allocator;
const sift = @import("sift.zig");
const perspective = @import("perspective.zig");
const strips = @import("develop.zig").strips;
const Matrix = perspective.Matrix;
const product = perspective.product;
pub const Vec = @Vector(3, f64);

pub const Photo = struct {
    features: sift.Features,
    width: usize,
    height: usize,
    /// In pixels of this small picture, when all files say so.
    focal: ?f64 = null,

    pub fn ray(self: Photo, x: f64, y: f64, camera: Camera) Vec {
        const v = self.straight(x, y, camera)[0];
        return v / @as(Vec, @splat(length(v)));
    }

    // Undoes the bend, by Newton's method. Also how the ray moves with it.
    fn straight(self: Photo, x: f64, y: f64, camera: Camera) [2]Vec {
        const cx = (number(self.width) - 1) / 2;
        const cy = (number(self.height) - 1) / 2;
        const at = Vec{ x - cx, y - cy, 0 };
        const r = dot(at, at) / (cx * cx + cy * cy);
        var share: f64 = 1;
        if (camera.bend != 0) for (0..4) |_| {
            const s = camera.bend * r * share * share;
            share -= (share * (1 + s) - 1) / (1 + 3 * s);
        };
        const grow = -r * share * share * share / (1 + 3 * camera.bend * r * share * share);
        return .{ at * @as(Vec, @splat(share)) + Vec{ 0, 0, camera.focal }, at * @as(Vec, @splat(grow)) };
    }
};
/// `turn` takes a ray of this camera (right, down, forward) to the panorama.
/// The lens moves a point outwards by `bend` times its squared distance from the
/// middle, in half diagonals.
pub const Camera = struct { focal: f64, bend: f64 = 0, turn: Matrix = perspective.identity };
pub const most_bend = 0.1;
pub const Result = union(enum) {
    cameras: []Camera,
    /// One bit for each photo that shares too little with the others. Several of
    /// them belong together.
    apart: u32,
};

pub fn bit(photo: usize) u32 {
    return @as(u32, 1) << @intCast(photo);
}

const Match = struct { a: u32, b: u32, distance: u32 };
const Pair = struct {
    a: usize,
    b: usize,
    /// Every place that looks the same in both.
    all: []const Match = &.{},
    /// Only the matches that agree with `map`.
    matches: []const Match = &.{},
    /// From the centre of `a` to the centre of `b`.
    map: Matrix = perspective.identity,
    confidence: f64 = 0,
};

fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

pub fn dot(a: Vec, b: Vec) f64 {
    return @reduce(.Add, a * b);
}

pub fn length(v: Vec) f64 {
    return @sqrt(dot(v, v));
}

pub fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

pub fn unit(v: Vec) Vec {
    return v / @as(Vec, @splat(@max(1e-30, length(v))));
}

pub fn times(m: Matrix, v: Vec) Vec {
    return .{ m[0] * v[0] + m[1] * v[1] + m[2] * v[2], m[3] * v[0] + m[4] * v[1] + m[5] * v[2], m[6] * v[0] + m[7] * v[1] + m[8] * v[2] };
}

pub fn transpose(m: Matrix) Matrix {
    return .{ m[0], m[3], m[6], m[1], m[4], m[7], m[2], m[5], m[8] };
}

pub fn column(m: Matrix, i: usize) Vec {
    return .{ m[i], m[i + 3], m[i + 6] };
}

pub fn rows(a: Vec, b: Vec, c: Vec) Matrix {
    return .{ a[0], a[1], a[2], b[0], b[1], b[2], c[0], c[1], c[2] };
}

/// A turn about the axis `w` by its length in radians.
pub fn rotation(w: Vec) Matrix {
    const angle = length(w);
    if (angle < 1e-15) return perspective.identity;
    const n = unit(w);
    const c = @cos(angle);
    const s = @sin(angle);
    const k = n * @as(Vec, @splat(1 - c));
    return .{
        c + n[0] * k[0],        n[0] * k[1] - s * n[2], n[0] * k[2] + s * n[1],
        n[1] * k[0] + s * n[2], c + n[1] * k[1],        n[1] * k[2] - s * n[0],
        n[2] * k[0] - s * n[1], n[2] * k[1] + s * n[0], c + n[2] * k[2],
    };
}

// The nearest rotation, by averaging the matrix with its inverse transpose.
fn nearest(m: Matrix) ?Matrix {
    var r = m;
    const det = dot(column(m, 0), cross(column(m, 1), column(m, 2)));
    if (!(@abs(det) > 1e-9)) return null;
    for (&r) |*v| v.* /= std.math.cbrt(det);
    for (0..40) |_| {
        const other = transpose(perspective.inverse(r) orelse return null);
        var change: f64 = 0;
        for (&r, other) |*v, o| {
            change = @max(change, @abs(o - v.*));
            v.* = (v.* + o) / 2;
        }
        if (change < 1e-14) break;
    }
    return r;
}

/// Solves a symmetric positive system in place. False when it isn't one.
pub fn cholesky(a: []f64, b: []f64) bool {
    const n = b.len;
    for (0..n) |i| {
        for (0..i + 1) |j| {
            var sum = a[i * n + j];
            for (0..j) |k| sum -= a[i * n + k] * a[j * n + k];
            if (i == j) {
                if (!(sum > 0)) return false;
                a[i * n + i] = @sqrt(sum);
            } else a[i * n + j] = sum / a[j * n + j];
        }
        for (0..i) |k| b[i] -= a[i * n + k] * b[k];
        b[i] /= a[i * n + i];
    }
    var i = n;
    while (i > 0) {
        i -= 1;
        for (i + 1..n) |k| b[i] -= a[k * n + i] * b[k];
        b[i] /= a[i * n + i];
    }
    return true;
}

fn separation(a: *const sift.Descriptor, b: *const sift.Descriptor) u32 {
    const u: @Vector(128, u8) = a.*;
    const v: @Vector(128, u8) = b.*;
    // Wide enough for every sum. Without checks this becomes one dot product per 16 bytes.
    const d: @Vector(128, u32) = @max(u, v) -% @min(u, v);
    return @reduce(.Add, d *% d);
}

const Nearest = struct {
    index: u32 = 0,
    best: u32 = std.math.maxInt(u32),
    second: u32 = std.math.maxInt(u32),

    fn add(self: *Nearest, index: usize, distance: u32) void {
        if (distance < self.best) {
            self.second = self.best;
            self.best = distance;
            self.index = @intCast(index);
        } else self.second = @min(self.second, distance);
    }

    // The distances are squared. The best has to be 35% nearer.
    fn clear(self: Nearest) bool {
        return self.second < std.math.maxInt(u32) and number(self.best) < 0.65 * 0.65 * number(self.second);
    }
};

fn compare(arena: Allocator, a: sift.Features, b: sift.Features) ![]Match {
    const forward = try arena.alloc(Nearest, a.points.len);
    const back = try arena.alloc(Nearest, b.points.len);
    @memset(forward, .{});
    @memset(back, .{});
    for (a.descriptors, 0..) |*u, i| {
        for (b.descriptors, 0..) |*v, j| {
            const d = separation(u, v);
            forward[i].add(j, d);
            back[j].add(i, d);
        }
    }
    var out: std.ArrayList(Match) = .empty;
    for (forward, 0..) |f, i| {
        if (f.clear()) try out.append(arena, .{ .a = @intCast(i), .b = f.index, .distance = f.best });
    }
    for (back, 0..) |f, j| {
        if (!f.clear()) continue;
        if (forward[f.index].clear() and forward[f.index].index == j) continue;
        try out.append(arena, .{ .a = f.index, .b = @intCast(j), .distance = f.best });
    }
    return out.items;
}

const Points = [2][2]f64;

fn positions(photos: []const Photo, pair: *const Pair, m: Match) Points {
    const p = photos[pair.a].features.points[m.a];
    const q = photos[pair.b].features.points[m.b];
    return .{
        .{ p.x - (number(photos[pair.a].width) - 1) / 2, p.y - (number(photos[pair.a].height) - 1) / 2 },
        .{ q.x - (number(photos[pair.b].width) - 1) / 2, q.y - (number(photos[pair.b].height) - 1) / 2 },
    };
}

fn miss(m: *const Matrix, p: Points) [2]f64 {
    const at = perspective.map(m, p[0]);
    return .{ at[0] - p[1][0], at[1] - p[1][1] };
}

// The least-squares map through the points. Repeats with the scale found
// before, which turns the algebraic error into pixels.
fn fit(points: []const Points) ?Matrix {
    var m = perspective.identity;
    for (0..if (points.len == 4) 1 else 6) |pass| {
        var a: [64]f64 = @splat(0);
        var b: [8]f64 = @splat(0);
        for (points) |p| {
            const x, const y = p[0];
            const u, const v = p[1];
            const w = if (pass == 0) 1 else 1 / (m[6] * x + m[7] * y + 1);
            for ([_][8]f64{ .{ x, y, 1, 0, 0, 0, -x * u, -y * u }, .{ 0, 0, 0, x, y, 1, -x * v, -y * v } }, p[1]) |row, value| {
                for (0..8) |i| {
                    for (0..i + 1) |j| a[i * 8 + j] += row[i] * row[j] * w * w;
                    b[i] += row[i] * value * w * w;
                }
            }
        }
        if (!cholesky(&a, &b)) return null;
        m[0..8].* = b;
        for (m) |v| if (!std.math.isFinite(v)) return null;
    }
    return m;
}

fn agree(arena: Allocator, photos: []const Photo, pair: *Pair) !void {
    const all = pair.all;
    if (all.len < 6) return;
    const points = try arena.alloc(Points, all.len);
    for (points, all) |*p, m| p.* = positions(photos, pair, m);
    var random = std.Random.DefaultPrng.init(pair.a * 64 + pair.b);
    var best: usize = 0;
    var map: Matrix = undefined;
    var tries: f64 = 2000;
    var turn: f64 = 0;
    while (turn < tries) : (turn += 1) {
        var sample: [4]Points = undefined;
        for (&sample, 0..) |*s, i| {
            s.* = points[random.random().uintLessThan(usize, points.len)];
            for (sample[0..i]) |other| {
                if (std.meta.eql(other, s.*)) break;
            } else continue;
            break;
        } else {
            const m = fit(&sample) orelse continue;
            var count: usize = 0;
            for (points) |p| {
                const e = miss(&m, p);
                count += @intFromBool(e[0] * e[0] + e[1] * e[1] < 9);
            }
            if (count > best) {
                best = count;
                map = m;
                const share = std.math.pow(f64, number(count) / number(points.len), 4);
                tries = @min(2000, @log(0.005) / @log(@max(1e-12, 1 - @min(share, 1 - 1e-12))));
            }
        }
    }
    if (best < 6) return;
    // Settle on the matches that agree with the map fitted to all of them.
    const kept = try arena.alloc(Match, all.len);
    const inside = try arena.alloc(Points, all.len);
    for (0..3) |_| {
        var n: usize = 0;
        for (points, all) |p, m| {
            const e = miss(&map, p);
            if (e[0] * e[0] + e[1] * e[1] >= 9) continue;
            kept[n] = m;
            inside[n] = p;
            n += 1;
        }
        if (n < 6) return;
        pair.matches = kept[0..n];
        map = fit(inside[0..n]) orelse return;
    }
    if (perspective.inverse(map) == null) return;
    pair.map = map;
    // Brown and Lowe, Automatic Panoramic Image Stitching using Invariant Features.
    pair.confidence = trust(pair.matches.len, all.len);
}

fn trust(right: usize, all: usize) f64 {
    return number(right) / (8 + 0.3 * number(all));
}

/// From here on two photos do show the same place.
const sure = 0.7;

const Compare = struct {
    photos: []const Photo,
    pairs: []Pair,
    arenas: []std.heap.ArenaAllocator,
    failed: *std.atomic.Value(bool),

    fn run(self: @This(), first: usize, end: usize) void {
        for (first..end) |i| self.one(i) catch self.failed.store(true, .monotonic);
    }

    fn one(self: @This(), i: usize) !void {
        const arena = self.arenas[i].allocator();
        const pair = &self.pairs[i];
        pair.all = try compare(arena, self.photos[pair.a].features, self.photos[pair.b].features);
        try agree(arena, self.photos, pair);
    }
};

// Both focal lengths behind a map between two rotated views.
fn focals(h: Matrix) ?f64 {
    const Candidate = struct {
        fn best(v1: f64, d1: f64, v2: f64, d2: f64) ?f64 {
            const swap = v1 < v2;
            const high = if (swap) v2 else v1;
            const low = if (swap) v1 else v2;
            const above = if (swap) d2 else d1;
            const below = if (swap) d1 else d2;
            if (!(high > 0)) return null;
            if (low > 0) return @sqrt(if (@abs(above) > @abs(below)) high else low);
            return @sqrt(high);
        }
    };
    const d1 = h[6] * h[7];
    const d2 = (h[7] - h[6]) * (h[7] + h[6]);
    const second = Candidate.best(-(h[0] * h[1] + h[3] * h[4]) / d1, d1, (h[0] * h[0] + h[3] * h[3] - h[1] * h[1] - h[4] * h[4]) / d2, d2) orelse return null;
    const d3 = h[0] * h[3] + h[1] * h[4];
    const d4 = h[0] * h[0] + h[1] * h[1] - h[3] * h[3] - h[4] * h[4];
    const first = Candidate.best(-h[2] * h[5] / d3, d3, (h[5] * h[5] - h[2] * h[2]) / d4, d4) orelse return null;
    const f = @sqrt(first * second);
    return if (std.math.isFinite(f)) f else null;
}

// Every residual is the gap between the two rays of a match, in pixels.
const Bundle = struct {
    photos: []const Photo,
    pairs: []const Pair,
    cameras: []Camera,
    /// The photos in the panorama so far, and each one's place in this list.
    members: []const usize,
    slots: []const usize,
    /// One for each pair.
    blocks: []Block,
    /// Looks for the bend of the lens too.
    bends: bool = false,

    /// What one pair adds to the equations: two cameras and the bend.
    const Block = struct { normal: [9][9]f64, right: [9]f64, cost: f64 };

    const Terms = struct { gap: Vec, a: [4]Vec, b: [4]Vec, bend: Vec };

    // The ray, and how it moves when the focal length grows by a small share
    // and when the lens bends more.
    fn side(photo: Photo, camera: Camera, x: f64, y: f64) [3]Vec {
        const v, const moved = photo.straight(x, y, camera);
        const n: Vec = @splat(length(v));
        const p = v / n;
        const zoomed = Vec{ 0, 0, camera.focal };
        return .{
            times(camera.turn, p),
            times(camera.turn, (zoomed - p * @as(Vec, @splat(dot(p, zoomed)))) / n),
            times(camera.turn, (moved - p * @as(Vec, @splat(dot(p, moved)))) / n),
        };
    }

    fn terms(self: *const Bundle, pair: *const Pair, m: Match) Terms {
        const p = self.photos[pair.a].features.points[m.a];
        const q = self.photos[pair.b].features.points[m.b];
        const u, const du, const ub = side(self.photos[pair.a], self.cameras[pair.a], p.x, p.y);
        const v, const dv, const vb = side(self.photos[pair.b], self.cameras[pair.b], q.x, q.y);
        const scale: Vec = @splat(@sqrt(self.cameras[pair.a].focal * self.cameras[pair.b].focal));
        const gap = (u - v) * scale;
        const half: Vec = @splat(0.5);
        var out: Terms = .{ .gap = gap, .a = undefined, .b = undefined, .bend = (ub - vb) * scale };
        out.a[0] = du * scale + gap * half;
        out.b[0] = gap * half - dv * scale;
        for ([_]Vec{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, 0..) |axis, k| {
            out.a[k + 1] = cross(axis, u) * scale;
            out.b[k + 1] = -cross(axis, v) * scale;
        }
        return out;
    }

    // How far a photo's focal length is from what its file says, or from nothing.
    fn zoom(self: *const Bundle, i: usize) f64 {
        return @log(self.cameras[i].focal / (self.photos[i].focal orelse 1));
    }

    fn tie(self: *const Bundle) f64 {
        var sum: f64 = 0;
        for (self.members) |i| sum += self.zoom(i);
        return sum / number(self.members.len);
    }

    fn energy(self: *const Bundle) f64 {
        strips(self, self.pairs.len, @min(48, self.pairs.len), costs);
        var sum: f64 = 0;
        for (self.blocks[0..self.pairs.len]) |block| sum += block.cost;
        const mean = self.tie();
        for (self.members) |i| sum += (self.zoom(i) - mean) * (self.zoom(i) - mean) * hold;
        const bend = self.cameras[self.members[0]].bend;
        return sum + bend * bend * straighten;
    }

    fn costs(self: *const Bundle, first: usize, end: usize) void {
        for (self.pairs[first..end], self.blocks[first..end]) |*pair, *block| {
            block.cost = 0;
            for (pair.matches) |m| {
                const gap = self.terms(pair, m).gap;
                block.cost += weigh(dot(gap, gap)).cost;
            }
        }
    }

    fn equations(self: *const Bundle, first: usize, end: usize) void {
        for (self.pairs[first..end], self.blocks[first..end]) |*pair, *block| {
            block.normal = @splat(@splat(0));
            block.right = @splat(0);
            for (pair.matches) |m| {
                const t = self.terms(pair, m);
                const weight = weigh(dot(t.gap, t.gap)).weight;
                const columns = t.a ++ t.b ++ .{t.bend};
                for (columns, 0..) |ci, i| {
                    block.right[i] -= weight * dot(ci, t.gap);
                    for (columns, 0..) |cj, j| block.normal[i][j] += weight * dot(ci, cj);
                }
            }
        }
    }

    // One lens took all photos, and the file knows about a zoom between them.
    // A difference of 1% counts as much as ten matches that miss by a pixel.
    const hold = 1e5;
    // Most files are corrected already.
    const straighten = 1e4;

    // A few matches sit on something near the camera or in motion.
    fn weigh(square: f64) struct { cost: f64, weight: f64 } {
        const s = 2.25;
        return .{ .cost = s * @log(1 + square / s), .weight = 1 / (1 + square / s) };
    }

    fn refine(self: *Bundle, arena: Allocator) !f64 {
        const last = self.members.len * 4;
        const n = last + @intFromBool(self.bends);
        const normal = try arena.alloc(f64, n * n);
        const right = try arena.alloc(f64, n);
        const trial = try arena.alloc(f64, n * n);
        const step = try arena.alloc(f64, n);
        const before = try arena.dupe(Camera, self.cameras);
        var damping: f64 = 1e-3;
        var energy_now = self.energy();
        for (0..60) |_| {
            @memset(normal, 0);
            @memset(right, 0);
            strips(@as(*const Bundle, self), self.pairs.len, @min(48, self.pairs.len), equations);
            for (self.pairs, self.blocks[0..self.pairs.len]) |pair, *block| {
                var at: [9]usize = undefined;
                for (0..4) |i| {
                    at[i] = self.slots[pair.a] * 4 + i;
                    at[i + 4] = self.slots[pair.b] * 4 + i;
                }
                at[8] = last;
                const count: usize = if (self.bends) 9 else 8;
                for (at[0..count], 0..) |row, i| {
                    right[row] += block.right[i];
                    for (at[0..count], 0..) |column_, j| normal[row * n + column_] += block.normal[i][j];
                }
            }
            const mean = self.tie();
            for (self.members, 0..) |photo, i| {
                right[i * 4] -= hold * (self.zoom(photo) - mean);
                for (0..self.members.len) |j| normal[i * 4 * n + j * 4] += hold * (@as(f64, if (i == j) 1 else 0) - 1 / number(self.members.len));
            }
            if (self.bends) {
                right[last] -= straighten * self.cameras[self.members[0]].bend;
                normal[last * n + last] += straighten;
            }
            @memcpy(before, self.cameras);
            const better = while (damping < 1e9) : (damping *= 8) {
                @memcpy(trial, normal);
                @memcpy(step, right);
                for (0..n) |i| trial[i * n + i] += damping * (normal[i * n + i] + 1e-6);
                if (!cholesky(trial, step)) continue;
                for (self.members, 0..) |photo, i| {
                    const c = &self.cameras[photo];
                    const old = before[photo];
                    c.focal = old.focal * @exp(std.math.clamp(step[i * 4], -0.5, 0.5));
                    if (self.bends) c.bend = std.math.clamp(old.bend + step[last], -most_bend, most_bend);
                    c.turn = product(rotation(step[i * 4 + 1 ..][0..3].*), old.turn);
                }
                const energy_next = self.energy();
                if (energy_next < energy_now) {
                    const gain = energy_now - energy_next;
                    energy_now = energy_next;
                    damping = @max(1e-9, damping / 8);
                    break gain > energy_now * 1e-7;
                }
            } else blk: {
                @memcpy(self.cameras, before);
                break :blk false;
            };
            if (!better) break;
        }
        return energy_now;
    }
};

const Tree = struct {
    parent: []usize,

    fn root(self: Tree, i: usize) usize {
        var k = i;
        while (self.parent[k] != k) k = self.parent[k];
        return k;
    }
};

/// The largest group that no photo in `members` belongs to, or only `next`.
fn strangers(groups: []const usize, members: []const usize, next: usize) u32 {
    var sets: [32]u32 = @splat(0);
    for (groups, 0..) |group, i| sets[group] |= bit(i);
    for (members) |i| sets[groups[i]] = 0;
    var most = bit(next);
    for (sets) |set| if (@popCount(set) > @popCount(most)) {
        most = set;
    };
    return most;
}

const worth = 0.9;

/// Where a photo points that shares only a few places with each of several
/// others. One turn has to explain them all.
const Guess = struct {
    turn: Matrix = perspective.identity,
    confidence: f64 = 0,

    const Place = struct { pair: usize, match: Match, own: Vec, world: Vec };
    /// How far a place may be off, in pixels.
    const near = 4;
    /// More only cost time. The clearest ones come first.
    const enough = 500;

    fn find(arena: Allocator, photos: []const Photo, cameras: []const Camera, members: []const usize, all: []const Pair, index: usize) !Guess {
        const camera = Camera{ .focal = cameras[index].focal, .bend = cameras[index].bend };
        var list: std.ArrayList(Place) = .empty;
        for (all, 0..) |pair, k| {
            const other = if (pair.a == index) pair.b else if (pair.b == index) pair.a else continue;
            if (std.mem.findScalar(usize, members, other) == null) continue;
            for (pair.all) |m| {
                const p = photos[index].features.points[if (pair.a == index) m.a else m.b];
                const q = photos[other].features.points[if (pair.a == index) m.b else m.a];
                try list.append(arena, .{ .pair = k, .match = m, .own = photos[index].ray(p.x, p.y, camera), .world = times(cameras[other].turn, photos[other].ray(q.x, q.y, cameras[other])) });
            }
        }
        std.mem.sort(Place, list.items, {}, struct {
            fn clearer(_: void, a: Place, b: Place) bool {
                return a.match.distance < b.match.distance;
            }
        }.clearer);
        const places = list.items[0..@min(enough, list.items.len)];
        const limit = near / camera.focal;
        var most: usize = 0;
        var self = Guess{};
        for (places, 0..) |p, i| for (places[0..i]) |q| {
            const apart = length(p.own - q.own);
            if (apart < 0.05 or @abs(apart - length(p.world - q.world)) > limit) continue;
            const turn = product(frame(p.world, q.world), transpose(frame(p.own, q.own)));
            const right = count(places, turn, limit);
            if (right > most) {
                most = right;
                self.turn = turn;
            }
        };
        for (0..3) |_| {
            var sum: Matrix = @splat(0);
            for (places) |p| {
                if (length(times(self.turn, p.own) - p.world) > limit) continue;
                for (0..3) |i| for (0..3) |j| {
                    sum[i * 3 + j] += @as([3]f64, p.world)[i] * @as([3]f64, p.own)[j];
                };
            }
            self.turn = nearest(sum) orelse return .{};
        }
        // Only what the photos would share can tell whether this is right.
        var right: usize = 0;
        var shared: usize = 0;
        for (places, 0..) |p, i| {
            const other = if (all[p.pair].a == index) all[p.pair].b else all[p.pair].a;
            const seen = times(transpose(cameras[other].turn), times(self.turn, p.own));
            const half = Vec{ number(photos[other].width), number(photos[other].height), 0 } * @as(Vec, @splat(0.5));
            if (seen[2] <= 0 or @abs(seen[0] / seen[2]) * cameras[other].focal > half[0] or @abs(seen[1] / seen[2]) * cameras[other].focal > half[1]) continue;
            // The same place in a third photo is no more evidence.
            for (places[0..i]) |q| {
                if (length(q.own - p.own) < limit) break;
            } else {
                shared += 1;
                right += @intFromBool(length(times(self.turn, p.own) - p.world) <= limit);
            }
        }
        self.confidence = trust(right, shared);
        return self;
    }

    // Two directions as three axes.
    fn frame(a: Vec, b: Vec) Matrix {
        const side = unit(cross(a, b));
        return transpose(rows(a, side, cross(a, side)));
    }

    fn count(places: []const Place, turn: Matrix, limit: f64) usize {
        var sum: usize = 0;
        for (places) |p| {
            const gap = times(turn, p.own) - p.world;
            sum += @intFromBool(dot(gap, gap) <= limit * limit);
        }
        return sum;
    }
};

/// Turns every camera about the panorama's own centre photo. The arena keeps the
/// result. It depends on the order of the photos, so sort them by what they show.
pub fn solve(arena: Allocator, photos: []const Photo, cancelled: ?*const fn () callconv(.c) bool) !Result {
    const n = photos.len;
    if (n < 2) return error.Invalid;
    for (photos) |p| std.debug.assert((p.focal == null) == (photos[0].focal == null));
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    const all = try temporary.alloc(Pair, n * (n - 1) / 2);
    var k: usize = 0;
    for (0..n) |j| for (0..j) |i| {
        all[k] = .{ .a = i, .b = j };
        k += 1;
    };
    const arenas = try temporary.alloc(std.heap.ArenaAllocator, all.len);
    for (arenas) |*a| a.* = .init(std.heap.page_allocator);
    defer for (arenas) |*a| a.deinit();
    var failed = std.atomic.Value(bool).init(false);
    // Only this thread knows whether the task was cancelled.
    var first: usize = 0;
    while (first < all.len) {
        const end = @min(first + 48, all.len);
        strips(Compare{ .photos = photos, .pairs = all[first..end], .arenas = arenas[first..end], .failed = &failed }, end - first, end - first, Compare.run);
        if (failed.load(.monotonic)) return error.OutOfMemory;
        if (cancelled) |f| if (f()) return error.Cancelled;
        first = end;
    }

    // Start with the most photos that hang together through pairs that agree well.
    const groups = Tree{ .parent = try temporary.alloc(usize, n) };
    for (groups.parent, 0..) |*p, i| p.* = i;
    var pairs: std.ArrayList(Pair) = .empty;
    for (all) |pair| {
        if (pair.confidence < sure) continue;
        try pairs.append(temporary, pair);
        groups.parent[groups.root(pair.a)] = groups.root(pair.b);
    }
    const together = try temporary.alloc(usize, n);
    const sizes = try temporary.alloc(usize, n);
    @memset(sizes, 0);
    for (together, 0..) |*group, i| {
        group.* = groups.root(i);
        sizes[group.*] += 1;
    }
    const main = std.mem.findMax(usize, sizes);
    if (sizes[main] < 2) return .{ .apart = bit(0) };
    var members: std.ArrayList(usize) = .empty;
    for (together, 0..) |group, i| if (group == main) try members.append(temporary, i);
    var kept: usize = 0;
    for (pairs.items) |pair| if (together[pair.a] == main) {
        pairs.items[kept] = pair;
        kept += 1;
    };
    pairs.items.len = kept;

    const cameras = try arena.alloc(Camera, n);
    var estimates: std.ArrayList(f64) = .empty;
    for (pairs.items) |pair| if (focals(pair.map)) |f| try estimates.append(temporary, f);
    std.mem.sort(f64, estimates.items, {}, std.sort.asc(f64));
    for (cameras, photos) |*c, photo| {
        c.* = .{ .focal = photo.focal orelse if (estimates.items.len * 2 >= members.items.len - 1) estimates.items[estimates.items.len / 2] else number(photo.width + photo.height) };
    }

    // Chain the turns along the best-supported tree, from the photo in its middle.
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn stronger(_: void, a: Pair, b: Pair) bool {
            return a.matches.len > b.matches.len;
        }
    }.stronger);
    const linked = try temporary.alloc(?Pair, n * n);
    @memset(linked, null);
    for (groups.parent, 0..) |*p, i| p.* = i;
    for (pairs.items) |pair| {
        const a = groups.root(pair.a);
        const b = groups.root(pair.b);
        if (a == b) continue;
        groups.parent[a] = b;
        linked[pair.a * n + pair.b] = pair;
        linked[pair.b * n + pair.a] = pair;
    }
    const queue = try temporary.alloc(usize, n);
    const steps = try temporary.alloc(usize, n);
    var centre: usize = 0;
    var reach: usize = std.math.maxInt(usize);
    for (members.items) |start| {
        const far = walk(linked, n, start, queue, steps);
        if (far < reach) {
            reach = far;
            centre = start;
        }
    }
    _ = walk(linked, n, centre, queue, steps);
    cameras[centre].turn = perspective.identity;
    for (queue[1..members.items.len], 1..) |to, at| {
        for (queue[0..at]) |from| {
            const pair = linked[from * n + to] orelse continue;
            // `map` runs from a to b. The ray of `to` turns into the one of `from`.
            const back = if (pair.a == from) perspective.inverse(pair.map).? else pair.map;
            const f = cameras[from].focal;
            const g = cameras[to].focal;
            const turn = nearest(product(perspective.scale(1 / f, 1 / f), product(back, perspective.scale(g, g)))) orelse return .{ .apart = bit(to) };
            cameras[to].turn = product(cameras[from].turn, turn);
            break;
        }
    }

    const slots = try temporary.alloc(usize, n);
    for (members.items, 0..) |photo, i| slots[photo] = i;
    var bundle = Bundle{ .photos = photos, .pairs = pairs.items, .cameras = cameras, .members = members.items, .slots = slots, .blocks = try temporary.alloc(Bundle.Block, all.len) };
    var energy = try bundle.refine(temporary);
    // Then the others, the clearest first. Each one can help the next.
    while (members.items.len < n) {
        if (cancelled) |f| if (f()) return error.Cancelled;
        const typical = cameras[centre];
        var best = Guess{};
        var next: usize = undefined;
        for (0..n) |i| {
            if (std.mem.findScalar(usize, members.items, i) != null) continue;
            if (photos[i].focal == null) cameras[i].focal = typical.focal;
            const guess = try Guess.find(temporary, photos, cameras, members.items, all, i);
            if (best.confidence > 0 and guess.confidence <= best.confidence) continue;
            best = guess;
            next = i;
        }
        if (best.confidence < sure) return .{ .apart = strangers(together, members.items, next) };
        cameras[next].turn = best.turn;
        for (all) |*pair| {
            const other = if (pair.a == next) pair.b else if (pair.b == next) pair.a else continue;
            if (std.mem.findScalar(usize, members.items, other) == null) continue;
            if (pair.confidence < sure) {
                var agreed: std.ArrayList(Match) = .empty;
                for (pair.all) |m| {
                    const p = photos[pair.a].features.points[m.a];
                    const q = photos[pair.b].features.points[m.b];
                    const gap = times(cameras[pair.a].turn, photos[pair.a].ray(p.x, p.y, cameras[pair.a])) - times(cameras[pair.b].turn, photos[pair.b].ray(q.x, q.y, cameras[pair.b]));
                    if (length(gap) * cameras[next].focal <= Guess.near) try agreed.append(temporary, m);
                }
                pair.matches = agreed.items;
            }
            if (pair.matches.len > 0) try pairs.append(temporary, pair.*);
        }
        slots[next] = members.items.len;
        try members.append(temporary, next);
        bundle.members = members.items;
        bundle.pairs = pairs.items;
        energy = try bundle.refine(temporary);
    }
    // Near things that move between the photos can look like a bent lens. A real
    // one explains far more of the matches.
    const unbent = try temporary.dupe(Camera, cameras);
    bundle.bends = true;
    if (try bundle.refine(temporary) > energy * worth or @abs(cameras[0].bend) >= most_bend) @memcpy(cameras, unbent);
    for (cameras, photos, 0..) |c, photo, i| {
        const side = number(@max(photo.width, photo.height));
        if (!(c.focal > side * 0.2 and c.focal < side * 12)) return .{ .apart = bit(i) };
    }
    const home = transpose(cameras[centre].turn);
    for (cameras) |*c| c.turn = product(home, c.turn);
    return .{ .cameras = cameras };
}

// The direction that varies least between `axes`.
fn flattest(axes: []const Vec) Vec {
    var m: Matrix = @splat(0);
    for (axes) |a| {
        for (0..3) |i| for (0..3) |j| {
            m[i * 3 + j] += @as([3]f64, a)[i] * @as([3]f64, a)[j];
        };
    }
    // The largest eigenvector of what is left after taking the matrix from its trace.
    const trace = m[0] + m[4] + m[8];
    for (&m, 0..) |*v, i| v.* = (if (i % 4 == 0) trace else 0) - v.*;
    var power = m;
    for (0..40) |_| {
        power = product(power, power);
        var top: f64 = 0;
        for (power) |v| top = @max(top, @abs(v));
        for (&power) |*v| v.* /= top;
    }
    var best: Vec = @splat(0);
    for (0..3) |i| if (length(column(power, i)) > length(best)) {
        best = column(power, i);
    };
    return unit(best);
}

/// An upright edge as two rays of one camera, already turned with it.
pub const Edge = [2]Vec;

/// Right and down as the photographer sees the photo, after `turns` quarter turns clockwise.
fn upright(camera: Camera, turns: u2) [2]Vec {
    const x = column(camera.turn, 0);
    const y = column(camera.turn, 1);
    return switch (turns) {
        0 => .{ x, y },
        1 => .{ -y, x },
        2 => .{ -x, -y },
        3 => .{ y, -x },
    };
}

/// Turns the whole panorama so that its horizon lies level. A row of photos
/// says where the horizon is. Long upright edges say it better.
pub fn level(arena: Allocator, cameras: []Camera, turns: []const u2, edges: []Edge) !void {
    var down: Vec = @splat(0);
    var front: Vec = @splat(0);
    for (cameras, turns) |c, n| {
        down += upright(c, n)[1];
        front += column(c.turn, 2);
    }
    down = unit(down);
    var right = unit(cross(down, front));
    var basis = rows(right, down, cross(right, down));
    // A sweep upwards has little spread along the horizon, so its photos can't
    // tell where that lies.
    var low: Vec = @splat(std.math.inf(f64));
    var high = -low;
    for (cameras) |c| {
        const ray = times(basis, column(c.turn, 2));
        low = @min(low, ray);
        high = @max(high, ray);
    }
    if (high[0] - low[0] > high[1] - low[1]) {
        const axes = try arena.alloc(Vec, cameras.len);
        for (axes, cameras, turns) |*a, c, n| a.* = upright(c, n)[0];
        var flat = flattest(axes);
        if (dot(flat, down) < 0) flat = -flat;
        if (dot(flat, down) > 0.7) {
            down = flat;
            right = unit(cross(down, front));
            basis = rows(right, down, cross(right, down));
        }
    }
    // Every upright edge spans a plane through the camera that holds the
    // vertical. Leave out what leans, such as a roof or a branch.
    var planes: std.ArrayList(Vec) = .empty;
    for (edges) |e| {
        const n = unit(cross(times(basis, e[0]), times(basis, e[1])));
        if (@abs(n[1]) < 0.15) try planes.append(arena, n);
    }
    if (planes.items.len >= 5) {
        var tilt = [2]f64{ 0, 0 };
        for (0..12) |_| {
            var a = [4]f64{ 0.2, 0, 0, 0.2 };
            var b = [2]f64{ 0, 0 };
            for (planes.items) |n| {
                const gap = n[0] * tilt[0] + n[2] * tilt[1] + n[1];
                const w = 1 / (1 + (gap / 0.025) * (gap / 0.025));
                a[0] += w * n[0] * n[0];
                a[2] += w * n[0] * n[2];
                a[3] += w * n[2] * n[2];
                b[0] -= w * n[0] * n[1];
                b[1] -= w * n[2] * n[1];
            }
            if (!cholesky(&a, &b)) break;
            tilt = b;
        }
        var support: usize = 0;
        for (planes.items) |n| support += @intFromBool(@abs(n[0] * tilt[0] + n[2] * tilt[1] + n[1]) < 0.015);
        if (support * 20 > planes.items.len * 11) basis = product(rotation(.{ -tilt[1], 0, tilt[0] }), basis);
    }
    for (cameras) |*c| c.turn = product(basis, c.turn);
}

fn walk(linked: []const ?Pair, n: usize, start: usize, queue: []usize, steps: []usize) usize {
    @memset(steps, std.math.maxInt(usize));
    steps[start] = 0;
    queue[0] = start;
    var end: usize = 1;
    var at: usize = 0;
    while (at < end) : (at += 1) {
        for (0..n) |i| {
            if (linked[queue[at] * n + i] == null or steps[i] != std.math.maxInt(usize)) continue;
            steps[i] = steps[queue[at]] + 1;
            queue[end] = i;
            end += 1;
        }
    }
    return steps[queue[end - 1]];
}

test "the distance between descriptors holds the largest there is" {
    try std.testing.expectEqual(128 * 255 * 255, separation(&@splat(0), &@splat(255)));
    var steps: sift.Descriptor = undefined;
    for (&steps, 0..) |*v, i| v.* = @intCast(i);
    try std.testing.expectEqual(127 * 128 * 255 / 6, separation(&steps, &@splat(0)));
}

test "photos of a turning camera find their turns and focal length" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    // A sky full of points with their own descriptions.
    const stars = try a.alloc(Vec, 3000);
    const looks = try a.alloc(sift.Descriptor, stars.len);
    for (stars, looks) |*s, *l| {
        s.* = unit(.{ r.floatNorm(f64) * 1.5, r.floatNorm(f64) * 0.3, 1 });
        r.bytes(l);
    }
    var truth: [4]Camera = undefined;
    var photos: [5]Photo = undefined;
    for (&truth, 0..) |*c, i| c.* = .{ .focal = 700, .turn = rotation(.{ 0.02 * number(i), 0.35 * number(i), 0.01 }) };
    for (&photos, 0..) |*photo, i| {
        var points: std.ArrayList(sift.Feature) = .empty;
        var descriptors: std.ArrayList(sift.Descriptor) = .empty;
        if (i < 4) for (stars, looks) |s, l| {
            const q = times(transpose(truth[i].turn), s);
            const x = q[0] / q[2] * 700 + 383.5;
            const y = q[1] / q[2] * 700 + 255.5;
            if (q[2] < 0.1 or x < 0 or y < 0 or x > 767 or y > 511) continue;
            try points.append(a, .{ .x = @floatCast(x + r.floatNorm(f64) * 0.2), .y = @floatCast(y + r.floatNorm(f64) * 0.2), .size = 2, .angle = 0, .response = 1, .octave = 0, .layer = 1 });
            try descriptors.append(a, l);
        };
        photo.* = .{ .features = .{ .points = points.items, .descriptors = descriptors.items }, .width = 768, .height = 512 };
    }
    const found = (try solve(a, photos[0..4], null)).cameras;
    for (found, truth) |c, want| {
        try t.expectApproxEqRel(@as(f64, 700), c.focal, 0.004);
        const across = product(transpose(found[0].turn), c.turn);
        const wanted = product(transpose(truth[0].turn), want.turn);
        for (across, wanted) |u, v| try t.expectApproxEqAbs(v, u, 0.003);
    }
    // A fifth photo that shares a few points with two others. Neither pair is sure on its own.
    const last = Camera{ .focal = 700, .turn = rotation(.{ 0.3, 0.52, 0.04 }) };
    var points: std.ArrayList(sift.Feature) = .empty;
    var descriptors: std.ArrayList(sift.Descriptor) = .empty;
    var shares: [4]usize = @splat(0);
    for (stars, looks) |s, l| {
        var at: [2]?[2]f64 = undefined;
        for (&at, [_]Camera{ last, truth[1] }) |*xy, c| {
            const q = times(transpose(c.turn), s);
            const v = Vec{ q[0] / q[2] * 700 + 383.5, q[1] / q[2] * 700 + 255.5, 0 };
            xy.* = if (q[2] < 0.1 or v[0] < 0 or v[1] < 0 or v[0] > 767 or v[1] > 511) null else .{ v[0], v[1] };
        }
        const xy = at[0] orelse continue;
        const k: usize = if (at[1] == null) 2 else 1;
        if (shares[k] == 5) continue;
        const q = times(transpose(truth[k].turn), s);
        if (@abs(q[0] / q[2]) > 0.5 or @abs(q[1] / q[2]) > 0.33) continue;
        shares[k] += 1;
        try points.append(a, .{ .x = @floatCast(xy[0]), .y = @floatCast(xy[1]), .size = 2, .angle = 0, .response = 1, .octave = 0, .layer = 1 });
        try descriptors.append(a, l);
    }
    try t.expectEqual([4]usize{ 0, 5, 5, 0 }, shares);
    var five = photos;
    five[4].features = .{ .points = points.items, .descriptors = descriptors.items };
    const joined = (try solve(a, &five, null)).cameras;
    const across = product(transpose(joined[1].turn), joined[4].turn);
    for (across, product(transpose(truth[1].turn), last.turn)) |u, v| try t.expectApproxEqAbs(v, u, 0.004);
    // Two photos of somewhere else belong together. The fifth one belongs nowhere.
    var two = photos;
    for (two[2..4]) |*photo| {
        const other = try a.dupe(sift.Descriptor, photo.features.descriptors);
        for (other) |*look| for (look) |*v| {
            v.* = ~v.*;
        };
        photo.features.descriptors = other;
    }
    try t.expectEqual(bit(2) | bit(3), (try solve(a, two[0..4], null)).apart);
    try t.expectEqual(bit(2) | bit(3), (try solve(a, &two, null)).apart);
    // The same through a lens that bends lines.
    for (photos[0..4]) |*photo| for (@constCast(photo.features.points)) |*p| {
        const x = p.x - 383.5;
        const y = p.y - 255.5;
        const out = 1 + 0.04 * (x * x + y * y) / (383.5 * 383.5 + 255.5 * 255.5);
        p.x = x * out + 383.5;
        p.y = y * out + 255.5;
    };
    const bent = (try solve(a, photos[0..4], null)).cameras;
    for (bent) |c| {
        try t.expectApproxEqAbs(0.04, c.bend, 0.003);
        try t.expectApproxEqRel(@as(f64, 700), c.focal, 0.006);
    }
    for (found) |c| try t.expect(@abs(c.bend) < 0.002);
    // The fifth photo shows none of these points.
    try t.expectEqual(bit(4), (try solve(a, &photos, null)).apart);
}

test "a row that the photographer turned is level the way it was turned" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    // Held on its side, so the picture's right points up. The last one was held upright.
    const side = Matrix{ 0, 1, 0, -1, 0, 0, 0, 0, 1 };
    var cameras: [3]Camera = undefined;
    for (&cameras, 0..) |*c, i| {
        const across = rotation(.{ 0, 0.4 * (@as(f64, @floatFromInt(i)) - 1), 0 });
        c.* = .{ .focal = 1, .turn = product(rotation(.{ 0.1, 0.2, 0.05 }), if (i == 2) across else product(across, side)) };
    }
    try level(arena.allocator(), &cameras, &.{ 3, 3, 0 }, &.{});
    for (cameras) |c| try t.expectApproxEqAbs(0, column(c.turn, 2)[1], 1e-6);
    try t.expectApproxEqAbs(1, upright(cameras[0], 3)[1][1], 1e-6);
    try t.expectApproxEqAbs(1, cameras[2].turn[4], 1e-6);
}
