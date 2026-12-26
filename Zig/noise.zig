//! Smooth colour residuals independently of luminance. Use the spread of
//! each signal to distinguish small variations from coherent boundaries.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const RGB = local.RGB;
const Field = @Vector(4, f32);

const Colour = struct {
    amount: f32,
    detail: f32,

    pub fn measure(rgb: RGB) Field {
        const y = local.luminance(rgb);
        const red = rgb[0] - y;
        const blue = rgb[2] - y;
        return .{ red, blue, red * red + blue * blue, y * y };
    }

    pub fn adjust(self: Colour, rgb: RGB, mean: Field) RGB {
        const point = measure(rgb);
        const variance = @max(0, mean[2] - mean[0] * mean[0] - mean[1] * mean[1]);
        const threshold = 0.00005 + 0.01 * mean[3];
        const weight = self.amount * threshold / (threshold + variance * self.detail);
        const dr = (mean[0] - point[0]) * weight;
        const db = (mean[1] - point[1]) * weight;
        // Solve for the green residual so the correction has zero Y.
        return rgb + RGB{ dr, -(0.28804 * dr + 0.00009 * db) / 0.71187, db };
    }
};

const Luminance = struct {
    amount: f32,
    detail: f32,
    contrast: f32,
    pub const measure = local.moments;

    pub fn adjust(self: Luminance, rgb: RGB, mean: @Vector(2, f32)) RGB {
        const y = local.light(rgb);
        const variance = @max(0, mean[1] - mean[0] * mean[0]);
        const sigma = 0.001 + self.amount * 0.1;
        const noise = sigma * sigma;
        const smooth = self.amount * noise / (noise + variance * (1 + 12 * self.detail));
        // Retain local contrast where the signal exceeds the noise floor.
        const restore = self.contrast * variance / (variance + noise);
        // Opposing channel values can cancel at black. Fade the correction
        // there so that a tiny positive Y cannot amplify a colour fringe.
        const positive = local.luminance(@max(rgb, @as(RGB, @splat(0))));
        const weight = if (@reduce(.Min, rgb) < 0 and positive > 0) y * y / positive else 1;
        return local.relight(rgb, y, (mean[0] - y) * smooth * (1 - restore) * weight, 1);
    }
};

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.chroma != 0) try local.window(pic, scratch, 0.75 + s.smoothness * 0.05, Colour{
        .amount = s.chroma / 100,
        .detail = s.chroma_detail / 100,
    });
    if (s.luminance != 0) try local.window(pic, scratch, 1.5, Luminance{
        .amount = s.luminance / 100,
        .detail = s.luma_detail / 100,
        .contrast = s.luma_contrast / 100,
    });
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
