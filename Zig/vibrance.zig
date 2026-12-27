//! Change chroma about the brightest channel. Positive vibrance protects
//! warm hues. Negative vibrance also darkens midtones at a given chroma.
const std = @import("std");
const d = @import("develop.zig");

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    const amount = settings.vibrance;
    if (amount == 0) return;
    if (!(@abs(amount) <= 100)) return error.InvalidVibrance;
    if (settings.black_and_white or !std.mem.allEqual(f32, &settings.grey_mix, 0)) return;
    try d.parallel(picture, amount / 100, rows);
}

fn rows(amount: f32, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end)) |*rgb| {
        const r, const g, const b = rgb.*;
        const peak = @max(r, g, b);
        const span = peak - @min(r, g, b);
        if (span == 0 or peak <= 0) continue;
        const s = @min(1, span / peak);
        const v = @min(1, peak);
        var boost: f32 = undefined;
        var shift: f32 = undefined;
        if (amount > 0) {
            // Suppress the lift near black and roll off towards white.
            const light = @min(1, 1.35 * v / (v + 0.038)) * (1 - 0.64 * v);
            const red = if (r == peak)
                std.math.clamp(if (g >= b) (0.83 - (g - b) / span) * 3 else 1 - (b - g) / span, 0, 1)
            else
                0;
            const protected = red * red * (3 - 2 * red);
            boost = amount * light * (1.38 - 1.12 * s) * (1 - 0.8 * protected);
            // The peak can be many stops above Y on saturated blues.
            // Limit the pivot to 1.5 Y so a boost cannot drive the
            // whole colour through black as the blue channel rises.
            const y: f32 = @floatCast(@import("import_scene.zig").luminance(.{ r, g, b }));
            shift = boost * @max(span * (0.42 - 0.23 * v + 0.39 * protected), peak - 1.5 * y);
        } else {
            // Even at -100, vivid colours keep some of their chroma.
            // The bend controls the rate of fading between the endpoints.
            // Ease out of black without reversing a saturated blue ramp.
            const shadow = @max(0, 1 - 12.5 * v);
            const light = 1 - shadow * shadow * shadow;
            const s2 = s * s;
            const retained = light * s * (0.24 + 0.24 * v + (0.43 - 0.2 * v) * s2 * s2);
            const bend = ((0.30 + s * (1.25 - 0.55 * s)) * (1 - s) + 0.04 * s) * (1 - 0.60 * v);
            boost = amount * (1 - retained + (1 + amount) * bend);
            shift = span * amount * light * (1 - v) * (1.76 - 1.66 * s);
        }
        for (rgb) |*value| value.* += (value.* - peak) * boost + shift;
    }
}

test "reducing vibrance keeps vivid blues distinct and preserves shadow gradients" {
    var pixels: [256][3]f32 = undefined;
    for (&pixels, 0..) |*rgb, i| rgb.* = .{ 0, 0, @as(f32, @floatFromInt(i)) / 1024 };
    var picture = d.Picture{
        .pixels = @ptrCast(&pixels),
        .width = pixels.len,
        .height = 1,
        .full_long_edge = pixels.len,
    };
    try apply(&picture, .{ .vibrance = -100 }, std.testing.allocator);
    for (pixels[1..], pixels[0 .. pixels.len - 1]) |current, previous| {
        try std.testing.expect(current[0] > previous[0] and current[2] > previous[2]);
    }
    const blue = pixels[pixels.len - 1];
    try std.testing.expect(blue[0] > 0 and blue[2] - blue[0] > 0.1);
}
