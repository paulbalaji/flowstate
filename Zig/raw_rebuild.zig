//! Rebuild clipped colours on the mosaic from the two colours beside them.
//! Ported from darktable src/iop/hlreconstruct/opposed.c a798d5faad8ac0771f897b8953fe8514c16eb0f3
//! Copyright (C) 2022-2026 darktable developers.
//! SPDX-License-Identifier: GPL-3.0-or-later
//! Developed by garagecoder and Iain of G'MIC with jenshannoschwalm of darktable.
//! The mark at 98.7% of white is theirs too, from src/iop/highlights.c.
//!
//! Changed for flowstate. Written in Zig, in tiles that skip every part of
//! a photo without a clipped site. Bayer only. White balance is As Shot.
//! Where all three colours clip, they meet at one level, so white stays
//! white. Light ends at four times sensor white, the most a frame holds.
const std = @import("std");
const strips = @import("develop.zig").strips;
const Mosaic = @import("mosaic.zig").Mosaic;
const rebuilt = @import("rebuilt_area.zig");
const Sample = @import("sample.zig").Sample;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;

const side = 48;
/// Clipped sites are recorded in blocks of three by three.
const block = 3;
const clip = 0.987;
/// A clipped sample can sit a little lower beside others. Sony's lossy files
/// keep seven bits of the distance to the darkest of sixteen samples, which
/// loses up to 3%, and noise reaches below the mark where a sensor clips softly.
const nearly = 0.96;
const scale = Scale.rebuilt;

/// Samples from `cut` on are clipped. Those from `near` on have an entry in
/// the list of new light. One below `cut` gains light only beside a clipped
/// one of its colour. Cleaning asks here which samples it leaves alone.
pub const Marks = struct {
    cut: u16,
    near: u16,

    pub fn of(black: u16, stop: u16) Marks {
        return .{ .cut = share(black, stop, clip), .near = share(black, stop, nearly) };
    }

    fn share(black: u16, stop: u16, part: f32) u16 {
        return black + @as(u16, @intFromFloat(@ceil(part * @as(f32, @floatFromInt(stop - black)))));
    }

    /// Whether a site gives no more than a lower limit of its light.
    pub fn full(self: Marks, samples: []const u16, width: usize, height: usize, x: usize, y: usize) bool {
        const v = samples[y * width + x];
        if (v >= self.cut or v < self.near) return v >= self.cut;
        // The four nearest of the same colour. Green has them on the diagonals.
        const green = (x + y) % 2 == 1;
        const steps: [4][2]i8 = if (green) .{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } } else .{ .{ 0, -2 }, .{ -2, 0 }, .{ 2, 0 }, .{ 0, 2 } };
        for (steps) |step| {
            const u = @as(isize, @intCast(x)) + step[0];
            const w = @as(isize, @intCast(y)) + step[1];
            if (u < 0 or w < 0 or u >= width or w >= height) continue;
            if (samples[@as(usize, @intCast(w)) * width + @as(usize, @intCast(u))] >= self.cut) return true;
        }
        return false;
    }
};

