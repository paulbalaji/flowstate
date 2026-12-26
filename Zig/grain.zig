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

pub const Span = extern struct {
    first: u32,
    last: u32,
    start: f32,
    finish: f32,

    pub fn init(pos: usize, step: f64) Span {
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

// The integrated noise depends on output coordinates and grain size
// alone. Keep the two fields independent so Amount and Roughness stay live.
pub const Field = struct {
    values: [][2]f32 = &.{},
    width: usize = 0,
    cells: [2]f64 = .{ 0, 0 },

    pub fn deinit(self: *Field) void {
        std.heap.page_allocator.free(self.values);
    }

    fn prepare(self: *Field, area: usize, width: usize, cells: [2]f64) !bool {
        const same = self.values.len == area and self.width == width and std.meta.eql(self.cells, cells);
        if (self.values.len != area) {
            const values = try std.heap.page_allocator.alloc([2]f32, area);
            self.deinit();
            self.values = values;
        }
        self.width = width;
        self.cells = cells;
        return same;
    }
};

const Grain = struct {
    field: ?[][2]f32,
    columns: []const [2]Span,
    cells: [2]f64,
    amplitude: [2]f32,

    fn rows(g: Grain, pic: *Picture, first: usize, end: usize) void {
        for (first..end) |y| {
            const ys = [2]Span{ Span.init(y, 1 / g.cells[0]), Span.init(y, 1 / g.cells[1]) };
            for (0..pic.width) |x| {
                const i = y * pic.width + x;
                var amount: f32 = 0;
                inline for (0..2) |k| {
                    if (g.columns.len != 0 and (g.field != null or g.amplitude[k] != 0)) {
                        const value = average(g.columns[x][k], ys[k], @floatCast(g.cells[k]));
                        if (g.field) |field| field[i][k] = value;
                        amount += g.amplitude[k] * value;
                    } else if (g.field) |field| amount += g.amplitude[k] * field[i][k];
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
    const cells = [2]f64{ plan.smooth, plan.rough };
    const field = if (pic.cache) |cache| &cache.grain else null;
    const reuse = if (field) |f| try f.prepare(pic.width * pic.height, pic.width, cells) else false;
    errdefer if (field) |f| {
        f.width = 0;
    };
    const columns = try scratch.alloc([2]Span, if (reuse) 0 else pic.width);
    defer scratch.free(columns);
    for (columns, 0..) |*col, x| col.* = .{ Span.init(x, 1 / plan.smooth), Span.init(x, 1 / plan.rough) };
    try develop.parallel(pic, Grain{
        .field = if (field) |f| f.values else null,
        .columns = columns,
        .cells = cells,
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
