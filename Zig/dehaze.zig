//! Estimate the veil from a smoothed dark channel. A bright patch next to
//! deep shadows needs less correction than the same patch in mist.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const surround = @import("surround.zig");
const Field = @Vector(3, f32);
const RGB = local.RGB;

// Limit the change of chroma at the new luminance. Keep headroom in the
// brightest channel and leave existing out-of-range values available.
fn veil(rgb: RGB, ratio: f32, saturation: f32) RGB {
    const y = local.luminance(rgb);
    const lo = @reduce(.Min, rgb);
    const hi = @reduce(.Max, rgb);
    const target = if (y <= 0 or y >= 1) y else std.math.clamp(y * ratio * ratio, @min(y, 1e-7), @max(y, 0.99997));
    var gain = ratio * saturation;
    if (lo < y) gain = @min(gain, (target - @min(1e-6, lo)) / (y - lo));
    if (hi > y) gain = @min(gain, (@max(0.99997, hi) - target) / (hi - y));
    return @as(RGB, @splat(target)) + (rgb - @as(RGB, @splat(y))) * @as(RGB, @splat(gain));
}

const Haze = struct {
    pub const guide_name = "haze";
    amount: f32,
    pub const sigma = 0.08;

    pub fn at(self: Haze, pic: *const develop.Picture, i: usize) ?Haze {
        const value = pic.local.amount("dehaze", i, self.amount);
        return if (value == 0) null else .{ .amount = value / 100 };
    }

    pub fn measure(_: Haze, tile: surround.Tile) Field {
        // Average before taking minima so a single noisy site cannot set the veil.
        const step = @max(1, (tile.width + 2) / 4);
        var dark: f32 = 1;
        var total: f32 = 0;
        var y: usize = 0;
        while (y < tile.height) : (y += step) {
            var x: usize = 0;
            while (x < tile.width) : (x += step) {
                const patch = surround.Tile{
                    .picture = tile.picture,
                    .x = tile.x + x,
                    .y = tile.y + y,
                    .width = @min(step, tile.width - x),
                    .height = @min(step, tile.height - y),
                };
                const rgb = patch.average();
                dark = @min(dark, @reduce(.Min, rgb));
                total += local.luminance(rgb) * @as(f32, @floatFromInt(patch.width * patch.height));
            }
        }
        const light = std.math.clamp(total / @as(f32, @floatFromInt(tile.width * tile.height)), 0, 1);
        return .{ @sqrt(@max(0, dark)), @sqrt(light), light };
    }

    pub fn prepare(data: []Field, tmp: []Field, w: usize, h: usize) void {
        // Extend darkness to the surrounding 1.2% of the long edge.
        const radius = (@max(w, h) * 3 + 128) / 256;
        for (0..h) |y| {
            for (0..w) |x| {
                var dark = data[y * w + x][0];
                for (x -| radius..@min(x + radius + 1, w)) |i| dark = @min(dark, data[y * w + i][0]);
                tmp[y * w + x][0] = dark;
            }
        }
        for (0..h) |y| {
            for (0..w) |x| {
                var dark = tmp[y * w + x][0];
                for (y -| radius..@min(y + radius + 1, h)) |j| dark = @min(dark, tmp[j * w + x][0]);
                data[y * w + x][0] = dark;
            }
        }
    }

    pub fn adjust(self: Haze, rgb: RGB, base: Field) RGB {
        const y = @min(1, local.light(rgb));
        const v = std.math.clamp(base[0], 0, 1);
        const m = std.math.clamp(base[1], 0, 1);
        // A black edge can inflate the variance even in a flat region.
        const spread = @min(@sqrt(@max(0, base[2] - m * m)), 2 * @max(0, m - v));
        const dark = @sqrt(std.math.clamp(@reduce(.Min, rgb), 0, 1)) - y;
        const bright = @sqrt(std.math.clamp(@reduce(.Max, rgb), 0, 1)) - y;
        const a = self.amount;
        // Measure the separation from the dark channel and the
        // displacement of the colour range from neutral. These distinguish
        // a dark, saturated subject from a weak veil in a pale surround.
        const contrast = v * (y - v);
        const gap = m - v;
        const density = if (a > 0)
            0.24 - 0.59 * y + 1.91 * v - 1.15 * contrast - 0.24 * gap +
                1.34 * spread + 0.42 * (dark + bright) + a * (0.22 + 1.66 * v - y)
        else
            0.92 - 2.1 * y + 2.51 * v + 3.14 * contrast + 1.59 * gap +
                spread + 0.95 * (dark + bright) - a * (0.14 + 0.79 * v - 0.25 * y);
        const chroma = if (a > 0)
            0.1 + 0.67 * y + 1.3 * v - 0.7 * (gap + spread) + 1.3 * dark + 0.35 * bright + a * (0.24 * v - 0.11)
        else
            -0.53 + 2 * y + 0.08 * v + 0.34 * gap - 1.68 * spread + 1.8 * (dark + bright) - a * (0.34 + 3.6 * v);
        // Smooth the guide in skies, reverting to the pixel near edges.
        // Limit the correction by the pixel's own headroom at white.
        const delta = m - y;
        const guide = if (a > 0) y + delta / (1 + 1000 * delta * delta + 60 * spread * spread) else y;
        const square = guide * guide;
        const headroom = if (a > 0) @min(1 - square * square * square, 12 * (1 - y)) else 1;
        // A dark channel well below the local range is evidence of
        // clear detail. Protect the dark side of a bright surround.
        // When adding haze, discount the separation due to colour.
        const clear = @max(0, gap - spread);
        const damping = if (a > 0)
            48 * clear * clear * @max(0, delta)
        else
            24 * @max(0, gap - spread + dark + bright) * (bright - dark);
        const ratio = 1 / (guide + (1 - guide) * @exp(a * headroom * @max(0, density) / (1 + damping)));
        return veil(rgb, ratio, @exp(a * std.math.clamp(chroma, -1, 2.5)));
    }
};

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.dehaze == 0 and !pic.local.has("dehaze") and !(pic.guides != null and pic.guides.?.phase == .scene)) return;
    try surround.apply(pic, scratch, Haze{ .amount = s.dehaze });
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