/// What the untouched samples say.
const Plan = struct {
    mosaic: Mosaic,
    marks: Marks,
    cols: usize,
    rows: usize,
    marked: []bool,
    /// Where the new light of each tile starts in a list of all of it.
    first: []usize,
    /// What the estimate misses beside clipped areas, for each colour.
    offset: [3]f32 = @splat(0),

    /// Null for a photo without a clipped site.
    pub fn find(allocator: std.mem.Allocator, m: Mosaic) !?Plan {
        if (m.width < side or m.height < side or m.stop <= m.black) return null;
        const cols = (m.width + side - 1) / side;
        const rows = (m.height + side - 1) / side;
        var plan = Plan{
            .mosaic = m,
            .marks = .of(m.black, m.stop),
            .cols = cols,
            .rows = rows,
            .marked = try allocator.alloc(bool, cols * rows),
            .first = &.{},
        };
        errdefer plan.deinit(allocator);
        plan.first = try allocator.alloc(usize, cols * rows + 1);
        // One bit for each colour.
        const blocks = try allocator.alloc(u8, (m.width / block) * (m.height / block));
        defer allocator.free(blocks);
        const sums = try allocator.alloc(Sum, rows);
        defer allocator.free(sums);
        const job = Search{ .plan = &plan, .blocks = blocks, .sums = sums };
        strips(&job, rows, rows, Search.mark);
        // A tile without a clipped site can still end beside one.
        const clipped = try allocator.dupe(bool, plan.marked);
        defer allocator.free(clipped);
        var count: usize = 0;
        for (plan.first[0 .. cols * rows], plan.marked, 0..) |*n, *hit, i| {
            hit.* = n.* != 0 and adjoins(clipped, cols, i % cols, i / cols);
            const sites = if (hit.*) n.* else 0;
            n.* = count;
            count += sites;
        }
        plan.first[cols * rows] = count;
        if (count == 0) {
            plan.deinit(allocator);
            return null;
        }
        strips(&job, rows, rows, Search.compare);
        // In a fixed order, so the number of cores never shows.
        var total = Sum{};
        for (sums) |s| for (0..3) |c| {
            total.miss[c] += s.miss[c];
            total.sites[c] += s.sites[c];
        };
        for (&plan.offset, total.miss, total.sites) |*o, miss, n| {
            if (n > 100) o.* = @floatCast(miss / @as(f64, @floatFromInt(n)));
        }
        return plan;
    }

    pub fn deinit(self: Plan, allocator: std.mem.Allocator) void {
        allocator.free(self.marked);
        allocator.free(self.first);
    }

    /// The light of every site from `near` on, one after the other. Marks the
    /// cells of those that gained light.
    pub fn estimate(self: *const Plan, allocator: std.mem.Allocator, sites: *rebuilt.Sites) ![]Sample {
        const light = try allocator.alloc(Sample, self.first[self.first.len - 1]);
        strips(&Estimate{ .plan = self, .light = light, .sites = sites }, self.rows, self.rows, Estimate.run);
        return light;
    }

    /// Write that light over the samples and bend all of them.
    pub fn store(self: *const Plan, light: []const Sample, samples: []u16) void {
        strips(&Store{ .plan = self, .light = light, .samples = samples }, self.rows, self.rows, Store.run);
    }
};

/// Rebuild the samples in place. Returns the scale they have now. A photo
/// where no site gained light keeps its samples and its plain scale. `area`
/// says where in the photo the others are. Cleaning comes after the search
/// and leaves alone whatever decides on new light, so both frames of a photo
/// get the same.
pub fn rebuild(allocator: std.mem.Allocator, m: Mosaic, samples: []u16, area: *rebuilt.Area, cleaning: ?*@import("clean.zig").Request) !Scale {
    const found = try Plan.find(allocator, m);
    defer if (found) |plan| plan.deinit(allocator);
    if (cleaning) |request| try request.run(allocator, m, samples);
    const plan = found orelse return .{};
    const sites = try allocator.create(rebuilt.Sites);
    defer allocator.destroy(sites);
    @memset(sites, false);
    const light = try plan.estimate(allocator, sites);
    defer allocator.free(light);
    if (std.mem.max(u16, bare(light)) <= scale.close(m.stop).stored) return .{};
    plan.store(light, samples);
    area.around(sites);
    return scale;
}

const Sum = struct {
    miss: [3]f64 = @splat(0),
    sites: [3]u32 = @splat(0),
};

/// The pixels of one tile.
const Tile = struct {
    x0: usize,
    x1: usize,
    y0: usize,
    y1: usize,

    fn init(m: Mosaic, x: usize, y: usize) Tile {
        return .{ .x0 = x * side, .x1 = @min(m.width, (x + 1) * side), .y0 = y * side, .y1 = @min(m.height, (y + 1) * side) };
    }
};

/// Light with As Shot applied, one where green stops.
const Balance = struct {
    m: Mosaic,
    gain: [3]f32,

    fn init(m: Mosaic) Balance {
        var gain: [3]f32 = undefined;
        for (&gain, m.neutral) |*g, n| g.* = @floatCast(1 / (n * @as(f64, @floatFromInt(m.stop - m.black))));
        return .{ .m = m, .gain = gain };
    }

    /// The mean of each colour in the 3x3 sites around one.
    fn means(self: Balance, x: usize, y: usize) [3]f32 {
        var sum: [3]u32 = @splat(0);
        var count: [3]u32 = @splat(0);
        for (y -| 1..@min(y + 2, self.m.height)) |v| {
            for (x -| 1..@min(x + 2, self.m.width)) |u| {
                const c = u % 2 + v % 2;
                sum[c] += self.m.samples[v * self.m.width + u] -| self.m.black;
                count[c] += 1;
            }
        }
        var out: [3]f32 = undefined;
        for (&out, sum, count, self.gain) |*o, s, n, g|
            o.* = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(n)) * g;
        return out;
    }
};

