//! Texture follows fine colour differences, including isoluminant detail.
//! Measure spread in root light to reduce overshoot at strong transitions.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const RGB = local.RGB;
const Field = @Vector(6, f32);

pub const radius = 21;

pub fn scratchBytes(width: usize, height: usize) usize {
    return width * local.windowRows(width, height, radius) * @sizeOf(Field);
}

const Texture = struct {
    pub const guide_name = "texture";
    amount: f32,

    pub fn at(self: Texture, pic: *const develop.Picture, i: usize) ?Texture {
        const value = pic.local.amount("texture", i, self.amount);
        return if (value == 0) null else .{ .amount = strength(value) };
    }

    pub fn measure(rgb: RGB) Field {
        const root = @sqrt(@max(@as(RGB, @splat(0)), rgb));
        const y = local.luminance(root);
        return .{ root[0], root[1], root[2], root[0] * y, root[1] * y, root[2] * y };
    }

    pub fn adjust(self: Texture, rgb: RGB, base: Field) RGB {
        const mean = RGB{ base[0], base[1], base[2] };
        const y = local.luminance(mean);
        // Predict the part of each channel that follows local brightness.
        // A strong edge should suppress only correlated variations. Colour
        // detail crossing the edge still receives the full adjustment.
        const covariance = RGB{ base[3], base[4], base[5] } - mean * @as(RGB, @splat(y));
        const variance = @max(0, local.luminance(covariance));
        const root = @sqrt(@max(@as(RGB, @splat(0)), rgb));
        const slope = (local.luminance(root) - y) / (variance + 0.006);
        const residual = root - mean - covariance * @as(RGB, @splat(slope));
        const delta = residual * @as(RGB, @splat(self.amount / (1 + 4 * variance)));
        return rgb + delta * (root + @max(root + delta, @as(RGB, @splat(0))));
    }
};

// Compress both tails so doubling the setting near its limit adds
// less fine contrast than doubling a small adjustment.
pub fn strength(value: f32) f32 {
    const slope: f32 = if (value > 0) 0.013 else 0.0105;
    return value * slope / (1 + 0.005 * @abs(value));
}

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.texture == 0 and !pic.local.has("texture") and !local.Guides.preparing(pic)) return;
    try local.window(pic, scratch, radius, Texture{ .amount = s.texture });
}

test "texture reveals or softens fine blue detail across a strong brightness edge" {
    for ([_]f32{ -50, 50 }) |value| {
        var data: [61 * 3]f32 = @splat(0.25);
        for (0..30) |i| @memset(data[3 * i ..][0..2], 0.04);
        data[92] = 0.28;
        var pic = develop.Picture{ .pixels = &data, .width = 61, .height = 1, .full_long_edge = 61 };
        try apply(&pic, .{ .texture = value }, std.testing.allocator);
        try std.testing.expect((data[92] - 0.28) * value > 0.4);
        try std.testing.expect(@abs(data[91] - 0.25) < 0.025);
        try std.testing.expectEqual(0.25, data[2]);
    }
}

test "Texture across row and column boundaries matches a single window with the same surround" {
    const allocator = std.testing.allocator;
    // Just over eight megapixels, with odd dimensions on both axes.
    const side = 2897;
    const pixels = try allocator.alloc(f32, 3 * side * side);
    defer allocator.free(pixels);
    var whole = develop.Picture{ .pixels = pixels, .width = side, .height = side, .full_long_edge = side };
    for (pixels, 0..) |*v, i| v.* = @as(f32, @floatFromInt(1 + (i * 43) % 173)) / 173;

    const size = 151;
    const start = (side - size) / 2;
    var data: [3 * size * size]f32 = undefined;
    var patch = develop.Picture{ .pixels = &data, .width = size, .height = size, .full_long_edge = size };
    for (0..size) |y| @memcpy(patch.rows(y, y + 1), whole.rows(start + y, start + y + 1)[start..][0..size]);
    try apply(&patch, .{ .texture = 100 }, allocator);
    try apply(&whole, .{ .texture = 100 }, allocator);
    for (radius..size - radius) |y| {
        const expected = patch.rows(y, y + 1)[radius .. size - radius];
        const actual = whole.rows(start + y, start + y + 1)[start + radius .. start + size - radius];
        try std.testing.expectEqualSlices([3]f32, expected, actual);
    }
}
