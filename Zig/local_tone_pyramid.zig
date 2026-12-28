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

/// remap receives a Gaussian sample and its expanded guide.
/// adjust receives original RGB, light and final guide.
pub fn filter(pic: *Picture, scratch: std.mem.Allocator, op: anytype) !void {
    const Op = @TypeOf(op);
    // Each row depends only on the completed neighbouring level and its
    // own samples. Join the workers before changing levels.
    const Step = struct {
        coarse: Level,
        fine: Level,

        fn reduce(self: @This(), first: usize, end: usize) void {
            for (first..end) |y| {
                const a = self.fine.row(2 * y -| 1);
                const b = self.fine.row(2 * y);
                const c = self.fine.row(@min(2 * y + 1, self.fine.height - 1));
                const d = self.fine.row(@min(2 * y + 2, self.fine.height - 1));
                for (self.coarse.row(y), 0..) |*v, x| {
                    v.* = (Level.across(a, x) + 3 * (Level.across(b, x) + Level.across(c, x)) + Level.across(d, x)) * 0.125;
                }
            }
        }

        fn reconstruct(self: @This(), first: usize, end: usize) void {
            for (first..end) |y| {
                const pair = self.coarse.expand(y);
                for (self.fine.row(y), 0..) |*v, x| v.* = Op.remap(v.*, pair.at(x, v.*));
            }
        }
    };
    const Pass = struct {
        coarse: Level,
        filter_op: Op,

        fn finish(self: @This(), picture: *Picture, first: usize, end: usize) void {
            for (first..end) |y| {
                const pair = self.coarse.expand(y + picture.origin[1]);
                const row = picture.rows(y, y + 1);
                var x: usize = 0;
                while (x + 4 <= row.len) : (x += 4)
                    self.adjust(pair, row[x..][0..4], x + picture.origin[0], y * picture.width + x, 4);
                if (x != row.len) {
                    // Pad only the short final group. Clamp guide and mask
                    // indices to its last real pixel, even at a section edge.
                    var tail: [4][3]f32 = @splat(row[row.len - 1]);
                    @memcpy(tail[0 .. row.len - x], row[x..]);
                    self.adjust(pair, &tail, x + picture.origin[0], y * picture.width + x, row.len - x);
                    @memcpy(row[x..], tail[0 .. row.len - x]);
                }
            }
        }

        inline fn adjust(self: @This(), pair: Pair, pixels: *[4][3]f32, x: usize, i: usize, count: usize) void {
            var samples: @Vector(4, f32) = undefined;
            var guide: @Vector(4, f32) = undefined;
            inline for (0..4) |j| {
                const v = light(pixels[j]);
                samples[j] = v;
                guide[j] = Op.remap(v, pair.at(x + @min(j, count - 1), v));
            }
            self.filter_op.adjust(pixels, samples, guide, i, count);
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
        if (count == 1) {
            try develop.parallel(pic, level, Level.first);
        } else {
            const step = Step{ .coarse = level, .fine = levels[count - 2] };
            develop.strips(step, h, develop.stripCount(w, h), Step.reduce);
        }
        if (@max(w, h) <= 24) break;
    }
    var i = count - 1;
    while (i > 0) {
        const coarse = levels[i];
        i -= 1;
        const dest = levels[i];
        if (pic.cancelled) |ask| if (ask()) return error.Cancelled;
        const step = Step{ .coarse = coarse, .fine = dest };
        develop.strips(step, dest.height, develop.stripCount(dest.width, dest.height), Step.reconstruct);
    }
    if (pic.guides) |g| {
        g.tone = levels[0];
        if (op.highlights == 0 and op.shadows == 0) return;
    }
    try develop.parallel(pic, Pass{ .coarse = levels[0], .filter_op = op }, Pass.finish);
}
