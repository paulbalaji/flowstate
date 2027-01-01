//! Where a sensor stops. Many Canon bodies scale the lowest and in-between ISOs
//! down after readout, and some lens and aperture settings back up. A blown area
//! then holds one code well below the last one the file can store. No tag gives
//! it: Canon's specular white lies up to a quarter below, over real detail.
const std = @import("std");

pub const Area = struct {
    raw: []const u16,
    stride: usize,
    width: usize,
    height: usize,
};

// Lossy compression spreads a pile over a few codes on either side.
const spread = 8;
const window = 64 + spread;
const lowest = 0.7;
const reach = window + (16384 * 3) / 10 + 2;
const Counts = [4][reach]u32;

// 80 KB, too much for the stack of a worker.
const Tally = struct {
    allocator: std.mem.Allocator,
    failed: std.atomic.Value(bool) = .init(false),
    area: Area,
    low: u16,
    white: u16,
    counts: *Counts,

    fn rows(self: *Tally, first: usize, end: usize) void {
        const local = self.allocator.create(Counts) catch return self.failed.store(true, .monotonic);
        defer self.allocator.destroy(local);
        for (local) |*plane| @memset(plane, 0);
        for (first..end) |y| {
            const row = self.area.raw[y * self.area.stride ..][0..self.area.width];
            for (row, 0..) |code, x| {
                if (code >= self.low) local[(y & 1) * 2 + (x & 1)][@min(code, self.white) - self.low] += 1;
            }
        }
        for (self.counts, local) |*all, *part| for (all, part) |*sum, n| {
            if (n != 0) _ = @atomicRmw(u32, sum, .Add, n, .monotonic);
        };
    }
};

/// The code at which blown samples of this photo pile up. Returns `white`, the last
/// code of the format, unless the pile is certain: one code towers over those below
/// it, and next to nothing lies above it in any colour. Too high a code leaves a
/// cast in blown areas, too low a code would rebuild over detail.
pub fn level(allocator: std.mem.Allocator, area: Area, black: u16, white: u16) !u16 {
    return detect(allocator, area, black, white, false);
}

/// A small clipped patch can leave fewer than a hundred sites in each
/// plane. Require independent peaks near the same code in at least three
/// planes before using these as evidence of a lower sensor limit.
pub fn sharedLevel(allocator: std.mem.Allocator, area: Area, black: u16, white: u16) !u16 {
    return detect(allocator, area, black, white, true);
}

fn detect(allocator: std.mem.Allocator, area: Area, black: u16, white: u16, shared: bool) !u16 {
    if (white >= 16384 or black >= white or area.width == 0 or area.height == 0) return white;
    const span: f64 = @floatFromInt(white - black);
    const start = black + @as(u16, @intFromFloat(span * lowest));
    if (start < window) return white;
    const low = start - window;
    const counts = try allocator.create(Counts);
    defer allocator.destroy(counts);
    for (counts) |*plane| @memset(plane, 0);
    var tally = Tally{ .allocator = allocator, .area = area, .low = low, .white = white, .counts = counts };
    @import("develop.zig").strips(&tally, area.height, @min(32, area.height), Tally.rows);
    if (tally.failed.load(.monotonic)) return error.OutOfMemory;

    var top: usize = 0;
    var piled: u64 = 0;
    var peaks: [4]usize = @splat(0);
    const minimum: u32 = if (shared) 32 else 100;
    for (counts, &peaks) |*plane, *peak| {
        var best: u32 = 0;
        for (plane[window..], window..) |n, i| {
            if (n < minimum or n <= best) continue;
            if (n / 16 < std.mem.max(u32, plane[i - window ..][0 .. window - spread])) continue;
            best = n;
            peak.* = i;
            top = @max(top, i);
        }
        piled += best;
    }
    if (piled == 0) return white;
    if (shared) {
        var close: usize = 0;
        for (peaks) |peak| {
            if (peak > 0 and top - peak <= (white - black) / 100) close += 1;
        }
        if (close < 3) return white;
    }
    // A few defective or scaled sites may lie higher.
    var above: u64 = 0;
    for (counts) |*plane| {
        for (plane[@min(reach, top + spread + 1)..]) |n| above += n;
    }
    if (32 * above > piled) return white;
    const code = low + @as(u16, @intCast(top));
    // The last fiftieth makes no visible difference. Leave those photos alone.
    return if (@as(f64, @floatFromInt(code - black)) < 0.98 * span) code else white;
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
    return level(std.testing.allocator, .{ .raw = raw, .stride = side, .width = side, .height = side }, 2048, 16383) catch unreachable;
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

test "several small piles below white identify a shared stop without sacrificing brighter detail" {
    var raw = scene(12000);
    const area = Area{ .raw = &raw, .stride = side, .width = side, .height = side };
    for (0..4) |phase| {
        for (0..48) |i| raw[(phase / 2) * side + i * 2 + phase % 2] = @intCast(15860 - phase * 20);
        if (phase == 0) try std.testing.expectEqual(16383, try sharedLevel(std.testing.allocator, area, 2048, 16383));
    }
    try std.testing.expectEqual(15860, try sharedLevel(std.testing.allocator, area, 2048, 16383));
    @memset(raw[side * 2 .. side * 3], 16383);
    try std.testing.expectEqual(16383, try sharedLevel(std.testing.allocator, area, 2048, 16383));
}
