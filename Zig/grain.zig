//! Blend two independent grain fields. Integrating their cell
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

const Weight = @Vector(2, f32);

pub const Film = extern struct { amount: f32 = 0, size: f32 = 0, kind: u32 = 0 };

pub export fn sg_film_grain(name: [*:0]const u8, amount: f32) Film {
    const key = std.meta.stringToEnum(@import("film.zig").Key, std.mem.span(name)) orelse return .{};
    const full: f32 = switch (key) {
        .n1 => 8,
        .n6 => 20,
        .n8, .n9, .c3, .s1, .s2, .b2 => 12,
        .s4, .b4 => 16,
        .b1 => 28,
        .b3 => 32,
    };
    return .{
        .amount = full * amount / 100,
        .size = switch (key) {
            .n1, .n9, .c3, .b2 => 0,
            else => 10,
        },
        .kind = if (@tagName(key)[0] == 'b') 1 else 3,
    };
}

pub fn on(s: Settings) bool {
    return s.grain != 0 or s.film_grain.amount != 0;
}

/// Above Size 25 the panel's grain softens the picture and reads around a
/// pixel. All other grain needs the place and the pixel alone.
pub fn softens(s: Settings) bool {
    return s.grain != 0 and s.size > 25;
}

/// The settings each layer of grain is drawn with, the panel's first.
pub const Layers = struct {
    items: [2]Settings,
    films: [2]bool,
    count: usize,

    pub fn init(s: Settings) Layers {
        var out = Layers{ .items = .{ s, s }, .films = .{ false, false }, .count = 0 };
        if (s.grain != 0) out.count = 1;
        const film = s.film_grain;
        if (film.amount != 0) {
            const own = &out.items[out.count];
            own.grain, own.size, own.roughness, own.grain_type = .{ film.amount, film.size, 50, film.kind };
            out.films[out.count] = true;
            out.count += 1;
        }
        return out;
    }
};

// Only the three taps at either end can differ from the interior.
// Calculate them once per axis for both the CPU and Metal.
pub const Span = extern struct {
    first: u32,
    last: u32,
    left: [3][2]f32,
    right: [3][2]f32,

    pub fn init(pos: usize, layer: Layer) Span {
        const a = @as(f64, @floatFromInt(pos)) / layer.cell + 1.21;
        const b = @as(f64, @floatFromInt(pos + 1)) / layer.cell + 1.21;
        var span = Span{ .first = @intFromFloat(@floor(a) - 1), .last = @intFromFloat(@ceil(b)), .left = undefined, .right = undefined };
        for (0..3) |i| {
            span.left[i] = layer.tap(a, b, @floatFromInt(span.first + i));
            span.right[i] = layer.tap(a, b, @floatFromInt(span.last - i));
        }
        return span;
    }

    fn weight(self: Span, i: u32, whole: Weight) Weight {
        if (i - self.first < 3) return self.left[i - self.first];
        if (self.last - i < 3) return self.right[self.last - i];
        return whole;
    }
};

// One field per finished frame, calibrated on a 6000 × 4000 picture.
const reference = 6000;

