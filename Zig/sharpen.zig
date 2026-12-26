//! Sharpen luminance in root light. Masking selects edges while Detail
//! admits weaker texture. Limit large lifts near high contrast transitions.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");

const Sharpen = struct {
    amount: f32,
    detail: f32,
    mask: f32,
    pub const measure = local.moments;

    pub fn adjust(self: Sharpen, rgb: local.RGB, mean: @Vector(2, f32)) local.RGB {
        const y = local.light(rgb);
        const variance = @max(0, mean[1] - mean[0] * mean[0]);
        const edge = variance / (variance + self.mask * self.mask + 1e-9);
        const texture = 1 + self.detail / (1 + 400 * variance);
        const difference = y - mean[0];
        const lift = self.amount * edge * texture * difference / @sqrt(1 + 100 * difference * difference);
        const fade = std.math.clamp(8 * @min(y, 1 - y), 0, 1);
        return local.relight(rgb, y, lift * fade, 1);
    }
};

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.sharpen == 0) return;
    if (!(s.radius >= 0.5 and s.radius <= 3)) return error.InvalidPicture;
    try local.window(pic, scratch, s.radius, Sharpen{
        .amount = s.sharpen / 100,
        .detail = s.detail / 150,
        .mask = s.masking / 1000,
    });
}

test "masking rejects weak ripples but sharpens a strong edge" {
    for ([_]f32{ 0, 100 }) |mask| {
        var data: [11 * 3]f32 = @splat(0.25);
        @memset(data[6..9], 0.251);
        @memset(data[21..], 0.6);
        var pic = develop.Picture{ .pixels = &data, .width = 11, .height = 1, .full_long_edge = 11 };
        try apply(&pic, .{ .sharpen = 100, .masking = mask, .radius = 1.5 }, std.testing.allocator);
        try std.testing.expect(if (mask == 0) data[6] > 0.2515 else data[6] < 0.25101);
        try std.testing.expect(data[18] < 0.24 and data[21] > 0.61);
        try std.testing.expectEqual(data[21], data[23]);
    }
}
