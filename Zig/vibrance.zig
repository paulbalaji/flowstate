//! Change chroma about the brightest channel. Positive vibrance protects
//! warm hues. Negative vibrance also darkens midtones at a given chroma.
const std = @import("std");
const d = @import("develop.zig");

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    const amount = settings.vibrance;
    if (amount == 0) return;
    if (!(@abs(amount) <= 100)) return error.InvalidVibrance;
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
        // Suppress the lift near black and roll off towards white.
        const light = @min(1, 1.35 * v / (v + 0.038)) * (1 - 0.64 * v);
        var boost: f32 = undefined;
        var shift: f32 = undefined;
        if (amount > 0) {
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
            boost = amount * (1 + (1 + amount) * (0.30 - 0.65 * s * s - 0.7 * s * v));
            shift = span * (amount * light * (1.90 - 1.48 * s));
        }
        for (rgb) |*value| value.* += (value.* - peak) * boost + shift;
    }
}
