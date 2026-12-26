//! Lens falloff is centred on the uncropped image. The Effects vignette
//! instead follows the finished frame, including its aspect ratio.
const std = @import("std");
const develop = @import("develop.zig");
const Picture = develop.Picture;
const Settings = develop.Settings;

pub const Mask = extern struct {
    gain: f32,
    radius: f32,
    spread: f32,
    roundness: f32,
    protect: f32,

    pub fn init(amount: f32, midpoint: f32, feather: f32, roundness: f32, protect: f32) Mask {
        return .{
            .gain = @exp2(amount / 40) - 1,
            .radius = 350 + midpoint * 8,
            .spread = 1 + feather * 4,
            .roundness = roundness / 100,
            .protect = if (amount < 0) protect / 100 else 0,
        };
    }

    fn weight(m: Mask, x: f32, y: f32) f32 {
        const inner = @max(0, m.radius - m.spread);
        const radial = std.math.clamp((@sqrt(x * x + y * y) - inner) / (m.radius + m.spread - inner), 0, 1);
        if (m.roundness >= 0) return radial;
        // Feather the signed distance to a rounded rectangle.
        const dx = @abs(x) - 0.9 * m.radius;
        const dy = @abs(y) - 0.9 * m.radius;
        const a = @max(dx, 0);
        const b = @max(dy, 0);
        const distance = @min(0, @max(dx, dy)) + @sqrt(a * a + b * b) - m.radius * 0.1;
        const t = std.math.clamp(0.5 + 0.35 * distance / m.spread, 0, 1);
        const square = t * t * (3 - 2 * t);
        return radial + (radial - square) * m.roundness;
    }

    fn rows(m: Mask, pic: *Picture, first: usize, end: usize) void {
        const w: f32 = @floatFromInt(pic.width);
        const h: f32 = @floatFromInt(pic.height);
        const side = @min(w, h);
        const sx = 2000 / (w + (side - w) * @max(0, m.roundness));
        const sy = 2000 / (h + (side - h) * @max(0, m.roundness));
        for (first..end) |y| {
            const v = (@as(f32, @floatFromInt(y)) + 0.5 - h / 2) * sy;
            for (0..pic.width) |x| {
                const u = (@as(f32, @floatFromInt(x)) + 0.5 - w / 2) * sx;
                const rgb = pic.pixels[3 * (y * pic.width + x) ..][0..3];
                const light = std.math.clamp(0.28804 * rgb[0] + 0.71187 * rgb[1] + 0.00009 * rgb[2], 0, 1);
                const gain = 1 + m.gain * m.weight(u, v) * (1 - m.protect * light);
                for (rgb) |*c| c.* *= gain;
            }
        }
    }
};

pub const Lens = struct {
    pub fn apply(pic: *Picture, s: Settings, _: std.mem.Allocator) !void {
        if (s.lens_amount != 0) try develop.parallel(pic, Mask.init(s.lens_amount, s.lens_midpoint, 65, 100, 0), Mask.rows);
    }
};

pub fn apply(pic: *Picture, s: Settings, _: std.mem.Allocator) !void {
    if (s.vignette != 0) try develop.parallel(pic, Mask.init(s.vignette, s.midpoint, s.feather, s.roundness, s.vignette_highlights), Mask.rows);
}

test "off-centre crop keeps optical falloff but recentres the protected vignette" {
    var data: [9 * 3 * 3]f32 = @splat(0.25);
    var pic = Picture{ .pixels = &data, .width = 9, .height = 3, .full_long_edge = 9 };
    const crop = Settings{ .crop_ratio = 1, .centre_x = 1, .lens_amount = 40 };
    try develop.apply(&pic, crop, std.testing.allocator);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pic.pixels[12], 1e-6);
    @memset(pic.pixels, 0.25);
    @memset(pic.pixels[0..3], 1.25);
    try apply(&pic, .{ .vignette = -40, .feather = 0, .vignette_highlights = 100 }, std.testing.allocator);
    try std.testing.expectEqual(1.25, pic.pixels[0]);
    try std.testing.expectEqual(0.25, pic.pixels[12]);
    try std.testing.expect(pic.pixels[24] < 0.25);
}
