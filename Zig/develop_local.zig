//! Both controls use the same unedited guide. The scene key sets the
//! transition, while differences within the picture set the local strength.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const Meter = @import("develop_tone.zig").Meter;
const pyramid = @import("local_tone_pyramid.zig");

const Tone = struct {
    key: Scene,
    meter: ?Meter,
    masks: @import("masks.zig").Frame,
    highlights: f32,
    shadows: f32,

    // Pass small differences to the next scale. Retain large steps in the
    // guide so a contrasting field cannot pull detail across a strong edge.
    pub fn remap(_: Tone, value: f32, parent: f32, _: usize) f32 {
        const delta = parent - value;
        const t = delta / 0.28;
        return value + delta / (1 + t * t);
    }

    fn highlight(self: Tone, y: f32, guide: f32) f32 {
        return self.highlights * (0.012 + 0.077 * y + 1.14 * @max(0, guide - self.key.mean - 0.06));
    }

    fn shadow(self: Tone, guide: f32) f32 {
        return self.shadows * (self.key.floor + 1.08 * @max(0, self.key.shadow - guide));
    }

    // A bounded change in the odds of square-root lightness fixes both
    // endpoints without clipping the values between them.
    fn move(x: f32, amount: f32) f32 {
        if (x <= 0 or x >= 1) return x;
        const gain = (1 + amount) / (1 + amount * (2 * @sqrt(x) - 1));
        return x * gain * gain;
    }

    pub fn adjust(global: Tone, rgb: local.RGB, y: f32, base: f32, i: usize) local.RGB {
        var self = global;
        const highlights = self.masks.amount("highlights", i, self.highlights);
        const shadows = self.masks.amount("shadows", i, self.shadows);
        if (highlights == 0 and shadows == 0) return rgb;
        const gain = scaled(highlights, shadows, self.meter);
        self.highlights = gain.highlights;
        self.shadows = gain.shadows;
        // Fade the local part at either end. High-contrast steps should
        // retain their plateaux even at the limits of the sliders.
        const weight = @min(0.85, 2 * y, @max(0, 3 - 4 * y));
        const guide = y + weight * (base - y);
        const amount = std.math.clamp(self.highlight(y, guide) + self.shadow(guide), -0.7, 0.7);
        const lo = @reduce(.Min, rgb);
        const hi = @reduce(.Max, rgb);
        const dark = move(lo, amount);
        const bright = move(hi, amount);
        const scale = if (hi > lo) (bright - dark) / (hi - lo) else 0;
        return @as(local.RGB, @splat(dark)) + (rgb - @as(local.RGB, @splat(lo))) * @as(local.RGB, @splat(scale));
    }
};

pub const Scene = struct { mean: f32, shadow: f32, floor: f32 };

// Estimate occupancy of both ends with soft thresholds. A bright tail
// broadens Shadows, while a large near-black field narrows it.
fn sceneKey(pic: *develop.Picture) Scene {
    const step = spacing(pic);
    var total: f64 = 0;
    var dark: f64 = 0;
    var bright: f64 = 0;
    var count: usize = 0;
    var y: usize = @min(pic.height - 1, step / 2);
    while (y < pic.height) : (y += step) {
        const row = pic.rows(y, y + 1);
        var x: usize = @min(pic.width - 1, step / 2);
        while (x < pic.width) : (x += step) {
            const v = @min(1, local.light(row[x]));
            total += v;
            dark += @max(0, 0.15 - v);
            bright += @max(0, v - 0.8);
            count += 1;
        }
    }
    const n: f64 = @floatFromInt(count);
    const mean = total / n;
    const low = dark / (0.15 * n);
    const high = bright / (0.2 * n);
    // On a dark RAW the unlit field brings the highlight transition down.
    // Penalising Shadows for that field as well leaves little lift at night.
    const raw = pic.camera != null;
    const highlight = if (raw)
        std.math.clamp(mean - 0.38 * low - 0.015, -0.035, 0.68)
    else
        std.math.clamp(mean, 0.22, 0.68);
    const shadow: f32 = @floatCast(if (raw)
        std.math.clamp(0.88 * mean + 0.065 + 0.6 * high, 0.215, 0.65)
    else
        std.math.clamp(mean + 0.7 * high - 4 * low * low, 0.18, 0.58));
    const t = shadow / 0.42;
    return .{
        .mean = @floatCast(highlight),
        .shadow = shadow,
        .floor = if (raw) 0.035 + 0.02 * t * t else 0.04 * t * t,
    };
}

