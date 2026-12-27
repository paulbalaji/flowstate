//! Lens falloff is centred on the uncropped image. The Effects vignette
//! instead follows the finished frame, including its aspect ratio.
const std = @import("std");
const develop = @import("develop.zig");
const Picture = develop.Picture;
const Settings = develop.Settings;
const curve = @import("curve.zig");
const tone = @import("dcp_curve.zig");
const srgb = @import("dcp_map.zig");
const Style = enum(u32) { highlight = 1, colour, paint };

// The radial gain acts on exposure. Estimate it from root light with a
// monotone rational curve fitted to a synthetic grey ramp. Its quadratic
// inverse rolls bright corrections off gradually without clipping the input.
fn exposure(channel: f32) f32 {
    const x = @sqrt(std.math.clamp(channel, 0, 1));
    return x * (1 - 0.9326 * x) / (1 + x * (0.669 * x - 1.6574));
}

fn fromExposure(q: f32) f32 {
    const x = (2 * q) / (1 + 1.6574 * q + @sqrt(1 + q * (0.07097476 * q - 0.4156)));
    return x * x;
}

fn scaleExposure(channel: f32, gain: f32) f32 {
    if (gain == 1 or channel <= 0) return channel;
    return fromExposure(exposure(channel) * gain) + @max(0, channel - 1);
}

pub const Lens = struct {
    strength: f32,
    power: f32,
    darken: bool,

    fn rows(self: Lens, pic: *Picture, first: usize, end: usize) void {
        const canvas = pic.canvas orelse .{ pic.width, pic.height };
        const w: f32 = @floatFromInt(canvas[0]);
        const h: f32 = @floatFromInt(canvas[1]);
        const scale = 1 / (w * w + h * h);
        for (first..end) |y| {
            const v = 2 * @as(f32, @floatFromInt(y + pic.origin[1])) + 1 - h;
            for (pic.rows(y, y + 1), 0..) |*rgb, x| {
                const u = 2 * @as(f32, @floatFromInt(x + pic.origin[0])) + 1 - w;
                const r2 = (u * u + v * v) * scale;
                const falloff = if (self.power == 3) r2 * r2 * r2 else std.math.pow(f32, r2, self.power);
                const gain = 1 + self.strength * falloff;
                for (rgb) |*channel| channel.* = scaleExposure(channel.*, if (self.darken) 1 / gain else gain);
            }
        }
    }

    pub fn apply(pic: *Picture, s: Settings, _: std.mem.Allocator) !void {
        if (s.lens_amount == 0) return;
        try develop.parallel(pic, Lens{
            .strength = @exp2(@abs(s.lens_amount) / 50) - 1,
            .power = 1 + s.lens_midpoint / 25,
            .darken = s.lens_amount < 0,
        }, rows);
    }
};

// Invert a few equal-density contours from flat greys. Midpoint moves the
// contours, Feather changes their spacing. Interpolate positions before
// sampling so a hard edge moves continuously across the frame.
const Contours = [9]f64;
const normal: Contours = .{ 0, 0.22, 0.38, 0.52, 0.62, 0.70, 0.80, 0.90, 1 };

fn contours(value: f32, stops: [5]Contours) [normal.len]curve.Point {
    const t = std.math.clamp(value / 25, 0, 4);
    const i: usize = @min(@as(usize, @intFromFloat(t)), 3);
    const f = t - @as(f32, @floatFromInt(i));
    var result: [normal.len]curve.Point = undefined;
    for (&result, normal, stops[i], stops[i + 1]) |*point, r, a, b| {
        point.* = .{ .x = a + (b - a) * f, .y = r };
    }
    return result;
}

