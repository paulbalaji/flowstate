//! Highlight scatter in linear ProPhoto, after the local tone and before
//! colour, curves and framing.
//! All glows see the same sharp image. Only the final pass changes pixels.
const std = @import("std");
const d = @import("develop.zig");
const RGB = @import("neighbourhood.zig").RGB;
const Allocator = std.mem.Allocator;
pub const Style = enum(u32) { diffusion, bloom, halation, motion, streak, _ };

pub const List = extern struct {
    count: u32 = 0,
    entries: [5]Glow = @splat(.{}),

    pub fn on(list: *const List) bool {
        for (list.entries[0..@min(list.count, list.entries.len)]) |g| if (g.enabled and g.amount != 0) return true;
        return false;
    }

    pub fn active(list: List, ordered: *[5]Glow) ![]const Glow {
        if (list.count > list.entries.len) return error.InvalidAmount;
        var n: usize = 0;
        for (list.entries[0..list.count]) |g| {
            if (!g.valid()) return error.InvalidAmount;
            if (!g.enabled or g.amount == 0) continue;
            ordered[n] = g;
            n += 1;
        }
        std.mem.sort(Glow, ordered[0..n], {}, Glow.precedes);
        return ordered[0..n];
    }
};

const Command = enum(u32) { select, add, remove, reset, toggle };

fn slot(list: *const List, style: u32) ?u32 {
    for (list.entries[0..@min(list.count, list.entries.len)], 0..) |g, i| if (@backingInt(g.style) == style) return @intCast(i);
    return null;
}

// Glows go by their style, and a list has one of each at most. Returns the one to show next.
pub export fn sg_glow_edit(list: *List, selected: u32, command: u32, style: u32) u32 {
    const action = std.enums.fromInt(Command, command) orelse return selected;
    if (action == .add) {
        const amounts = [_]f32{ 40, 40, 75, 22, 14 };
        if (style >= amounts.len or slot(list, style) != null or list.count >= list.entries.len) return selected;
        list.entries[list.count] = .{ .style = @fromBackingInt(style), .amount = amounts[style] };
        list.count += 1;
        return style;
    }
    const index = slot(list, style) orelse return selected;
    const item = &list.entries[index];
    switch (action) {
        .select => return style,
        .add => unreachable,
        .remove => {
            list.count -= 1;
            for (index..list.count) |i| list.entries[i] = list.entries[i + 1];
            list.entries[list.count] = .{};
        },
        .reset => {
            item.* = .{ .style = item.style };
            return style;
        },
        .toggle => item.enabled = !item.enabled,
    }
    return selected;
}

