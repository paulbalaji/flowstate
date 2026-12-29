//! A limit multiplies the completed (possibly inverted) mask. Work in
//! upright, unedited BrushGuide bytes, never the display or cropped photo.
const std = @import("std");
const brush = @import("brush.zig");
const RGB = @Vector(3, f32);
const Point = @Vector(2, f32);
pub const Pixel = [4]u8;

pub const Guide = struct {
    rgba: []const Pixel,
    width: u32,
    height: u32,

    pub fn init(pixels: []const Pixel, width: u32, height: u32) !Guide {
        if (width == 0 or height == 0 or @as(u64, width) * height != pixels.len) return error.InvalidMask;
        return .{ .rgba = pixels, .width = width, .height = height };
    }

    fn noise(self: Guide) f32 {
        return brush.guideNoise(self.rgba.ptr, self.width, self.height);
    }

    pub fn pick(self: Guide, start: Point, end: Point) ![3]f32 {
        for ([2]Point{ start, end }) |p| {
            if (!brush.unit(p[0]) or !brush.unit(p[1])) return error.InvalidMask;
        }
        const scale = Point{ @floatFromInt(self.width), @floatFromInt(self.height) };
        return brush.sample(self.rgba.ptr, self.width, self.height, start * scale, end * scale);
    }

    pub fn threshold(self: Guide) u32 {
        return @intFromFloat(@round(18 + 3 * self.noise()));
    }

    // Median of the centre and its four neighbours, then a weighted
    // average within two pixels. Skip neighbours across a colour edge.
    pub fn filtered(self: Guide, x: u32, y: u32, limit: u32) Pixel {
        const i = @as(usize, y) * self.width + x;
        const a = rgb(self.rgba[if (x == 0) i else i - 1]);
        const b = rgb(self.rgba[if (x + 1 == self.width) i else i + 1]);
        const c = rgb(self.rgba[if (y == 0) i else i - self.width]);
        const d = rgb(self.rgba[if (y + 1 == self.height) i else i + self.width]);
        const lo = @max(@min(a, b), @min(c, d));
        const hi = @min(@max(a, b), @max(c, d));
        const centre = @min(@max(rgb(self.rgba[i]), @min(lo, hi)), @max(lo, hi));
        var sum: Triple = @splat(0);
        var total: u32 = 0;
        for (y -| 2..@min(self.height, y + 3)) |row| {
            for (x -| 2..@min(self.width, x + 3)) |col| {
                const v = rgb(self.rgba[row * self.width + col]);
                const w = limit -| @reduce(.Max, @max(v, centre) - @min(v, centre));
                sum += v * @as(Triple, @splat(w));
                total += w;
            }
        }
        const result = if (total == 0) centre else (sum + @as(Triple, @splat(total / 2))) / @as(Triple, @splat(total));
        return .{ @intCast(result[0]), @intCast(result[1]), @intCast(result[2]), 255 };
    }
    const Triple = @Vector(3, u32);
    fn rgb(pixel: Pixel) Triple {
        return @as(@Vector(3, u8), pixel[0..3].*);
    }
};

fn luma(rgb: RGB) f32 {
    return @reduce(.Add, rgb * RGB{ 0.2126, 0.7152, 0.0722 });
}

// Same layout as Range in mask_range.metal. The handles and Width use 0...100.
// No picks means brightness. An unfinished colour pick has no active limit.
pub const Range = extern struct {
    low: f32 = 0,
    high: f32 = 100,
    width: f32 = 50,
    count: u32 = 0,
    picks: [5][3]f32 = @splat(@splat(0)),

    pub fn add(self: *Range, sample: [3]f32) !void {
        if (self.count >= self.picks.len) return error.InvalidMask;
        for (sample) |c| if (!(c >= 0 and c <= 255.001)) return error.InvalidMask;
        self.picks[self.count] = sample;
        self.count += 1;
    }

    pub fn weight(self: Range, pixel: Pixel) f32 {
        const rgb: RGB = @floatFromInt(@as(@Vector(3, u8), pixel[0..3].*));
        var distance: f32 = 0;
        if (self.count == 0) {
            const y = luma(rgb) * (100.0 / 255.0);
            distance = @max(self.low - y, y - self.high) / 12;
        } else {
            // Remove most of the common light change so shaded leaves
            // still match. Keep some to distinguish neutral tones.
            var nearest: f32 = std.math.inf(f32);
            for (self.picks[0..self.count]) |pick| {
                const delta = rgb - @as(RGB, pick);
                const d = delta - @as(RGB, @splat(0.8 * luma(delta)));
                nearest = @min(nearest, @reduce(.Add, d * d));
            }
            const radius = 12 + 0.65 * self.width;
            distance = (@sqrt(nearest) - 0.4 * radius) / (0.6 * radius);
        }
        const t = std.math.clamp(distance, 0, 1);
        return 1 - t * t * (3 - 2 * t);
    }
};

test "a bright noise spike does not punch a hole in a shadow selection" {
    var pixels: [25]Pixel = @splat(.{ 50, 50, 50, 255 });
    pixels[12] = .{ 245, 245, 245, 255 };
    const guide = try Guide.init(&pixels, 5, 5);
    const range = Range{ .high = 25 };
    try std.testing.expectEqual(@as(f32, 1), range.weight(guide.filtered(2, 2, 12)));
}

test "a bright noise spike does not break a colour match or spill across an edge" {
    const other = Pixel{ 196, 196, 196, 255 };
    for ([_]Pixel{
        .{ 188, 127, 99, 255 },
        .{ 83, 122, 49, 255 },
        .{ 93, 162, 233, 255 },
        .{ 251, 30, 159, 255 },
    }) |colour| {
        var pixels: [50]Pixel = @splat(other);
        for (0..5) |y| @memset(pixels[y * 10 ..][0..5], colour);
        pixels[22] = .{ 255, 255, 255, 255 };
        const guide = try Guide.init(&pixels, 10, 5);
        var range = Range{};
        try range.add(try guide.pick(.{ 0.2, 0.45 }, .{ 0.28, 0.55 }));
        try std.testing.expectEqual(@as(f32, 1), range.weight(guide.filtered(2, 2, 54)));
        try std.testing.expectEqual(@as(f32, 1), range.weight(guide.filtered(4, 2, 54)));
        try std.testing.expectEqual(@as(f32, 0), range.weight(guide.filtered(5, 2, 54)));
    }
}