inline fn cube(v: f32) f32 {
    return v * v * v;
}

/// The two other colours stand in for this one.
inline fn opposed(means: [3]f32, c: usize) f32 {
    return cube(0.5 * (std.math.cbrt(means[(c + 1) % 3]) + std.math.cbrt(means[(c + 2) % 3])));
}

const Search = struct {
    plan: *Plan,
    blocks: []u8,
    sums: []Sum,

    fn mark(self: *const Search, start: usize, end: usize) void {
        const p = self.plan;
        const m = p.mosaic;
        const cols = m.width / block;
        const rows = m.height / block;
        for (start..end) |row| {
            const top = @min(rows, row * side / block);
            @memset(self.blocks[top * cols .. @min(rows, (row + 1) * side / block) * cols], 0);
            for (0..p.cols) |col| {
                const t = Tile.init(m, col, row);
                var brightest: u16 = 0;
                for (t.y0..t.y1) |y| brightest = @max(brightest, std.mem.max(u16, m.samples[y * m.width ..][t.x0..t.x1]));
                const i = row * p.cols + col;
                p.marked[i] = brightest >= p.marks.cut;
                p.first[i] = 0;
                if (brightest < p.marks.near) continue;
                for (t.y0..t.y1) |y| for (m.samples[y * m.width ..][t.x0..t.x1], t.x0..) |v, x| {
                    if (v < p.marks.near) continue;
                    p.first[i] += 1;
                    if (v < p.marks.cut) continue;
                    if (y / block < rows and x / block < cols)
                        self.blocks[y / block * cols + x / block] |= @as(u8, 1) << @intCast(x % 2 + y % 2);
                };
            }
        }
    }

    /// The colours that clip in or near a block, up to three blocks away.
    fn near(self: *const Search, x: usize, y: usize) u8 {
        const m = self.plan.mosaic;
        const cols = m.width / block;
        const rows = m.height / block;
        if (x < 3 or y < 3 or x + 3 >= cols or y + 3 >= rows) return self.blocks[y * cols + x];
        var found: u8 = 0;
        for ([_]usize{ 2, 3, 3, 3, 3, 3, 2 }, 0..) |reach, j| {
            for (self.blocks[(y + j - 3) * cols + x - reach ..][0 .. 2 * reach + 1]) |b| found |= b;
        }
        return found;
    }

    /// Beside a clipped area the truth is known. Compare it with the estimate.
    fn compare(self: *const Search, start: usize, end: usize) void {
        const p = self.plan;
        const m = p.mosaic;
        const cols = m.width / block;
        const rows = m.height / block;
        const light = Balance.init(m);
        const least: u16 = m.black + @as(u16, @intFromFloat(0.2 * clip * @as(f32, @floatFromInt(m.stop - m.black))));
        for (start..end) |row| {
            var sum = Sum{};
            for (0..p.cols) |col| {
                if (!adjoins(p.marked, p.cols, col, row)) continue;
                const t = Tile.init(m, col, row);
                var by = t.y0 / block;
                while (by * block < t.y1) : (by += 1) {
                    var bx = t.x0 / block;
                    while (bx * block < t.x1) : (bx += 1) {
                        // The last sites belong to the last whole block.
                        const found = self.near(@min(bx, cols - 1), @min(by, rows - 1));
                        if (found == 0) continue;
                        for (by * block..@min(t.y1, (by + 1) * block)) |y| for (bx * block..@min(t.x1, (bx + 1) * block)) |x| {
                            const c = x % 2 + y % 2;
                            const v = m.samples[y * m.width + x];
                            if (found >> @intCast(c) & 1 == 0 or v <= least or v >= p.marks.cut) continue;
                            sum.miss[c] += @as(f32, @floatFromInt(v - m.black)) * light.gain[c] - opposed(light.means(x, y), c);
                            sum.sites[c] += 1;
                        };
                    }
                }
            }
            self.sums[row] = sum;
        }
    }
};

/// Whether this tile or one of the eight around it is marked.
fn adjoins(marked: []const bool, cols: usize, col: usize, row: usize) bool {
    for (row -| 1..@min(row + 2, marked.len / cols)) |y| {
        for (marked[y * cols ..][col -| 1..@min(col + 2, cols)]) |hit| if (hit) return true;
    }
    return false;
}

