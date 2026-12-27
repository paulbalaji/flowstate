const std = @import("std");
const d = @import("develop.zig");
const scene = @import("import_scene.zig");
const colour = @import("colour.zig");
const hueSector = @import("dcp_map.zig").hueSector;

pub const Band = extern struct { hue: f32, saturation: f32, luminance: f32 };
pub const Wheel = [361]Band;

// Centres measured on linear ProPhoto patches. The last sample closes
// the red seam. Wider bands allow proportionally more hue movement.
pub fn wheel(controls: [8]d.Control) !Wheel {
    const angles = [_]usize{ 0, 30, 55, 95, 160, 230, 275, 330, 360 };
    const travel = [_]f64{ 30, 28, 35, 56, 64, 62, 50, 30 };
    var result: Wheel = undefined;
    for (controls, 0..) |a, i| {
        if (!(@abs(a.hue) <= 100 and @abs(a.saturation) <= 100 and @abs(a.luminance) <= 100)) return error.InvalidMixer;
        const next = (i + 1) % 8;
        const b = controls[next];
        const width: f64 = @floatFromInt(angles[i + 1] - angles[i]);
        for (angles[i]..angles[i + 1]) |degree| {
            const t = @as(f64, @floatFromInt(degree - angles[i])) / width;
            const w = t * t * (3 - 2 * t);
            result[degree] = .{
                .hue = @floatCast((a.hue * travel[i] * (1 - w) + b.hue * travel[next] * w) / 100),
                .saturation = @floatCast((a.saturation * (1 - w) + b.saturation * w) / 100),
                .luminance = @floatCast((a.luminance * (1 - w) + b.luminance * w) / 100),
            };
        }
    }
    // At full travel neighbouring colours can cross. Bound the drop in
    // rotation per degree in both directions and split the correction.
    // One warm-up lap carries the constraint across the red seam.
    const limit = 0.95;
    var upper: [360]f32 = undefined;
    var high = result[359].hue;
    var low = result[0].hue;
    for (0..360) |i| {
        high = @max(result[i].hue, high - limit);
        low = @min(result[359 - i].hue, low + limit);
    }
    for (0..360) |i| {
        high = @max(result[i].hue, high - limit);
        upper[i] = high;
    }
    for (0..360) |step| {
        const i = 359 - step;
        low = @min(result[i].hue, low + limit);
        result[i].hue = (upper[i] + low) * 0.5;
    }
    result[360] = result[0];
    return result;
}

pub fn sample(table: *const Wheel, hue: f32) Band {
    const i: usize = @min(359, @as(usize, @intFromFloat(hue)));
    const t = hue - @as(f32, @floatFromInt(i));
    const a = table[i];
    const b = table[i + 1];
    return .{
        .hue = a.hue + t * (b.hue - a.hue),
        .saturation = a.saturation + t * (b.saturation - a.saturation),
        .luminance = a.luminance + t * (b.luminance - a.luminance),
    };
}

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    for (settings.mixer) |band| {
        if (band.hue != 0 or band.saturation != 0 or band.luminance != 0 or picture.local.has("hue")) {
            const table = try wheel(settings.mixer);
            return d.parallel(picture, &table, rows);
        }
    }
}

fn rows(table: *const Wheel, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end), first * picture.width..) |*rgb, i| {
        const r, const g, const b = rgb.*;
        const peak = @max(r, g, b);
        const span = peak - @min(r, g, b);
        if (span == 0 or peak <= 0) continue;
        // Select the channels before the division, as in the preview.
        const first_channel: f64 = if (peak == r) g else if (peak == g) b else r;
        const second_channel: f64 = if (peak == r) b else if (peak == g) r else g;
        const base: f64 = if (peak == r) (if (first_channel < second_channel) 360 else 0) else if (peak == g) 120 else 240;
        const hue: f32 = @floatCast(base + (first_channel - second_channel) * 60 / span);
        const band = sample(table, hue);
        const local_hue = picture.local.delta("hue", i);
        const turn = if (local_hue == 0) band.hue else @mod(540 + band.hue + local_hue, 360) - 180;
        const sat = band.saturation;
        const lum = band.luminance;
        if (turn == 0 and sat == 0 and lum == 0) continue;

        const s = @min(1, span / peak);
        const strength = @max(0, sat) * (1 - s);
        // The same hue patch responds less near black. Scale the move
        // with the square root of the peak and taper lifts to keep the
        // strongest channel below white. Taper cuts by luminance so
        // the weaker channels keep rising after the peak hits white.
        const y: f32 = @floatCast(scene.luminance(.{ r, g, b }));
        const light = std.math.clamp(y, 0, 1);
        const headroom = 1 - light * light;
        const value = @min(1, peak);
        const amount = 3 * s * @abs(lum) * @sqrt(value);
        const lift = if (lum < 0) 0 else amount;
        const gain = (1 + lift) / (1 + amount * (if (lum < 0) headroom else value));
        // Bright patches lose saturation on a lift and gain it on a cut.
        // Scale the ratio of chroma to the neutral component. This keeps
        // greys and fully saturated colours fixed without clipping.
        const width = span * (1 + strength);
        const fraction = s * (1 + strength);
        const stretch = 2 * @abs(lum) * value;
        const extra = if (lum < 0) stretch else 0;
        const weight = if (lum < 0) fraction else 1 - fraction;
        const chroma = width * (1 + extra) / (1 + stretch * weight);
        const tint = colour.hueVector(hue + turn);
        const centre: f32 = @floatCast(scene.luminance(tint));
        const shift = @mulAdd(f32, chroma, centre - 1, peak - y);
        const room = if (shift < 0) light else 1 - light;
        // Limit brightness shifts from hue and luminance before
        // desaturating so opposite colours fade to the same grey.
        const keep = if (room > 0) headroom * room / (room + @abs(shift)) else 0;
        // Draw the adjusted extrema towards their new midpoint.
        const cut = @min(0, sat);
        const top = @mulAdd(f32, shift, keep - 1, peak) + 0.5 * chroma * cut;
        inline for (0..3) |c| rgb[c] = gain * @mulAdd(f32, chroma * (1 + cut), @as(f32, @floatCast(tint[c])) - 1, top);
    }
}

