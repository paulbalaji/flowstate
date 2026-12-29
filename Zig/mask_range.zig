//! A limit multiplies the completed (possibly inverted) mask. Work in
//! upright, unedited BrushGuide bytes, never the display or cropped photo.
const std = @import("std");
const brush = @import("brush.zig");
const RGB = @Vector(3, f32);
const Point = @Vector(2, f32);
pub const Pixel = [4]u8;

pub const Guide = struct {
    rgba: []const Pixel,
    width: u32,
    height: u32,

    pub fn init(pixels: []const Pixel, width: u32, height: u32) !Guide {
        if (width == 0 or height == 0 or @as(u64, width) * height != pixels.len) return error.InvalidMask;
        return .{ .rgba = pixels, .width = width, .height = height };
    }

    fn noise(self: Guide) f32 {
        return brush.guideNoise(self.rgba.ptr, self.width, self.height);
    }

    pub fn pick(self: Guide, start: Point, end: Point) ![3]f32 {
        for ([2]Point{ start, end }) |p| {
            if (!brush.unit(p[0]) or !brush.unit(p[1])) return error.InvalidMask;
        }
        const scale = Point{ @floatFromInt(self.width), @floatFromInt(self.height) };
        return brush.sample(self.rgba.ptr, self.width, self.height, start * scale, end * scale);
    }

    pub fn threshold(self: Guide) u32 {
        return @intFromFloat(@round(18 + 3 * self.noise()));
    }

    // Median of the centre and its four neighbours, then a weighted
    // average within two pixels. Skip neighbours across a colour edge.
    pub fn filtered(self: Guide, x: u32, y: u32, limit: u32) Pixel {
        const i = @as(usize, y) * self.width + x;
        const a = rgb(self.rgba[if (x == 0) i else i - 1]);
        const b = rgb(self.rgba[if (x + 1 == self.width) i else i + 1]);
        const c = rgb(self.rgba[if (y == 0) i else i - self.width]);
        const d = rgb(self.rgba[if (y + 1 == self.height) i else i + self.width]);
        const lo = @max(@min(a, b), @min(c, d));
        const hi = @min(@max(a, b), @max(c, d));
        const centre = @min(@max(rgb(self.rgba[i]), @min(lo, hi)), @max(lo, hi));
        var sum: Triple = @splat(0);
        var total: u32 = 0;
        for (y -| 2..@min(self.height, y + 3)) |row| {
            for (x -| 2..@min(self.width, x + 3)) |col| {
                const v = rgb(self.rgba[row * self.width + col]);
                const w = limit -| @reduce(.Max, @max(v, centre) - @min(v, centre));
                sum += v * @as(Triple, @splat(w));
                total += w;
            }
        }
        const result = if (total == 0) centre else (sum + @as(Triple, @splat(total / 2))) / @as(Triple, @splat(total));
        return .{ @intCast(result[0]), @intCast(result[1]), @intCast(result[2]), 255 };
    }
    const Triple = @Vector(3, u32);
    fn rgb(pixel: Pixel) Triple {
        return @as(@Vector(3, u8), pixel[0..3].*);
    }
};

fn luma(rgb: RGB) f32 {
    return @reduce(.Add, rgb * RGB{ 0.2126, 0.7152, 0.0722 });
}

// Same layout as Range in mask_range.metal. The handles and Width use 0...100.
// No picks means brightness. An unfinished colour pick has no active limit.
pub const Range = extern struct {
    low: f32 = 0,
    high: f32 = 100,
    width: f32 = 50,
    count: u32 = 0,
    picks: [5][3]f32 = @splat(@splat(0)),

    pub fn validate(self: Range) !void {
        if (!(self.low >= 0 and self.low <= self.high and self.high <= 100 and self.width >= 0 and self.width <= 100) or self.count > self.picks.len) return error.InvalidMask;
        for (self.picks) |pick| {
            for (pick) |c| if (!(c >= 0 and c <= 255.001)) return error.InvalidMask;
        }
    }

    pub fn add(self: *Range, sample: [3]f32) !void {
        if (self.count >= self.picks.len) return error.InvalidMask;
        for (sample) |c| if (!(c >= 0 and c <= 255.001)) return error.InvalidMask;
        self.picks[self.count] = sample;
        self.count += 1;
    }

    pub fn weight(self: Range, pixel: Pixel) f32 {
        const rgb: RGB = @floatFromInt(@as(@Vector(3, u8), pixel[0..3].*));
        var distance: f32 = 0;
        if (self.count == 0) {
            const y = luma(rgb) * (100.0 / 255.0);
            distance = @max(self.low - y, y - self.high) / 12;
        } else {
            // Remove most of the common light change so shaded leaves
            // still match. Keep some to distinguish neutral tones.
            var nearest: f32 = std.math.inf(f32);
            for (self.picks[0..self.count]) |pick| {
                const delta = rgb - @as(RGB, pick);
                const d = delta - @as(RGB, @splat(0.8 * luma(delta)));
                nearest = @min(nearest, @reduce(.Add, d * d));
            }
            const radius = 12 + 0.65 * self.width;
            distance = (@sqrt(nearest) - 0.4 * radius) / (0.6 * radius);
        }
        const t = std.math.clamp(distance, 0, 1);
        return 1 - t * t * (3 - 2 * t);
    }
};

