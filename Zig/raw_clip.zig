//! Where a sensor stops. Many Canon bodies scale the lowest and in-between ISOs
//! down after readout, and some lens and aperture settings back up. A blown area
//! then holds one code well below the last one the file can store. No tag gives
//! it: Canon's specular white lies up to a quarter below, over real detail.
const std = @import("std");

pub const Area = struct {
    raw: []const u16,
    stride: usize,
    first: usize = 0,
    width: usize,
    height: usize,
};

// Lossy compression spreads a pile over a few codes on either side.
const spread = 8;
const window = 64 + spread;
const lowest = 0.7;
const reach = window + (16384 * 3) / 10 + 2;
const Counts = [4][reach]u32;

const Tally = struct {
    area: Area,
    low: u16,
    white: u16,
    counts: *Counts,

    fn rows(self: *const Tally, first: usize, end: usize) void {
        var local: Counts = @splat(@splat(0));
        for (first..end) |y| {
            const row = self.area.raw[self.area.first + y * self.area.stride ..][0..self.area.width];
            for (row, 0..) |code, x| {
                if (code >= self.low) local[(y & 1) * 2 + (x & 1)][@min(code, self.white) - self.low] += 1;
            }
        }
        for (self.counts, &local) |*all, *part| for (all, part) |*sum, n| {
            if (n != 0) _ = @atomicRmw(u32, sum, .Add, n, .monotonic);
        };
    }
};

/// The code at which blown samples of this photo pile up. Returns `white`, the last
/// code of the format, unless the pile is certain: one code towers over those below
/// it, and next to nothing lies above it in any colour. Too high a white leaves a
/// cast in blown areas, too low a white would cut detail.
pub fn level(area: Area, black: u16, white: u16) u16 {
    if (white >= 16384 or black >= white or area.width == 0 or area.height == 0) return white;
    const span: f64 = @floatFromInt(white - black);
    const start = black + @as(u16, @intFromFloat(span * lowest));
    if (start < window) return white;
    const low = start - window;
    var counts: Counts = @splat(@splat(0));
    const tally = Tally{ .area = area, .low = low, .white = white, .counts = &counts };
    @import("develop.zig").strips(&tally, area.height, @min(32, area.height), Tally.rows);

    var top: usize = 0;
    var piled: u64 = 0;
    for (&counts) |*plane| {
        var best: u32 = 0;
        for (plane[window..], window..) |n, i| {
            if (n < 100 or n <= best) continue;
            if (n < 16 * std.mem.max(u32, plane[i - window ..][0 .. window - spread])) continue;
            best = n;
            top = @max(top, i);
        }
        piled += best;
    }
    if (piled == 0) return white;
    // A few defective or scaled sites may lie higher.
    var above: u64 = 0;
    for (&counts) |*plane| {
        for (plane[@min(reach, top + spread + 1)..]) |n| above += n;
    }
    if (32 * above > piled) return white;
    const code = low + @as(u16, @intCast(top));
    // The last fiftieth makes no visible difference. Leave those photos alone.
    return if (@as(f64, @floatFromInt(code - black)) < 0.98 * span) code else white;
}

/// Keep the brightness when a lower code becomes white. The same code means the
/// same light, whether or not something in the photo was blown.
pub fn exposure(black: u16, code: u16, white: u16) f64 {
    if (code == white) return 0;
    return @log2(@as(f64, @floatFromInt(code - black)) / @as(f64, @floatFromInt(white - black)));
}

const side = 96;

// A ramp in every colour, up to `peak`, with some noise.
fn scene(peak: u16) [side * side]u16 {
    var raw: [side * side]u16 = undefined;
    var state = std.Random.DefaultPrng.init(7);
    for (&raw, 0..) |*code, i| {
        const x = i % side;
        code.* = @intCast(2048 + (@as(u32, peak) - 2048) * (x + 1) / side - state.random().uintLessThan(u32, 90));
    }
    return raw;
}

fn find(raw: []const u16) u16 {
    return level(.{ .raw = raw, .stride = side, .width = side, .height = side }, 2048, 16383);
}

test "a photo that nothing blows keeps the white of the format" {
    for ([_]u16{ 4000, 11000, 12500, 13422, 15000, 16000 }) |peak| {
        try std.testing.expectEqual(16383, find(&scene(peak)));
    }
    // An even wall has one brightness, but its noise covers many codes.
    var raw = scene(5000);
    var state = std.Random.DefaultPrng.init(3);
    for (raw[0 .. side * side / 2]) |*code| code.* = 13000 + state.random().uintLessThan(u16, 200);
    try std.testing.expectEqual(16383, find(&raw));
}

test "blown samples give the white, in one colour or in all, with a few sites above" {
    for ([_]u16{ 12100, 13422, 15303 }) |stop| {
        var raw = scene(16300);
        for (&raw) |*code| code.* = @min(code.*, stop);
        try std.testing.expectEqual(stop, find(&raw));
        raw[side * 40 + 50] = 16383;
        raw[side * 41 + 50] = stop + 50;
        try std.testing.expectEqual(stop, find(&raw));
        var green = scene(9000);
        for (0..side) |y| for (60..side) |x| {
            if ((x ^ y) & 1 == 1) green[y * side + x] = stop;
        };
        try std.testing.expectEqual(stop, find(&green));
    }
}

test "a pile with detail above it isn't the white, nor is a small, low or nearly full one" {
    // One colour goes on where another stops.
    var raw = scene(16300);
    for (&raw, 0..) |*code, i| {
        if ((i / side ^ i) & 1 == 1) code.* = @min(code.*, 13422);
    }
    try std.testing.expectEqual(16383, find(&raw));
    raw = scene(9000);
    @memset(raw[0..300], 13422);
    try std.testing.expectEqual(16383, find(&raw));
    for ([_]u16{ 11500, 16200, 16383 }) |stop| {
        raw = scene(9000);
        @memset(raw[0 .. side * side / 2], stop);
        try std.testing.expectEqual(16383, find(&raw));
    }
}

test "a brighter exposure of the same light keeps its codes" {
    try std.testing.expectEqual(0, exposure(2048, 16383, 16383));
    try std.testing.expectApproxEqAbs(-0.3338, exposure(2048, 13422, 16383), 1e-4);
}
