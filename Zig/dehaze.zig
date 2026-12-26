//! Estimate the veil from a smoothed dark channel. A bright patch next to
//! deep shadows needs less correction than the same patch in mist.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const surround = @import("surround.zig");
const Field = @Vector(2, f32);

const Remove = struct {
    amount: f32,
    pub const sigma = 0.08;

    pub fn measure(_: Remove, tile: surround.Tile) Field {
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
        const light = total / @as(f32, @floatFromInt(tile.width * tile.height));
        return .{ @sqrt(@max(0, dark)), @sqrt(std.math.clamp(light, 0, 1)) };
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

    pub fn adjust(self: Remove, rgb: local.RGB, base: Field) local.RGB {
        const y = @min(1, local.light(rgb));
        const v = std.math.clamp(base[0], 0, 1);
        const light = std.math.clamp(base[1], 0, 1);
        const dark = @sqrt(@max(0, @reduce(.Min, rgb)));
        const a = self.amount;
        const density = 0.3 + v * (3.65 * (1 - y) + 0.86 * v + 0.56 * a) + y * (1.28 * y - 1.66) + 0.5 * light;
        const chroma = 0.48 + 2 * (v - light) + 1.44 * v * v + 0.53 * y + 1.42 * (dark - y);
        // Scale the ratio of light to remaining headroom to hold both endpoints.
        const divisor = y + (1 - y) * @exp(a * @max(0, density));
        const saturation = @exp(a * std.math.clamp(chroma, 0, 2));
        if (y == 0 or y == 1) {
            // A channel curve can take Y past white or below black while
            // other channels remain visible. Continue the limiting chroma
            // gain without compressing the extra luminance.
            const grey: local.RGB = @splat(local.luminance(rgb));
            return grey + (rgb - grey) * @as(local.RGB, @splat(saturation / divisor));
        }
        return local.relight(rgb, y, y / divisor - y, saturation);
    }
};

const Add = struct {
    amount: f32,
    pub const measure = local.moments;

    pub fn adjust(self: Add, rgb: local.RGB, base: @Vector(2, f32)) local.RGB {
        const y = local.light(rgb);
        if (y <= 0) return rgb;
        // Carry the limiting chroma correction through white. A green
        // curve can cross it with red and blue still in display range.
        const saturation = 1 + self.amount * 1.5 * @min(1, y);
        const lift = -self.amount * @max(0, 1 - y) * (2 * y + 0.6 * (base[0] - y)) / (1 + 1.25 * y);
        return local.relight(rgb, y, lift, saturation);
    }
};

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    if (s.dehaze == 0) return;
    if (s.dehaze < 0) return local.window(pic, scratch, 89, Add{ .amount = s.dehaze / 100 });
    try surround.apply(pic, scratch, Remove{ .amount = s.dehaze / 100 });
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