pub const Glow = extern struct {
    style: Style = .bloom,
    amount: f32 = 0,
    range: f32 = 50,
    spread: f32 = 50,
    warmth: f32 = 0,
    direction: f32 = 0,
    softness: f32 = 50,
    enabled: bool = true,

    fn valid(g: Glow) bool {
        return @backingInt(g.style) <= @backingInt(Style.streak) and g.amount >= 0 and g.amount <= 100 and
            g.range >= 0 and g.range <= 100 and g.spread >= 0 and g.spread <= 100 and
            @abs(g.warmth) <= 100 and @abs(g.direction) <= 180 and g.softness >= 0 and g.softness <= 100;
    }

    pub fn sameSource(g: Glow, prev: Glow) bool {
        return g.source() == prev.source() and (g.style == .diffusion or g.range == prev.range);
    }

    pub const Band = extern struct { lo: f32, width: f32, gain: f32, narrow: f32, wide: f32, blue: f32 };

    pub fn band(g: Glow, raw: bool) Band {
        const range = g.range * 0.02 - 1;
        const narrow = @max(0, -range);
        const wide = @max(0, range);
        // The same light rendered through a camera profile and a finished
        // TIFF has different highlight compression. Keep the same blur,
        // admitting more midtones for Diffusion and less energy near white.
        // Threshold, transition width and energy at Range 0, 50 and 100.
        const Point = @Vector(3, f32);
        const low: Point, const middle: Point, const high: Point = switch (g.source()) {
            .diffusion => .{
                .{ 0.29, if (raw) 0.40 else 0.52, 1 },
                if (raw) .{ -0.035, 0.40, 1 } else .{ 0.01, 0.52, 1 },
                .{ -0.49, if (raw) 0.40 else 0.52, 1 },
            },
            .bloom => .{
                .{ 0.77, 0.12, if (raw) 0.24 else 0.54 },
                if (raw) .{ 0.32, 0.55, 0.48 } else .{ 0.30, 0.76, 1.10 },
                .{ -0.15, 0.24, if (raw) 0.33 else 0.76 },
            },
            .halation => .{
                .{ 0.80, 0.19, if (raw) 0.22 else 0.47 },
                if (raw) .{ 0.56, 0.57, 0.43 } else .{ 0.59, 0.39, 0.92 },
                .{ 0.25, 0.77, if (raw) 0.46 else 0.99 },
            },
            .motion => .{
                .{ 0.675, 0.34, if (raw) 0.62 else 1 },
                if (raw) .{ 0.025, 0.65, 0.69 } else .{ 0.025, 0.84, 1.12 },
                .{ -0.585, 0.30, if (raw) 0.62 else 1 },
            },
            else => unreachable,
        };
        const point = middle + (low - middle) * grey(narrow) + (high - middle) * grey(wide);
        return .{ .lo = point[0], .width = point[1], .gain = point[2], .narrow = narrow, .wide = wide, .blue = if (raw) 0.3 else 1 };
    }

    pub fn weights(g: Glow, scale: f32) struct { [16]f32, usize } {
        const radius = g.sigma() * scale;
        const level = if (g.directional())
            0.5 * @log2(1 + 1.72 * radius * radius)
        else
            @log2(@max(1, radius * (if (g.style == .diffusion) @as(f32, 1.4) else 1.23)));
        const n: usize = @intFromFloat(level);
        var result: [16]f32 = @splat(0);
        const t = level - float(n);
        // Equal-ratio rings grow fourfold in area. A r^-2.6 tail
        // therefore carries 2^-0.6 as much energy per octave.
        const tail: f32 = switch (g.style) {
            .diffusion => 0.06,
            .bloom => 0.001,
            .halation => 0.01,
            .motion, .streak => 0,
            _ => unreachable,
        };
        for (0..2) |j| {
            const share = if (j == 0) 1 - t else t;
            const tight = if (g.style == .diffusion) share * 0.34 else 0;
            result[(n + j) -| 2] += tight;
            result[n + j] += share - tight;
            var w = (share - tight) * tail;
            for (1..4) |k| {
                result[n + j + k] += w;
                result[n + j] -= w;
                w *= 0.66;
            }
        }
        var last: usize = 0;
        for (result, 0..) |w, i| if (w > 0) {
            last = i;
        };
        return .{ result, last };
    }

    pub const Path = struct { width: usize, lines: usize, vertical: bool, backwards: bool, slope: f32, decay: f32 };

    pub fn path(g: Glow, width: usize, height: usize, scale: f32) Path {
        const angle = g.direction * (std.math.pi / 180.0);
        const x = @cos(angle);
        const y = @sin(angle);
        const vertical = @abs(y) > @abs(x);
        const major = if (vertical) y else x;
        const slope = (if (vertical) x else y) / major;
        const w = if (vertical) height else width;
        const h = if (vertical) width else height;
        const lines = h + 2 + @as(usize, @intFromFloat(@abs(slope) * float(w)));
        const length = 106 * scale * @exp2((g.spread - 50) * 0.042) * @abs(major);
        return .{ .width = w, .lines = lines, .vertical = vertical, .slope = slope, .decay = @exp(-1 / length), .backwards = major < 0 };
    }

    pub fn directional(g: Glow) bool {
        return g.style == .motion or g.style == .streak;
    }

    pub fn source(g: Glow) Style {
        return if (g.directional()) .motion else g.style;
    }

    fn precedes(_: void, a: Glow, b: Glow) bool {
        if (a.source() != b.source()) return @backingInt(a.source()) < @backingInt(b.source());
        inline for (.{ "range", "spread", "softness", "direction", "warmth", "amount" }) |key| {
            if (@field(a, key) != @field(b, key)) return @field(a, key) < @field(b, key);
        }
        return @backingInt(a.style) < @backingInt(b.style);
    }

    // Two crossing trails can fill the shadows between their rays.
    // Weight by the other direction's share of the light so splitting
    // an entry, reversing its axis or fading it out is continuous.
    pub fn crossing(g: Glow, entries: []const Glow) f32 {
        if (g.style != .streak or entries.len < 2) return 0;
        var total: f32 = 0;
        var cross: f32 = 0;
        for (entries) |other| {
            if (other.style != .streak) continue;
            const sine = @sin(@mod(other.direction - g.direction, 180) * (std.math.pi / 180.0));
            total += other.amount;
            cross += other.amount * sine * sine;
        }
        return cross / total;
    }

    pub fn tint(g: Glow) RGB {
        const t = g.warmth * 0.01;
        if (g.style == .halation) return .{ 1, 0.39 - 0.16 * t, 0.13 };
        if (g.style == .diffusion) return .{ 1 + 0.10 * t, 1 + 0.035 * t, 1 - 0.10 * t };
        if (t < 0) return .{ 1 + 0.26 * t, 1 + 0.10 * t, 1 - 0.25 * t };
        return .{ 1 + 0.32 * t, 1 + 0.04 * t, 1 - 0.34 * t };
    }

    // Step widths at 1536 px. Spread changes the length of a trail,
    // Softness its cross-section.
    fn sigma(g: Glow) f32 {
        const s = g.spread * 0.02 - 1;
        return switch (g.style) {
            .diffusion => 17 * @exp2(s),
            .bloom => 24.5 * @exp2(s * (2.15 + 0.63 * s)),
            .halation => 10.2 * @exp2(1.25 * s),
            .motion, .streak => 0.35 + 0.00048 * g.softness * g.softness,
            _ => unreachable,
        };
    }
};

fn grey(x: f32) RGB {
    return @splat(x);
}

fn float(x: usize) f32 {
    return @floatFromInt(x);
}

fn smooth(t: f32) f32 {
    const x = std.math.clamp(t, 0, 1);
    return x * x * (3 - 2 * x);
}

fn brightness(c: RGB) f32 {
    return c[1] + 0.26 * (c[0] - c[1]) + 0.17 * (c[2] - c[1]);
}

