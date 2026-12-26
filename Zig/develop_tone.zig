//! Develop tone controls on linear ProPhoto RGB.
const std = @import("std");
const maps = @import("dcp_map.zig");
const Curve = @import("dcp_curve.zig").Curve;
const develop = @import("develop.zig");

pub const middle = -@log2(@as(f64, 0.18));

/// Shared with the linear DNG probe. Sorts the supplied tile exposures.
pub fn pivotEV(tiles: []f64) !f64 {
    if (tiles.len < 2) return error.NoContrast;
    var sum: f64 = 0;
    for (tiles) |ev| sum += ev;
    if (!std.math.isFinite(sum)) return error.InvalidSample;
    const last = tiles.len - 1;
    const mean = sum / @as(f64, @floatFromInt(tiles.len));
    std.mem.sortUnstable(f64, tiles, {}, std.sort.asc(f64));
    // Linear interpolation at the 0.01st and 99.99th percentiles in EV.
    const tail = 0.0001 * @as(f64, @floatFromInt(last));
    const i: usize = @intFromFloat(tail);
    const t = tail - @as(f64, @floatFromInt(i));
    const bright = tiles[i] + (tiles[i + 1] - tiles[i]) * t;
    const dark = tiles[last - i] + (tiles[last - i - 1] - tiles[last - i]) * t;
    if (dark <= bright) return error.NoContrast;
    return middle - 2 + 4 * (mean - bright) / (dark - bright);
}

// Estimate once from the full crop, before white balance or exposure.
// The prepared green plane has already had black subtracted and has
// roughly four 16-bit codes per 14-bit sensor code.
pub fn estimate(allocator: std.mem.Allocator, camera: []const [3]u16, width: usize) !f64 {
    const cols = width / 8;
    const rows = camera.len / width / 8;
    const tiles = try allocator.alloc(f64, cols * rows);
    defer allocator.free(tiles);
    for (0..rows) |y| {
        for (0..cols) |x| {
            var green: u32 = 0;
            for (0..8) |dy| {
                const start = (8 * y + dy) * width + 8 * x;
                for (camera[start..][0..8]) |rgb| green += rgb[1];
            }
            tiles[y * cols + x] = -@log2(@max(4, @as(f64, @floatFromInt(green)) / 64));
        }
    }
    // Flat scenes have no measurable span. A handful of outliers outside
    // the percentile window can also put the mean outside that window.
    const ev = pivotEV(tiles) catch return middle;
    return std.math.clamp(ev, middle - 2, middle + 2);
}

fn adjust(linear: f64, ev: f64, s: f64) f64 {
    const t = std.math.pow(f64, linear, 1 / ev);
    const w = 1 - @abs(2 * t - 1);
    const g = if (s >= 0) 1 + 0.76 * s * w else 1 / (1 + (@exp2(-s) - 1) * w);
    return std.math.pow(f64, std.math.clamp(0.5 + (t - 0.5) * g, 0, 1), ev);
}

// Compose the edits before the profile point curve. Sample its inverse
// once per table, never per pixel. Without a profile the input is linear.
const steps = 4096;
const Table = [steps + 1]f32;

fn build(table: *Table, curve: ?Curve, ev: f64, settings: develop.Settings) void {
    var lo: f64 = 0;
    var hi: f64 = 0;
    var step: usize = 0;
    for (table, 0..) |*value, i| {
        // A quadratic grid gives the toe more resolution.
        const root = @as(f64, @floatFromInt(i)) / steps;
        var x = root * root;
        if (curve) |c| {
            const target = maps.encode(x);
            while (hi < target and step < steps) {
                step += 1;
                lo = hi;
                hi = c.eval(@as(f64, @floatFromInt(step)) / steps);
            }
            const fraction = if (hi > lo) (hi - target) / (hi - lo) else 0;
            x = maps.decode((@as(f64, @floatFromInt(step)) - fraction) / steps);
        }
        const y = adjust(x, ev, @as(f64, settings.contrast) / 100);
        value.* = @floatCast(if (curve) |c| maps.decode(c.eval(maps.encode(y))) else y);
    }
}