const Estimate = struct {
    plan: *const Plan,
    light: []Sample,
    sites: *rebuilt.Sites,

    fn run(self: *const Estimate, start: usize, end: usize) void {
        const p = self.plan;
        const m = p.mosaic;
        const balance = Balance.init(m);
        const span: f32 = @floatFromInt(m.stop - m.black);
        const headroom = @as(f32, @floatFromInt(scale.headroom() * (m.white - m.black))) / span;
        const strongest: f32 = @floatCast(@max(m.neutral[0], m.neutral[1], m.neutral[2]));
        const weakest: f32 = @floatCast(@min(m.neutral[0], m.neutral[1], m.neutral[2]));
        // One level for all three, where the weakest colour stops,
        // but never more than every colour can hold.
        const most = @min(1 / weakest, headroom / strongest);
        // Less than a thirty-second more is no colour to keep.
        const gained = scale.close(@as(u32, m.stop) + (m.stop - m.black) / 32).stored;
        for (start..end) |row| for (0..p.cols) |col| {
            const i = row * p.cols + col;
            if (!p.marked[i]) continue;
            var next = p.first[i];
            const t = Tile.init(m, col, row);
            for (t.y0..t.y1) |y| for (m.samples[y * m.width ..][t.x0..t.x1], t.x0..) |sample, x| {
                if (sample < p.marks.near) continue;
                defer next += 1;
                if (!p.marks.full(m.samples, m.width, m.height, x, y)) {
                    self.light[next] = scale.close(sample);
                    continue;
                }
                const c = x % 2 + y % 2;
                const means = balance.means(x, y);
                const own = @as(f32, @floatFromInt(sample -| m.black)) * balance.gain[c];
                var least: f32 = 1;
                for (means, m.neutral) |mean, n| least = @min(least, mean * @as(f32, @floatCast(n)));
                // On the way there the last colour says how bright it is.
                const core = @min(most, @max(own, most * least));
                const way = std.math.clamp(4 * least - 3, 0, 1);
                const guess = if (way < 1) @max(own, opposed(means, c) + p.offset[c]) else core;
                const v = guess + way * (core - guess);
                const light = v * span * @as(f32, @floatCast(m.neutral[c]));
                self.light[next] = scale.close(m.black + @as(u32, @intFromFloat(@round(std.math.clamp(light, 0, headroom * span)))));
                if (self.light[next].stored <= gained) continue;
                // Tiles in two rows can share a cell.
                @atomicStore(bool, &self.sites[y * rebuilt.side / m.height * rebuilt.side + x * rebuilt.side / m.width], true, .monotonic);
            };
            // Cleaning may have taken some below `near`, but none above it.
            @memset(self.light[next..p.first[i + 1]], .{ .stored = 0 });
        };
    }
};

const Store = struct {
    plan: *const Plan,
    light: []const Sample,
    samples: []u16,

    fn run(self: *const Store, start: usize, end: usize) void {
        const p = self.plan;
        const m = p.mosaic;
        for (start..end) |row| for (0..p.cols) |col| {
            const i = row * p.cols + col;
            const t = Tile.init(m, col, row);
            var next = p.first[i];
            for (t.y0..t.y1) |y| {
                const samples = self.samples[y * m.width ..][t.x0..t.x1];
                if (p.marked[i]) {
                    for (samples) |*v| if (v.* >= p.marks.near) {
                        v.* = self.light[next].stored;
                        next += 1;
                    } else {
                        v.* = scale.close(v.*).stored;
                    };
                } else if (m.white > scale.knee) {
                    for (samples) |*v| v.* = scale.close(v.*).stored;
                }
            }
        };
    }
};

const testing = std.testing;
const test_width = 210;
const test_height = 200;
const Scene = [test_width * test_height]u16;
var lamp_area: rebuilt.Area = .{};

// A lamp on a wall that is a little warmer than white, up to `peak` times
// sensor white in green. Capped it is what the sensor would give.
fn lamp(neutral: [3]f64, peak: f64, capped: bool) Scene {
    var raw: Scene = undefined;
    for (&raw, 0..) |*v, i| {
        const x = i % test_width;
        const y = i / test_width;
        const dx = (@as(f64, @floatFromInt(x)) - 100) / 40;
        const dy = (@as(f64, @floatFromInt(y)) - 90) / 40;
        const wall = [3]f64{ 1.1, 1, 0.9 };
        const c = x % 2 + y % 2;
        const light = (0.1 + peak * @exp(-dx * dx - dy * dy)) * wall[c] * neutral[c];
        v.* = 512 + @as(u16, @intFromFloat(@round(15000 * if (capped) @min(1, light) else light)));
    }
    return raw;
}

