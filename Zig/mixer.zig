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
    const angles = [_]usize{ 0, 29, 54, 99, 160, 226, 276, 329, 360 };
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
        if (band.hue != 0 or band.saturation != 0 or band.luminance != 0) {
            const table = try wheel(settings.mixer);
            return d.parallel(picture, &table, rows);
        }
    }
}

fn rows(table: *const Wheel, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end)) |*rgb| {
        const r, const g, const b = rgb.*;
        const peak = @max(r, g, b);
        const span = peak - @min(r, g, b);
        if (span == 0 or peak <= 0) continue;
        const hue: f32 = @floatCast(60 * hueSector(r, g, b, peak, span));
        const band = sample(table, hue);
        const turn = band.hue;
        const sat = band.saturation;
        const lum = band.luminance;
        if (turn == 0 and sat == 0 and lum == 0) continue;

        const s = @min(1, span / peak);
        const strength = if (sat > 0) sat * (1 - s) else sat;
        // Change luminance with a monotone exposure curve. For a fixed
        // colour the multiplier at black is constant, and white stays
        // white. Deriving gain from the brightest channel instead made
        // the weak channels fall on saturated blue ramps.
        const y: f32 = @floatCast(scene.luminance(.{ r, g, b }));
        const exposure = @exp2(2 * s * lum);
        const gain = exposure / (1 + (exposure - 1) * std.math.clamp(y, 0, 1));
        if (turn == 0 and sat == 0) {
            for (rgb) |*v| v.* *= gain;
            continue;
        }
        // A hue rotation or saturation change must not undo that curve.
        // Centre the new chroma vector on the original luminance.
        const chroma = span * (1 + strength);
        const tint = colour.hueVector(hue + turn);
        const centre = scene.luminance(tint);
        inline for (0..3) |c| rgb[c] = gain * (y + chroma * @as(f32, @floatCast(tint[c] - centre)));
    }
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
