//! Noise on a photo with a Bayer mosaic mixes two frames. One is developed
//! from the mosaic as it is, the other from the cleaned mosaic. The mix is
//! made in square roots, where noise is about as strong in dark as in
//! bright areas. In plain light the grain above black turns into flecks.
const std = @import("std");

/// What is left of the untouched frame at Noise 0, 25, 50, 75 and 100.
/// The middle three won the blind vote.
pub const shares = [5]f32{ 1, 0.51, 0.35, 0.18, 0.08 };

/// Straight lines between the five. Noise from the slider and all masks
/// together comes in here, so it can lie outside 0 to 100.
pub fn share(noise: f32) f32 {
    const at = std.math.clamp(noise, 0, 100) / 25;
    const low: usize = @min(@as(usize, @intFromFloat(at)), shares.len - 2);
    return std.math.lerp(shares[low], shares[low + 1], at - @as(f32, @floatFromInt(low)));
}

/// One channel of one pixel, in light.
pub fn mix(untouched: f32, clean: f32, left: f32) f32 {
    const root = left * @sqrt(untouched) + (1 - left) * @sqrt(clean);
    return root * root;
}

const testing = std.testing;

test "Noise leaves the voted share of the untouched frame" {
    for ([_][2]f32{ .{ 0, 1 }, .{ 1, 0.9804 }, .{ 12.5, 0.755 }, .{ 25, 0.51 }, .{ 50, 0.35 }, .{ 60, 0.282 }, .{ 75, 0.18 }, .{ 100, 0.08 }, .{ -40, 1 }, .{ 180, 0.08 } }) |row|
        try testing.expectApproxEqAbs(row[1], share(row[0]), 1e-6);
}

const difference = @import("colour_difference.zig");
const Mosaic = @import("mosaic.zig").Mosaic;
const wrap = @import("sample.zig").wrap;

test "the first step of Noise can't be seen at ISO 102,400" {
    const side = 256;
    const black = 512;
    const white = 16383;
    const neutral = [3]f64{ 0.5, 1, 0.6 };
    // The 5D Mark IV at its highest ISO, and greens that sit apart by 2%.
    const noise = @import("raw_noise.zig").measured(.canon5d4, 102400).?;
    const codes = try testing.allocator.alloc(u16, 2 * side * side);
    defer testing.allocator.free(codes);
    const frames = try testing.allocator.alloc([3]u16, 2 * side * side);
    defer testing.allocator.free(frames);
    var random = std.Random.DefaultPrng.init(4);
    for (0..side) |y| for (0..side) |x| {
        // Eight tones from near black up, in grey, skin, leaf and sky, with an edge between any two.
        const tone = std.math.pow(f64, 0.62, @floatFromInt(x / 32));
        const colour = ([4][3]f64{ .{ 1, 1, 1 }, .{ 1, 0.62, 0.45 }, .{ 0.4, 0.7, 0.2 }, .{ 0.35, 0.6, 1 } })[y / 64];
        const channel = (x & 1) + (y & 1);
        const light = 0.8 * tone * colour[channel] * neutral[channel];
        const level = if (channel == 1) light * (if (y & 1 == 0) @as(f64, 0.99) else 1.01) else light;
        const sigma = @sqrt(noise.a[channel] * level + noise.b[channel]);
        for ([_]f64{ level + sigma * random.random().floatNorm(f64), light }, 0..) |value, frame|
            codes[(frame * side + y) * side + x] = @intFromFloat(std.math.clamp(@round(black + value * (white - black)), 0, white));
    };
    for (0..2) |frame| {
        const area = side * side;
        const mosaic = Mosaic.of(codes[frame * area ..][0..area], side, side, black, white, neutral);
        try @import("bayer.zig").rggb(mosaic, wrap(frames[frame * area ..][0..area]));
    }
    var seen: [side * side]f64 = undefined;
    for (&seen, frames[0 .. side * side], frames[side * side ..]) |*out, untouched, clean| {
        var before: [3]f64 = undefined;
        var after: [3]f64 = undefined;
        for (0..3) |c| {
            const n = @as(f32, @floatFromInt(untouched[c])) / 65535;
            const d = @as(f32, @floatFromInt(clean[c])) / 65535;
            before[c] = n;
            after[c] = mix(n, d, share(1));
        }
        out.* = difference.between(difference.lab(before), difference.lab(after));
    }
    std.mem.sort(f64, &seen, {}, std.sort.asc(f64));
    try testing.expect(seen[seen.len * 999 / 1000] < 1);
}
