//! Both controls use the same unedited guide. The scene key sets the
//! transition, while differences within the picture set the local strength.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const tone = @import("develop_tone.zig");
const Meter = tone.Meter;
const pyramid = @import("local_tone_pyramid.zig");

const Tone = struct {
    key: Scene,
    meter: ?Meter,
    gain: Strengths,
    masks: @import("masks.zig").Frame,
    highlights: f32,
    shadows: f32,

    // Pass small differences to the next scale. Retain large steps in the
    // guide so a contrasting field cannot pull detail across a strong edge.
    pub fn remap(value: f32, parent: f32) f32 {
        const delta = parent - value;
        const t = delta / 0.28;
        return value + delta / (1 + t * t);
    }

    const Vec = @Vector(4, f32);

    fn splat(value: f32) Vec {
        return @splat(value);
    }

    // A bounded change in the odds of square-root lightness fixes both
    // endpoints without clipping the values between them.
    fn move(x: Vec, amount: Vec) Vec {
        const gain = (splat(1) + amount) / (splat(1) + amount * (splat(2) * @sqrt(@max(splat(0), x)) - splat(1)));
        return @select(f32, (x > splat(0)) & (x < splat(1)), x * gain * gain, x);
    }

    // Four independent pixels share the same calculation. Keep inactive
    // mask samples unchanged, even where rescaling would round a channel.
    pub fn adjust(self: Tone, pixels: *[4][3]f32, y: Vec, base: Vec, i: usize, count: usize) void {
        var highlights: Vec = @splat(self.gain.highlights);
        var shadows: Vec = @splat(self.gain.shadows);
        var inactive: @Vector(4, bool) = @splat(self.highlights == 0 and self.shadows == 0);
        if (self.masks.layers.len != 0) {
            inline for (0..4) |j| {
                const k = i + @min(j, count - 1);
                const high = self.masks.amount("highlights", k, self.highlights);
                const low = self.masks.amount("shadows", k, self.shadows);
                inactive[j] = high == 0 and low == 0;
                const gain = scaled(high, low, self.meter);
                highlights[j] = gain.highlights;
                shadows[j] = gain.shadows;
            }
        }
        // Fade the local part at either end. High-contrast steps should
        // retain their plateaux even at the limits of the sliders.
        const weight = @min(splat(0.85), splat(2) * y, @max(splat(0), splat(3) - splat(4) * y));
        const guide = y + weight * (base - y);
        const excess = @max(splat(0), guide - splat(self.key.mean) - splat(0.06));
        const high = highlights * (splat(0.012) + splat(0.077) * y + splat(1.14) * excess);
        const raising = shadows > splat(0);
        const transition = @select(f32, raising, splat(self.key.lift), splat(self.key.shadow));
        const floor = @select(f32, raising, splat(self.key.lift_floor), splat(self.key.floor));
        const low = shadows * (floor + splat(1.08) * @max(splat(0), transition - guide));
        // Even a constant lift gives darker pixels more gain. Offset the
        // first-order change in gain around the base, leaving flat areas alone.
        const lift = @max(splat(0), low);
        const shadow = low + (y - base) * lift * (splat(1) + lift);
        const amount = @min(splat(0.7), @max(splat(-0.7), high + shadow));
        var rgb: [3]Vec = undefined;
        inline for (0..3) |c| {
            inline for (0..4) |j| rgb[c][j] = pixels[j][c];
        }
        const lo = @min(rgb[0], rgb[1], rgb[2]);
        const hi = @max(rgb[0], rgb[1], rgb[2]);
        const dark = move(lo, amount);
        const bright = move(hi, amount);
        const scale = (bright - dark) / @select(f32, hi > lo, hi - lo, splat(1));
        inline for (rgb, 0..) |channel, c| {
            const result = @select(f32, inactive, channel, dark + (channel - lo) * scale);
            inline for (0..4) |j| pixels[j][c] = result[j];
        }
    }
};

pub const Scene = extern struct { mean: f32, shadow: f32, floor: f32, lift: f32, lift_floor: f32 };

const shadow_slope = 0.13;
const shadow_offset = 0.05;

// Beyond full slider gain, a longer dark tail still lowers the scene
// mean. Widen the lift instead. pivotEV places the mean between the
// bright and dark ends over four stops centred on middle grey.
pub fn shadowReach(m: Meter) f32 {
    if (m.dark <= 0 or m.bright <= m.dark) return 0;
    const span = @log2(m.bright / @max(m.dark, 1.0 / 65535.0));
    const below = span * (tone.middle + 2 - m.pivot_ev) / 4;
    const full: f64 = (1 - shadow_offset) / shadow_slope;
    if (below <= full / 2) return 0;
    // Invert move's gain at black in square-root light.
    const gain = @exp2((below - full / 2) / 2);
    return @floatCast((gain - 1) / (gain + 1));
}

fn shadowFloor(raw: bool, value: f32) f32 {
    const t = value / 0.42;
    return if (raw) 0.035 + 0.02 * t * t else 0.04 * t * t;
}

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
    const lift = if (pic.camera) |camera|
        @max(shadow, @min(@sqrt(0.18), shadow + shadowReach(camera.meter)))
    else
        shadow;
    return .{
        .mean = @floatCast(highlight),
        .shadow = shadow,
        .floor = shadowFloor(raw, shadow),
        .lift = lift,
        .lift_floor = shadowFloor(raw, lift),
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
    const shadow_gain = std.math.clamp(shadow_slope * span + shadow_offset, 0.5, 1);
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
    const gain = try strengths(s, meter);
    try pyramid.filter(pic, scratch, Tone{
        .key = key,
        .gain = gain,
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

test "lifting a backlit surface keeps the separation between its stripes" {
    // Five percent modulation in square-root light against a bright sky.
    var pixels: [512 * 3]f32 = undefined;
    var pic = develop.Picture{ .width = 512, .height = 1, .full_long_edge = 512, .pixels = &pixels };
    const row = pic.rows(0, 1);
    for (row[0..256], 0..) |*pixel, x| {
        const y: f32 = if (x % 16 < 8) 0.114 else 0.126;
        pixel.* = @splat(y * y);
    }
    @memset(row[256..], @splat(0.95 * 0.95));
    try apply(&pic, .{ .shadows = 85 }, std.testing.allocator);
    const dark = local.light(row[128]);
    const bright = local.light(row[136]);
    try std.testing.expect(dark > 0.18);
    try std.testing.expect((bright - dark) / (bright + dark) > 0.04);
}

test "positive Shadows reach middle tones above a long dark tail" {
    // Same wall at the same brightness. Both meters already give full
    // strength, but one records two more stops below the middle.
    var pixels: [64 * 3]f32 = undefined;
    var pic = develop.Picture{ .width = 64, .height = 1, .full_long_edge = 64, .pixels = &pixels };
    const row = pic.rows(0, 1);
    var values: [2][2]f32 = undefined;
    for ([_]f64{ 256, 1024 }, &values) |range, *pair| {
        pic.camera = .{ .meter = .{ .bright = 0.5, .dark = 0.5 / range } };
        for ([_]f32{ -85, 85 }, pair) |shadows, *value| {
            @memset(row, @splat(0.04));
            try apply(&pic, .{ .shadows = shadows }, std.testing.allocator);
            value.* = local.light(row[0]);
        }
    }
    try std.testing.expectEqual(values[0][0], values[1][0]);
    try std.testing.expect(values[1][1] > values[0][1] + 0.03);
}
