//! The last step of Bayer reconstruction, in aligned camera RGB.
const std = @import("std");
const Pixel = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;
const testing = std.testing;

const RGB = @Vector(3, f32);

pub const Sensor = extern struct {
    weights: [3]f32,
    shot: f32,
    read: f32,
    red: f32,
    blue: f32,
    knee: u32,

    fn scale(self: Sensor) Scale {
        return .{ .knee = @intCast(self.knee) };
    }

    fn open(self: Sensor, p: Pixel) RGB {
        return @floatFromInt(self.scale().openRgb(p));
    }

    fn light(self: Sensor, rgb: RGB) f32 {
        return @reduce(.Add, rgb * @as(RGB, self.weights));
    }
};

// Estimate the local colour-to-light ratio from both Bayer phases.
// Repeated changes in light off the centre support an alias. A lone
// point on a uniform background has no such support, and a strong
// colour difference compared to the local texture belongs to the subject.
fn estimate(src: []const Pixel, i: usize, w: usize, sensor: Sensor) Pixel {
    const value = sensor.open(src[i]);
    var sum: RGB = @splat(0);
    const limit: f32 = @floatFromInt(sensor.scale().limit());
    var lo: f32 = limit;
    var hi: f32 = 0;
    for ([_]usize{ i - w - 1, i - w, i - w + 1, i - 1, i + 1, i + w - 1, i + w, i + w + 1 }) |j| {
        const v = sensor.open(src[j]);
        lo = @min(lo, sensor.light(v));
        hi = @max(hi, sensor.light(v));
        sum += v;
    }
    const mean = (sum + value) / @as(RGB, @splat(9));
    const y = sensor.light(value);
    const m = sensor.light(mean);
    if (y < 1 or m < 1) return src[i];
    var target = mean * @as(RGB, @splat(y / m));
    // A strong reversal across three samples suggests fine texture.
    // Use the stronger axis to widen the estimate above the noise floor.
    const variance = sensor.read + sensor.shot * m;
    const w2 = 2 * w;
    if (i >= w2 and i + w2 < src.len and i % w >= 2 and i % w + 2 < w) {
        var fine: f32 = 0;
        for ([_]usize{ 1, w }) |d| {
            const a = sensor.light(sensor.open(src[i - 2 * d]));
            const b = sensor.light(sensor.open(src[i - d]));
            const c = sensor.light(sensor.open(src[i + d]));
            const e = sensor.light(sensor.open(src[i + 2 * d]));
            fine = @max(fine, (b - y) * (c - y));
            fine = @max(fine, @max((a - b) * (y - b), (e - c) * (y - c)));
        }
        const scale = fine / (fine + 6 * variance + 1);
        if (scale > 0) {
            // Half weight on the rim balances the two Bayer phases on
            // each axis. The 5 x 5 weights sum to 64.
            var wide: RGB = @splat(0);
            for (0..5) |dy| {
                var row: RGB = @splat(0);
                for (0..5) |dx| {
                    const v = sensor.open(src[i - w2 - 2 + dy * w + dx]);
                    row += if (dx == 0 or dx == 4) v else v + v;
                }
                wide += if (dy == 0 or dy == 4) row else row + row;
            }
            const wy = sensor.light(wide);
            if (wy > 64) target += (wide * @as(RGB, @splat(y / wy)) - target) * @as(RGB, @splat(scale));
        }
    }
    if (@reduce(.Max, target) > limit) return src[i];
    const delta = target - value;
    const spread = (hi - lo) * (hi - lo);
    const texture = spread / (spread + 10 * variance + 1);
    const support = @min(1, (0.25 * spread + 0.02 * y * y) / (1 + @reduce(.Add, delta * delta)));
    // Leave clipped colours and a patch of consistent red or blue alone.
    const keep = std.math.clamp(8 * @reduce(.Min, value) / y - 1, 0, 1);
    const peak = @max(mean[0] / sensor.red, mean[2] / sensor.blue);
    const colour = std.math.clamp(4 - 2 * peak / @max(1, mean[1]), 0, 1);
    return sensor.scale().closeRgb(@intFromFloat(@round(value + delta * @as(RGB, @splat(texture * support * keep * colour)))));
}

