//! Softening follows a narrow blur in linear light. Positive Clarity
//! responds over much larger distances, mostly to similar tones.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const surround = @import("surround.zig");

const Soften = struct {
    strength: f32,
    pub const sigma = 0.014;

    pub fn measure(_: Soften, tile: surround.Tile) @Vector(1, f32) {
        return .{std.math.clamp(local.luminance(tile.average()), 0, 1)};
    }

    pub fn adjust(self: Soften, rgb: local.RGB, base: @Vector(1, f32)) local.RGB {
        const y = local.light(rgb);
        if (y <= 0.06 or y >= 1) return rgb;
        const gain = @min(0.69, 2.23 * (y - 0.06), 1.48 * (1 - y));
        const difference = base[0] - y * y;
        const lift = difference / (1 + 0.85 * @max(0, difference));
        return local.relight(rgb, y, self.strength * gain * lift, 1);
    }
};

const Enhance = struct {
    amount: f32,
    pub const measure = local.moments;

    pub fn adjust(self: Enhance, rgb: local.RGB, base: @Vector(2, f32)) local.RGB {
        const y = local.light(rgb);
        const mean = base[0];
        // Raise contrast in textured midtones. Gate out smooth noise
        // and broad steps before limiting the contribution of outliers.
        const variance = @max(0, base[1] - mean * mean);
        const difference = y - mean;
        const v = 150 * variance;
        const weight = v / ((v + 0.15) * (1 + v * v * v));
        const lift = weight * difference / (1 + 100 * difference * difference);
        // Keep the contrast pivot steady in smooth areas. At edges use
        // the pixel itself, so neither plateau borrows its neighbour's tone.
        const anchor = y - difference / (1 + 8 * v);
        const contrast = (2.07 - 0.57 * y) * y * @max(0, 1 - y) * (anchor - 0.4);
        const fade = std.math.clamp(@min(y, 1 - y) * 8, 0, 1);
        // Ease into the darkening before relight fades the correction at
        // black. Otherwise a rising shadow ramp can turn back on itself.
        const toe = y * y / (y * y + 0.000225);
        return local.relight(rgb, y, self.amount * toe * (contrast + 0.55 * fade * lift), 1);
    }
};

pub fn softening(amount: f32) f32 {
    // A unit blend keeps the response increasing even on a white surround.
    return -1.68 * amount / (1 - 0.68 * amount);
}

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.clarity == 0) return;
    const amount = s.clarity / 100;
    if (amount < 0) return surround.apply(pic, scratch, Soften{ .strength = softening(amount) });
    const native = @min(144, @as(f32, @floatFromInt(pic.full_long_edge)) * 0.025);
    try local.window(pic, scratch, native, Enhance{ .amount = amount });
}

test "clarity follows the surround and agrees after reducing a step edge" {
    for ([_]f32{ -50, 50 }) |amount| {
        var result: [2]f32 = undefined;
        for ([_]usize{ 200, 400 }, &result) |w, *v| {
            var data: [400 * 3]f32 = @splat(0.16);
            @memset(data[w / 2 * 3 ..], 0.36);
            var pic = develop.Picture{ .pixels = data[0 .. w * 3], .width = w, .height = 1, .full_long_edge = 400 };
            try apply(&pic, .{ .clarity = amount }, std.testing.allocator);
            v.* = data[w / 2 * 3];
            if (w == 400) v.* = (v.* + data[w / 2 * 3 + 3]) / 2;
            try std.testing.expect((v.* - 0.36) * amount > 0);
            try std.testing.expectApproxEqAbs(@as(f32, 0.16), data[0], 1e-5);
        }
        try std.testing.expectApproxEqAbs(result[0], result[1], 0.003);
    }
}

test "maximum clarity keeps adjacent grey steps ordered against a contrasting surround" {
    var data: [1024 * 3]f32 = undefined;
    var pic = develop.Picture{ .pixels = &data, .width = 1024, .height = 1, .full_long_edge = 1024 };
    for ([_]f32{ -100, 100 }) |amount| {
        for ([_]f32{ 0, 0.49, 1.25 }) |background| {
            @memset(&data, background);
            // Put both steps in one map cell. The brighter step must stay
            // brighter on either side of a dark or light surround.
            @memset(data[510 * 3 .. 511 * 3], 0.16);
            @memset(data[511 * 3 .. 512 * 3], 0.18);
            try apply(&pic, .{ .clarity = amount }, std.testing.allocator);
            try std.testing.expect(data[511 * 3] > data[510 * 3]);
            if (background > 1) try std.testing.expectEqual(background, data[0]);
        }
    }
}
