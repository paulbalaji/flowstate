//! DNG 1.7.1 pp. 115–116. Map coordinates refer to the entire image at
//! the current stage, even for a single Bayer phase or a partial area.
const std = @import("std");

const Axis = struct {
    lo: usize,
    hi: usize,
    fraction: f64,

    fn at(position: usize, size: usize, points: usize, spacing: f64, origin: f64) Axis {
        const center = (@as(f64, @floatFromInt(position)) + 0.5) / @as(f64, @floatFromInt(size));
        const index = std.math.clamp((center - origin) / spacing, 0, @as(f64, @floatFromInt(points - 1)));
        const lo: usize = @intFromFloat(index);
        return .{ .lo = lo, .hi = @min(lo + 1, points - 1), .fraction = index - @as(f64, @floatFromInt(lo)) };
    }

    fn mix(self: Axis, a: f64, b: f64) f64 {
        return a * (1 - self.fraction) + b * self.fraction;
    }
};

const dng = @import("dng_warp.zig");
const Sample = @import("sample.zig").Sample;
const Scale = @import("sample.zig").Scale;
const warp = @import("warp_probe.zig");

pub const Map = struct {
    top: usize,
    left: usize,
    bottom: usize,
    right: usize,
    plane: usize,
    planes: usize,
    dy: usize,
    dx: usize,
    rows: usize,
    cols: usize,
    channels: usize,
    sy: f64,
    sx: f64,
    oy: f64,
    ox: f64,
    data: []const u8,

    fn real(bytes: []const u8) !f64 {
        const n: f64 = @bitCast(std.mem.readInt(u64, bytes[0..8], .big));
        if (!std.math.isFinite(n)) return error.InvalidOpcode;
        return n;
    }

    pub fn read(data: []const u8, w: usize, h: usize, components: usize) !Map {
        if (data.len < 76) return error.InvalidOpcode;
        var area: [8]usize = undefined;
        for (&area, 0..) |*v, i| v.* = dng.word(data[i * 4 ..], .big);
        const top, const left, const bottom, const right, const plane, const planes, const dy, const dx = area;
        if (top >= bottom or bottom > h or left >= right or right > w or
            planes == 0 or plane + planes > components or dx == 0 or dy == 0) return error.InvalidOpcode;
        const rows: usize = dng.word(data[32..], .big);
        const cols: usize = dng.word(data[36..], .big);
        const channels: usize = dng.word(data[72..], .big);
        const size = data.len - 76;
        if (rows == 0 or cols == 0 or channels == 0 or rows * cols > size / 4 / channels or
            rows * cols * channels * 4 != size) return error.InvalidOpcode;
        const sy = try real(data[40..]);
        const sx = try real(data[48..]);
        const oy = try real(data[56..]);
        const ox = try real(data[64..]);
        if (sx <= 0 or sy <= 0) return error.InvalidOpcode;
        for (0..size / 4) |i| {
            const gain: f32 = @bitCast(dng.word(data[76 + 4 * i ..], .big));
            if (!std.math.isFinite(gain) or gain <= 0) return error.InvalidOpcode;
        }
        return .{ .top = top, .left = left, .bottom = bottom, .right = right, .plane = plane, .planes = planes, .dy = dy, .dx = dx, .rows = rows, .cols = cols, .channels = channels, .sy = sy, .sx = sx, .oy = oy, .ox = ox, .data = data[76..] };
    }

    fn sample(self: Map, comptime order: std.lang.Endian, row: usize, col: usize, channel: usize) f32 {
        const i = (row * self.cols + col) * self.channels + channel;
        return @bitCast(std.mem.readInt(u32, self.data[4 * i ..][0..4], order));
    }

    pub fn apply(self: Map, scale: Scale, pixels: [*]Sample, w: usize, h: usize, comptime components: usize) void {
        self.applyOrdered(.big, scale, pixels, w, h, components);
    }

    fn applyOrdered(self: Map, comptime order: std.lang.Endian, scale: Scale, pixels: [*]Sample, w: usize, h: usize, comptime components: usize) void {
        var y = self.top;
        while (y < self.bottom) : (y += self.dy) {
            const v = Axis.at(y, h, self.rows, self.sy, self.oy);
            var x = self.left;
            while (x < self.right) : (x += self.dx) {
                const u = Axis.at(x, w, self.cols, self.sx, self.ox);
                for (0..self.planes) |c| {
                    const channel = @min(c, self.channels - 1);
                    const left = v.mix(self.sample(order, v.lo, u.lo, channel), self.sample(order, v.hi, u.lo, channel));
                    const right = v.mix(self.sample(order, v.lo, u.hi, channel), self.sample(order, v.hi, u.hi, channel));
                    const pixel = &pixels[(y * w + x) * components + self.plane + c];
                    pixel.* = warp.store(scale, @as(f64, @floatFromInt(scale.open(pixel.*))) * u.mix(left, right));
                }
            }
        }
    }
};