const Grid = struct {
    data: []RGB,
    w: usize,
    h: usize,

    fn init(a: Allocator, w: usize, h: usize) !Grid {
        return .{ .data = try a.alloc(RGB, w * h), .w = w, .h = h };
    }

    fn row(g: Grid, y: usize) []RGB {
        return g.data[y * g.w ..][0..g.w];
    }

    fn sample(g: Grid, x: Axis, y: Axis) RGB {
        const a = g.row(y.lo);
        const b = g.row(y.hi);
        const top = a[x.lo] + grey(x.t) * (a[x.hi] - a[x.lo]);
        const bottom = b[x.lo] + grey(x.t) * (b[x.hi] - b[x.lo]);
        return top + grey(y.t) * (bottom - top);
    }
};

const Axis = struct {
    lo: usize,
    hi: usize,
    t: f32,

    fn at(i: usize, step: usize, n: usize) Axis {
        const p = @max(0, (float(i) + 0.5) / float(step) - 0.5);
        const j: usize = @intFromFloat(p);
        return .{ .lo = j, .hi = @min(n - 1, j + 1), .t = p - @floor(p) };
    }
};

fn run(job: anytype, rows: usize, comptime work: anytype) void {
    d.strips(job, rows, if (rows < 64) 1 else 5, work);
}

const Source = struct {
    pic: *d.Picture,
    step: usize,
    light: Grid,

    // Pool linear light before estimating clipping. A reduced preview
    // cannot reconstruct the individual sites within a bright tile.
    fn build(s: Source, first: usize, end: usize) void {
        for (first..end) |j| {
            const top = j * s.step;
            const bottom = @min(top + s.step, s.pic.height);
            for (s.light.row(j), 0..) |*light, i| {
                const left = i * s.step;
                const right = @min(left + s.step, s.pic.width);
                var sum = grey(0);
                for (top..bottom) |y| {
                    for (s.pic.rows(y, y + 1)[left..right]) |pixel| {
                        sum += pixel;
                    }
                }
                const scale = grey(1 / float((bottom - top) * (right - left)));
                light.* = @min(grey(4), @max(grey(0), sum * scale));
            }
        }
    }
};

const Gate = struct {
    src: Source,
    dst: Grid,
    style: Style,
    band: Glow.Band,

    fn build(g: Gate, first: usize, end: usize) void {
        const style = g.style;
        const band = g.band;
        const narrow = band.narrow;
        const wide = band.wide;
        for (first..end) |y| {
            const light = g.src.light.row(y);
            const above = g.src.light.row(y -| 1);
            const below = g.src.light.row(@min(g.dst.h - 1, y + 1));
            for (g.dst.row(y), light, 0..) |*out, c, x| {
                const l = brightness(c);
                const surround = (above[x] + below[x] + light[x -| 1] + light[@min(x + 1, light.len - 1)]) * grey(0.25);
                const local = brightness(surround);
                const spread = l - @reduce(.Min, c);
                const clipped = @min(1, l);
                const l2 = clipped * clipped;
                const l4 = l2 * l2;
                const l9 = l4 * l4 * clipped;
                const l12 = l4 * l4 * l4;
                const l24 = l12 * l12;
                const power = c * grey(2.2 + 7.7 * l9 + 8.7 * l24 * l24 * clipped);
                const peak = brightness(power);
                const hot = smooth((peak - 1.5) / 9);
                const neighbour = (local - l) * (1 - hot);
                const key = switch (style) {
                    .motion => l,
                    .bloom => l + 0.41 * neighbour - (0.034 + 0.25 * narrow) * spread + (1 - 0.3 * narrow) * hot * (1 - l),
                    .halation => l + (0.38 + 0.12 * wide) * neighbour + 0.48 * hot * (1 - l) -
                        (1 - wide) * band.blue * 1.5 * @max(0, c[2] - c[0]) - (0.06 + 0.17 * narrow) * spread,
                    else => unreachable,
                };
                const weight = smooth((key - band.lo) / band.width) * band.gain;
                const colour = switch (style) {
                    // Film scatter favours red light. A white core in a
                    // blue light still has a blue surround.
                    .halation => blk: {
                        const blue = smooth((surround[2] - surround[1]) / 0.065);
                        break :blk grey(peak * (1 - 0.75 * band.blue * (1 - wide) * blue));
                    },
                    // Clipped cores have lost their hue. Estimate it from
                    // the neighbouring, less exposed light at the rim.
                    .bloom => blk: {
                        const rim = (surround - grey(local)) + (c - grey(l));
                        const chroma = 5 * smooth((l - 0.52) / 0.32) / (1 + 8 * @reduce(.Max, @abs(rim)));
                        // Concentrate energy in bright cores, especially
                        // compact lights against a dark background.
                        const core = smooth((peak - 1.5) / 3) * (1 - @min(1, local)) * (1 - wide) * (1 - narrow);
                        break :blk @max(grey(0), power + grey(peak * chroma) * rim) * grey(1 + 1.4 * core);
                    },
                    .motion => power,
                    else => unreachable,
                };
                out.* = colour * grey(weight);
            }
        }
    }
};

