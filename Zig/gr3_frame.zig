// GR III camera RGB. Interpolate the active margins in sensor coordinates.
const std = @import("std");
const pages = @import("pages.zig");
const dng = @import("gr3_dng.zig");
const jpeg = @import("gr3_jpeg.zig");
const bayer = @import("bayer.zig");
const develop = @import("develop.zig");
const Camera = @import("sample.zig").Camera;
const wrap = @import("sample.zig").wrap;
const Mosaic = @import("mosaic.zig").Mosaic;
pub const Interpolation = enum { directional, edge_green, profile };

// On every core. The shadow cells were just read that way, after which
// a pass over the samples on a single core takes 2 ms longer.
const Limit = struct {
    codes: []u16,
    white: u16,
    beyond: std.atomic.Value(bool) = .init(false),

    fn run(self: *Limit, first: usize, end: usize) void {
        for (self.codes[first..end]) |*code| {
            if (code.* > 16383) return self.beyond.store(true, .monotonic);
            code.* = @min(code.*, self.white);
        }
    }
};

fn reconstruct(allocator: std.mem.Allocator, active: []u16, width: usize, height: usize, out: []Camera, neutral: [3]f64, black: u16, white: u16, interpolation: Interpolation, found: ?*@import("raw_shadows.zig").Grid) !Mosaic {
    var limit = Limit{ .codes = active, .white = white };
    develop.strips(&limit, active.len, develop.stripCount(width, height), Limit.run);
    if (limit.beyond.load(.monotonic)) return error.InvalidSample;
    const mosaic = try Mosaic.init(allocator, active, width, height, black, white, neutral, found);
    switch (interpolation) {
        .directional => try bayer.rggb(mosaic, out),
        inline else => |mode| try bayer.gr3EdgeGreen(mosaic, out, mode == .profile),
    }
    bayer.restore(mosaic, out, @splat(black), null);
    return mosaic;
}

// The right masked strip precedes digital gain. Its pedestal stops
// rising at 1024, even when BlackLevel is higher in the active area.
// Stay clear of the edge and count inliers so hot sites cannot skew it.
fn checkBlack(raw: []const u16, stride: usize, black: u16) !void {
    const base = @min(black, 1024);
    const tolerance = 12 + base / 16;
    var near: usize = 0;
    var below: usize = 0;
    const rows = raw.len / stride;
    for (0..rows) |y| {
        const row = raw[y * stride ..][0..stride];
        for (row[stride - 24 .. stride - 4]) |v| near += @intFromBool(@abs(@as(i32, v) - base) <= tolerance);
        // The active image must not sit substantially below its own black.
        for (1..9) |i| below += @intFromBool(row[i * stride / 10] < black -| tolerance * 4);
    }
    if (near < rows * 15 or below > rows) return error.InvalidBlack;
}

fn activeFrame(allocator: std.mem.Allocator, input: dng.Input, interpolation: Interpolation, noise: ?*?@import("raw_noise.zig").Model, shadows: ?*@import("raw_shadows.zig").Grid) ![]Camera {
    const sensor = @import("raw_shadows.zig");
    const raw = try sensor.unpack(shadows, sensor.filled, .{ allocator, dng.sensor_width * dng.sensor_height, jpeg.decode, .{input.payload} });
    defer pages.discard(allocator, raw);
    try checkBlack(raw[dng.top * dng.sensor_width .. (dng.top + dng.active_height) * dng.sensor_width], dng.sensor_width, input.black);

    // Compact the active area in place. Release the sensor buffer before
    // allocating a rotated RGB frame.
    for (0..dng.active_height) |y| {
        const src = (y + dng.top) * dng.sensor_width + dng.left;
        std.mem.copyForwards(u16, raw[y * dng.active_width ..][0..dng.active_width], raw[src..][0..dng.active_width]);
    }
    const n = dng.active_width * dng.active_height;
    const camera = try pages.buffer(allocator, Camera, n);
    errdefer pages.discard(allocator, camera);
    if (shadows) |grid| try grid.capture(allocator, raw[input.crop.y * dng.active_width + input.crop.x ..], dng.active_width, input.crop.w, input.crop.h, input.black, input.white, input.portrait());
    const mosaic = try reconstruct(allocator, raw[0..n], dng.active_width, dng.active_height, camera, input.neutral, input.black, input.white, interpolation, shadows);
    if (noise) |m| m.* = try @import("raw_noise.zig").measure(mosaic, camera);
    return camera;
}