fn spacing(pic: *const develop.Picture) usize {
    return @max(1, @max(pic.width, pic.height) / 256);
}

// A mask must not change Highlights or Shadows outside its own area.
// Measure the scene as it is without masks, from the same samples.
pub fn unmasked(pic: *const develop.Picture, settings: develop.Settings, scratch: std.mem.Allocator) !Scene {
    const step = spacing(pic);
    const left = @min(pic.width - 1, step / 2);
    const top = @min(pic.height - 1, step / 2);
    const w = (pic.width - 1 - left) / step + 1;
    const h = (pic.height - 1 - top) / step + 1;
    const pixels = try scratch.alloc(f32, w * h * 3);
    defer scratch.free(pixels);
    var small = pic.*;
    small.pixels = pixels;
    small.width = w;
    small.height = h;
    small.local = .{};
    const source = if (pic.camera) |camera| camera.source else null;
    if (source != null and pic.local.has("exposure")) {
        // The RAW pixels already include local Exposure. Rebuild only the
        // scene samples at Basic Exposure, with the same calibration.
        try source.?.sample(&small, left, top, step);
        try @import("develop_calibration.zig").apply(&small, settings, scratch);
    } else for (0..h) |y| {
        const row = pic.rows(top + y * step, top + y * step + 1);
        for (small.rows(y, y + 1), 0..) |*rgb, x| rgb.* = row[left + x * step];
    }
    try @import("develop_tone.zig").controls(&small, settings, scratch);
    return sceneKey(&small);
}

pub const Strengths = struct { highlights: f32, shadows: f32 };

pub fn strengths(s: develop.Settings, meter: ?Meter) !Strengths {
    if (!(@abs(s.highlights) <= 100 and @abs(s.shadows) <= 100)) return error.InvalidAmount;
    return scaled(s.highlights, s.shadows, meter);
}

pub const Factors = extern struct { highlights: f32 = 1, shadows: f32 = 1, easing: f32 = 1 };

pub fn factors(meter: ?Meter) Factors {
    // A short tonal range needs less compression. Use the full photo's
    // span in stops so zooming or cropping cannot change the gain.
    const span: f32 = if (meter) |m| @floatCast(@log2(m.bright / @max(m.dark, 1.0 / 65535.0))) else 8;
    const highlight_gain = std.math.clamp(0.1 * span + 0.3, 0.65, 1);
    const shadow_gain = std.math.clamp(0.13 * span + 0.05, 0.5, 1);
    return .{ .highlights = highlight_gain, .shadows = shadow_gain, .easing = if (meter != null) 0.4 else 1 };
}

fn scaled(highlights: f32, shadow: f32, meter: ?Meter) Strengths {
    // A large lift can turn a backlit silhouette grey. Ease the last
    // half of positive Shadows while keeping the slope continuous.
    const extra = @max(0, shadow - 50);
    const gain = factors(meter);
    const shadows = shadow - gain.easing * extra * extra / (50 + extra);
    return .{
        .highlights = gain.highlights * highlights * (if (highlights > 0) @as(f32, 0.0105) else 0.0095),
        .shadows = gain.shadows * shadows * (if (shadows > 0) @as(f32, 0.0106) else 0.0093),
    };
}

pub fn apply(pic: *develop.Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    const build = if (pic.guides) |g| g.phase == .scene else false;
    if (!build and s.highlights == 0 and s.shadows == 0 and !pic.local.has("highlights") and !pic.local.has("shadows")) return;
    const key = if (pic.guides) |g| blk: {
        if (build) g.scene = pic.scene orelse sceneKey(pic);
        break :blk g.scene;
    } else pic.scene orelse sceneKey(pic);
    const meter = if (pic.camera) |c| c.meter else null;
    _ = try strengths(s, meter);
    try pyramid.filter(pic, scratch, Tone{
        .key = key,
        .meter = meter,
        .masks = pic.local,
        .highlights = s.highlights,
        .shadows = s.shadows,
    });
}