pub const Mask = struct {
    density: [2049]f32,
    x: Axis,
    y: Axis,
    darken: bool,
    protect: f32,
    style: Style,

    pub const Axis = extern struct {
        offset: f32,
        scale: f32,
        weight: f32,
        fn square(axis: Axis, position: usize) f32 {
            const v = @max(0, 1 - (axis.offset - @abs(@as(f32, @floatFromInt(position)) + 0.5 - axis.offset)) * axis.scale);
            return v * v * axis.weight;
        }
    };

    pub fn init(width: usize, height: usize, s: Settings) !Mask {
        if (s.vignette_style < 1 or s.vignette_style > 3 or !(@abs(s.vignette) <= 100 and @abs(s.roundness) <= 100 and
            s.midpoint >= 0 and s.midpoint <= 100 and s.feather >= 0 and s.feather <= 100 and
            s.vignette_highlights >= 0 and s.vignette_highlights <= 100)) return error.InvalidPicture;
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const round = s.roundness / 100;
        const side = @max(w, h) * (1 + 0.9 * @min(round, 0));
        const wx = 0.5 + @max(0, round) * (w * w / (w * w + h * h) - 0.5);
        var mask = Mask{
            .x = .{ .offset = w / 2, .scale = 2 / @min(side, w), .weight = wx },
            .y = .{ .offset = h / 2, .scale = 2 / @min(side, h), .weight = 1 - wx },
            .density = undefined,
            .darken = s.vignette < 0,
            .protect = s.vignette_highlights / 100,
            .style = @fromBackingInt(@intCast(s.vignette_style)),
        };
        const mid = contours(s.midpoint, .{
            .{ 0, 0.054, 0.181, 0.308, 0.403, 0.486, 0.593, 0.743, 1 },
            .{ 0, 0.160, 0.288, 0.412, 0.508, 0.593, 0.711, 0.852, 1 },
            normal,
            .{ 0, 0.317, 0.515, 0.660, 0.750, 0.814, 0.877, 0.933, 1 },
            .{ 0, 0.542, 0.722, 0.867, 0.932, 0.957, 0.973, 0.983, 1 },
        });
        const soft = contours(s.feather, .{
            .{ 0.65, 0.676, 0.690, 0.6983, 0.7029, 0.7061, 0.7094, 0.7134, 0.724 },
            .{ 0, 0.413, 0.536, 0.615, 0.663, 0.697, 0.735, 0.796, 1 },
            normal,
            if (mask.style == .paint)
                .{ 0, 0.10, 0.25, 0.423, 0.567, 0.695, 0.844, 0.95, 1 }
            else
                .{ 0, 0.121, 0.303, 0.494, 0.631, 0.743, 0.864, 0.934, 0.98 },
            if (mask.style == .paint)
                .{ 0, 0.044, 0.163, 0.342, 0.518, 0.690, 0.878, 0.975, 1 }
            else
                .{ 0, 0.292, 0.455, 0.594, 0.702, 0.799, 0.898, 0.945, 0.97 },
        });
        const amount = @abs(s.vignette) / 100;
        const shading = attenuation(amount, mask.style);
        const opacity: f32 = @floatCast(if (mask.darken) 1 - srgb.decode(1 - amount) else srgb.decode(amount));
        for (&mask.density, 0..) |*entry, i| {
            const radius = @as(f64, @floatFromInt(i)) / 2048;
            const u = curve.sample(&mid, radius);
            const r: f32 = if (u <= soft[0].x) 0 else @floatCast(curve.sample(&soft, u));
            entry.* = if (mask.style == .paint)
                opacity * (if (mask.darken) @as(f32, @floatCast(curve.sample(&shading, r))) else @min(1, lift(r, 1) / 11.7))
            else if (mask.darken)
                @floatCast(curve.sample(&shading, r))
            else
                lift(r, amount) * (if (mask.style == .colour) @as(f32, 0.54) else 1);
        }
        return mask;
    }

    // Negative amounts attenuate scene light. Positive amounts add a veil,
    // strongest on black. Both responses are fitted to synthetic grey steps.
    fn attenuation(a: f64, style: Style) [13]curve.Point {
        const radii = [_]f64{ 0, 0.2, 0.3, 0.4, 0.5, 0.6, 0.65, 0.7, 0.75, 0.8, 0.85, 0.9, 1 };
        const half = [_]f64{ 0, 0.002, 0.013, 0.05, 0.143, 0.312, 0.426, 0.546, 0.647, 0.707, 0.744, 0.766, 0.794 };
        const full = [_]f64{ 0, 0.003, 0.02, 0.082, 0.234, 0.474, 0.62, 0.768, 0.88, 0.94, 0.967, 0.977, 0.989 };
        const overlay = [_]f64{ 0, 0.003, 0.0195, 0.075, 0.207, 0.446, 0.601, 0.764, 0.891, 0.957, 0.986, 0.996, 1 };
        var points: [radii.len]curve.Point = undefined;
        for (&points, radii, half, full, overlay) |*point, x, b, c, paint| {
            const y = if (style == .paint)
                paint
            else if (a <= 0.5)
                a * (2 * b + (1 - 2 * a) * (0.55 * b + 0.25 * b * b))
            else
                b + (2 * a - 1) * (c - b) * (1 + 2.5 * b * (1 - a));
            point.* = .{ .x = x, .y = y };
        }
        return points;
    }

    fn lift(r: f32, a: f32) f32 {
        const x = r * r;
        const x4 = x * x * x * x;
        const shape = r * x * x * (0.07 + x * (12.21 + x * (124 * x - 63))) / (1 + x4 * (4.23 + 16.24 * x * x * x));
        return shape * a * a * (2.61 + a * (0.56 + 0.256 * a));
    }

    fn shade(gain: f32, c: f64) f64 {
        return scaleExposure(@floatCast(c), gain);
    }

    fn rows(self: *const Mask, pic: *Picture, first: usize, end: usize) void {
        for (first..end) |y| {
            const v = self.y.square(y + pic.origin[1]);
            for (pic.rows(y, y + 1), 0..) |*rgb, x| {
                const t = 2048 * @sqrt(v + self.x.square(x + pic.origin[0]));
                const i: usize = @min(2047, @as(usize, @intFromFloat(t)));
                const d = self.density[i] + (t - @as(f32, @floatFromInt(i))) * (self.density[i + 1] - self.density[i]);
                if (d == 0) continue;
                // Protect the whole pixel according to its brightest channel.
                // Moving the three channels separately can colour a highlight.
                const peak = @max(rgb[0], rgb[1], rgb[2]);
                const protection = self.protect * std.math.clamp((exposure(peak) - 0.8) * 0.28, 0, 1);
                if (self.darken and self.style == .highlight) {
                    const gain = 1 - d * (1 - protection);
                    const result = tone.applyTone(.{ rgb[0], rgb[1], rgb[2] }, gain, shade);
                    for (rgb, result) |*c, value| c.* = @floatCast(value);
                    continue;
                }
                for (rgb) |*channel| {
                    const c = channel.*;
                    if (self.style == .paint) {
                        channel.* += d * (if (self.darken) -c else 1 - c);
                    } else if (self.darken) {
                        const density = d * (0.976 + 0.035 * std.math.clamp(c, 0, 1));
                        channel.* = scaleExposure(c, @max(0, 1 - density * (1 - protection)));
                    } else {
                        const q = exposure(c);
                        const delta = @min(8, d);
                        channel.* = fromExposure(q + delta * (1 - 0.111 * q)) + (c - std.math.clamp(c, 0, 1));
                    }
                }
            }
        }
    }
};