// Regress the finished match on local RGB. One fit per overlapping
// square, interpolated at the pixel, keeps thin lines from cutting holes
// in the selection without blurring across a large colour change.
pub const Fit = @Vector(4, f32);
const step = 16;

pub fn columns(n: u32) u32 {
    return (n - 1 + step - 1) / step + 1;
}

fn rangeRGB(px: Pixel) RGB {
    return @floatFromInt(@as(@Vector(3, u8), px[0..3].*));
}

fn fit(guide: Guide, weights: []const u16, x: u32, y: u32) Fit {
    var sum: RGB = @splat(0);
    var weighted: RGB = @splat(0);
    var square: f32 = 0;
    var total: f32 = 0;
    var n: f32 = 0;
    for (y -| step..@min(guide.height, y + step + 1)) |row| {
        for (x -| step..@min(guide.width, x + step + 1)) |col| {
            const i = row * guide.width + col;
            const rgb = rangeRGB(guide.rgba[i]);
            const w = @as(f32, @floatFromInt(weights[i])) / 65535;
            sum += rgb;
            weighted += rgb * @as(RGB, @splat(w));
            total += w;
            square += @reduce(.Add, rgb * rgb);
            n += 1;
        }
    }
    const mean = sum / @as(RGB, @splat(n));
    const variance = @max(0, square - @reduce(.Add, mean * sum));
    const covariance = weighted - mean * @as(RGB, @splat(total));
    var slope = covariance / @as(RGB, @splat(variance + 3600 * n));
    // At a strong colour edge, project onto the line between the selected
    // and unselected means. Taper off when either side covers less than
    // about a tenth of the patch. Weight by separation to the fourth power
    // so noise in a weak channel has little say in the mixture.
    const fraction = total / n;
    const delta = covariance / @as(RGB, @splat(n * @max(0.1, fraction * (1 - fraction))));
    const spread = @reduce(.Max, delta) - @reduce(.Min, delta);
    if (spread > 100) {
        const axis = delta * delta * delta * delta * delta;
        const projection = axis / @as(RGB, @splat(@reduce(.Add, axis * delta)));
        const t = @min(1, (spread - 100) / 80);
        slope += (projection - slope) * @as(RGB, @splat(t * t * (3 - 2 * t)));
    }
    return .{ slope[0], slope[1], slope[2], fraction - @reduce(.Add, slope * mean) };
}

fn mix(a: Fit, b: Fit, pos: u32) Fit {
    const t = @as(f32, @floatFromInt(pos % step)) / step;
    return a + (b - a) * @as(Fit, @splat(t));
}

// Pass the filtered guide. Finish before intersecting with the shape.
// The same plane can then serve every exposure change.
pub fn refine(guide: Guide, weights: []u16, scratch: []Fit) !void {
    const stride = columns(guide.width);
    const rows = columns(guide.height);
    if (weights.len != guide.rgba.len or scratch.len < @as(usize, stride) * rows) return error.InvalidMask;
    for (0..rows) |y| for (0..stride) |x| {
        scratch[y * stride + x] = fit(guide, weights, @intCast(x * step), @intCast(y * step));
    };
    for (guide.rgba, weights, 0..) |pixel, *w, i| {
        const x: u32 = @intCast(i % guide.width);
        const y: u32 = @intCast(i / guide.width);
        const a = (y / step) * stride;
        const b = @min(y / step + 1, rows - 1) * stride;
        const left = x / step;
        const right = @min(left + 1, stride - 1);
        const line = mix(mix(scratch[a + left], scratch[a + right], x), mix(scratch[b + left], scratch[b + right], x), y);
        const rgb = rangeRGB(pixel);
        const value = @reduce(.Add, line * Fit{ rgb[0], rgb[1], rgb[2], 1 });
        w.* = @intFromFloat(@round(65535 * std.math.clamp(value, 0, 1)));
    }
}