test "isolated greys follow their surrounds at preview and export sizes" {
    const allocator = std.testing.allocator;
    for ([_]develop.Settings{ .{ .highlights = 50 }, .{ .shadows = 50 } }) |settings| {
        const grey: f32 = if (settings.highlights != 0) 0.36 else 0.0625;
        var levels: [2][2]f32 = undefined;
        for ([_]usize{ 256, 512 }, &levels) |w, *pair| {
            const h = w / 2;
            const pixels = try allocator.alloc(f32, w * h * 3);
            defer allocator.free(pixels);
            var pic = develop.Picture{ .width = w, .height = h, .pixels = pixels, .full_long_edge = 512 };
            for (0..h) |y| {
                const row = pixels[3 * y * w ..][0 .. 3 * w];
                @memset(row[0 .. 3 * w / 2], 0.01);
                @memset(row[3 * w / 2 ..], 0.64);
                for ([_]usize{ w / 4, 3 * w / 4 }) |x| @memset(row[3 * (x - w / 128) .. 3 * (x + w / 128)], grey);
            }
            pixels[0..3].* = .{ -0.1, 0.1, 1.25 };
            try develop.apply(&pic, settings, allocator);
            try std.testing.expectEqual(@as(f32, -0.1), pixels[0]);
            try std.testing.expectEqual(@as(f32, 1.25), pixels[2]);
            for ([_]usize{ w / 4, 3 * w / 4 }, pair) |x, *value| {
                const rgb = pic.rows(h / 2, h / 2 + 1)[x];
                value.* = rgb[0];
                try std.testing.expect(rgb[0] > grey and rgb[0] == rgb[1] and rgb[1] == rgb[2]);
            }
            const delta = pair[1] - pair[0];
            try std.testing.expect(if (settings.highlights != 0) delta > 0.01 else delta < -0.005);
        }
        for (levels[0], levels[1]) |small, large| try std.testing.expectApproxEqAbs(large, small, 0.003);
    }
}

test "extreme tone adjustments leave both sides of an oblique step flat" {
    const w = 257;
    const h = 96;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(f32, w * h * 3);
    defer allocator.free(pixels);
    var pic = develop.Picture{ .width = w, .height = h, .pixels = pixels, .full_long_edge = w };
    for ([_]develop.Settings{ .{ .highlights = -100 }, .{ .shadows = 100 } }) |settings| {
        const dark: f32 = if (settings.highlights != 0) 0.0004 else 0.2025;
        const light: f32 = if (settings.highlights != 0) 0.3025 else 0.9025;
        for (0..h) |y| {
            const row = pic.rows(y, y + 1);
            const edge = w / 2 - h / 2 + y;
            @memset(row[0..edge], @splat(dark));
            @memset(row[edge..], @splat(light));
        }
        try develop.apply(&pic, settings, allocator);
        for (0..h) |y| {
            const row = pic.rows(y, y + 1);
            const edge = w / 2 - h / 2 + y;
            try std.testing.expect(row[0][0] < row[w - 1][0]);
            for (row, 0..) |rgb, x| {
                const plateau = if (x < edge) row[0] else row[w - 1];
                try std.testing.expectApproxEqAbs(plateau[0], rgb[0], 0.00001);
            }
        }
    }
}

test "reducing fine texture elsewhere leaves a flat Shadows patch unchanged" {
    const pattern = [_]f32{ 0.41, 0.09, 0.01, 0.49 };
    var full: [512][3]f32 = undefined;
    var half: [256][3]f32 = undefined;
    for (&full, 0..) |*rgb, i| rgb.* = @splat(if (i < 128) 0.0625 else pattern[i % 4]);
    for (&half, 0..) |*rgb, i| rgb.* = @splat((full[2 * i][0] + full[2 * i + 1][0]) / 2);
    for ([_][][3]f32{ &full, &half }) |row| {
        var pic = develop.Picture{ .pixels = @ptrCast(row), .width = row.len, .height = 1, .full_long_edge = full.len };
        try apply(&pic, .{ .shadows = -100 }, std.testing.allocator);
    }
    try std.testing.expectApproxEqAbs(full[32][0], half[16][0], 0.0001);
}
