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
        const shadow = @max(0, 1 - 12.5 * v);
        const light = 1 - shadow * shadow * shadow;
        const s2 = s * s;
        var boost: f32 = undefined;
        var shift: f32 = undefined;
        if (amount > 0) {
            const red = if (r == peak)
                std.math.clamp(if (g >= b) (0.83 - (g - b) / span) * 3 else 1 - (b - g) / span, 0, 1)
            else
                0;
            // The chroma gain accelerates most on muted colours. Warm hues
            // start gently, then catch up as the slider approaches +100.
            const gain = amount * light * (1 - (0.77 - 0.18 * s) * v);
            const bend = gain * (1 - 0.85 * s);
            const cool = (0.79 - 0.16 * s - 0.54 * s2) / (1 - 0.77 * bend);
            const warm = (0.40 * amount + 0.30 * s2) * (1 - 0.90 * s2 * s2) / (1 - 0.40 * bend);
            boost = gain * (cool + red * (warm - cool));
            // Peak lift stays nearly linear even when chroma accelerates.
            const lift = amount * light * (1 - v) * (1 - 0.95 * s) *
                (0.47 + red * (0.44 * amount + 0.20 * s2 - 0.47));
            // The peak can be many stops above Y on saturated blues.
            // Limit the pivot to 1.5 Y so a boost cannot drive the
            // whole colour through black as the blue channel rises.
            const y: f32 = @floatCast(@import("import_scene.zig").luminance(.{ r, g, b }));
            shift = @max(span * lift, boost * (peak - 1.5 * y));
        } else {
            // Even at -100, vivid colours keep some of their chroma.
            // The bend controls the rate of fading between the endpoints.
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

test "positive vibrance builds chroma gradually on skin and accelerates on muted greens" {
    // Linear ProPhoto patch spans from the +25 and +100 Develop exports.
    const patches = [_][3]f32{ .{ 0.14355, 0.17987, 0.12248 }, .{ 0.18003, 0.13189, 0.10804 } };
    for ([_]f32{ 25, 100 }, [_][2]f32{ .{ 0.0672, 0.0743 }, .{ 0.1285, 0.1073 } }) |amount, expected| {
        var pixels = patches;
        var picture = d.Picture{
            .pixels = @ptrCast(&pixels),
            .width = pixels.len,
            .height = 1,
            .full_long_edge = pixels.len,
        };
        try apply(&picture, .{ .vibrance = amount }, std.testing.allocator);
        for (pixels, expected, patches) |rgb, span, input| {
            const initial = std.mem.max(f32, &input) - std.mem.min(f32, &input);
            const result = std.mem.max(f32, &rgb) - std.mem.min(f32, &rgb);
            try std.testing.expectApproxEqRel(span - initial, result - initial, 0.15);
        }
    }
}
