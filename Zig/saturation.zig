const std = @import("std");
const d = @import("develop.zig");
const scene = @import("import_scene.zig");

const RGB = [3]f32;

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    // As for Monochrome, saturation cannot colour the grey. Preserve the paper.
    if (settings.film.paper != null) return;
    const amount = settings.saturation;
    const variable = picture.local.has("saturation");
    if (amount == 0 and !variable) return;
    if (!(@abs(amount) <= 100)) return error.InvalidSaturation;
    try d.parallel(picture, amount, rows);
}

fn rows(amount: f32, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end), first * picture.width..) |*rgb, i| {
        const slider = picture.local.amount("saturation", i, amount);
        if (slider == 0) continue;
        const factor = 1 + slider / 100;
        const y: f32 = @floatCast(scene.luminance(wide(rgb.*)));
        rgb.* = adjust(rgb.*, y, factor);
    }
}

fn scale(rgb: RGB, y: f32, factor: f32) RGB {
    var out = rgb;
    for (&out) |*v| v.* = y + (v.* - y) * factor;
    return out;
}

fn adjust(rgb: RGB, y: f32, factor: f32) RGB {
    var out = scale(rgb, y, factor);
    const r, const g, const b = rgb;
    if (!(r > g and g > b and b > 0)) return out;

    // A linear stretch drops blue too quickly on warm midtones. The
    // product of the channel gaps fades out at red, yellow and grey.
    // Taper through zero blue. A full correction there changes the
    // chroma gain sharply when the result is clipped into sRGB.
    const gaps = (r - g) * ((g - b) / r);
    const weight = std.math.clamp(out[2] + 0.5 * b, 0, b) / r;
    const offset = factor * (factor - 1) * gaps * weight;

    // Preserve linear ProPhoto luminance and the red to blue span.
    const green: f32 = @floatCast(comptime scene.luminance(.{ 1, 0, 1 }) / scene.luminance(.{ 0, 1, 0 }));
    out[0] += offset;
    out[1] -= green * offset;
    out[2] += offset;
    return out;
}

fn wide(rgb: RGB) [3]f64 {
    return .{ rgb[0], rgb[1], rgb[2] };
}

fn hue(rgb: RGB) f64 {
    const lab = scene.toLab(wide(rgb));
    return std.math.atan2(lab[2], lab[1]);
}

fn chroma(rgb: RGB) f64 {
    const lab = scene.toLab(wide(rgb));
    return @sqrt(lab[1] * lab[1] + lab[2] * lab[2]);
}

test "Saturation keeps warm midtones closer to their original hue" {
    const rgb = RGB{ 0.5, 0.3, 0.16 };
    const y: f32 = @floatCast(scene.luminance(wide(rgb)));
    const old = scale(rgb, y, 1.4);
    const new = adjust(rgb, y, 1.4);
    try std.testing.expect(@abs(hue(new) - hue(rgb)) < @abs(hue(old) - hue(rgb)));
    try std.testing.expectApproxEqAbs(@as(f64, y), scene.luminance(wide(new)), 0.000001);
}

test "Saturation preserves greys and the strength of each hue at every slider position" {
    for (0..201) |i| {
        const factor = @as(f32, @floatFromInt(i)) / 100;
        for ([_]f32{ -0.1, 0, 0.18, 1, 1.2 }) |grey| {
            try std.testing.expectEqual(RGB{ grey, grey, grey }, adjust(@splat(grey), grey, factor));
        }
        for (0..24) |h| {
            const angle = @as(f64, @floatFromInt(h)) * (std.math.pi / 12.0);
            const v = scene.fromLab(.{ 60, 20 * @cos(angle), 20 * @sin(angle) });
            const rgb = RGB{ @floatCast(v[0]), @floatCast(v[1]), @floatCast(v[2]) };
            const y: f32 = @floatCast(scene.luminance(v));
            const out = adjust(rgb, y, factor);
            if (i == 0) try std.testing.expectEqual(RGB{ y, y, y }, out);
            if (i == 100) continue;
            const base = chroma(rgb);
            const gain = chroma(scale(rgb, y, factor)) - base;
            try std.testing.expectApproxEqRel(gain, chroma(out) - base, 0.15);
        }
    }
}

test "Saturation stays continuous as blue crosses zero" {
    const rgb = RGB{ 0.5, 0.25, 0.04 };
    const y: f32 = @floatCast(scene.luminance(wide(rgb)));
    // Cross both ends of the taper and zero between them.
    for ([_]f32{ 0.5, 0, -0.5 }) |edge| {
        const factor = (y - edge * rgb[2]) / (y - rgb[2]);
        const before = adjust(rgb, y, factor - 0.00001);
        const after = adjust(rgb, y, factor + 0.00001);
        for (before, after) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.00001);
    }
    try std.testing.expectEqual(scale(rgb, y, 1.45), adjust(rgb, y, 1.45));
}
