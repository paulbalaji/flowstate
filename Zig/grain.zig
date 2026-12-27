//! Blend two independent monochrome grain fields. Integrating their cell
//! weights over each pixel preserves texture when a preview is reduced.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const Picture = develop.Picture;
const Settings = develop.Settings;

fn noise(x: u32, y: u32, seed: u32) f32 {
    var z = (x *% 0x9e3779b9) ^ (y *% 0x85ebca6b) ^ seed;
    z = (z ^ (z >> 16)) *% 0x7feb352d;
    z = (z ^ (z >> 15)) *% 0x846ca68b;
    z ^= z >> 16;
    // Sum four uniform bytes for a bell-shaped distribution of unit variance.
    const pairs = (z & 0xff00ff) + ((z >> 8) & 0xff00ff);
    const sum = (pairs & 0xffff) + (pairs >> 16);
    return (@as(f32, @floatFromInt(sum)) - 510) * 0.006766;
}

pub const Span = extern struct {
    first: u32,
    last: u32,
    start: f32,
    finish: f32,

    pub fn init(pos: usize, step: f64) Span {
        const a = @as(f64, @floatFromInt(pos)) * step + 1.21;
        const b = @as(f64, @floatFromInt(pos + 1)) * step + 1.21;
        return .{
            .first = @intFromFloat(a),
            .last = @intFromFloat(@ceil(b) - 1),
            .start = @floatCast((@floor(a) + 1 - a) / step),
            .finish = @floatCast((b - @ceil(b) + 1) / step),
        };
    }

    fn coverage(self: Span, i: u32, whole: f32) f32 {
        if (i < self.first or i > self.last) return 0;
        if (self.first == self.last) return 1;
        if (i == self.first) return self.start;
        if (i == self.last) return self.finish;
        return whole;
    }

    // Fold the two negative taps into the pixel footprint. This removes
    // broad fluctuations in fine grain without a separate blur of the image.
    fn weight(self: Span, i: u32, layer: Layer) f32 {
        const cell: f32 = @floatCast(layer.cell);
        return self.coverage(i, cell) - layer.reject * (self.coverage(i -% 1, cell) + self.coverage(i + 1, cell));
    }
};

// One field per finished frame, calibrated on a 6000 × 4000 picture.
const reference = 6000;

const Layer = struct {
    cell: f64,
    reject: f32,
    amplitude: f32,
    seed: u32,

    // Integrate the autocorrelation of the three taps over a pixel.
    // At widths above one cell the two adjacent cells also contribute.
    fn power(width: f32, reject: f32) f32 {
        const v = 1 + 2 * reject * reject;
        if (width <= 1) return v - (v + 2 * reject) * width / 3;
        const a = @max(0, 2 - width);
        const b = @min(1, width - 1);
        const near = width - 1 + a * a * a / 6;
        const far = @max(0, width - 2) + b * b * b / 6;
        return (v * (width - 1.0 / 3.0) - 4 * reject * near + 2 * reject * reject * far) / (width * width);
    }

    fn init(cell: f32, reject: f32, strength: f32, edge: f32, seed: u32) Layer {
        const coverage = power(reference / (@max(2048, edge) * cell), reject);
        return .{ .cell = @as(f64, cell) * edge / reference, .reject = reject, .amplitude = strength / coverage, .seed = seed };
    }

    fn average(layer: Layer, xs: Span, ys: Span) f32 {
        var value: f32 = 0;
        var y = ys.first - 1;
        while (y <= ys.last + 1) : (y += 1) {
            var row: f32 = 0;
            var x = xs.first - 1;
            while (x <= xs.last + 1) : (x += 1) row += xs.weight(x, layer) * noise(x, y, layer.seed);
            value += row * ys.weight(y, layer);
        }
        return value;
    }
};

pub const Field = struct {
    values: [][2]f32 = &.{},
    width: usize = 0,
    reject: f32 = 0,
    cells: [2]f64 = .{ 0, 0 },

    pub fn deinit(self: *Field) void {
        std.heap.page_allocator.free(self.values);
    }

    fn prepare(self: *Field, area: usize, width: usize, cells: [2]f64, reject: f32) !bool {
        const same = self.values.len == area and self.width == width and self.reject == reject and std.meta.eql(self.cells, cells);
        if (self.values.len != area) {
            const values = try std.heap.page_allocator.alloc([2]f32, area);
            self.deinit();
            self.values = values;
        }
        self.width = width;
        self.reject = reject;
        self.cells = cells;
        return same;
    }
};