test "opposing hue edits preserve colour order across the red seam and every band" {
    var strip: [361][3]f32 = undefined;
    var picture = d.Picture{ .pixels = @ptrCast(&strip), .width = strip.len, .height = 1, .full_long_edge = strip.len };
    for ([_]f32{ -100, 100 }) |amount| {
        var settings = d.Settings{};
        for (&settings.mixer, 0..) |*band, i| band.hue = if (i % 2 == 0) amount else -amount;
        for (&strip, 0..) |*rgb, i| {
            const tint = colour.hueVector(@floatFromInt(i));
            inline for (rgb, 0..) |*v, c| v.* = @floatCast(0.1 + 0.6 * tint[c]);
        }
        try apply(&picture, settings, std.testing.allocator);
        var previous: ?f64 = null;
        for (strip) |rgb| {
            const r, const g, const b = rgb;
            const peak = @max(r, g, b);
            const hue = hueSector(r, g, b, peak, peak - @min(r, g, b));
            if (previous) |last| {
                const step = @mod(hue - last, 6);
                try std.testing.expect(step > 0 and step < 1);
            }
            previous = hue;
        }
    }
}

test "opposite colours fade to the same grey without a brightness cast" {
    var strip = [_][3]f32{
        .{ 0.94, 0.94, 0.06 },
        .{ 0.06, 0.06, 0.94 },
        .{ 0.5, 0.5, 0.5 },
    };
    var picture = d.Picture{ .pixels = @ptrCast(&strip), .width = strip.len, .height = 1, .full_long_edge = strip.len };
    var settings = d.Settings{};
    for (&settings.mixer) |*band| band.saturation = -100;
    try apply(&picture, settings, std.testing.allocator);
    for (strip) |rgb| {
        for (rgb) |channel| try std.testing.expectApproxEqAbs(@as(f32, 0.5), channel, 0.00001);
    }
}

test "blue luminance lifts midtones without a strong gain near black" {
    var strip = [_][3]f32{
        .{ 0.002, 0.0025, 0.004 },
        .{ 0.1, 0.125, 0.2 },
        .{ 0.5, 0.625, 1 },
    };
    var picture = d.Picture{ .pixels = @ptrCast(&strip), .width = strip.len, .height = 1, .full_long_edge = strip.len };
    var settings = d.Settings{};
    settings.mixer[5].luminance = 50;
    try apply(&picture, settings, std.testing.allocator);
    try std.testing.expect(strip[0][2] >= 0.004 and strip[0][2] < 0.0044);
    try std.testing.expect(strip[1][2] > 0.24);
    try std.testing.expect(strip[2][2] <= 1);
    try std.testing.expect(strip[2][0] > 0.55);
}

test "mixer keeps increasing colour ramps ordered through every band" {
    // The phone ramp crossed the old peak-dependent gain knee near
    // (0.1625, 0.1346, 0.7582). Exercise the whole wheel on the same ray.
    var strip: [129][3]f32 = undefined;
    var picture = d.Picture{ .pixels = @ptrCast(&strip), .width = strip.len, .height = 1, .full_long_edge = strip.len };
    for ([_]f64{ 0, 30, 60, 100, 160, 230, 275, 330 }, 0..) |angle, i| {
        const tint = colour.hueVector(angle);
        for ([_]f32{ -100, -40, 60, 100 }) |amount| {
            for (&strip, 0..) |*rgb, j| {
                const level = @as(f32, @floatFromInt(j)) / 128;
                inline for (rgb, 0..) |*v, k| v.* = level * @as(f32, @floatCast(0.18 + 0.82 * tint[k]));
            }
            var settings = d.Settings{};
            settings.mixer[i].luminance = amount;
            try apply(&picture, settings, std.testing.allocator);
            var previous: f64 = -1;
            for (strip) |rgb| {
                const y = scene.luminance(.{ rgb[0], rgb[1], rgb[2] });
                try std.testing.expect(y > previous);
                previous = y;
            }
        }
    }
}
