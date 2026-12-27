//! Compress distances to 18% grey, fixing both endpoints. A single gain
//! for linear RGB preserves chromaticity, including outside the display.
const std = @import("std");
const d = @import("develop.zig");
const scene = @import("import_scene.zig");

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    if (settings.neutral_profile) try d.parallel(picture, {}, rows);
}

fn rows(_: void, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end)) |*rgb| {
        const y: f32 = @floatCast(scene.luminance(.{ rgb[0], rgb[1], rgb[2] }));
        if (y <= 0 or y >= 1) continue;
        const gain = 1 + 0.36 * (0.18 - y) * (1 - y) / (0.18 + 0.64 * y);
        for (rgb) |*channel| channel.* *= gain;
    }
}

test "Neutral moves every interior grey towards mid grey without crossing or reversing" {
    var ramp: [10001][3]f32 = undefined;
    for (&ramp, 0..) |*rgb, i| rgb.* = @splat(@as(f32, @floatFromInt(i)) / 10000);
    try std.testing.expectEqual(0, d.sg_develop(@ptrCast(&ramp), ramp.len * 3, ramp.len, 1, ramp.len, &.{ .neutral_profile = true }));
    for (ramp, 0..) |rgb, i| {
        const x = @as(f32, @floatFromInt(i)) / 10000;
        try std.testing.expect(rgb[0] == rgb[1] and rgb[1] == rgb[2]);
        if (i > 0) try std.testing.expect(rgb[0] > ramp[i - 1][0]);
        if (i == 0 or i == 1800 or i == 10000)
            try std.testing.expectEqual(x, rgb[0])
        else
            try std.testing.expect(@abs(rgb[0] - 0.18) < @abs(x - 0.18));
    }
}
