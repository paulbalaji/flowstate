//! Broad Develop effects use a coarse map of the original picture. Its
//! spacing follows the frame, so export and preview see the same surround.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const Picture = develop.Picture;

pub const Tile = struct {
    picture: *const Picture,
    x: usize,
    y: usize,
    width: usize,
    height: usize,

    pub fn average(t: Tile) local.RGB {
        var total: local.RGB = @splat(0);
        for (t.y..t.y + t.height) |row| {
            const start = (row * t.picture.width + t.x) * 3;
            const pixels = t.picture.pixels[start..][0 .. t.width * 3];
            for (0..t.width) |i| total += pixels[i * 3 ..][0..3].*;
        }
        return total / @as(local.RGB, @splat(@floatFromInt(t.width * t.height)));
    }
};

const Axis = struct {
    lo: usize,
    hi: usize,
    weight: f32,

    fn init(pos: usize, step: usize, count: usize) Axis {
        const x = @max(0, (@as(f32, @floatFromInt(pos)) + 0.5) / @as(f32, @floatFromInt(step)) - 0.5);
        const lo: usize = @intFromFloat(x);
        return .{ .lo = lo, .hi = @min(lo + 1, count - 1), .weight = x - @floor(x) };
    }
};

pub fn apply(pic: *Picture, scratch: std.mem.Allocator, op: anytype) !void {
    const Op = @TypeOf(op);
    const Field = @TypeOf(op.measure(@as(Tile, undefined)));
    const Map = struct {
        data: []Field,
        step: usize,
        w: usize,
        h: usize,
        filter: Op,

        fn build(m: @This(), p: *Picture, first: usize, end: usize) void {
            for ((first + m.step - 1) / m.step..(end + m.step - 1) / m.step) |j| {
                const y = j * m.step;
                for (0..m.w) |i| {
                    const x = i * m.step;
                    m.data[j * m.w + i] = m.filter.measure(.{
                        .picture = p,
                        .x = x,
                        .y = y,
                        .width = @min(p.width - x, m.step),
                        .height = @min(p.height - y, m.step),
                    });
                }
            }
        }

        // Transpose each pass so the second axis reads contiguous rows too.
        fn blur(src: []const Field, dst: []Field, w: usize, h: usize, r: usize) void {
            const factor: Field = @splat(1 / @as(f32, @floatFromInt(2 * r + 1)));
            for (0..h) |j| {
                const row = src[j * w ..][0..w];
                var sum = row[0] * @as(Field, @splat(@floatFromInt(r)));
                for (0..r) |i| sum += row[@min(i, w - 1)];
                for (0..w) |i| {
                    sum += row[@min(i + r, w - 1)];
                    dst[i * h + j] = sum * factor;
                    sum -= row[i -| r];
                }
            }
        }

        fn sample(m: @This(), row: usize, x: Axis) Field {
            const a = m.data[row * m.w + x.lo];
            const b = m.data[row * m.w + x.hi];
            return a + (b - a) * @as(Field, @splat(x.weight));
        }

        fn finish(m: @This(), p: *Picture, first: usize, end: usize) void {
            for (first..end) |j| {
                const y = Axis.init(j + p.origin[1], m.step, m.h);
                for (p.rows(j, j + 1), 0..) |*rgb, i| {
                    const x = Axis.init(i + p.origin[0], m.step, m.w);
                    const top = m.sample(y.lo, x);
                    const bottom = m.sample(y.hi, x);
                    rgb.* = local.adjust(m.filter, p, j * p.width + i, rgb.*, top + (bottom - top) * @as(Field, @splat(y.weight)));
                }
            }
        }
    };

    const size = pic.canvas orelse [2]usize{ pic.width, pic.height };
    const step = @max(1, (@max(size[0], size[1]) + 128) / 256);
    const w = (size[0] + step - 1) / step;
    const h = (size[1] + step - 1) / step;
    if (pic.guides) |g| if (g.phase != .scene)
        return develop.parallel(pic, Map{ .data = @field(g, Op.guide_name), .w = w, .h = h, .step = step, .filter = op }, Map.finish);
    const data = try scratch.alloc(Field, w * h);
    defer scratch.free(data);
    const tmp = try scratch.alloc(Field, w * h);
    defer scratch.free(tmp);
    const map = Map{ .data = data, .w = w, .h = h, .step = step, .filter = op };
    try develop.parallel(pic, map, Map.build);
    if (@hasDecl(Op, "prepare")) Op.prepare(data, tmp, w, h);
    // Three box filters approximate a Gaussian of the requested width.
    const radius: usize = @intFromFloat(Op.sigma * @as(f32, @floatFromInt(@max(w, h))));
    for (0..3) |_| {
        Map.blur(data, tmp, w, h, radius);
        Map.blur(tmp, data, h, w, radius);
    }
    if (pic.guides) |g| {
        @field(g, Op.guide_name) = try g.storage.allocator().dupe(Field, data);
        if (op.amount == 0) return;
    }
    try develop.parallel(pic, map, Map.finish);
}