const Layer = struct {
    cell: f64,
    reject: f32,
    surround: f32,
    softness: f32,
    amplitude: f32,
    dye: f32,
    seed: u32,

    // Integral of a cell with a linear transition across each boundary.
    // Silver can keep hard edges. Dye clouds fade into their neighbours.
    fn integral(layer: Layer, x: f64) f64 {
        const start = @max(0, 0.5 - @abs(x));
        const end = @max(0, 0.5 - @abs(x - 1));
        return std.math.clamp(x, 0, 1) + 0.5 * layer.softness * (start * start - end * end) -
            layer.reject * (std.math.clamp(x + 1, 0, 1) + std.math.clamp(x - 1, 0, 1));
    }

    // Subtract a weak, broad field from the same samples. Its square
    // footprint includes the diagonals, so a single fluctuation does
    // not leave a cross of opposite signs on the cell axes.
    fn tap(layer: Layer, a: f64, b: f64, i: f64) Weight {
        const overlap = @max(0, @min(b, i + 2) - @max(a, i - 1));
        return .{
            @floatCast((layer.integral(b - i) - layer.integral(a - i)) / (b - a)),
            @floatCast(layer.surround * overlap / (b - a)),
        };
    }

    // An interior tap covers one cell and its three-cell surround.
    pub fn whole(layer: Layer) Weight {
        return .{ @floatCast(layer.cell * (1 - 2 * layer.reject)), @floatCast(3 * layer.cell * layer.surround) };
    }

    // Average over subpixel phases. For a two-axis product the variance
    // is the square of the one-axis power. The fields share their noise,
    // so include the squared cross term when taking the difference.
    fn power(layer: Layer, width: f64) f32 {
        var sum: Weight = @splat(0);
        var cross: f32 = 0;
        for (0..64) |phase| {
            const a = (@as(f64, @floatFromInt(phase)) + 0.5) / 64;
            var i: f64 = -1;
            while (i <= @ceil(a + width)) : (i += 1) {
                const v = layer.tap(a, a + width, i);
                sum += v * v;
                cross += v[0] * v[1];
            }
        }
        return @sqrt(@reduce(.Add, sum * sum) - 2 * cross * cross) / 64;
    }

    fn init(cell: f32, reject: f32, surround: f32, softness: f32, strength: f32, dye: f32, edge: f32, native: f32, seed: u32) Layer {
        var layer = Layer{ .cell = @as(f64, cell) * edge / reference, .reject = reject, .surround = @sqrt(surround), .softness = softness, .amplitude = strength, .dye = dye, .seed = seed };
        const coverage = layer.power(reference / (native * cell));
        layer.amplitude /= coverage;
        layer.dye /= coverage;
        return layer;
    }

    fn average(layer: Layer, xs: Span, ys: Span) f32 {
        var value: Weight = @splat(0);
        var y = ys.first;
        while (y <= ys.last) : (y += 1) {
            var row: Weight = @splat(0);
            var x = xs.first;
            while (x <= xs.last) : (x += 1) row += xs.weight(x, layer.whole()) * @as(Weight, @splat(noise(x, y, layer.seed)));
            value += row * ys.weight(y, layer.whole());
        }
        return value[0] - value[1];
    }
};

// Only these settings change the fields. Amount, Roughness and changes
// earlier in the edit can reuse both fields.
pub const FieldKey = struct {
    width: usize,
    height: usize,
    edge: usize,
    native_edge: usize,
    size: f32,
    grain_type: u32,
    film: bool,

    pub fn init(width: usize, height: usize, edge: usize, native_edge: usize, s: Settings, own: bool) FieldKey {
        return .{ .width = width, .height = height, .edge = edge, .native_edge = native_edge, .size = s.size, .grain_type = s.grain_type, .film = own };
    }
};

pub const Field = struct {
    values: [][2]f32 = &.{},
    keys: ?[2]?FieldKey = null,

    pub fn deinit(self: *Field) void {
        std.heap.page_allocator.free(self.values);
    }

    fn prepare(self: *Field, keys: [2]?FieldKey, count: usize) !bool {
        if (self.keys) |old| if (std.meta.eql(old, keys)) return true;
        const area = count * keys[0].?.width * keys[0].?.height;
        if (self.values.len != area) {
            const values = try std.heap.page_allocator.alloc([2]f32, area);
            self.deinit();
            self.values = values;
        }
        self.keys = keys;
        return false;
    }
};