const Grain = struct {
    field: ?[][2]f32,
    columns: []const [2]Span,
    layers: [2]Layer,
    taper: f32,

    fn rows(g: Grain, pic: *Picture, first: usize, end: usize) void {
        for (first..end) |y| {
            const ys = [2]Span{ Span.init(y, 1 / g.layers[0].cell), Span.init(y, 1 / g.layers[1].cell) };
            for (pic.rows(y, y + 1), 0..) |*rgb, x| {
                const i = y * pic.width + x;
                var amount: f32 = 0;
                inline for (g.layers, 0..) |layer, k| {
                    if (g.columns.len != 0 and (g.field != null or layer.amplitude != 0)) {
                        const value = layer.average(g.columns[x][k], ys[k]);
                        if (g.field) |field| field[i][k] = value;
                        amount += layer.amplitude * value;
                    } else if (g.field) |field| amount += layer.amplitude * field[i][k];
                }
                for (rgb) |*c| {
                    if (c.* <= 0 or c.* >= 1) continue;
                    const root = @sqrt(c.*);
                    const fade = @min(1, g.taper * @min(root, 1 - root));
                    c.* += amount * root * (1 + 1.6 * @sqrt(root)) * fade;
                }
            }
        }
    }
};

// Coarse grain also softens the picture. A pair of moving means
// approximates the measured blur of square-root light on grey steps.
// Signed roots carry out-of-range samples through the same operation.
const Soften = struct {
    pub fn measure(rgb: local.RGB) local.RGB {
        const root = @sqrt(@abs(rgb));
        return @select(f32, rgb < @as(local.RGB, @splat(0)), -root, root);
    }

    pub fn adjust(_: Soften, _: local.RGB, mean: local.RGB) local.RGB {
        return mean * @abs(mean);
    }
};

pub const Plan = struct {
    layers: [2]Layer,
    taper: f32,
    radius: f32,

    fn sizeAt(edge: f32, size: f32) f32 {
        const value = std.math.pow(f32, edge * size / 168000, 0.85);
        return value / (1 + 0.15 * @max(0, value - 1));
    }

    pub fn init(output_edge: usize, s: Settings) !Plan {
        if (!(s.size >= 0 and s.size <= 100 and s.roughness >= 0 and s.roughness <= 100 and s.grain > 0 and s.grain <= 100) or output_edge == 0 or output_edge > std.math.maxInt(i32)) return error.InvalidPicture;
        const edge: f32 = @floatFromInt(output_edge);
        const mix = s.roughness / 100;
        const coarse_size = @max(0, s.size - 25) / 75;
        const sigma = edge * 0.0006;
        const variance = sigma * sigma * coarse_size * @min(1, s.grain / 50);
        const radius = 3 * variance / (1 + @sqrt(1 + 6 * variance));
        // Sample the same cells at every zoom. Match strength at delivery
        // resolution and let smaller thumbnails average the texture away.
        const field = sizeAt(reference, s.size);
        const t = sizeAt(@max(2048, edge), s.size);
        const amount = s.grain / 50 * (1 - 0.000012 * s.grain * s.grain) * (1 + 0.1 * coarse_size * @max(0, t - 1));
        const fine = amount * (1 - mix) * 0.044 / std.math.cbrt(0.04 + 0.96 * t * t * t);
        const coarse = amount * mix * 0.044 / std.math.pow(f32, 0.08 + 0.92 * t, 0.42);
        const layers = [2]Layer{
            Layer.init(@sqrt(0.83 + 4.2 * field * field), 0.21, fine, edge, 0x73696c76),
            Layer.init(@sqrt(0.83 + 9.2 * field * field), 0.20 * @exp(-6 * field), coarse, edge, 0x67726169),
        };
        return .{ .layers = layers, .radius = radius, .taper = 0.42 / @sqrt(fine * fine + coarse * coarse) };
    }
};

pub fn apply(pic: *Picture, s: Settings, scratch: std.mem.Allocator) !void {
    if (s.grain == 0) return;
    const plan = try Plan.init(if (pic.grain_edge == 0) @max(pic.width, pic.height) else pic.grain_edge, s);
    if (plan.radius > 0) {
        try local.window(pic, scratch, plan.radius / pic.scale(), Soften{});
        try local.window(pic, scratch, plan.radius / pic.scale(), Soften{});
    }
    const layers = plan.layers;
    const cells = [2]f64{ layers[0].cell, layers[1].cell };
    const field = if (pic.cache) |cache| &cache.grain else null;
    const reuse = if (field) |f| try f.prepare(pic.width * pic.height, pic.width, cells, layers[1].reject) else false;
    errdefer if (field) |f| {
        f.width = 0;
    };
    const columns = try scratch.alloc([2]Span, if (reuse) 0 else pic.width);
    defer scratch.free(columns);
    for (columns, 0..) |*col, x| col.* = .{ Span.init(x, 1 / layers[0].cell), Span.init(x, 1 / layers[1].cell) };
    try develop.parallel(pic, Grain{
        .field = if (field) |f| f.values else null,
        .columns = columns,
        .layers = layers,
        .taper = plan.taper,
    }, Grain.rows);
}