test "strong dehaze keeps saturated colours in gamut and in channel order" {
    for ([_]f32{ -100, 100 }) |amount| {
        var pixels = [_]f32{ 0.001, 0.12, 0.99, 0.3, 0.8, 0.99 };
        var pic = develop.Picture{ .pixels = &pixels, .width = 2, .height = 1, .full_long_edge = 2 };
        try apply(&pic, .{ .dehaze = amount }, std.testing.allocator);
        for (pic.rows(0, 1)) |rgb| {
            try std.testing.expect(0 < rgb[0] and rgb[0] < rgb[1] and rgb[1] < rgb[2] and rgb[2] < 1);
        }
    }
}

test "positive dehaze approaches white continuously and preserves headroom" {
    var pixels: [1024][3]f32 = undefined;
    var pic = develop.Picture{ .pixels = @ptrCast(&pixels), .width = pixels.len, .height = 1, .full_long_edge = pixels.len };
    for ([_]f32{ 0.94, 0.5 }) |background| {
        @memset(&pixels, @splat(background));
        const ramp = pixels[510..515];
        for (ramp, [_]f32{ 0.99999, 0.999999, 1, 1.000001, 1.2 }) |*rgb, grey| rgb.* = @splat(grey);
        try apply(&pic, .{ .dehaze = 100 }, std.testing.allocator);
        try std.testing.expect(ramp[0][0] < ramp[1][0] and ramp[1][0] <= ramp[2][0]);
        try std.testing.expectApproxEqAbs(@as(f32, 1), ramp[1][0], 0.000003);
        try std.testing.expectEqual(@as(f32, 1), ramp[2][0]);
        try std.testing.expectApproxEqAbs(@as(f32, 1.000001), ramp[3][0], 1e-7);
        try std.testing.expectApproxEqAbs(@as(f32, 1.2), ramp[4][0], 2e-7);
    }
}