pub export fn sg_dng_gain_map(
    pixels: [*][3]u16,
    width: usize,
    height: usize,
    gains: [*]const [3]f32,
    cols: usize,
    rows: usize,
    spacing_x: f64,
    spacing_y: f64,
    origin_x: f64,
    origin_y: f64,
) c_int {
    if (width == 0 or height == 0 or width > std.math.maxInt(usize) / 6 / height or
        cols == 0 or rows == 0 or cols > std.math.maxInt(usize) / 12 / rows) return 1;
    if (!std.math.isFinite(origin_x) or !std.math.isFinite(origin_y) or
        !std.math.isFinite(spacing_x) or !std.math.isFinite(spacing_y) or spacing_x <= 0 or spacing_y <= 0) return 1;
    for (gains[0 .. rows * cols]) |gain| {
        for (gain) |v| if (!std.math.isFinite(v) or v <= 0) return 1;
    }
    const map = Map{ .top = 0, .left = 0, .bottom = height, .right = width, .plane = 0, .planes = 3, .dy = 1, .dx = 1, .rows = rows, .cols = cols, .channels = 3, .sy = spacing_y, .sx = spacing_x, .oy = origin_y, .ox = origin_x, .data = std.mem.sliceAsBytes(gains[0 .. rows * cols]) };
    map.applyOrdered(@import("builtin").target.cpu.arch.endian(), .{}, @ptrCast(pixels), width, height, 3);
    return 0;
}

test "map validation precedes any gain and single-point grids clamp" {
    const original: [2][3]u16 = @splat(.{ 5, 7, 32768 });
    var pixels = original;
    const gains = [_][3]f32{ .{ 0.5, 0.5, 2 }, .{ 1, 1, std.math.nan(f32) } };
    try std.testing.expectEqual(1, sg_dng_gain_map(&pixels, 2, 1, &gains, 2, 1, 1, 1, 0, 0));
    try std.testing.expectEqualDeep(original, pixels);
    try std.testing.expectEqual(0, sg_dng_gain_map(&pixels, 2, 1, &gains, 1, 1, 1, 1, 0, 0));
    try std.testing.expectEqualDeep(@as([2][3]u16, @splat(.{ 2, 4, 65535 })), pixels);
}

test "pitched gain maps use image coordinates, clamp edges and repeat the last map plane" {
    var bytes: [76 + 16]u8 = @splat(0);
    for ([_]u32{ 1, 1, 7, 7, 0, 1, 2, 2, 2, 2 }, 0..) |v, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], v, .big);
    for ([_]f64{ 0.5, 0.5, 0.25, 0.25 }, 0..) |v, i| std.mem.writeInt(u64, bytes[40 + i * 8 ..][0..8], @bitCast(v), .big);
    bytes[75] = 1;
    for ([_]f32{ 1, 3, 5, 7 }, 0..) |v, i| std.mem.writeInt(u32, bytes[76 + i * 4 ..][0..4], @bitCast(v), .big);
    var raw: [49]u16 = @splat(100);
    (try Map.read(&bytes, 7, 7, 1)).apply(.{}, @import("sample.zig").wrap(&raw), 7, 7, 1);
    for (raw, 0..) |v, i| {
        const expected = [_]u16{ 100, 200, 300, 300, 400, 500, 500, 600, 700 };
        const x = i % 7;
        const y = i / 7;
        try std.testing.expectEqual(if (x % 2 == 1 and y % 2 == 1) expected[y / 2 * 3 + x / 2] else @as(u16, 100), v);
    }
    bytes[19] = 1;
    bytes[23] = 2;
    try std.testing.expectError(error.InvalidOpcode, Map.read(&bytes, 7, 7, 1));
    var rgb: [49][3]u16 = @splat(.{ 100, 200, 15000 });
    (try Map.read(&bytes, 7, 7, 3)).apply(.{}, @ptrCast(&rgb), 7, 7, 3);
    try std.testing.expectEqual([3]u16{ 100, 800, 60000 }, rgb[24]);
    try std.testing.expectEqual([3]u16{ 100, 1400, 65535 }, rgb[40]);
    try std.testing.expectError(error.InvalidOpcode, Map.read(bytes[0 .. bytes.len - 1], 7, 7, 3));
}