test "preview grain equals reduced export for fine and coarse mixes" {
    for ([_]f32{ 0, 25, 100 }, [_]f32{ 0, 50, 100 }) |size, roughness| {
        const s = Settings{ .grain = 55, .size = size, .roughness = roughness };
        var full: [960 * 48 * 3]f32 = @splat(0.4);
        var preview: [320 * 16 * 3]f32 = @splat(0.4);
        var a = Picture{ .pixels = &full, .width = 960, .height = 48, .full_long_edge = 960 };
        var b = Picture{ .pixels = &preview, .width = 320, .height = 16, .full_long_edge = 960 };
        try apply(&a, s, std.testing.allocator);
        try apply(&b, s, std.testing.allocator);
        var variance: f32 = 0;
        for (0..16) |y| {
            for (0..320) |x| {
                var sum: f32 = 0;
                for (0..3) |j| {
                    for (0..3) |i| sum += full[((y * 3 + j) * 960 + x * 3 + i) * 3];
                }
                const v = preview[(y * 320 + x) * 3];
                variance += (v - 0.4) * (v - 0.4);
                try std.testing.expectApproxEqAbs(sum / 9, v, 1e-6);
            }
        }
        try std.testing.expect(variance > 0.01);
    }
}

test "native grain has the measured amplitude and short correlation on mid-grey" {
    const width = 6720;
    const height = 12;
    const pixels = try std.testing.allocator.alloc(f32, width * height * 3);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0.16);
    var pic = Picture{ .pixels = pixels, .width = width, .height = height, .full_long_edge = width };
    try apply(&pic, .{ .grain = 50 }, std.testing.allocator);
    var power: f64 = 0;
    var pairs: f64 = 0;
    for (0..height) |y| {
        const line = pic.rows(y, y + 1);
        for (line[0 .. width - 1], line[1..]) |left, right| {
            const delta = @sqrt(left[0]) - 0.4;
            power += delta * delta;
            pairs += delta * (@sqrt(right[0]) - 0.4);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f64, 0.031), @sqrt(power / ((width - 1) * height)), 0.005);
    try std.testing.expectApproxEqAbs(@as(f64, 0.62), pairs / power, 0.08);
}

test "large grain softens an edge without moving the adjacent flat tones" {
    const width = 2000;
    const height = 96;
    const pixels = try std.testing.allocator.alloc(f32, width * height * 3);
    defer std.testing.allocator.free(pixels);
    var pic = Picture{ .pixels = pixels, .width = width, .height = height, .full_long_edge = width };
    for (0..height) |j| {
        const row = pixels[j * width * 3 ..][0 .. width * 3];
        @memset(row[0 .. width * 3 / 2], 0.09);
        @memset(row[width * 3 / 2 ..], 0.49);
    }
    try apply(&pic, .{ .grain = 50, .size = 100 }, std.testing.allocator);
    var means: [4]f32 = @splat(0);
    for (0..height) |j| {
        const row = pic.rows(j, j + 1);
        for (&means, [_]usize{ 960, 999, 1000, 1040 }) |*v, x| v.* += @sqrt(row[x][0]) / height;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), means[0], 0.025);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), means[3], 0.025);
    try std.testing.expect(means[1] > 0.38 and means[2] < 0.62 and means[1] < means[2]);
}

test "a crop and a whole frame deliver the same grain at the same size" {
    const allocator = std.testing.allocator;
    const width = 1200;
    const height = 120;
    const buffer = try allocator.alloc(f32, width * height * 3);
    defer allocator.free(buffer);
    const baseline = try allocator.alloc(f32, width * height * 3);
    defer allocator.free(baseline);
    for ([_]u32{ 0, 1 }) |turns| {
        for ([_]f64{ 1, 0.7, 0.5, 0.25, 0.1 }) |fraction| {
            const margin = (1 - fraction) / 2;
            const s = Settings{
                .crop = .{ margin, margin, 1 - margin, 1 - margin },
                .turns = turns,
                .straighten = if (fraction == 0.5) 3 else 0,
                .grain = 40,
                .edge = 900,
            };
            @memset(buffer, 0.25);
            var pic = Picture{ .pixels = buffer, .width = width, .height = height, .full_long_edge = 6000 };
            try develop.apply(&pic, s, allocator);
            try std.testing.expectEqual(@as(usize, if (turns == 0) 900 else 90), pic.width);
            try std.testing.expectEqual(@as(usize, 900 * 90 * 3), pic.pixels.len);
            if (fraction == 1) {
                @memcpy(baseline[0..pic.pixels.len], pic.pixels);
            } else {
                try std.testing.expectEqualSlices(f32, baseline[0..pic.pixels.len], pic.pixels);
            }
        }
    }
}
