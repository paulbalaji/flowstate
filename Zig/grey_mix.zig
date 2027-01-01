//! Adjust monochrome brightness using the hue and saturation of the
//! original colour. A plain RGB source uses its own ProPhoto luminance.
const std = @import("std");
const d = @import("develop.zig");
const mixer = @import("mixer.zig");
const scene = @import("import_scene.zig");
const hueSector = @import("dcp_map.zig").hueSector;

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    // B&W Mix has already exposed the negative. Take the edited lightness
    // onto the paper here so that Colour Grading can still tone the print.
    if (settings.film.paper != null)
        return d.parallel(picture, settings.film, @import("film_profile.zig").Profile.paperRows);
    if (!settings.black_and_white and std.mem.allEqual(f32, &settings.grey_mix, 0)) return;
    if (picture.colour_guide) |guide| {
        if (guide.len != picture.width * picture.height) return error.InvalidPicture;
    }
    var controls: [8]d.Control = undefined;
    for (&controls, settings.grey_mix) |*control, amount| control.* = .{ .hue = 0, .saturation = 0, .luminance = amount };
    const table = try mixer.wheel(controls);
    try d.parallel(picture, &table, rows);
}

fn rows(table: *const mixer.Wheel, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end), first * picture.width..) |*rgb, i| {
        const guide = if (picture.colour_guide) |source| source[i] else rgb.*;
        if (picture.colour_guide == null) rgb.* = @splat(@floatCast(scene.luminance(.{ guide[0], guide[1], guide[2] })));
        const scale = factor(table, guide, rgb[1]);
        for (rgb) |*value| value.* *= scale;
    }
}

pub fn factor(table: *const mixer.Wheel, guide: [3]f32, green: f32) f32 {
    const r, const g, const b = guide;
    const peak = @max(r, g, b);
    const span = peak - @min(r, g, b);

    if (span == 0 or peak <= 0) return 1;
    const hue: f32 = @floatCast(60 * hueSector(r, g, b, peak, span));
    const amount = mixer.sample(table, hue).luminance;
    if (amount == 0) return 1;
    const s = @min(1, span / peak);
    const v = @min(1, peak);
    const y = @sqrt(std.math.clamp(green, 0, 1));
    const response = if (amount > 0)
        (1.2 - 0.7 * y) * @sqrt(v) / @max(y, 0.1)
    else
        darkening(s, v, (b - @min(r, g, b)) / span, -amount);
    const gain = @max(0, 1 + amount * s * response);
    return gain * gain;
}

// On the signed patch sweep a downward adjustment had a stronger effect
// in bright blues. Weight continuously by blue's position in the triplet,
// including across the aqua and purple band boundaries.
fn darkening(s: f32, v: f32, blue: f32, amount: f32) f32 {
    const v4 = v * v * v * v;
    const base = 0.9 + s - v + amount * (2.5 * v - 0.32 - 0.37 * s);
    const cool = 0.22 - s + v * (2.85 * s - 0.45) + 0.85 * v4 * v4;
    return @max(0, base + blue * cool);
}