test "clipped colours come back from the two beside them" {
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    const truth = lamp(neutral, 1.8, false);
    const capped = lamp(neutral, 1.8, true);
    var raw = capped;
    try testing.expectEqual(scale, try rebuild(testing.allocator, .of(&raw, test_width, test_height, 512, 15512, neutral), &raw, &lamp_area, null));
    var before: f64 = 0;
    var after: f64 = 0;
    var clipped: f64 = 0;
    for (truth, capped, raw) |t, c, r| {
        const light = scale.open(.{ .stored = r });
        if (c < 512 + 14400) {
            try testing.expect(@abs(@as(i64, light) - c) <= 4);
            continue;
        }
        before += @floatFromInt(@abs(@as(i64, t) - c));
        after += @floatFromInt(@abs(@as(i64, t) - light));
        clipped += 1;
    }
    try testing.expect(clipped > 1000);
    try testing.expect(after < 0.2 * before);
    // The photo knows where that is.
    try testing.expectEqual(1, lamp_area.at(90 * test_width + 100, test_width, test_height));
    for ([_]usize{ 0, test_width - 1, raw.len - 1 }) |corner| try testing.expectEqual(0, lamp_area.at(corner, test_width, test_height));
}

test "where every colour clips they meet at one level, also with a neutral no frame could hold" {
    for ([_][3]f64{ .{ 0.5, 1, 0.65 }, .{ 0.7, 1, 0.2 } }) |neutral| {
        var raw = lamp(neutral, 9, true);
        try testing.expectEqual(scale, try rebuild(testing.allocator, .of(&raw, test_width, test_height, 512, 15512, neutral), &raw, &lamp_area, null));
        var level: [3]f64 = undefined;
        for ([_]usize{ 90 * test_width + 100, 90 * test_width + 101, 91 * test_width + 101 }, 0..) |i, c|
            level[c] = @as(f64, @floatFromInt(scale.open(.{ .stored = raw[i] }) - 512)) / 15000 / neutral[c];
        try testing.expectApproxEqRel(@min(4, 1 / @min(neutral[0], neutral[2])), level[1], 0.002);
        try testing.expectApproxEqRel(level[1], level[0], 0.002);
        try testing.expectApproxEqRel(level[1], level[2], 0.002);
    }
}

test "the way into a core without colour has no step" {
    // White light that grows evenly from left to right, by 0.013 every two sites.
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    var raw: Scene = undefined;
    for (&raw, 0..) |*v, i| {
        const x = i % test_width;
        const light = (0.8 + 0.0065 * @as(f64, @floatFromInt(x))) * neutral[x % 2 + i / test_width % 2];
        v.* = 512 + @as(u16, @intFromFloat(@round(15000 * @min(1, light))));
    }
    try testing.expectEqual(scale, try rebuild(testing.allocator, .of(&raw, test_width, test_height, 512, 15512, neutral), &raw, &lamp_area, null));
    const row = raw[90 * test_width ..][0..test_width];
    var step: f64 = 0;
    for (row[0 .. test_width - 2], row[2..], 0..) |near, next, x| {
        if (x % 2 == 0) continue;
        step = @max(step, @as(f64, @floatFromInt(scale.open(.{ .stored = next }) -| scale.open(.{ .stored = near }))) / 15000);
    }
    try testing.expect(step < 0.025);
}

test "a photo without rebuilt light keeps its samples and its plain scale" {
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    var raw = lamp(neutral, 0.6, true);
    // A hot pixel in every colour, far from any light.
    for ([_]usize{ 20 * test_width + 20, 20 * test_width + 51, 51 * test_width + 31 }) |i| raw[i] = 15512;
    const same = raw;
    try testing.expectEqual(Scale{}, try rebuild(testing.allocator, .of(&raw, test_width, test_height, 512, 15512, neutral), &raw, &lamp_area, null));
    try testing.expectEqualSlices(u16, &same, &raw);
    // Too small for a tile, and nothing but white.
    var tiny: [36]u16 = @splat(15512);
    try testing.expectEqual(Scale{}, try rebuild(testing.allocator, .of(&tiny, 6, 6, 512, 15512, neutral), &tiny, &lamp_area, null));
}

