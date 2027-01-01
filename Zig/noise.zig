//! Smooth colour residuals independently of luminance. Use the spread of
//! each signal to distinguish small variations from coherent boundaries.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const RGB = local.RGB;
const Field = @Vector(7, f32);

// Diagonal differences cancel a linear ramp. Their median estimates the
// noise floor even with a few strong edges crossing the sample grid.
pub fn noiseFloor(pic: *develop.Picture) f32 {
    const side = 32;
    var samples: [side * side]f32 = undefined;
    if (pic.width < 2 or pic.height < 2) return 0;
    for (0..side) |j| {
        const y = (2 * j + 1) * (pic.height - 1) / (2 * side);
        const a = pic.rows(y, y + 1);
        const b = pic.rows(y + 1, y + 2);
        for (0..side) |i| {
            const x = (2 * i + 1) * (pic.width - 1) / (2 * side);
            const dx = local.light(a[x]) - local.light(a[x + 1]);
            const below = local.light(b[x]) - local.light(b[x + 1]);
            samples[j * side + i] = @abs(dx - below);
        }
    }
    std.mem.sortUnstable(f32, &samples, {}, std.sort.asc(f32));
    return @min(0.04, samples[samples.len / 2] * 0.74);
}

const Colour = struct {
    pub const guide_name = "colour";
    amount: f32,
    threshold: f32,

    pub fn measure(rgb: RGB) Field {
        const y = local.luminance(rgb);
        const scale = @sqrt(@max(0.002, y));
        const red = (rgb[0] - y) / scale;
        const blue = (rgb[2] - y) / scale;
        return .{ red, blue, red * red + blue * blue, scale, scale * scale, red * scale, blue * scale };
    }

    pub fn adjust(self: Colour, rgb: RGB, mean: Field) RGB {
        const point = measure(rgb);
        const variance = @max(0, mean[2] - mean[0] * mean[0] - mean[1] * mean[1]);
        const ratio = variance / self.threshold;
        const weight = self.amount * point[3] / (1 + ratio * ratio);
        // A wider window needs an edge guide. Regress both colour
        // residuals on light, with regularisation in flat patches.
        const spread = @max(0, mean[4] - mean[3] * mean[3]);
        const slope = (point[3] - mean[3]) / (spread + 0.002);
        const dr = (mean[0] - point[0] + slope * (mean[5] - mean[3] * mean[0])) * weight;
        const db = (mean[1] - point[1] + slope * (mean[6] - mean[3] * mean[1])) * weight;
        // Solve for the green residual so the correction has zero Y.
        return rgb + RGB{ dr, -(0.28804 * dr + 0.00009 * db) / 0.71187, db };
    }
};

const Luminance = struct {
    pub const guide_name = "light";
    amount: f32,
    noise: f32,
    contrast: f32,
    detail: f32,
    pub const measure = local.moments;

    pub fn at(self: Luminance, pic: *const develop.Picture, i: usize) ?Luminance {
        const value = pic.local.amount("noise", i, self.amount);
        if (value <= 0) return null;
        const amount = value / 100;
        const floor = self.noise;
        const high = std.math.clamp(60 * (floor - 0.003), 0, 1);
        const measured = (0.01 + 2 * floor + 0.055 * high) * (0.65 + amount);
        const sigma = @max(measured, 0.022 + 0.006 * amount) * (1.4 - 0.008 * self.detail);
        var result = self;
        result.amount = @min(0.95, 0.14 + 810 * floor) * @sqrt(amount) * (1 + 0.3 * @max(0, 1 - 2 * amount));
        result.noise = sigma * sigma;
        return result;
    }

    pub fn adjust(self: Luminance, rgb: RGB, mean: @Vector(2, f32)) RGB {
        const y = local.light(rgb);
        const variance = @max(0, mean[1] - mean[0] * mean[0]);
        const smooth = self.amount * self.noise / (self.noise + variance);
        // Retain local contrast where the signal exceeds the noise floor.
        const restore = self.contrast * variance / (variance + self.noise);
        // Opposing channel values can cancel at black. Fade the correction
        // there so that a tiny positive Y cannot amplify a colour fringe.
        const positive = local.luminance(@max(rgb, @as(RGB, @splat(0))));
        const weight = if (@reduce(.Min, rgb) < 0 and positive > 0) y * y / positive else 1;
        return local.relight(rgb, y, (mean[0] - y) * smooth * (1 - restore) * weight, 1);
    }
};

// A section carries the whole picture's level. Otherwise sample the image
// after Texture and Clarity, before any local noise reduction.
pub fn detailFloor(pic: *develop.Picture) f32 {
    return pic.noise_floor orelse noiseFloor(pic);
}

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    const prepare = local.Guides.preparing(pic);
    const luma = s.luminance != 0 or !s.noise_done and pic.local.has("noise");
    if (s.chroma == 0 and !luma and !prepare) return;
    const floor = detailFloor(pic);
    pic.noise_floor = floor;
    const high = std.math.clamp(60 * (floor - 0.003), 0, 1);
    if (s.chroma != 0) {
        const sigma = (0.027 + 0.00032 * s.chroma + 7 * floor + 0.16 * high) * (1.64 - 0.0128 * s.chroma_detail);
        const radius = (3.9 + 0.046 * s.smoothness) * (1 + 100 * floor);
        try local.window(pic, scratch, radius, Colour{
            .amount = 1 - @exp(-s.chroma / (8 - 3 * high)),
            .threshold = sigma * sigma,
        });
    }
    if (luma or prepare) {
        try local.window(pic, scratch, 1.75 + 65 * floor + high, Luminance{
            .amount = s.luminance,
            .noise = floor,
            .detail = s.luma_detail,
            .contrast = 0.001 * s.luma_contrast,
        });
    }
}

test "colour noise reduction removes a blue speck without moving luminance or bleeding over a colour edge" {
    var data: [21 * 3]f32 = @splat(0.25);
    data[8] += 0.02;
    for (11..21) |i| data[i * 3 + 2] = 0.9;
    const original = data;
    var pic = develop.Picture{ .pixels = &data, .width = 21, .height = 1, .full_long_edge = 21 };
    try apply(&pic, .{ .chroma = 100, .chroma_detail = 100, .smoothness = 50 }, std.testing.allocator);
    try std.testing.expect(data[8] < 0.255);
    try std.testing.expect(data[32] < 0.255);
    for (0..21) |i| try std.testing.expectApproxEqAbs(local.luminance(original[i * 3 ..][0..3].*), local.luminance(data[i * 3 ..][0..3].*), 1e-6);
}

test "luminance detail and contrast retain structure while reducing a low contrast impulse" {
    var values: [3]f32 = undefined;
    for ([_]f32{ 0, 100, 0 }, [_]f32{ 0, 0, 100 }, &values) |detail, contrast, *v| {
        var data: [5 * 3]f32 = @splat(0.25);
        @memset(data[6..9], 0.31);
        var pic = develop.Picture{ .pixels = &data, .width = 5, .height = 1, .full_long_edge = 5 };
        try apply(&pic, .{ .luminance = 75, .luma_detail = detail, .luma_contrast = contrast }, std.testing.allocator);
        v.* = data[6];
        try std.testing.expect(v.* > 0.25 and v.* < 0.31);
    }
    try std.testing.expect(values[0] < values[1] and values[0] < values[2]);
}
