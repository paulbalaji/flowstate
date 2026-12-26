//! Texture follows fine colour differences, including isoluminant detail.
//! Measure spread in root light to reduce overshoot at strong transitions.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const RGB = local.RGB;
const Field = @Vector(4, f32);

const Texture = struct {
    amount: f32,

    pub fn measure(rgb: RGB) Field {
        const root = @sqrt(@max(@as(RGB, @splat(0)), rgb));
        const y = local.luminance(root);
        return .{ root[0], root[1], root[2], y * y };
    }

    pub fn adjust(self: Texture, rgb: RGB, base: Field) RGB {
        const mean = RGB{ base[0], base[1], base[2] };
        const y = local.luminance(mean);
        const variance = @max(0, base[3] - y * y);
        const strength: RGB = @splat(self.amount / (1 + 170 * variance));
        const root = @sqrt(@max(@as(RGB, @splat(0)), rgb));
        const delta = (root - mean) * strength;
        return rgb + delta * (root + @max(root + delta, @as(RGB, @splat(0))));
    }
};

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.texture == 0) return;
    const amount = s.texture * @as(f32, if (s.texture > 0) 0.0102 else 0.0084);
    try local.window(pic, scratch, 21, Texture{ .amount = amount });
}

test "texture reveals or softens fine blue detail on a flat red and green field" {
    for ([_]f32{ -50, 50 }) |value| {
        var data: [61 * 3]f32 = @splat(0.25);
        data[92] = 0.28;
        var pic = develop.Picture{ .pixels = &data, .width = 61, .height = 1, .full_long_edge = 61 };
        try apply(&pic, .{ .texture = value }, std.testing.allocator);
        try std.testing.expect((data[92] - 0.28) * value > 0);
        try std.testing.expectEqual(0.25, data[91]);
        try std.testing.expectEqual(0.25, data[2]);
    }
}