fn crop(active: []const Camera, stride: usize, out: []Camera, area: dng.Crop, portrait: bool) void {
    const width = area.w;
    const height = area.h;
    const source = active[area.y * stride + area.x ..];
    if (portrait) return @import("raw_blocks.zig").rotateLeft(source, out, stride, width, height);
    for (0..height) |y| {
        std.mem.copyForwards(Camera, out[y * width ..][0..width], source[y * stride ..][0..width]);
    }
}

pub fn cameraFrame(allocator: std.mem.Allocator, input: dng.Input, interpolation: Interpolation, noise: ?*?@import("raw_noise.zig").Model, shadows: ?*@import("raw_shadows.zig").Grid) ![]Camera {
    const camera = try activeFrame(allocator, input, interpolation, noise, shadows);
    // Portrait tags share the orientation 8 grid and Bayer phase.
    // Finish the turn or reflection after the strip filters.
    if (input.portrait()) {
        defer pages.discard(allocator, camera);
        if (shadows) |grid| grid.setArea(allocator, try grid.area.turned(allocator, .left));
        const upright = try pages.buffer(allocator, Camera, input.crop.w * input.crop.h);
        crop(camera, dng.active_width, upright, input.crop, true);
        return upright;
    }
    // Preserve the in-place crop. The caller frees the whole allocation.
    crop(camera, dng.active_width, camera, input.crop, false);
    return camera;
}

test "GR III preserves measured channels and uses clipped neighbours" {
    var raw = [_]u16{ 63, 64, 65, 255, 1000, 16314, 16383, 67 };
    const neutral = [3]f64{ 0.37, 1, 0.58 };
    var rgb: [8][3]u16 = undefined;
    _ = try reconstruct(std.testing.allocator, &raw, 4, 2, wrap(&rgb), neutral, 64, 16314, .directional, null);
    var expected: [8][3]u16 = undefined;
    try bayer.rggb(.of(&.{ 63, 64, 65, 255, 1000, 16314, 16314, 67 }, 4, 2, 64, 16314, neutral), wrap(&expected));
    for (&expected, [_]u16{ 0, 0, 4, 770, 3774, 65535, 65535, 12 }, [_]usize{ 0, 1, 0, 1, 1, 2, 1, 2 }) |*pixel, code, c| pixel[c] = code;
    try std.testing.expectEqual(expected, rgb);
    raw[5] = 16384;
    try std.testing.expectError(error.InvalidSample, reconstruct(std.testing.allocator, &raw, 4, 2, wrap(&rgb), neutral, 64, 16314, .directional, null));
}

test "GR III measured sites use the declared levels and truncate after scaling" {
    const neutral = [3]f64{ 0.37, 1, 0.58 };
    var rgb: [4][3]u16 = undefined;
    for ([_][2]u16{ .{ 64, 16314 }, .{ 128, 16253 }, .{ 512, 15351 }, .{ 1024, 14322 }, .{ 4032, 12065 } }) |pair| {
        const black, const white = pair;
        var raw = [_]u16{ black - 1, black + 1000, white - 1, 16383 };
        _ = try reconstruct(std.testing.allocator, &raw, 2, 2, wrap(&rgb), neutral, black, white, .directional, null);
        try std.testing.expectEqual(white, raw[3]);
        try std.testing.expectEqual(0, rgb[0][0]);
        try std.testing.expectEqual(65535000 / @as(u32, white - black), rgb[1][1]);
        try std.testing.expectEqual(@as(u16, @intFromFloat(65535.0 * @as(f64, @floatFromInt(white - black - 1)) / @as(f64, @floatFromInt(white - black)))), rgb[2][1]);
        try std.testing.expectEqual(65535, rgb[3][2]);
    }
    // Float32 scaling rounds up to 3866 before truncation. Integer division gives 3865.
    var raw = [_]u16{ 128, 1079, 128, 128 };
    _ = try reconstruct(std.testing.allocator, &raw, 2, 2, wrap(&rgb), neutral, 128, 16249, .directional, null);
    try std.testing.expectEqual(3866, rgb[1][1]);
}