const Reduce = struct {
    src: Grid,
    dst: Grid,

    // Centred binomial reduction, clamped at the photograph boundary.
    fn pair(row: []const RGB, x: usize) RGB {
        const last = row.len - 1;
        return (row[x -| 1] + row[@min(last, x + 2)] + grey(3) * (row[x] + row[@min(last, x + 1)])) * grey(0.125);
    }

    fn build(r: Reduce, first: usize, end: usize) void {
        for (first..end) |y| {
            const a = r.src.row(2 * y -| 1);
            const b = r.src.row(2 * y);
            const c = r.src.row(@min(2 * y + 1, r.src.h - 1));
            const e = r.src.row(@min(2 * y + 2, r.src.h - 1));
            for (r.dst.row(y), 0..) |*v, x| {
                v.* = (pair(a, 2 * x) + pair(e, 2 * x) + grey(3) * (pair(b, 2 * x) + pair(c, 2 * x))) * grey(0.125);
            }
        }
    }
};

// The chain is lazy and shared across spreads, tints and directions
// selecting the same source. The source mask must precede convolution.
const Pyramid = struct {
    levels: [16]Grid = undefined,
    count: usize = 1,

    fn add(p: *Pyramid, arena: Allocator, base: Grid) !void {
        const next = try Grid.init(arena, (base.w + 1) / 2, (base.h + 1) / 2);
        run(Reduce{ .src = base, .dst = next }, next.h, Reduce.build);
        p.levels[p.count] = next;
        p.count += 1;
    }

    fn mix(p: *Pyramid, arena: Allocator, g: Glow, scale: f32) !Grid {
        const weights, const last = g.weights(scale);
        while (p.count <= last) try p.add(arena, p.levels[p.count - 1]);
        var previous: ?Grid = null;
        for (0..last + 1) |i| {
            const j = last - i;
            const src = p.levels[j];
            const dst = try Grid.init(arena, src.w, src.h);
            run(Expand{ .src = src, .dst = dst, .lower = previous, .weight = weights[j] }, dst.h, Expand.build);
            previous = dst;
        }
        return previous.?;
    }
};

const Expand = struct {
    src: Grid,
    dst: Grid,
    lower: ?Grid,
    weight: f32,
    fn build(e: Expand, first: usize, end: usize) void {
        for (first..end) |j| {
            const out = e.dst.row(j);
            const src = e.src.row(j);
            if (e.lower) |low| {
                const y = Axis.at(j, 2, low.h);
                for (out, src, 0..) |*v, c, i| v.* = c * grey(e.weight) + low.sample(Axis.at(i, 2, low.w), y);
            } else for (out, src) |*v, c| {
                v.* = c * grey(e.weight);
            }
        }
    }
};

// Shear once onto lines parallel to the requested angle. Recursing in
// these coordinates avoids repeated interpolation across a narrow trail.
const Trail = struct {
    grid: Grid,
    lines: Grid,
    vertical: bool,
    slope: f32,
    decay: f32,
    backwards: bool,
    both: bool,

    fn offset(t: Trail, x: usize) f32 {
        return if (t.slope < 0) -t.slope * float(x) else t.slope * float(t.lines.w - 1 - x);
    }

    fn pixel(t: Trail, x: usize, y: usize) *RGB {
        return if (t.vertical) &t.grid.row(x)[y] else &t.grid.row(y)[x];
    }

    fn filter(t: Trail, first: usize, end: usize) void {
        const height = if (t.vertical) t.grid.w else t.grid.h;
        for (first..end) |j| {
            const row = t.lines.row(j);
            for (row, 0..) |*v, x| {
                const pos = float(j) - t.offset(x);
                const y: usize = @intFromFloat(@max(0, pos));
                const f = pos - @floor(pos);
                const a = if (pos >= 0 and y < height) t.pixel(x, y).* else grey(0);
                const b = if (pos < 0) (if (pos >= -1) t.pixel(x, 0).* else grey(0)) else if (y + 1 < height) t.pixel(x, y + 1).* else grey(0);
                v.* = a + (b - a) * grey(f);
            }
            var sum = grey(0);
            if (t.both) {
                for (0..row.len) |k| {
                    const x = row.len - 1 - k;
                    const v = row[x];
                    row[x] = sum;
                    sum = v + sum * grey(t.decay);
                }
                // Recover the source from successive reverse sums.
                var forward = grey(0);
                for (row) |*v| {
                    const next = v.*;
                    forward = sum + grey(t.decay) * (forward - next);
                    v.* = (forward + sum) * grey(1 - t.decay);
                    sum = next;
                }
            } else for (0..row.len) |k| {
                const x = if (t.backwards) row.len - 1 - k else k;
                sum = row[x] + grey(t.decay) * sum;
                row[x] = sum * grey(1 - t.decay);
            }
        }
    }

    fn restore(t: Trail, first: usize, end: usize) void {
        for (first..end) |j| {
            for (t.grid.row(j), 0..) |*v, i| {
                const x = if (t.vertical) j else i;
                const pos = float(if (t.vertical) i else j) + t.offset(x);
                const y: usize = @intFromFloat(pos);
                const a = t.lines.row(y)[x];
                const b = t.lines.row(y + 1)[x];
                v.* = a + grey(pos - @floor(pos)) * (b - a);
            }
        }
    }

    fn apply(arena: Allocator, grid: Grid, g: Glow, scale: f32) !void {
        const path = g.path(grid.w, grid.h, scale);
        const lines = try Grid.init(arena, path.width, path.lines);
        const t = Trail{ .grid = grid, .lines = lines, .vertical = path.vertical, .slope = path.slope, .decay = path.decay, .both = g.style == .streak, .backwards = path.backwards };
        run(t, lines.h, filter);
        run(t, grid.h, restore);
    }
};