pub fn apply(pic: *Picture, s: Settings, _: std.mem.Allocator) !void {
    if (s.vignette == 0) return;
    const canvas = pic.canvas orelse .{ pic.width, pic.height };
    const mask = try Mask.init(canvas[0], canvas[1], s);
    try develop.parallel(pic, &mask, Mask.rows);
}

test "off-centre crop keeps optical falloff but recentres the protected vignette" {
    var data: [9 * 3 * 3]f32 = @splat(0.25);
    var pic = Picture{ .pixels = &data, .width = 9, .height = 3, .full_long_edge = 9 };
    const crop = Settings{ .crop_ratio = 1, .centre_x = 1, .lens_amount = 40 };
    try develop.apply(&pic, crop, std.testing.allocator);
    try std.testing.expect(pic.pixels[0] < pic.pixels[12] and pic.pixels[12] < pic.pixels[24]);
    @memset(pic.pixels, 0.25);
    const highlight = [3]f32{ 1.25, 0.6, 0.2 };
    pic.pixels[0..3].* = highlight;
    try apply(&pic, .{ .vignette = -40, .vignette_highlights = 100 }, std.testing.allocator);
    try std.testing.expectEqual(highlight, pic.pixels[0..3].*);
    try std.testing.expectEqual(0.25, pic.pixels[12]);
    try std.testing.expect(pic.pixels[24] < 0.25);
}

test "lens gain and post-crop shading reproduce the grey field at seven tenths radius" {
    const Case = struct { settings: Settings, light: f32 };
    for ([_]Case{
        .{ .settings = .{ .lens_amount = -100 }, .light = 0.102 },
        .{ .settings = .{ .lens_amount = 100 }, .light = 0.248 },
        .{ .settings = .{ .vignette = -50 }, .light = 0.046 },
        .{ .settings = .{ .vignette = 50 }, .light = 0.356 },
        .{ .settings = .{ .vignette = -50, .vignette_style = 3 }, .light = 0.064 },
        .{ .settings = .{ .vignette = -50, .midpoint = 100 }, .light = 0.153 },
    }) |case| {
        var data: [10 * 10 * 3]f32 = @splat(0.1603);
        var pic = Picture{ .pixels = &data, .width = 10, .height = 10, .full_long_edge = 10 };
        try develop.apply(&pic, case.settings, std.testing.allocator);
        try std.testing.expectApproxEqAbs(case.light, data[11 * 3], 0.009);
        try std.testing.expectEqual(data[11 * 3], data[88 * 3 + 2]);
    }
}
