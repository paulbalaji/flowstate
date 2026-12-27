//! Softening follows a narrow blur in linear light. Positive Clarity
//! responds to detail over a larger surround.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const surround = @import("surround.zig");

const Soften = struct {
    pub const guide_name = "soften";
    amount: f32,
    pub const sigma = 0.014;

    pub fn at(self: Soften, pic: *const develop.Picture, i: usize) ?Soften {
        const value = pic.local.amount("clarity", i, self.amount);
        return if (value >= 0) null else .{ .amount = softening(value / 100) };
    }

    pub fn measure(_: Soften, tile: surround.Tile) @Vector(1, f32) {
        return .{std.math.clamp(local.luminance(tile.average()), 0, 1)};
    }

    pub fn adjust(self: Soften, rgb: local.RGB, base: @Vector(1, f32)) local.RGB {
        const y = local.light(rgb);
        if (y <= 0.06 or y >= 1) return rgb;
        const gain = @min(0.77, 2.65 * (y - 0.06), 1.48 * (1 - y));
        const difference = base[0] - y * y;
        const lift = difference / (1 + 0.85 * @max(0, difference));
        return local.relight(rgb, y, self.amount * gain * lift, 1);
    }
};

const Enhance = struct {
    amount: f32,
    pub const guide_name = "enhance";
    const Field = @Vector(2, f32);
    pub const sigma = 0.16;

    pub fn at(self: Enhance, pic: *const develop.Picture, i: usize) ?Enhance {
        const value = pic.local.amount("clarity", i, self.amount);
        return if (value <= 0) null else .{ .amount = value / 100 };
    }

    pub fn measure(_: Enhance, tile: surround.Tile) Field {
        return .{ @min(1, local.light(tile.average())), 0 };
    }

    // Opposing differences cancel smooth gradients. Measure them on
    // averaged patches at the same fraction of the frame at either size.
    // A lone hard edge contributes less than repeated moderate detail.
    pub fn prepare(data: []Field, _: []Field, w: usize, h: usize) void {
        for (0..h) |y| {
            const j = @min(y + 1, h - 1);
            for (0..w) |x| {
                const i = @min(x + 1, w - 1);
                const top = data[y * w + x][0] - data[y * w + i][0];
                const bottom = data[j * w + x][0] - data[j * w + i][0];
                const t = (top - bottom) / 0.032;
                const weight = 2 * t / (1 + t * t);
                data[y * w + x][1] = weight * weight;
            }
        }
    }

    pub fn adjust(self: Enhance, rgb: local.RGB, base: Field) local.RGB {
        const y = local.light(rgb);
        if (y <= 0 or y >= 1) return rgb;
        // Increase contrast about the surround without moving either
        // endpoint. Keep the contribution of isolated steps small.
        const diff = y - base[0];
        const t = 4.6 * base[1] * diff;
        const gain = t / @sqrt(1 + 1.6 * t * t);
        const contrast = 2 * gain * y * (1 - y) / (1 + gain * (2 * y - 1));
        const fade = @min(1, 8 * y, 8 * (1 - y));
        const lift = 0.2 * fade * diff / (1 + 500 * diff * diff);
        return local.relight(rgb, y, self.amount * (contrast + lift), 1);
    }
};

pub fn softening(amount: f32) f32 {
    // A unit blend keeps the response increasing even on a white surround.
    return -1.68 * amount / (1 - 0.68 * amount);
}

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    var negative = s.clarity < 0;
    var positive = s.clarity > 0;
    for (pic.local.layers) |layer| {
        const value = layer.mask.edits.clarity * layer.scale;
        negative = negative or value < 0;
        positive = positive or value > 0;
    }
    if (pic.guides) |g| if (g.phase == .scene) {
        if (!negative) try surround.apply(pic, scratch, Soften{ .amount = 0 });
        if (!positive) try surround.apply(pic, scratch, Enhance{ .amount = 0 });
    };
    if (negative) try surround.apply(pic, scratch, Soften{ .amount = s.clarity });
    if (positive) try surround.apply(pic, scratch, Enhance{ .amount = s.clarity });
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

test "positive clarity leaves plain grey unchanged across the tonal range" {
    var data: [128 * 3 * 8]f32 = undefined;
    var pic = develop.Picture{ .pixels = &data, .width = 128, .height = 8, .full_long_edge = 640 };
    for ([_]f32{ 0.01, 0.25, 0.5, 0.9 }) |grey| {
        @memset(&data, grey);
        try apply(&pic, .{ .clarity = 100 }, std.testing.allocator);
        for (data) |channel| try std.testing.expectApproxEqAbs(grey, channel, 1e-6);
    }
}