pub fn finish(pixels: []Pixel, w: usize, sensor: Sensor) !void {
    if (w < 3) return;
    const h = pixels.len / w;
    if (h < 3) return;
    if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test)
        return @import("preview.zig").bayerColour(pixels, w, sensor);
    // Delay each replacement by two rows so every sample is original.
    const allocator = std.heap.page_allocator;
    const rows = try allocator.alloc(Pixel, 3 * w);
    defer allocator.free(rows);
    for (1..h + 1) |y| {
        const next = rows[(y % 3) * w ..][0..w];
        const last = rows[((y + 1) % 3) * w ..][0..w];
        if (y + 1 < h) for (1..w - 1) |x| {
            next[x] = estimate(pixels, y * w + x, w, sensor);
        };
        if (y > 2) @memcpy(pixels[(y - 2) * w ..][1 .. w - 1], last[1 .. w - 1]);
    }
}

const test_sensor = Sensor{ .weights = .{ 0.25, 0.5, 0.25 }, .shot = 1, .read = 1, .red = 0.5, .blue = 0.5, .knee = 65535 };
const side = 41;
const Picture = enum { mesh, light, led, berries, print, embroidery, wire, grain };

fn point(kind: Picture, x: i32, y: i32) [3]u16 {
    const grey: [3]u16 = .{ 2000, 4000, 2000 };
    const red: [3]u16 = .{ 10500, 1800, 800 };
    const blue: [3]u16 = .{ 800, 1800, 11400 };
    switch (kind) {
        .mesh => {
            const i: usize = @intCast(@mod(3 * x + 2 * y, 9));
            const v = ([_]u16{ 1000, 2000, 4000, 7000, 8000, 7000, 4000, 2000, 1000 })[i];
            return .{ v / 2, v, v / 2 };
        },
        .light => if (x == 0 and y == 0) return red,
        .led => if (@abs(x) <= 9 and @mod(x, 6) == 1 and @abs(y) == 1) return blue,
        .berries => {
            const dx = @mod(x + 4, 8) - 4;
            if (dx * dx + y * y <= 4) return red;
        },
        .print => if ((@abs(x) == 4 and @abs(y) <= 10) or (y == 0 and @abs(x) < 4)) return red,
        .embroidery => if (@mod(x + y, 8) == 0) return if (@mod(x, 2) == 0) red else blue,
        .wire => if (x == 0) return red,
        .grain => {
            const v: u16 = @intCast(3000 + @mod(735 * x * x + 925 * y + 111 * x * y, 2000));
            return .{ v / 2, v, v / 2 };
        },
    }
    return grey;
}

fn fixture(kind: Picture, pixels: [][3]u16) !void {
    var raw: [side * side]u16 = undefined;
    for (&raw, 0..) |*sample, i| {
        const x = i % side;
        const y = i / side;
        const colour = point(kind, @as(i32, @intCast(x)) - 20, @as(i32, @intCast(y)) - 20);
        sample.* = colour[(x & 1) + (y & 1)] + 64;
    }
    try @import("bayer.zig").gr3EdgeGreen(.of(&raw, side, side, 64, 16314, .{ 0.5, 1, 0.5 }), wrap(pixels), true);
}

fn brightness(p: [3]u16) i32 {
    return @as(i32, p[0]) + 2 * @as(i32, p[1]) + p[2];
}

fn tint(p: [3]u16) u32 {
    return @abs(2 * @as(i32, p[0]) - p[1]) + @abs(2 * @as(i32, p[2]) - p[1]);
}

fn ratio(p: [3]u16, c: usize) f32 {
    return @as(f32, @floatFromInt(p[c])) / @as(f32, @floatFromInt(p[1]));
}

