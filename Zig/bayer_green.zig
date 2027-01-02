//! Balance a repeated sensitivity difference between the two green phases.
const std = @import("std");
const unit = 4096;
const range = 328;
const tile = 32;

pub fn measure(raw: []const u16, stride: usize, crop: [4]usize, black: [4]u16, cfa: [4]u8, white: u16) [4]i32 {
    const left, const top, const width, const height = crop;
    const first = std.mem.indexOfScalar(u8, &cfa, 1) orelse return @splat(0);
    const second = 3 - first;
    const greens = [2]usize{ first, second };
    var counts: [2 * range + 1]u32 = @splat(0);
    var total: u32 = 0;
    var quadrants: u4 = 0;
    for (0..height / tile) |row| {
        for (0..width / tile) |col| {
            const x = left + col * tile;
            const y = top + row * tile;
            var sums: [2]i32 = @splat(0);
            var low: [2]i32 = @splat(std.math.maxInt(i32));
            var high: [2]i32 = @splat(0);
            for (greens, 0..) |phase, k| {
                const dx = (x ^ phase) & 1;
                const dy = (y ^ (phase >> 1)) & 1;
                for (0..5) |j| for (0..5) |i| {
                    const code: i32 = raw[(y + 2 + 6 * j + dy) * stride + x + 2 + 6 * i + dx];
                    const v = code - black[phase];
                    low[k] = @min(low[k], v);
                    high[k] = @max(high[k], v);
                    sums[k] += v;
                };
            }
            const mean = @divTrunc(sums[0] + sums[1], 50);
            if (@min(low[0], low[1]) <= @max(32, white / 64) or
                high[0] * 4 >= 3 * @as(i32, white - black[first]) or
                high[1] * 4 >= 3 * @as(i32, white - black[second]) or
                @max(high[0] - low[0], high[1] - low[1]) >= @max(8, @divTrunc(mean, 8))) continue;
            const delta = @divTrunc(2 * unit * @as(i64, sums[0] - sums[1]), sums[0] + sums[1]);
            const bin: usize = @intCast(std.math.clamp(delta, -range, range) + range);
            counts[bin] += 1;
            total += 1;
            const quadrant: u2 = @as(u2, @intFromBool(2 * row >= height / tile)) * 2 + @intFromBool(2 * col >= width / tile);
            quadrants |= @as(u4, 1) << quadrant;
        }
    }
    if (total < 24 or @popCount(quadrants) < 2) return @splat(0);
    const lower = quantile(&counts, total / 10);
    const middle = quantile(&counts, total / 2);
    const upper = quantile(&counts, total - total / 10 - 1);
    // Texture can make green estimates disagree. Require the same sign
    // throughout the frame and a tight cluster clear of the noise floor.
    if (lower <= unit / 50 and upper >= -(unit / 50)) return @splat(0);
    if (upper - lower > unit / 40 or @abs(middle) >= range) return @splat(0);
    var shift: [4]i32 = @splat(0);
    shift[first] = -middle;
    shift[second] = middle;
    return shift;
}

fn quantile(counts: *const [2 * range + 1]u32, index: u32) i32 {
    var seen: u32 = 0;
    for (counts, 0..) |count, i| {
        seen += count;
        if (seen > index) return @as(i32, @intCast(i)) - range;
    }
    unreachable;
}

pub fn apply(code: u16, shift: i32) u16 {
    const strength = @min(16384, 65535 - @as(i32, code));
    const change = @divTrunc(@as(i64, code) * shift * strength, 2 * unit * 16384);
    return @intCast(@as(i64, code) + change);
}

test "a repeated green gain is corrected and a local difference is kept" {
    const t = std.testing;
    const w = 32 * 8;
    const raw = try t.allocator.alloc(u16, w * w);
    defer t.allocator.free(raw);
    for (0..w) |y| for (0..w) |x| {
        const bias: u16 = if (((x ^ y) & 1) != 0 and y % 2 == 0) 32 else 0;
        raw[y * w + x] = 800 + bias;
    };
    const crop = [4]usize{ 1, 1, w - 32, w - 32 };
    const black = [4]u16{ 64, 64, 64, 64 };
    const cfa = [4]u8{ 0, 1, 1, 2 };
    const shift = measure(raw, w, crop, black, cfa, 4095);
    try t.expectEqual(0, shift[0]);
    try t.expectApproxEqAbs(@as(f64, 0), @as(f64, @floatFromInt(@as(i32, apply(768, shift[1])) - apply(736, shift[2]))), 2);
    try t.expectEqual(65535, apply(65535, shift[1]));
    @memset(raw[0 .. w * w / 2], 800);
    try t.expectEqual([4]i32{ 0, 0, 0, 0 }, measure(raw, w, crop, black, cfa, 4095));

    // Both flat phases pass the 14-bit brightness gates. Their ratio is
    // rejected, but its numerator (2,252,800,000) needs more than 32 bits signed.
    for (0..w) |y| for (0..w) |x| {
        raw[y * w + x] = if (y % 2 == 0 and x % 2 == 1) 12000 else 1000;
    };
    try t.expectEqual([4]i32{ 0, 0, 0, 0 }, measure(raw, w, crop, black, cfa, 16383));
}
