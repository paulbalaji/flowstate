const std = @import("std");
const channels = 3;
const levels = 256;
const count = channels * levels;

// Exposure and contrast can map adjacent preview codes several bins apart.
// Smooth the display with a nine-tap binomial kernel (sigma sqrt(2)), never
// mixing in the black or white clipping counts. Renormalise both edges.
fn smooth(channel: []const u32, index: usize) f32 {
    const weights = [_]u64{ 1, 8, 28, 56, 70, 56, 28, 8, 1 };
    const radius = weights.len / 2;
    const start = @max(1, index -| radius);
    const stop = @min(levels - 1, index + radius + 1);
    var sum: u64 = 0;
    var total: u64 = 0;
    for (start..stop) |i| {
        const weight = weights[i + radius - index];
        sum += weight * channel[i];
        total += weight;
    }
    return @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(total));
}

pub export fn sg_histogram_plot(bins: ?[*]const u32, bin_count: usize, heights: ?[*]f32, level_count: usize) i32 {
    const input = bins orelse return 1;
    const output = heights orelse return 1;
    if (bin_count != count or level_count != count) return 1;
    const src = @intFromPtr(input);
    const dst = @intFromPtr(output);
    const span = count * @sizeOf(u32);
    if (src > std.math.maxInt(usize) - span or dst > std.math.maxInt(usize) - span) return 1;
    if (src < dst + span and dst < src + span) return 1;

    var peak: f32 = 0;
    var clipped: f32 = 0;
    for (0..channels) |channel| {
        const base = channel * levels;
        const raw = input[base..][0..levels];
        const plot = output[base..][0..levels];
        for ([_]usize{ 0, levels - 1 }) |i| {
            plot[i] = @floatFromInt(raw[i]);
            clipped = @max(clipped, plot[i]);
        }
        // Keep a solid colour at its exact code instead of inventing a spread.
        var occupied: usize = 0;
        for (raw[1 .. levels - 1]) |n| occupied += @intFromBool(n != 0);
        for (1..levels - 1) |i| {
            plot[i] = if (occupied > 1) smooth(raw, i) else @floatFromInt(raw[i]);
            peak = @max(peak, plot[i]);
        }
    }
    if (peak == 0) peak = clipped;
    if (peak > 0) {
        for (output[0..count]) |*level| level.* = @sqrt(@min(1, level.* / peak));
    }
    return 0;
}

test "display fills gaps in a clipped ramp without changing raw counts" {
    var bins: [count]u32 = @splat(0);
    bins[0] = std.math.maxInt(u32);
    bins[255] = 50000;
    for (1..255) |i| {
        if (i % 4 == 0) bins[i] = @intCast(i * 4);
    }
    const original = bins;
    var plot: [count]f32 = undefined;
    try std.testing.expectEqual(0, sg_histogram_plot(&bins, count, &plot, count));
    try std.testing.expectEqualSlices(u32, &original, &bins);
    try std.testing.expect(plot[0] == 1 and plot[255] == 1 and plot[200] > 0.8);
    for (plot[1..255]) |height| try std.testing.expect(height > 0 and height <= 1);
    for (plot[256..]) |height| try std.testing.expectEqual(0, height);
    bins[0] = 0;
    bins[255] = 0;
    var unclipped: [count]f32 = undefined;
    try std.testing.expectEqual(0, sg_histogram_plot(&bins, count, &unclipped, count));
    try std.testing.expectEqualSlices(f32, plot[1..255], unclipped[1..255]);
}

test "display uses one square-root scale, preserves solid colours and renormalises at edges" {
    var bins: [count]u32 = @splat(0);
    @memset(bins[1..255], 400);
    @memset(bins[257..511], 100);
    bins[512 + 128] = 225;
    var plot: [count]f32 = undefined;
    try std.testing.expectEqual(0, sg_histogram_plot(&bins, count, &plot, count));
    for (1..255) |i| {
        try std.testing.expectEqual(1, plot[i]);
        try std.testing.expectEqual(0.5, plot[256 + i]);
        try std.testing.expectEqual(@as(f32, if (i == 128) 0.75 else 0), plot[512 + i]);
    }
    for ([_]usize{ 0, 255, 256, 511, 512, 767 }) |i| try std.testing.expectEqual(0, plot[i]);
}

test "empty and endpoint-only displays are finite with no spill" {
    var bins: [count]u32 = @splat(0);
    var plot: [count]f32 = @splat(99);
    try std.testing.expectEqual(0, sg_histogram_plot(&bins, count, &plot, count));
    for (plot) |height| try std.testing.expectEqual(0, height);
    bins[0] = 16;
    bins[511] = 4;
    try std.testing.expectEqual(0, sg_histogram_plot(&bins, count, &plot, count));
    for (plot, 0..) |height, i| {
        const expected: f32 = if (i == 0) 1 else if (i == 511) 0.5 else 0;
        try std.testing.expectEqual(expected, height);
    }
}

test "display rejects invalid and overlapping buffers without writing" {
    var bins: [count + 1]u32 = @splat(42);
    var plot: [count]f32 = @splat(99);
    try std.testing.expectEqual(1, sg_histogram_plot(null, count, &plot, count));
    try std.testing.expectEqual(1, sg_histogram_plot(&bins, count, null, count));
    try std.testing.expectEqual(1, sg_histogram_plot(&bins, count - 1, &plot, count));
    try std.testing.expectEqual(1, sg_histogram_plot(&bins, count, &plot, count + 1));
    try std.testing.expectEqual(1, sg_histogram_plot(&bins, count, @ptrCast(&bins[1]), count));
    for (bins) |n| try std.testing.expectEqual(42, n);
    for (plot) |height| try std.testing.expectEqual(99, height);
}