test "a bright noise spike does not punch a hole in a shadow selection" {
    var pixels: [25]Pixel = @splat(.{ 50, 50, 50, 255 });
    pixels[12] = .{ 245, 245, 245, 255 };
    const guide = try Guide.init(&pixels, 5, 5);
    const range = Range{ .high = 25 };
    try std.testing.expectEqual(@as(f32, 1), range.weight(guide.filtered(2, 2, 12)));
}

test "a bright noise spike does not break a colour match or spill across an edge" {
    const other = Pixel{ 196, 196, 196, 255 };
    for ([_]Pixel{
        .{ 188, 127, 99, 255 },
        .{ 83, 122, 49, 255 },
        .{ 93, 162, 233, 255 },
        .{ 251, 30, 159, 255 },
    }) |colour| {
        var pixels: [50]Pixel = @splat(other);
        for (0..5) |y| @memset(pixels[y * 10 ..][0..5], colour);
        pixels[22] = .{ 255, 255, 255, 255 };
        const guide = try Guide.init(&pixels, 10, 5);
        var range = Range{};
        try range.add(try guide.pick(.{ 0.2, 0.45 }, .{ 0.28, 0.55 }));
        try std.testing.expectEqual(@as(f32, 1), range.weight(guide.filtered(2, 2, 54)));
        try std.testing.expectEqual(@as(f32, 1), range.weight(guide.filtered(4, 2, 54)));
        try std.testing.expectEqual(@as(f32, 0), range.weight(guide.filtered(5, 2, 54)));
    }
}

test "a thin grey pole stays darker than the sky after darkening bright areas" {
    const sky: Pixel = .{ 195, 195, 195, 255 };
    const pole: Pixel = .{ 135, 135, 135, 255 };
    var pixels: [65 * 33]Pixel = @splat(sky);
    for (0..33) |y| pixels[y * 65 + 32] = pole;
    const limit = Range{ .low = 70 };
    var weights: [pixels.len]u16 = undefined;
    for (&weights, pixels) |*w, pixel| w.* = @intFromFloat(@round(65535 * limit.weight(pixel)));
    var scratch: [columns(65) * columns(33)]Fit = undefined;
    try refine(try Guide.init(&pixels, 65, 33), &weights, &scratch);
    const i = 16 * 65 + 32;
    const pole_gain = @exp2(-1.5 * @as(f32, @floatFromInt(weights[i])) / 65535);
    const sky_gain = @exp2(-1.5 * @as(f32, @floatFromInt(weights[i + 2])) / 65535);
    // Linearise the two grey values before applying local Exposure.
    try std.testing.expect(std.math.pow(f32, (135.0 + 14.025) / (195.0 + 14.025), 2.4) * pole_gain < sky_gain);
    try std.testing.expect(weights[i + 2] > 60000);
}

test "darkening blue leaves no bright rim or dark spill across a two-colour edge" {
    const sky: Pixel = .{ 35, 160, 250, 255 };
    const wall: Pixel = .{ 135, 90, 115, 255 };
    var pixels: [65 * 33]Pixel = @splat(wall);
    for (0..33) |y| {
        @memset(pixels[y * 65 ..][0..32], sky);
        pixels[y * 65 + 31] = .{ 58, 145, 245, 255 };
    }
    var limit = Range{};
    try limit.add(rangeRGB(sky));
    var weights: [pixels.len]u16 = undefined;
    for (&weights, pixels) |*w, pixel| w.* = @intFromFloat(@round(65535 * limit.weight(pixel)));
    var scratch: [columns(65) * columns(33)]Fit = undefined;
    try refine(try Guide.init(&pixels, 65, 33), &weights, &scratch);
    const edge = 16 * 65 + 32;
    try std.testing.expect(weights[edge - 1] > 61000);
    try std.testing.expect(weights[edge] < 4500);
}