// Fit to the 25/50/100 step exposures. Express the shoulder as a
// positive increment so zero scattered light preserves even deep blacks.
// The square root resolves the toe without quantising the long tail.
fn scatter(c: RGB, light: RGB, radial: f32) RGB {
    const z = @max(grey(0), @min(light, grey(3.34)));
    const root = @sqrt(c);
    const toe = root * (grey(0.9) + root * (grey(2.62) + grey(3) * c));
    const rise = @sqrt(toe + z * (grey(1.28) - grey(2.05) * c));
    const headroom = grey(1) + c * (grey(0.90) * c - grey(1.86));
    const roll = grey(0.74) - grey(0.32) * c - grey(0.03) * root;
    const scale = grey(1) + z * (roll + z * (grey(0.32) - grey(0.52) * c));
    const high = @min(grey(1), @max(grey(0), (c - grey(0.64)) * grey(5)));
    const change = z * rise * headroom / scale * (grey(1) + grey(0.82 * radial) * high * high * (grey(3) - grey(2) * high));
    // A hard clip makes an arc where the brightest channel reaches
    // white on a smooth sky. Roll off the last quarter of the room.
    const room = grey(1) - c;
    const knee = grey(0.25 * radial) * room;
    const excess = @max(grey(0), change - (room - knee));
    return @min(grey(1), c + @min(change, room - knee) + excess * (knee / (knee + excess + grey(1e-8))));
}

const Layer = struct { glow: Glow, field: Grid, band: Glow.Band };

// Collapse added light at the reduced resolution. This leaves just one
// bilinear sample and one highlight shoulder per full-size pixel.
const Sum = struct {
    layer: Layer,
    previous: ?Grid,
    source: Grid,
    crossing: f32,

    fn add(s: Sum, first: usize, end: usize) void {
        const grid = s.layer.field;
        const tint = s.layer.glow.tint() * grey(s.layer.glow.amount * 0.01);
        const from = first * grid.w;
        const to = end * grid.w;
        const target = s.previous orelse grid;
        for (target.data[from..to], grid.data[from..to], s.source.data[from..to]) |*dst, v, c| {
            var light = v * tint;
            if (s.crossing > 0) light *= grey(1 - 0.75 * s.crossing * (1 - smooth(brightness(c) / 0.12)));
            dst.* = if (s.previous != null) dst.* + light else light;
        }
    }
};

// Preserve the crisp white point of directional trails. Broaden the
// shoulder continuously with the proportion of radial scatter.
// RAW Halation needs less lift in the shoulder to keep pale skies coloured.
pub fn radialShare(glows: []const Glow, raw: bool) f32 {
    var radial: f32 = 0;
    var total: f32 = 0;
    for (glows) |g| {
        if (g.style == .diffusion) continue;
        if (!g.directional()) radial += g.amount * (if (raw and g.style == .halation) @as(f32, 0.45) else 1);
        total += g.amount;
    }
    return if (total == 0) 0 else radial / total;
}

const Finish = struct {
    radial: f32,
    pic: *d.Picture,
    step: usize,
    diffuse: []const Layer,
    light: ?Grid,
    columns: []const Axis,
    height: usize,

    fn render(f: Finish, first: usize, end: usize) void {
        if (f.diffuse.len == 0) return f.combine(first, end, false, true);
        if (f.light == null) return f.combine(first, end, true, false);
        f.combine(first, end, true, true);
    }

    fn combine(f: Finish, first: usize, end: usize, comptime diffuse: bool, comptime add: bool) void {
        for (first..end) |y| {
            const v = Axis.at(y + f.pic.origin[1], f.step, f.height);
            for (f.pic.rows(y, y + 1), f.columns) |*pixel, u| {
                const original: RGB = pixel.*;
                const c = @min(grey(1), @max(grey(0), original));
                var sharp = c;
                if (diffuse) {
                    var mix = grey(0);
                    for (f.diffuse) |layer| {
                        const g = layer.glow;
                        const amount = g.amount * 0.01;
                        const field = layer.field.sample(u, v);
                        // Signed change to the sharp component, evaluated
                        // against the original even for multiple diffusions.
                        const y0 = brightness(c);
                        const mask = smooth((y0 - layer.band.lo) / layer.band.width);
                        const blur = @sqrt(field) * g.tint();
                        const contrast = (blur - grey(0.51)) * grey(2.5) * c * (grey(1) - c);
                        const soft = (blur - @sqrt(c)) * grey(0.94) * @sqrt(c) * (grey(1) - grey(0.46) * c * c * c * c);
                        // Limit subtraction against the sharp signal so
                        // admitting shadows cannot cut a black outline.
                        const shadow = smooth((y0 - 0.04) / 0.16);
                        const delta = @max(grey(0), soft) * grey(1 - shadow) + grey(shadow) * (contrast + soft);
                        const toe = 0.16 + 0.84 * smooth(y0 / 0.04);
                        const available = c + grey(0.01) + grey(0.35) * @max(grey(0), -delta);
                        // At wide Range a bright clearing also reaches the
                        // darkest gaps. A purely multiplicative lift leaves
                        // those gaps etched into the surrounding light.
                        const light = brightness(field);
                        const fill = 0.08 * layer.band.wide * smooth((light - 0.07) / 0.25) * smooth((light - y0) / 0.17);
                        const lift = @max(grey(0), blur * blur - c) * grey(fill);
                        const strength = amount * (1.07 - 0.07 * amount) * mask;
                        mix += delta * c / available * grey(strength * toe) + lift * grey(strength);
                    }
                    // Stacking several diffusions must still leave a
                    // sharp component, including at isolated bright pixels.
                    sharp = @min(grey(1), @max(c * grey(0.25), c + mix));
                }
                const output = if (add) scatter(sharp, f.light.?.sample(u, v), f.radial) else sharp;
                pixel.* = original + (output - c);
            }
        }
    }
};

