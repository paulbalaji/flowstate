//! Reduce square-root luminance, then reconstruct a guide from coarse to fine.
//! The original RGB supplies level zero and is only written on the final pass.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const Picture = develop.Picture;

pub const Level = struct {
    values: []f32,
    width: usize,
    height: usize,

    fn row(self: Level, y: usize) []f32 {
        return self.values[y * self.width ..][0..self.width];
    }

    fn first(self: Level, pic: *Picture, begin: usize, end: usize) void {
        for ((begin + 1) / 2..(end + 1) / 2) |y| {
            const a = pic.rows(2 * y, 2 * y + 1);
            const b = if (2 * y + 1 < pic.height) pic.rows(2 * y + 1, 2 * y + 2) else a;
            for (self.row(y), 0..) |*v, x| {
                const i = 2 * x;
                const j = @min(i + 1, pic.width - 1);
                v.* = (light(a[i]) + light(a[j]) + light(b[i]) + light(b[j])) * 0.25;
            }
        }
    }

    // Separable binomial kernel, centred between the two child pixels.
    fn across(src: []const f32, x: usize) f32 {
        const i = 2 * x;
        const last = src.len - 1;
        return (src[i -| 1] + 3 * (src[i] + src[@min(i + 1, last)]) + src[@min(i + 2, last)]) * 0.125;
    }

    fn reduce(self: Level, finer: Level) void {
        for (0..self.height) |y| {
            const a = finer.row(2 * y -| 1);
            const b = finer.row(2 * y);
            const c = finer.row(@min(2 * y + 1, finer.height - 1));
            const d = finer.row(@min(2 * y + 2, finer.height - 1));
            for (self.row(y), 0..) |*v, x| {
                v.* = (across(a, x) + 3 * (across(b, x) + across(c, x)) + across(d, x)) * 0.125;
            }
        }
    }

    fn expand(self: Level, y: usize) Pair {
        return .{
            .a = self.row(y / 2),
            .b = self.row(neighbour(y, self.height)),
            .above = self.row(y / 2 -| 2),
            .below = self.row(@min(y / 2 + 2, self.height - 1)),
        };
    }
};

fn light(rgb: local.RGB) f32 {
    return @min(1, local.light(rgb));
}

fn neighbour(i: usize, n: usize) usize {
    return if (i % 2 == 0) i / 2 -| 1 else @min(i / 2 + 1, n - 1);
}

const Pair = struct {
    a: []const f32,
    b: []const f32,
    above: []const f32,
    below: []const f32,

    fn at(self: Pair, x: usize, value: f32) f32 {
        const i = x / 2;
        const j = neighbour(x, self.a.len);
        const parent = (9 * self.a[i] + 3 * (self.a[j] + self.b[i]) + self.b[j]) * 0.0625;
        // A step has a matching plateau on one side. Only borrow light
        // when the guide agrees on both sides of the current sample.
        const left = self.a[i -| 2];
        const right = self.a[@min(i + 2, self.a.len - 1)];
        const lo = @min(left, right, self.above[i], self.below[i]);
        const hi = @max(left, right, self.above[i], self.below[i]);
        return std.math.clamp(parent, @min(value, 2 * hi - value), @max(value, 2 * lo - value));
    }
};

/// remap receives a Gaussian sample, its expanded guide and the scale
/// in current pixels. adjust receives original RGB, light and final guide.
pub fn filter(pic: *Picture, scratch: std.mem.Allocator, op: anytype) !void {
    const Op = @TypeOf(op);
    const Pass = struct {
        coarse: Level,
        filter_op: Op,

        fn finish(self: @This(), picture: *Picture, first: usize, end: usize) void {
            for (first..end) |y| {
                const pair = self.coarse.expand(y + picture.origin[1]);
                for (picture.rows(y, y + 1), 0..) |*rgb, x| {
                    const v = light(rgb.*);
                    const guide = self.filter_op.remap(v, pair.at(x + picture.origin[0], v), 1);
                    rgb.* = self.filter_op.adjust(rgb.*, v, guide, y * picture.width + x);
                }
            }
        }
    };
    if (pic.guides) |g| if (g.phase != .scene)
        return develop.parallel(pic, Pass{ .coarse = g.tone, .filter_op = op }, Pass.finish);
    var levels: [@bitSizeOf(usize)]Level = undefined;
    var count: usize = 0;
    defer for (levels[0..count], 0..) |level, index| {
        if (index != 0 or pic.guides == null) scratch.free(level.values);
    };
    var w = pic.width;
    var h = pic.height;
    while (true) {
        w = (w + 1) / 2;
        h = (h + 1) / 2;
        if (pic.cancelled) |ask| if (ask()) return error.Cancelled;
        // The first level survives in the viewport. Build it in place.
        const storage = if (count == 0 and pic.guides != null) pic.guides.?.storage.allocator() else scratch;
        const level = Level{ .values = try storage.alloc(f32, w * h), .width = w, .height = h };
        levels[count] = level;
        count += 1;
        if (count == 1) try develop.parallel(pic, level, Level.first) else level.reduce(levels[count - 2]);
        if (@max(w, h) <= 24) break;
    }
    var i = count - 1;
    while (i > 0) {
        const coarse = levels[i];
        i -= 1;
        const dest = levels[i];
        const scale = @as(usize, 1) << @intCast(i + 1);
        for (0..dest.height) |y| {
            if (y % 64 == 0) if (pic.cancelled) |ask| if (ask()) return error.Cancelled;
            const pair = coarse.expand(y);
            for (dest.row(y), 0..) |*v, x| v.* = op.remap(v.*, pair.at(x, v.*), scale);
        }
    }
    if (pic.guides) |g| {
        g.tone = levels[0];
        if (op.highlights == 0 and op.shadows == 0) return;
    }
    try develop.parallel(pic, Pass{ .coarse = levels[0], .filter_op = op }, Pass.finish);
}
