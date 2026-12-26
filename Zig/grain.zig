//! Integrate a fixed monochrome grain field over each output pixel. The
//! same areas contribute whether we reduce before or after adding grain.
const std = @import("std");
const develop = @import("develop.zig");
const Picture = develop.Picture;
const Settings = develop.Settings;

fn noise(x: u32, y: u32) f32 {
    var z = (x *% 0x9e3779b9) ^ (y *% 0x85ebca6b) ^ 0x73696c76;
    z = (z ^ (z >> 16)) *% 0x7feb352d;
    z = (z ^ (z >> 15)) *% 0x846ca68b;
    return @as(f32, @floatFromInt(z >> 8)) / 8388608 - 1;
}

const Span = struct {
    first: u32,
    last: u32,
    start: f32,
    finish: f32,

    fn init(pos: usize, step: f64) Span {
        const a = @as(f64, @floatFromInt(pos)) * step;
        const b = @as(f64, @floatFromInt(pos + 1)) * step;
        return .{
            .first = @intFromFloat(a),
            .last = @intFromFloat(@ceil(b) - 1),
            .start = @floatCast((@floor(a) + 1 - a) / step),
            .finish = @floatCast((b - @ceil(b) + 1) / step),
        };
    }

    fn weight(self: Span, i: u32, whole: f32) f32 {
        if (self.first == self.last) return 1;
        if (i == self.first) return self.start;
        if (i == self.last) return self.finish;
        return whole;
    }
};

fn average(xs: Span, ys: Span, whole: f32) f32 {
    if (xs.first == xs.last and ys.first == ys.last) return noise(xs.first, ys.first);
    var value: f32 = 0;
    var y = ys.first;
    while (y <= ys.last) : (y += 1) {
        var row: f32 = 0;
        var x = xs.first;
        while (x <= xs.last) : (x += 1) row += xs.weight(x, whole) * noise(x, y);
        value += row * ys.weight(y, whole);
    }
    return value;
}

const Grain = struct {
    columns: []const [2]Span,
    cells: [2]f64,
    amplitude: [2]f32,

    fn rows(g: Grain, pic: *Picture, first: usize, end: usize) void {
        for (first..end) |y| {
            const ys = [2]Span{ Span.init(y, 1 / g.cells[0]), Span.init(y, 1 / g.cells[1]) };
            for (g.columns, 0..) |xs, x| {
                var amount: f32 = 0;
                inline for (0..2) |k| {
                    if (g.amplitude[k] != 0) amount += g.amplitude[k] * average(xs[k], ys[k], @floatCast(g.cells[k]));
                }
                const rgb = pic.pixels[(y * pic.width + x) * 3 ..][0..3];
                for (rgb) |*c| c.* += amount * @max(0, @min(c.*, 1 - c.*));
            }
        }
    }
};

pub fn apply(pic: *Picture, s: Settings, scratch: std.mem.Allocator) !void {
    if (s.grain == 0) return;
    if (!(s.size >= 0 and s.size <= 100 and s.roughness >= 0 and s.roughness <= 100 and s.grain > 0 and s.grain <= 100)) return error.InvalidPicture;
    const edge: f64 = @floatFromInt(@max(pic.width, pic.height));
    const mix = s.roughness / 100;
    // Area integration already accounts for the preview attenuation.
    const plan = @import("render.zig").sg_render_grain(@floatFromInt(pic.full_long_edge), edge, edge, s.size, mix);
    const columns = try scratch.alloc([2]Span, pic.width);
    defer scratch.free(columns);
    for (columns, 0..) |*col, x| col.* = .{ Span.init(x, 1 / plan.smooth), Span.init(x, 1 / plan.rough) };
    try develop.parallel(pic, Grain{
        .columns = columns,
        .cells = .{ plan.smooth, plan.rough },
        .amplitude = .{ s.grain / 100 * (1 - mix), s.grain / 100 * mix },
    }, Grain.rows);
}

test "preview grain equals reduced export for fine and coarse mixes" {
    for ([_]f32{ 0, 25, 100 }, [_]f32{ 0, 50, 100 }) |size, roughness| {
        const s = Settings{ .grain = 55, .size = size, .roughness = roughness };
        var full: [96 * 48 * 3]f32 = @splat(0.4);
        var preview: [32 * 16 * 3]f32 = @splat(0.4);
        var a = Picture{ .pixels = &full, .width = 96, .height = 48, .full_long_edge = 96 };
        var b = Picture{ .pixels = &preview, .width = 32, .height = 16, .full_long_edge = 96 };
        try apply(&a, s, std.testing.allocator);
        try apply(&b, s, std.testing.allocator);
        var variance: f32 = 0;
        for (0..16) |y| {
            for (0..32) |x| {
                var sum: f32 = 0;
                for (0..3) |j| {
                    for (0..3) |i| sum += full[((y * 3 + j) * 96 + x * 3 + i) * 3];
                }
                const v = preview[(y * 32 + x) * 3];
                variance += (v - 0.4) * (v - 0.4);
                try std.testing.expectApproxEqAbs(sum / 9, v, 1e-6);
            }
        }
        try std.testing.expect(variance > 0.01);
    }
}
