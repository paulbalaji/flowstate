//! Estimate the local veil from the dark end of a root-light window.
//! Adding haze lifts shadows and reduces chroma. Removing it increases
//! local contrast most in low-contrast areas with a raised black point.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");

const Dehaze = struct {
    amount: f32,
    pub const measure = local.moments;

    pub fn adjust(self: Dehaze, rgb: local.RGB, base: @Vector(2, f32)) local.RGB {
        const y = local.light(rgb);
        if (y <= 0 or y >= 1) return rgb;
        const mean = base[0];
        const spread = @sqrt(@max(0, base[1] - mean * mean));
        const veil = std.math.clamp(mean - 1.5 * spread, 0, 1);
        const depth = @min(y, veil);
        const strength = self.amount;
        if (strength < 0) {
            const lift = -strength * (1 - y) * (2 * y + 0.6 * (mean - y)) / (1 + 1.25 * y);
            return local.relight(rgb, y, lift, 1 + strength * 1.5 * y);
        }
        const density = strength * depth / (0.7 + mean);
        return local.relight(rgb, y, -density * (1 - y), 1 + density * 1.25);
    }
};

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.dehaze == 0) return;
    try local.window(pic, scratch, 89, Dehaze{ .amount = s.dehaze / 100 });
}

test "dehaze responds to a dark surround, preserves neutral endpoints and reverses direction" {
    var data: [201 * 3]f32 = undefined;
    var pic = develop.Picture{ .pixels = &data, .width = 201, .height = 1, .full_long_edge = 201 };
    for ([_]f32{ -50, 50 }) |value| {
        @memset(&data, 0.25);
        @memset(data[0 .. 3 * 50], 0);
        @memset(data[600..], 1);
        try apply(&pic, .{ .dehaze = value }, std.testing.allocator);
        try std.testing.expectEqual(0, data[0]);
        try std.testing.expectEqual(1, data[600]);
        try std.testing.expect((data[450] - 0.25) * value < 0);
        try std.testing.expect(@abs(data[450] - 0.25) > @abs(data[180] - 0.25));
        try std.testing.expectEqual(data[450], data[452]);
    }
}