fn applyRows(table: *const Table, picture: *develop.Picture, first: usize, end: usize) void {
    const stride = 3 * picture.width;
    for (picture.pixels[first * stride .. end * stride]) |*channel| {
        const x = channel.*;
        if (!(x > 0 and x < 1)) continue;
        const pos = @sqrt(x) * steps;
        const i: usize = @intFromFloat(pos);
        channel.* = table[i] + (table[i + 1] - table[i]) * (pos - @as(f32, @floatFromInt(i)));
    }
}

pub fn apply(picture: *develop.Picture, settings: develop.Settings, scratch: std.mem.Allocator) !void {
    if (settings.contrast == 0) return;
    if (!(@abs(settings.contrast) <= 100)) return error.InvalidAmount;
    const table = try scratch.create(Table);
    defer scratch.destroy(table);
    build(table, picture.profile_curve, picture.pivot_ev, settings);
    try develop.parallel(picture, table, applyRows);
}

test "RAW contrast meters prepared green in complete blocks, with a flat scene fallback" {
    var camera: [8 * 25][3]u16 = @splat(.{ 0, 128, 65535 });
    try std.testing.expectEqual(middle, try estimate(std.testing.allocator, &camera, 25));
    for (0..8) |row| {
        for (0..8) |x| camera[row * 25 + x][1] = 512;
        camera[row * 25 + 24][1] = 65535;
    }
    // Three tiles at -9, -7, -7 EV. The bright tail cuts 0.0004 EV
    // from the span at the bright end.
    try std.testing.expectApproxEqAbs(middle - 2 + 4 * (9.0 - 23.0 / 3.0 - 0.0004) / 1.9996, try estimate(std.testing.allocator, &camera, 25), 1e-10);
}

test "RAW contrast holds endpoints and pivot and moves both sides in opposite directions" {
    const ev = 2;
    for ([_]f64{ -1, -0.5, 0.5, 1 }) |s| {
        try std.testing.expectEqual(0, adjust(0, ev, s));
        try std.testing.expectEqual(0.25, adjust(0.25, ev, s));
        try std.testing.expectEqual(1, adjust(1, ev, s));
        try std.testing.expect((adjust(0.0625, ev, s) - 0.0625) * s < 0);
        try std.testing.expect((adjust(0.5625, ev, s) - 0.5625) * s > 0);
    }
}

test "Contrast holds the profiled pivot and extended values at both sizes" {
    const allocator = std.testing.allocator;
    const curve = try Curve.init(allocator, .{
        .bytes = std.mem.asBytes(&[_]f32{ 0, 0, 0.5, 0.6, 1, 1 }),
        .endian = @import("builtin").cpu.arch.endian(),
    });
    defer curve.deinit(allocator);
    const pivot: f32 = @floatCast(maps.decode(0.6));
    const original = [_]f32{ -0.1, 0, 0.02, pivot, 0.75, 1.5 };
    for ([_]f32{ -100, 100 }) |amount| {
        var small = original;
        var large = original ++ original;
        var picture = develop.Picture{ .pixels = &small, .width = 2, .height = 1, .full_long_edge = 4, .profile_curve = curve, .pivot_ev = -@log2(maps.decode(0.5)) };
        try develop.apply(&picture, .{ .contrast = amount }, allocator);
        picture.width = 4;
        picture.pixels = &large;
        try develop.apply(&picture, .{ .contrast = amount }, allocator);
        try std.testing.expectEqualSlices(f32, &small, large[0..small.len]);
        try std.testing.expectEqualSlices(f32, original[0..2], small[0..2]);
        try std.testing.expectEqual(original[5], small[5]);
        try std.testing.expectApproxEqAbs(pivot, small[3], 1e-5);
        try std.testing.expect((small[2] - original[2]) * amount < 0 and (small[4] - original[4]) * amount > 0);
    }
}