test "GR III separates the optical pedestal from digital gain and ignores isolated hot sites" {
    var row: [256]u16 = @splat(2100);
    @memset(row[232..252], 1024);
    row[239] = 16383;
    try checkBlack(&row, row.len, 2048);
    try std.testing.expectError(error.InvalidBlack, checkBlack(&row, row.len, 512));
    try std.testing.expectError(error.InvalidBlack, checkBlack(&row, row.len, 4032));
}

test "GR III crops in active coordinates before turning orientation 8 anticlockwise" {
    var active: [16 * 14][3]u16 = undefined;
    for (&active, 0..) |*pixel, i| pixel.* = .{ @intCast(i), 1, 2 };
    var upright: [6][3]u16 = undefined;
    crop(wrap(&active), 16, wrap(&upright), .{ .w = 3, .h = 2 }, true);
    for (upright, [_]u16{ 204, 220, 203, 219, 202, 218 }) |pixel, i|
        try std.testing.expectEqual([3]u16{ i, 1, 2 }, pixel);
    crop(wrap(&active), 16, wrap(&active), .{ .w = 3, .h = 2 }, false);
    for (active[0..6], [_]u16{ 202, 203, 204, 218, 219, 220 }) |pixel, i|
        try std.testing.expectEqual([3]u16{ i, 1, 2 }, pixel);
}

test "a portrait gives back its pixels when memory runs out at the turn" {
    const t = std.testing;
    const data = try @import("raw_fixtures.zig").mosaicDng(false);
    defer t.allocator.free(data);
    var input = try dng.parse(data);
    input.orientation = 8;
    var last: usize = std.math.maxInt(usize);
    for (0..3) |back| {
        var memory = t.FailingAllocator.init(t.allocator, .{ .fail_index = last -| back });
        const a = memory.allocator();
        // Any map will do, as long as there is one to turn.
        const area = try a.create(@import("rebuilt_area.zig").Area);
        area.* = .{ .cells = @splat(7) };
        var grid = @import("raw_shadows.zig").Grid{ .area = area };
        const pixels = cameraFrame(a, input, .profile, null, &grid);
        grid.deinit(a);
        if (back == 0) {
            a.free(try pixels);
            last = memory.alloc_index;
        } else try t.expectError(error.OutOfMemory, pixels);
        try t.expectEqual(memory.allocated_bytes, memory.freed_bytes);
    }
}

test "GR III below-black zeros in a blue row remain zero at the measured sites" {
    var raw = [_]u16{ 272, 252, 232, 213, 1702, 0, 2291, 0 };
    var rgb: [8][3]u16 = undefined;
    _ = try reconstruct(std.testing.allocator, &raw, 4, 2, wrap(&rgb), .{ 0.37, 1, 0.58 }, 128, 16249, .directional, null);
    for ([_]usize{ 5, 7 }) |i| try std.testing.expectEqual(0, rgb[i][2]);
    try std.testing.expect(rgb[6][1] > 0);
}