const Grain = struct {
    field: ?[][2]f32,
    columns: []const [2]Span,
    plans: []const Plan,

    fn rows(g: Grain, pic: *Picture, first: usize, end: usize) void {
        const count = g.plans.len;
        for (first..end) |y| {
            var ys: [2][2]Span = undefined;
            for (g.plans, ys[0..count]) |plan, *spans| spans.* = .{ Span.init(pic.origin[1] + y, plan.layers[0]), Span.init(pic.origin[1] + y, plan.layers[1]) };
            for (pic.rows(y, y + 1), 0..) |*rgb, x| {
                const light = local.light(rgb.*);
                var amounts: [2]f32 = @splat(0);
                var dyes: [2]f32 = @splat(0);
                var densities: [2]f32 = undefined;
                for (g.plans, 0..) |plan, j| {
                    const i = (y * pic.width + x) * count + j;
                    inline for (plan.layers, 0..) |layer, k| {
                        const value = if (g.columns.len == 0) g.field.?[i][k] else layer.average(g.columns[x * count + j][k], ys[j][k]);
                        if (g.columns.len != 0) {
                            if (g.field) |field| field[i][k] = value;
                        }
                        amounts[j] += layer.amplitude * value;
                        dyes[j] += layer.dye * value;
                    }
                    densities[j] = 1 + plan.slope * (light - 0.45);
                }
                // Keep the dye variation nearly neutral in ProPhoto luminance.
                for (rgb, [3]f32{ 0.48, -0.194, 1 }) |*c, tint| {
                    if (c.* <= 0 or c.* >= 1) continue;
                    const root = @sqrt(c.*);
                    var delta: f32 = 0;
                    for (g.plans, 0..) |plan, j| {
                        const fade = @min(1, plan.taper * @min(root, 1 - root));
                        delta += (amounts[j] + dyes[j] * tint) * densities[j] * root * (1 + 1.6 * @sqrt(root)) * fade;
                    }
                    // Compress only the tails. A large negative sample on
                    // skin or sky must not punch a black hole in one channel.
                    const room = if (delta < 0) c.* else 1 - c.*;
                    const excess = @max(0, @abs(delta) - 0.7 * room);
                    c.* += delta - std.math.copysign(excess * excess / (0.3 * room + excess), delta);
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

// Relative cell diameters set the spread. Neighbour weights control
// clumping and edge definition. Slope tilts the response around middle
// grey. These are creative choices, not measurements of individual films.
const Texture = struct {
    fine: f32,
    coarse: f32,
    sharpness: f32,
    clump: f32,
    softness: f32,
    slope: f32,
    colour: f32,
    linear_growth: f32 = 0,
};
pub const texture_count = textures.len;
const textures = [_]Texture{
    .{ .fine = 0, .coarse = 0.43, .sharpness = -0.04, .clump = -0.04, .softness = 0.8, .slope = -0.08, .colour = 0, .linear_growth = 1 }, // Standard
    .{ .fine = 0.65, .coarse = 0.56, .sharpness = -0.04, .clump = 0.13, .softness = 0.86, .slope = 0.4, .colour = 0 }, // Speckled
    .{ .fine = 1.48, .coarse = 1.95, .sharpness = 0.12, .clump = 0.12, .softness = 0.58, .slope = 0.25, .colour = 0 }, // Coarse
    .{ .fine = 1.17, .coarse = 1.58, .sharpness = 0.03, .clump = 0.12, .softness = 0.94, .slope = -0.86, .colour = 0.32 }, // Night Colour
};

pub const Plan = struct {
    layers: [2]Layer,
    taper: f32,
    slope: f32,
    radius: f32,

    fn sizeAt(edge: f32, size: f32) f32 {
        const value = std.math.pow(f32, edge * size / 168000, 0.85);
        return value / (1 + 0.15 * @max(0, value - 1));
    }

    pub fn init(output_edge: usize, native_edge: usize, s: Settings, own: bool) !Plan {
        if (!(s.size >= 0 and s.size <= 100 and s.roughness >= 0 and s.roughness <= 100 and s.grain > 0 and s.grain <= 100) or output_edge == 0 or output_edge > std.math.maxInt(i32)) return error.InvalidPicture;
        if (s.grain_type >= textures.len) return error.InvalidPicture;
        const texture = textures[s.grain_type];
        const edge: f32 = @floatFromInt(output_edge);
        const mix = s.roughness / 100;
        const coarse_size = @max(0, s.size - 25) / 75;
        const sigma = edge * 0.0006;
        const variance = sigma * sigma * coarse_size * @min(1, s.grain / 50);
        const radius = 3 * variance / (1 + @sqrt(1 + 6 * variance));
        // Calibrate once on the uncropped photo. Only the pixel footprint
        // changes with output size. Keep the gain bounded for small originals.
        const native: f32 = @floatFromInt(@max(2048, native_edge));
        const field = sizeAt(reference, s.size);
        const t = sizeAt(native, s.size);
        // Scale the broad subtraction on the original, never on the
        // preview. Larger grains need progressively less cancellation.
        const growth = texture.linear_growth * coarse_size;
        const spread = @max(0, texture.linear_growth - 2.4 * growth);
        const surround = spread * std.math.lerp(@as(f32, 0.0104), 0.026, std.math.clamp((native - 4500) / 1500, 0, 1));
        // The native strength correction peaks near the reference
        // resolution, where a pixel spans most of a fine grain.
        const attenuation = 0.18 * @min(1, (native - 2048) / 3500) -
            0.035 * std.math.clamp((native - reference) / 700, 0, 1);
        const strength = 1 - spread * attenuation;
        const amount = strength * s.grain / 50 * (1 + 0.1 * coarse_size * @max(0, t - 1));
        const fine = amount * (1 - mix) * 0.044 / std.math.cbrt(0.04 + 0.96 * t * t * t);
        const coarse = amount * mix * 0.044 / std.math.pow(f32, 0.08 + 0.92 * t, 0.42);
        // Rotate the two independent fields a quarter turn for dye clouds.
        // This gives colour a different pattern without a third noise pass.
        const dye = if (s.film.paper != null or s.black_and_white or !std.mem.allEqual(f32, &s.grey_mix, 0)) 0 else texture.colour;
        const softness = @max(texture.softness, @min(0.85, 2 * coarse_size));
        // A common pitch keeps the two grain diameters close at large
        // sizes. The remaining spread sets their response to Roughness.
        const pitch = 0.046 * texture.linear_growth * s.size;
        const base = @max(0.83, 0.25 + pitch * pitch);
        const scale = field * field / (1 + 3 * growth);
        const fine_cell = @sqrt(base + 4.2 * scale * texture.fine * texture.fine);
        const coarse_cell = @sqrt(base + 9.2 * scale * texture.coarse * texture.coarse);
        // Below the cell size floor, ease out of the fine texture by
        // reducing neighbour rejection as the grain becomes resolvable.
        const subpixel = @max(0, 1 - fine_cell * native / reference);
        const fine_mix = texture.linear_growth * @max(0, 1 - 2 * field) * subpixel;
        const sharpness = std.math.lerp(texture.sharpness, 0.20, fine_mix);
        const clump = texture.clump * @max(0, 1 - 2 * growth);
        const layers = [2]Layer{
            Layer.init(fine_cell, sharpness, surround, softness, fine, dye * coarse, edge, native, if (own) 0x66696c6d else 0x73696c76),
            Layer.init(coarse_cell, 0.20 * @exp(-6 * field) - clump, surround, softness, coarse, -dye * fine, edge, native, if (own) 0x73746f63 else 0x67726169),
        };
        return .{ .layers = layers, .radius = radius, .slope = texture.slope, .taper = 0.54 / @sqrt(fine * fine + coarse * coarse) };
    }
};

pub fn apply(pic: *Picture, s: Settings, scratch: std.mem.Allocator) !void {
    if (!on(s)) return;
    const edge = if (pic.grain_edge == 0) @max(pic.width, pic.height) else pic.grain_edge;
    const layers = Layers.init(s);
    const count = layers.count;
    var plans: [2]Plan = undefined;
    var keys: [2]?FieldKey = .{ null, null };
    for (layers.items[0..count], layers.films[0..count], plans[0..count], keys[0..count]) |one, own, *plan, *key| {
        plan.* = try Plan.init(edge, pic.full_long_edge, one, own);
        key.* = .init(pic.width, pic.height, edge, pic.full_long_edge, one, own);
    }
    // Only coarse panel grain softens. No film's grain is that coarse.
    if (plans[0].radius > 0) {
        try local.window(pic, scratch, plans[0].radius / pic.scale(), Soften{});
        try local.window(pic, scratch, plans[0].radius / pic.scale(), Soften{});
    }
    const field = if (pic.cache) |cache| &cache.grain else null;
    const reuse = if (field) |f| try f.prepare(keys, count) else false;
    errdefer if (field) |f| {
        f.keys = null;
    };
    const columns = try scratch.alloc([2]Span, if (reuse) 0 else pic.width * count);
    defer scratch.free(columns);
    for (columns, 0..) |*col, i| {
        const plan = plans[i % count];
        col.* = .{ Span.init(pic.origin[0] + i / count, plan.layers[0]), Span.init(pic.origin[0] + i / count, plan.layers[1]) };
    }
    try develop.parallel(pic, Grain{
        .field = if (field) |f| f.values else null,
        .columns = columns,
        .plans = plans[0..count],
    }, Grain.rows);
}

test "preview grain equals reduced export for fine and coarse mixes" {
    for ([_]f32{ 0, 25, 100 }, [_]f32{ 0, 50, 100 }) |size, roughness| {
        // Stay below the highlight and shadow roll-off to test the field integral.
        const s = Settings{ .grain = 25, .size = size, .roughness = roughness };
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

test "film grain and the panel's grain add up as two layers, each with noise of its own" {
    const width = 6000;
    const height = 48;
    const pixels = try std.testing.allocator.alloc(f32, width * height * 3);
    defer std.testing.allocator.free(pixels);
    // The worst case: both of the same type and size.
    const panel = Settings{ .grain = 40, .size = 10, .grain_type = 3 };
    var powers: [3]f64 = @splat(0);
    for (&powers, [_]f32{ 0, 25, 25 }, [_]Settings{ panel, .{}, panel }) |*power, amount, input| {
        var s = input;
        s.film_grain = sg_film_grain("n6", amount);
        @memset(pixels, 0.16);
        var pic = Picture{ .pixels = pixels, .width = width, .height = height, .full_long_edge = width };
        try apply(&pic, s, std.testing.allocator);
        var mean: f64 = 0;
        for (pic.rows(0, height)) |rgb| mean += @sqrt(rgb[1]);
        mean /= width * height;
        for (pic.rows(0, height)) |rgb| power.* += (@sqrt(rgb[1]) - mean) * (@sqrt(rgb[1]) - mean);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), powers[2] / (powers[0] + powers[1]), 0.05);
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

test "Standard grain has no alternating bands in dark areas" {
    // Classic at 5616 px, Amount 60, Size 25 and Roughness 50.
    const width = 5616;
    const height = 64;
    const pixels = try std.testing.allocator.alloc(f32, width * height * 3);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0.04);
    var pic = Picture{ .pixels = pixels, .width = width, .height = height, .full_long_edge = width };
    try apply(&pic, .{ .grain = 60 }, std.testing.allocator);
    const samples = pic.rows(0, height);
    var mean: f64 = 0;
    for (samples) |rgb| mean += @sqrt(rgb[1]);
    mean /= width * height;
    for ([_]usize{ 1, width }) |stride| {
        var power: f64 = 0;
        var pairs: [7]f64 = @splat(0);
        for (0..height - 8) |y| {
            for (0..width - 8) |x| {
                const i = y * width + x;
                const delta = @sqrt(samples[i][1]) - mean;
                power += delta * delta;
                for (&pairs, 2..) |*pair, lag| pair.* += delta * (@sqrt(samples[i + lag * stride][1]) - mean);
            }
        }
        for (pairs, [_]f64{ 0.031, -0.029, 0, 0, 0, 0, 0 }) |pair, expected| {
            try std.testing.expectApproxEqAbs(expected, pair / power, 0.05);
        }
    }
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

test "grain keeps dark skin and bright sky samples inside the channel range" {
    const width = 2048;
    var pixels: [width * 6 * 3]f32 = undefined;
    var pic = Picture{ .pixels = &pixels, .width = width, .height = 6, .full_long_edge = width };
    for (0..textures.len) |kind| {
        for (pic.rows(0, 6), 0..) |*rgb, i| {
            rgb.* = if (i < width * 3) .{ 0.12, 0.06, 0.03 } else .{ 0.4, 0.7, 0.92 };
        }
        try apply(&pic, .{ .grain_type = @intCast(kind), .grain = 100 }, std.testing.allocator);
        for (pixels) |v| try std.testing.expect(v > 0 and v < 1);
        // Proximity to black must not cap the bright half of a grain
        // sample, or proximity to white the dark half.
        var brightest: f32 = 0;
        var darkest: f32 = 1;
        for (pic.rows(0, 3), pic.rows(3, 6)) |skin, sky| {
            brightest = @max(brightest, skin[2]);
            darkest = @min(darkest, sky[2]);
        }
        try std.testing.expect(brightest > 0.06 and darkest < 0.84);
    }
}

test "every grain type keeps its spacing across crops and turns at the same delivered size" {
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(f32, 480 * 320 * 3);
    defer allocator.free(buffer);
    var patch: [100][100 * 3]f32 = undefined;
    for (0..textures.len) |kind| {
        for ([_]Settings{
            .{},
            .{ .crop_ratio = 1 },
            .{ .crop_ratio = 16.0 / 9.0 },
            .{ .crop = .{ 0.4, 0.3, 0.6, 0.6 } },
            .{ .crop = .{ 0.25, 0.25, 0.75, 0.75 }, .straighten = 3 },
            .{ .crop = .{ 0.45, 0.45, 0.55, 0.55 }, .turns = 1 },
        }, 0..) |crop, i| {
            var s = crop;
            s.grain_type = @intCast(kind);
            s.grain = 70;
            s.size = 75;
            s.edge = 200;
            @memset(buffer, 0.25);
            var pic = Picture{ .pixels = buffer, .width = 480, .height = 320, .full_long_edge = 6000 };
            try develop.apply(&pic, s, allocator);
            if (s.turns == 0) {
                try std.testing.expectEqual(200, pic.width);
            } else {
                try std.testing.expect(pic.width == 133 and pic.height == 200);
            }
            // Compare the same square of pixels even when the row stride changes.
            for (&patch, 0..) |*row, y| {
                const pixels = pic.pixels[y * pic.width * 3 ..][0..row.len];
                if (i == 0) @memcpy(row, pixels) else try std.testing.expectEqualSlices(f32, row, pixels);
            }
        }
    }
}