pub fn dimensions(width: usize, height: usize) struct { usize, usize, usize, f32 } {
    const edge = @max(width, height);
    const step = @max(1, (edge + 256) / 512);
    const w = (width + step - 1) / step;
    const h = (height + step - 1) / step;
    const scale = float(edge) / (1536 * float(step));
    return .{ w, h, step, scale };
}

pub fn applyList(pic: *d.Picture, list: List, scratch: Allocator) !void {
    var storage: [5]Glow = undefined;
    const ordered = try list.active(&storage);
    const measuring = if (pic.guides) |g| g.phase == .scene else false;
    if (ordered.len == 0 and !measuring) return;
    var work = std.heap.ArenaAllocator.init(scratch);
    defer work.deinit();
    const arena = work.allocator();
    // Light spreads across the whole photo, whatever part of it is drawn.
    const size = pic.canvas orelse [2]usize{ pic.width, pic.height };
    const w, const h, const step, const scale = dimensions(size[0], size[1]);
    const src = Source{ .pic = pic, .step = step, .light = try Grid.init(arena, w, h) };
    if (pic.width == size[0] and pic.height == size[1]) {
        run(src, h, Source.build);
        if (measuring) {
            const kept = try pic.guides.?.storage.allocator().alloc([3]f32, w * h);
            for (kept, src.light.data) |*v, c| v.* = c;
            pic.guides.?.light_source = kept;
            if (ordered.len == 0) return;
        }
    } else {
        const kept = if (pic.guides) |g| g.light_source else &.{};
        if (kept.len != w * h) return error.InvalidPicture;
        for (src.light.data, kept) |*v, c| v.* = c;
    }
    var layers: [5]Layer = undefined;
    var pyramid = Pyramid{};
    var total: ?Grid = null;
    var diffusions: usize = 0;
    for (ordered, layers[0..ordered.len], 0..) |g, *layer, i| {
        const band = g.band(pic.camera != null);
        if (i == 0 or !g.sameSource(ordered[i - 1])) {
            pyramid.count = 1;
            if (g.style == .diffusion) {
                pyramid.levels[0] = src.light;
            } else {
                const dst = try Grid.init(arena, w, h);
                run(Gate{ .src = src, .dst = dst, .style = g.source(), .band = band }, h, Gate.build);
                pyramid.levels[0] = dst;
            }
        }
        const field = try pyramid.mix(arena, g, scale);
        if (g.directional()) try Trail.apply(arena, field, g, scale);
        layer.* = .{ .glow = g, .field = field, .band = band };
        if (g.style == .diffusion) {
            diffusions += 1;
        } else {
            run(Sum{ .layer = layer.*, .previous = total, .source = src.light, .crossing = g.crossing(ordered) }, h, Sum.add);
            if (total == null) total = field;
        }
    }
    const columns = try arena.alloc(Axis, pic.width);
    for (columns, 0..) |*x, i| x.* = Axis.at(i + pic.origin[0], step, w);
    run(Finish{
        .radial = radialShare(ordered, pic.camera != null),
        .pic = pic,
        .step = step,
        .columns = columns,
        .height = h,
        .light = total,
        .diffuse = layers[0..diffusions],
    }, pic.height, Finish.render);
}

pub fn apply(pic: *d.Picture, s: d.Settings, scratch: Allocator) !void {
    try applyList(pic, s.glow, scratch);
}

test "a list takes one glow of each style" {
    var list = List{};
    for ([_]u32{ 3, 1, 3, 0, 4, 1, 2, 9 }, [_]u32{ 1, 2, 2, 3, 4, 4, 5, 5 }) |style, count| {
        const shown = sg_glow_edit(&list, 3, @backingInt(Command.add), style);
        try std.testing.expectEqual(count, list.count);
        try std.testing.expect(shown == 3 or shown == style);
    }
    list.entries[0].amount = 70;
    try std.testing.expectEqual(0, sg_glow_edit(&list, 0, @backingInt(Command.remove), 1));
    try std.testing.expectEqual(null, slot(&list, 1));
    try std.testing.expectEqual(1, sg_glow_edit(&list, 0, @backingInt(Command.add), 1));
    try std.testing.expectEqual(5, list.count);
    try std.testing.expectEqual(70, list.entries[slot(&list, 3).?].amount);
}