test "samples stretched to the whole range make room above white" {
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    var narrow = lamp(neutral, 1.8, true);
    var wide: Scene = undefined;
    for (&wide, narrow) |*w, n| w.* = @intCast((@as(u32, n) - 512) * 65535 / 15000);
    const a = try rebuild(testing.allocator, .of(&narrow, test_width, test_height, 512, 15512, neutral), &narrow, &lamp_area, null);
    const b = try rebuild(testing.allocator, .of(&wide, test_width, test_height, 0, 65535, neutral), &wide, &lamp_area, null);
    for (narrow, wide) |n, w| {
        const light = @as(f64, @floatFromInt(a.open(.{ .stored = n }) - 512)) / 15000;
        try testing.expectApproxEqAbs(light, @as(f64, @floatFromInt(b.open(.{ .stored = w }))) / 65535, 1e-3);
    }
}

test "tiles find the same offsets as a search of the whole photo" {
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    const raw = lamp(neutral, 1.8, true);
    const m = Mosaic.of(&raw, test_width, test_height, 512, 15512, neutral);
    const plan = (try Plan.find(testing.allocator, m)).?;
    defer plan.deinit(testing.allocator);
    const light = Balance.init(m);
    var sum = Sum{};
    for (raw, 0..) |v, i| {
        const x = i % test_width;
        const y = i / test_width;
        const c = x % 2 + y % 2;
        if (v >= plan.marks.cut or v <= 512 + @as(u16, @intFromFloat(0.2 * 0.987 * 15000.0))) continue;
        // The scene keeps its lamp away from the edges.
        const beside = for (0..49) |k| {
            const dx = @as(i32, @intCast(k % 7)) - 3;
            const dy = @as(i32, @intCast(k / 7)) - 3;
            if (@abs(dx) + @abs(dy) == 6) continue;
            const bx = @as(i32, @intCast(@min(x / 3, test_width / 3 - 1))) + dx;
            const by = @as(i32, @intCast(@min(y / 3, test_height / 3 - 1))) + dy;
            if (bx < 0 or by < 0 or bx >= test_width / 3 or by >= test_height / 3) continue;
            const hit = for (0..9) |j| {
                const u = @as(usize, @intCast(3 * bx)) + j % 3;
                const w = @as(usize, @intCast(3 * by)) + j / 3;
                if (u % 2 + w % 2 == c and raw[w * test_width + u] >= plan.marks.cut) break true;
            } else false;
            if (hit) break true;
        } else false;
        if (!beside) continue;
        sum.miss[c] += @as(f32, @floatFromInt(v - 512)) * light.gain[c] - opposed(light.means(x, y), c);
        sum.sites[c] += 1;
    }
    for (plan.offset, sum.miss, sum.sites) |offset, miss, n| {
        try testing.expect(n > 100);
        try testing.expectApproxEqAbs(miss / @as(f64, @floatFromInt(n)), offset, 1e-6);
    }
}