test "GR III edge interpolation blends missing green and retains measured sites" {
    var raw: [64]u16 = @splat(4064);
    raw[36] = 6064;
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    var directional: [64][3]u16 = undefined;
    var blended: [64][3]u16 = undefined;
    _ = try reconstruct(std.testing.allocator, &raw, 8, 8, wrap(&directional), neutral, 64, 16314, .directional, null);
    _ = try reconstruct(std.testing.allocator, &raw, 8, 8, wrap(&blended), neutral, 64, 16314, .edge_green, null);
    try std.testing.expectEqual(directional[36], blended[36]);

    // Both axes have identical curvature. Only the green gradient changes.
    raw[28] = 3064;
    raw[35] = 3064;
    raw[37] = 5064;
    raw[44] = 5064;
    _ = try reconstruct(std.testing.allocator, &raw, 8, 8, wrap(&directional), neutral, 64, 16314, .directional, null);
    _ = try reconstruct(std.testing.allocator, &raw, 8, 8, wrap(&blended), neutral, 64, 16314, .edge_green, null);
    try std.testing.expectEqual(20165, directional[36][1]);
    try std.testing.expectEqual(17478, blended[36][1]);
    try std.testing.expectEqual(24197, blended[36][0]);
    for (directional, blended, 0..) |a, b, i| {
        const c = (i & 1) + ((i / 8) & 1);
        try std.testing.expectEqual(a[c], b[c]);
    }
}

test "GR III edge interpolation keeps measured channels and directional green at clipped red and blue sites" {
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    for ([_][2]u16{ .{ 64, 16314 }, .{ 128, 16253 }, .{ 512, 15351 }, .{ 1024, 14322 }, .{ 4032, 12065 } }) |pair| {
        const black, const white = pair;
        var raw: [100]u16 = undefined;
        for (&raw, 0..) |*sample, i| sample.* = black + @as(u16, @intCast((i * 359) % 8000));
        raw[22] = 16383;
        raw[77] = white;
        var directional: [100][3]u16 = undefined;
        var blended: [100][3]u16 = undefined;
        var original = raw;
        _ = try reconstruct(std.testing.allocator, &raw, 10, 10, wrap(&directional), neutral, black, white, .directional, null);
        _ = try reconstruct(std.testing.allocator, &original, 10, 10, wrap(&blended), neutral, black, white, .edge_green, null);
        for (directional, blended, 0..) |a, b, i| {
            const channel = (i & 1) + ((i / 10) & 1);
            try std.testing.expectEqual(a[channel], b[channel]);
        }
        try std.testing.expectEqual(directional[22][1], blended[22][1]);
        try std.testing.expectEqual(directional[77][1], blended[77][1]);
        try std.testing.expect(directional[44][1] != blended[44][1]);
    }
}

test "GR III profile adjusts flat red impulses with colour and shadow fades" {
    const neutral = [3]f64{ 0.25, 1, 0.25 };
    // Signals above black. With equal axes the edge estimate adds half
    // the impulse to green. At neutral 1/4 the profile adds the full
    // impulse, halfway back for a 2:1 mismatch or a red code of 512.
    const Case = struct { green: u16, background: u16, centre: u16, edge: u16, profile: u16 };
    for ([_]Case{
        .{ .green = 4000, .background = 800, .centre = 1000, .edge = 4100, .profile = 4200 },
        .{ .green = 2000, .background = 800, .centre = 1000, .edge = 2100, .profile = 2150 },
        .{ .green = 508, .background = 191, .centre = 127, .edge = 476, .profile = 460 },
    }) |case| {
        var raw: [64]u16 = undefined;
        for (&raw, 0..) |*sample, i| sample.* = 64 + if ((i ^ (i / 8)) & 1 == 0) case.background else case.green;
        raw[36] = 64 + case.centre; // Red
        raw[27] = 64 + case.centre; // Blue
        var edge: [64][3]u16 = undefined;
        var profile: [64][3]u16 = undefined;
        _ = try reconstruct(std.testing.allocator, &raw, 8, 8, wrap(&edge), neutral, 64, 16314, .edge_green, null);
        _ = try reconstruct(std.testing.allocator, &raw, 8, 8, wrap(&profile), neutral, 64, 16314, .profile, null);
        const baseline = (@as(u32, case.edge) * 65535 + 8125) / 16250;
        try std.testing.expectEqual(baseline, edge[36][1]);
        try std.testing.expectEqual(baseline, profile[27][1]);
        try std.testing.expectEqual((@as(u32, case.profile) * 65535 + 8125) / 16250, profile[36][1]);
        for (edge, profile, 0..) |a, b, i| {
            const channel = (i & 1) + ((i / 8) & 1);
            try std.testing.expectEqual(a[channel], b[channel]);
        }
    }
}