test "overlapping glows read the same lamp and share a single shoulder" {
    const w = 193;
    const h = 127;
    var lamp: [w * h][3]f32 = @splat(@splat(0));
    for (60..67) |y| @memset(lamp[y * w + 93 .. y * w + 100], @splat(1));
    const glows = [_]Glow{
        .{ .style = .motion, .direction = 45, .amount = 35 },
        .{ .style = .bloom, .amount = 20 },
        .{ .style = .streak, .amount = 15, .direction = -70 },
        .{ .style = .bloom, .amount = 25 },
        .{ .style = .diffusion, .amount = 25 },
    };
    var reversed = glows;
    std.mem.reverse(Glow, &reversed);
    var merged = glows;
    merged[1].amount += merged[3].amount;
    merged[3].amount = 0;
    var a = lamp;
    var b = lamp;
    var c = lamp;
    for ([_]*[w * h][3]f32{ &a, &b, &c }, [_][5]Glow{ glows, reversed, merged }) |data, list| {
        var picture = d.Picture{ .pixels = @ptrCast(data), .width = w, .height = h, .full_long_edge = w };
        try apply(&picture, .{ .glow = .{ .count = 5, .entries = list } }, std.testing.allocator);
    }
    try std.testing.expectEqualSlices([3]f32, &a, &b);
    for (a, c) |v, other| {
        try std.testing.expectApproxEqAbs(v[0], other[0], 0.00001);
        try std.testing.expectEqual(v[0], v[1]);
        try std.testing.expectEqual(v[1], v[2]);
    }
    try std.testing.expect(a[74 * w + 107][0] > a[52 * w + 85][0] + 0.05);
}

test "crossed Streaks keep a shadow between four lamps clearer than parallel rays" {
    const w = 193;
    var source: [w * w][3]f32 = @splat(@splat(0.01));
    for (&source, 0..) |*v, i| {
        const x = @abs(float(i % w) - 96);
        const y = @abs(float(i / w) - 96);
        if (@min(x, y) < 4 and @abs(@max(x, y) - 18) < 4) v.* = @splat(0.92);
    }
    var samples: [3]f32 = undefined;
    for (&samples, [_]f32{ 0, 90, 180 }) |*value, direction| {
        var row = source;
        var pic = d.Picture{ .pixels = @ptrCast(&row), .width = w, .height = w, .full_long_edge = w };
        var list = List{ .count = 2 };
        list.entries[0] = .{ .style = .streak, .amount = 12 };
        list.entries[1] = .{ .style = .streak, .amount = 12, .direction = direction };
        try applyList(&pic, list, std.testing.allocator);
        value.* = row[w * w / 2][0];
    }
    try std.testing.expect(samples[1] > 0.01 and samples[1] < samples[0]);
    try std.testing.expectApproxEqAbs(samples[0], samples[2], 0.0001);
}

test "a profiled lamp diffuses into midtones without the glare of a finished white patch" {
    const width = 512;
    var lamp: [width][3]f32 = @splat(@splat(0.15));
    @memset(lamp[240..272], @splat(0.94));
    for ([_]Style{ .diffusion, .bloom, .halation, .motion, .streak }) |style| {
        var list = List{ .count = 1 };
        list.entries[0] = .{ .style = style, .amount = 25 };
        var lifts: [2]f32 = undefined;
        for (&lifts, [_]bool{ false, true }) |*lift, raw| {
            var row = lamp;
            var pic = d.Picture{ .pixels = @ptrCast(&row), .width = width, .height = 1, .full_long_edge = width, .camera = if (raw) .{ .meter = .{} } else null };
            try applyList(&pic, list, std.testing.allocator);
            lift.* = row[275][0] - lamp[275][0];
            try std.testing.expect(lift.* > 0);
        }
        const finished, const camera = lifts;
        try std.testing.expect(if (style == .diffusion) camera > finished else camera < finished);
    }
}

test "scatter on a step follows the uncropped image at two sizes" {
    for ([_]Style{ .diffusion, .bloom, .halation, .motion, .streak }) |style| {
        var measurements: [2]RGB = undefined;
        for ([_]usize{ 384, 768 }, &measurements) |w, *value| {
            var row: [768][3]f32 = @splat(@splat(0.14));
            @memset(row[w / 2 .. w], @splat(1));
            var p = d.Picture{ .pixels = @ptrCast(row[0..w]), .width = w, .height = 1, .full_long_edge = 768 };
            var list = List{ .count = 1 };
            list.entries[0] = .{ .style = style, .direction = 180, .amount = 50 };
            try applyList(&p, list, std.testing.allocator);
            const i = w / 2 - w / 96;
            value.* = (@as(RGB, row[i]) + @as(RGB, row[i - 1])) * grey(0.5);
            if (style == .halation) try std.testing.expect(value[0] > value[1] and value[1] > value[2]);
            if (style != .diffusion) {
                try std.testing.expect(value[0] > 0.16);
                for (row[0..w]) |v| try std.testing.expect(v[0] >= 0.14);
            }
        }
        try std.testing.expectApproxEqAbs(measurements[0][0], measurements[1][0], 0.06);
    }
}