fn ripple(pixels: []const [3]u16) f32 {
    var total: f32 = 0;
    for (4..side - 4) |y| for (4..side - 4) |x| {
        const i = y * side + x;
        for ([_]usize{ 0, 2 }) |c| {
            total += @abs(ratio(pixels[i], c) - ratio(pixels[i + 1], c));
        }
    };
    return total;
}

test "a neutral mesh loses alternating Bayer colour without lifting or flattening its detail" {
    var pixels: [side * side][3]u16 = undefined;
    try fixture(.mesh, &pixels);
    const before = pixels;
    try finish(wrap(&pixels), side, test_sensor);
    var old: u64 = 0;
    var new: u64 = 0;
    for (before, pixels) |a, b| {
        old += tint(a);
        new += tint(b);
        try testing.expect(@abs(brightness(a) - brightness(b)) <= 2);
    }
    try testing.expect(ripple(&pixels) * 5 < ripple(&before));
    try testing.expect(new * 3 < old * 2);
}

test "tiny lights, LEDs, berries, print, embroidery and a thin wire keep their colour" {
    for ([_]Picture{ .light, .led, .berries, .print, .embroidery, .wire }) |kind| {
        var pixels: [side * side][3]u16 = undefined;
        try fixture(kind, &pixels);
        const before = pixels;
        try finish(wrap(&pixels), side, test_sensor);
        var count: usize = 0;
        for (before, pixels, 0..) |a, b, i| {
            const c = (i % side & 1) + (i / side & 1);
            if (c == 1 or a[c] < 40000) continue;
            const contrast = @as(i32, a[c]) - a[2 - c];
            if (contrast < 10000) continue;
            count += 1;
            try testing.expect((@as(i32, b[c]) - b[2 - c]) * 10 >= contrast * 9);
        }
        try testing.expect(count != 0);
    }
}

test "high ISO grain keeps its brightness sample by sample" {
    var pixels: [side * side][3]u16 = undefined;
    try fixture(.grain, &pixels);
    const before = pixels;
    var noisy = test_sensor;
    noisy.shot = 64;
    noisy.read = 65536;
    try finish(wrap(&pixels), side, noisy);
    for (before, pixels) |a, b| try testing.expect(@abs(brightness(a) - brightness(b)) <= 2);
}

test "Metal retains Bayer colour across strip boundaries and the last odd row" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    var expected: [side * side][3]u16 = undefined;
    const allocator = std.heap.page_allocator;
    const actual = try allocator.alloc([3]u16, expected.len);
    defer allocator.free(actual);
    for (std.enums.values(Picture)) |kind| {
        // A short image would otherwise use one-row strips.
        const count = if (kind == .mesh) side * 31 else expected.len;
        try fixture(kind, &expected);
        @memcpy(actual[0..count], expected[0..count]);
        try finish(wrap(expected[0..count]), side, test_sensor);
        try @import("preview.zig").bayerColour(wrap(actual[0..count]), side, test_sensor);
        for (expected[0..count], actual[0..count]) |a, b| {
            for (a, b) |v, u| try testing.expect(@abs(@as(i32, v) - u) <= 1);
        }
    }
}

test "Metal keeps the light range of bright Bayer neighbours above sensor white" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    var sensor = test_sensor;
    sensor.weights = .{ 0.5, 0.75, 0.5 };
    sensor.red = 1;
    sensor.blue = 1;
    const allocator = std.heap.page_allocator;
    const pixels = try allocator.alloc([3]u16, 25);
    defer allocator.free(pixels);
    @memset(pixels, .{ 50000, 50000, 50000 });
    pixels[12] = .{ 44000, 47000, 44000 };
    const expected = estimate(wrap(pixels), 12, 5, sensor);
    try @import("preview.zig").bayerColour(wrap(pixels), 5, sensor);
    for (bare(expected), pixels[12]) |a, b| try testing.expect(@abs(@as(i32, a) - b) <= 1);
}