test "cleaning changes nothing about rebuilt light, nor where it is" {
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    var truth = lamp(neutral, 1.8, true);
    // A bright area that isn't clipped. Noise takes single samples above the mark.
    for (160..test_height) |y| @memset(truth[y * test_width ..][0..60], 14700);
    var raw = truth;
    var random = std.Random.DefaultPrng.init(8);
    // Noise, and a sensor that clips softly.
    for (&raw) |*v| {
        const code = @as(f64, @floatFromInt(v.*)) + 200 * random.random().floatNorm(f64);
        const short: f64 = if (code >= 15512 and random.random().boolean()) 400 * random.random().float(f64) else 0;
        v.* = @intFromFloat(std.math.clamp(@round(code), 1, 15512) - short);
    }
    var clean = raw;
    const m = Mosaic.of(&raw, test_width, test_height, 512, 15512, neutral);
    const marks = Marks.of(512, 15512);
    var full: [raw.len]bool = undefined;
    var soft: usize = 0;
    for (&full, raw, 0..) |*f, v, i| {
        f.* = marks.full(&raw, test_width, test_height, i % test_width, i / test_width);
        soft += @intFromBool(f.* and v < marks.cut);
    }
    try testing.expect(soft > 100);
    const before = raw;
    var areas = [2]rebuilt.Area{ .{}, .{} };
    try testing.expectEqual(scale, try rebuild(testing.allocator, m, &raw, &areas[0], null));
    var request = @import("clean.zig").Request{ .body = .dng, .iso = 0, .noise = null };
    try testing.expectEqual(scale, try rebuild(testing.allocator, .of(&clean, test_width, test_height, 512, 15512, neutral), &clean, &areas[1], &request));
    try testing.expect(request.done);
    try testing.expectEqualSlices(u8, &areas[0].cells, &areas[1].cells);
    var noise = [2]f64{ 0, 0 };
    var lowered: usize = 0;
    for (full, raw, clean, before, truth) |f, a, b, v, t| {
        if (f) {
            try testing.expectEqual(a, b);
            continue;
        }
        // No light beyond white anywhere else. A bright one alone may fall.
        try testing.expect(b <= scale.close(marks.cut).stored);
        lowered += @intFromBool(v >= marks.near and b < scale.close(marks.near).stored);
        if (t < 3000) for (&noise, [2]u32{ v, scale.open(.{ .stored = b }) }) |*n, code| {
            n.* += std.math.pow(f64, @as(f64, @floatFromInt(code)) - @as(f64, @floatFromInt(t)), 2);
        };
    }
    try testing.expect(lowered > 10);
    // And it did clean.
    try testing.expect(noise[1] < 0.1 * noise[0]);
}

test "a site that misses the mark beside clipped ones of its colour gains light with them" {
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    const whole = lamp(neutral, 9, true);
    // Sixteen sites of one row, as a lossy file stores them, a single one, and
    // the first column of a tile that holds no clipped site at all.
    var raw = whole;
    for (0..16) |i| raw[90 * test_width + 91 + 2 * i] = 15512 - 470;
    raw[101 * test_width + 100] = 15512 - 250;
    const gaps = raw;
    var full = whole;
    _ = try rebuild(testing.allocator, .of(&full, test_width, test_height, 512, 15512, neutral), &full, &lamp_area, null);
    try testing.expectEqual(scale, try rebuild(testing.allocator, .of(&raw, test_width, test_height, 512, 15512, neutral), &raw, &lamp_area, null));
    for (raw, full, gaps, whole) |r, f, g, w| if (g != w)
        try testing.expectApproxEqRel(@as(f64, @floatFromInt(scale.open(.{ .stored = f }))), @as(f64, @floatFromInt(scale.open(.{ .stored = r }))), 0.03);

    // The clipped area ends with a tile. Its last sites lie just across.
    var edge: Scene = @splat(3000);
    for (0..48) |y| for (0..60) |x| {
        edge[y * test_width + x] = if (x < 48) 15512 else if (x == 48) 15200 else 14800;
    };
    edge[150 * test_width + 150] = 15200;
    try testing.expectEqual(scale, try rebuild(testing.allocator, .of(&edge, test_width, test_height, 512, 15512, neutral), &edge, &lamp_area, null));
    // Green there. Red stops last in this light and keeps its measured value.
    for (1..23) |y| try testing.expect(scale.open(.{ .stored = edge[(2 * y + 1) * test_width + 48] }) > 15512);
    // Alone it is a measurement like any other.
    try testing.expectEqual(15200, edge[150 * test_width + 150]);
}

test "where blown samples stop below white, everything that isn't blown stays as it is" {
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    const stop = 512 + 12300;
    var raw = lamp(neutral, 9, true);
    for (&raw) |*v| v.* = @min(v.*, stop);
    const before = raw;
    var m = Mosaic.of(&raw, test_width, test_height, 512, 15512, neutral);
    m.stop = stop;
    try testing.expectEqual(scale, try rebuild(testing.allocator, m, &raw, &lamp_area, null));
    var blown: usize = 0;
    for (raw, before, 0..) |r, b, i| {
        const now = scale.open(.{ .stored = r });
        if (b < 512 + 11808) {
            try testing.expectEqual(b, now);
        } else if (b == stop) {
            blown += 1;
            // White or brighter once As Shot is applied.
            const c = i % test_width % 2 + i / test_width % 2;
            const x = i % test_width;
            const y = i / test_width;
            if (@max(x, 100) - @min(x, 100) < 20 and @max(y, 90) - @min(y, 90) < 20)
                try testing.expect(@as(f64, @floatFromInt(now - 512)) > 15000 * neutral[c]);
        }
    }
    try testing.expect(blown > 1000);
}