test "Glow does not punch holes in shadow detail at slider limits" {
    const w = 195;
    const h = 91;
    var source: [w * h][3]f32 = undefined;
    // Dark, textured ramp. Single light flecks alternate with a
    // gradually brightening background around a white lamp.
    for (&source, 0..) |*pixel, i| {
        const x = i % w;
        const y = i / w;
        const ramp = 0.005 + 0.20 * float(x) / w;
        const fleck: f32 = if (x % 7 == 3 and y % 5 == 2) 0.12 else 0;
        const level = if (x > 152 and x < 177 and y > 32 and y < 57) 1 else ramp + fleck;
        pixel.* = @splat(level);
    }
    for ([_]Style{ .diffusion, .bloom, .halation, .motion, .streak }) |style| {
        inline for (.{ "amount", "range", "spread", "warmth", "direction", "softness" }, .{ 0, 0, 0, -100, -180, 0 }, .{ 100, 100, 100, 100, 180, 100 }) |key, lo, hi| {
            for ([_]f32{ lo, hi }) |value| {
                var g = Glow{ .style = style, .amount = 100 };
                @field(g, key) = value;
                var pixels = source;
                var pic = d.Picture{ .pixels = @ptrCast(&pixels), .width = w, .height = h, .full_long_edge = w };
                var list = List{ .count = 1 };
                list.entries[0] = g;
                try applyList(&pic, list, std.testing.allocator);
                for (1..h - 1) |y| {
                    for (1..w - 1) |x| {
                        const i = y * w + x;
                        const before = brightness(source[i]);
                        const after = brightness(pixels[i]);
                        if (before <= 0.04) try std.testing.expect(after >= before - 1e-6);
                        var low: f32 = 1;
                        var prior: f32 = 1;
                        for ([_]usize{ i - 1, i + 1, i - w, i + w }) |j| {
                            low = @min(low, brightness(pixels[j]));
                            prior = @min(prior, brightness(source[j]));
                        }
                        if (before >= prior) try std.testing.expect(after >= 0.5 * low);
                    }
                }
            }
        }
    }
}

test "small lamps scatter equally after linear preview reduction" {
    // A white site in each 2x2 block reduces to quarter grey. Compare
    // the light reaching the black strip beside the lamps, before crop.
    var list = List{ .count = 1 };
    list.entries[0].amount = 100;
    for ([_]f32{ 0.25, 0.5 }) |level| {
        var light: [2]f32 = undefined;
        for ([_]usize{ 4096, 2048 }, &light) |w, *value| {
            const h = w / 256;
            const pixels = try std.testing.allocator.alloc([3]f32, w * h);
            defer std.testing.allocator.free(pixels);
            @memset(pixels, @splat(0));
            for (0..h) |y| for (w / 2..w * 5 / 8) |x| {
                pixels[y * w + x] = @splat(if (w == 2048) level else if ((level == 0.5 or y % 2 == 0) and x % 2 == 0) 1 else 0);
            };
            var pic = d.Picture{ .pixels = @ptrCast(pixels), .width = w, .height = h, .full_long_edge = 4096 };
            try applyList(&pic, list, std.testing.allocator);
            value.* = pixels[w / 2 - w / 256][0];
        }
        if (level == 0.5) try std.testing.expect(light[0] > 0.002);
        try std.testing.expectApproxEqAbs(light[0], light[1], 0.002);
    }
}

test "a section glows as it does in the whole photo" {
    const w = 1100;
    const h = 700;
    const pixels = try std.testing.allocator.alloc([3]f32, w * h);
    defer std.testing.allocator.free(pixels);
    for (pixels, 0..) |*v, i| v.* = if (i % w > 640 and i % w < 700 and i / w > 300 and i / w < 340) @splat(1) else @splat(0.08);
    var list = List{ .count = 3 };
    list.entries[0].amount = 60;
    list.entries[1] = .{ .style = .diffusion, .amount = 40 };
    list.entries[2] = .{ .style = .motion, .amount = 30, .direction = 30 };
    const memory = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(memory);
    var guides = @import("guides.zig").Guides{ .storage = .init(memory) };
    const box = [4]usize{ 610, 270, 137, 91 };
    var tile: [box[2] * box[3]][3]f32 = undefined;
    for (0..box[3]) |y| @memcpy(tile[y * box[2] ..][0..box[2]], pixels[(y + box[1]) * w + box[0] ..][0..box[2]]);
    var whole = d.Picture{ .pixels = @ptrCast(pixels), .width = w, .height = h, .full_long_edge = w, .guides = &guides };
    try applyList(&whole, list, std.testing.allocator);
    guides.phase = .drag;
    var part = d.Picture{ .pixels = @ptrCast(&tile), .width = box[2], .height = box[3], .full_long_edge = w, .canvas = .{ w, h }, .origin = .{ box[0], box[1] }, .guides = &guides };
    try applyList(&part, list, std.testing.allocator);
    for (0..box[3]) |y| try std.testing.expectEqualSlices([3]f32, pixels[(y + box[1]) * w + box[0] ..][0..box[2]], tile[y * box[2] ..][0..box[2]]);
}
