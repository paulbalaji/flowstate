//! Local midtone contrast. Suppress broad halos at large changes in light.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");

const Clarity = struct {
    amount: f32,
    pub const measure = local.moments;

    pub fn adjust(self: Clarity, rgb: local.RGB, base: @Vector(2, f32)) local.RGB {
        const y = local.light(rgb);
        const mean = base[0];
        const spread = @sqrt(@max(0, base[1] - mean * mean));
        const edge = y - mean;
        const fade = std.math.clamp(@min(y, 1 - y) * 8, 0, 1);
        const lift = if (self.amount > 0)
            edge * 1.4 / (1 + 10 * spread)
        else
            edge * 0.65 * std.math.clamp(mean * 2, 0, 1);
        return local.relight(rgb, y, self.amount * fade * lift, 1);
    }
};

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.clarity == 0) return;
    const native = @min(144, @as(f32, @floatFromInt(pic.full_long_edge)) * 0.025);
    try local.window(pic, scratch, native, Clarity{ .amount = s.clarity / 100 });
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
