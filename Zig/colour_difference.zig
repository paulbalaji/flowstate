//! How far two colours are apart to the eye.
const std = @import("std");
const Lab = [3]f64;

/// Linear sRGB with white at one, seen in D65.
pub fn lab(rgb: [3]f64) Lab {
    const m = [3][3]f64{
        .{ 0.4124564, 0.3575761, 0.1804375 },
        .{ 0.2126729, 0.7151522, 0.0721750 },
        .{ 0.0193339, 0.1191920, 0.9503041 },
    };
    var xyz: [3]f64 = undefined;
    for (&xyz, m) |*out, row| {
        var v: f64 = 0;
        for (row, rgb) |k, x| v += k * std.math.clamp(x, 0, 1);
        out.* = v / (row[0] + row[1] + row[2]);
    }
    return fromXYZ(xyz);
}

/// XYZ already divided by the matching reference white.
pub fn fromXYZ(xyz: [3]f64) Lab {
    var f: [3]f64 = undefined;
    for (&f, xyz) |*out, v| {
        out.* = if (v > 216.0 / 24389.0) std.math.cbrt(v) else (24389.0 / 27.0 * v + 16) / 116;
    }
    return .{ 116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2]) };
}

/// CIEDE2000, after Sharma, Wu and Dalal, "The CIEDE2000 Color-Difference
/// Formula: Implementation Notes, Supplementary Test Data, and Mathematical
/// Observations" (2005).
pub fn between(one: Lab, two: Lab) f64 {
    const pi = std.math.pi;
    const mean = (std.math.hypot(one[1], one[2]) + std.math.hypot(two[1], two[2])) / 2;
    const g = 0.5 * (1 - @sqrt(seventh(mean)));
    const a1 = (1 + g) * one[1];
    const a2 = (1 + g) * two[1];
    const c1 = std.math.hypot(a1, one[2]);
    const c2 = std.math.hypot(a2, two[2]);
    const h1 = turn(std.math.atan2(one[2], a1));
    const h2 = turn(std.math.atan2(two[2], a2));
    const grey = c1 * c2 == 0;
    var dh = if (grey) 0 else h2 - h1;
    if (dh > pi) dh -= 2 * pi;
    if (dh < -pi) dh += 2 * pi;
    const h = if (grey) h1 + h2 else if (@abs(h1 - h2) <= pi) (h1 + h2) / 2 else if (h1 + h2 < 2 * pi) (h1 + h2) / 2 + pi else (h1 + h2) / 2 - pi;
    const l = (one[0] + two[0]) / 2;
    const c = (c1 + c2) / 2;
    const t = 1 - 0.17 * @cos(h - pi / 6.0) + 0.24 * @cos(2 * h) + 0.32 * @cos(3 * h + pi / 30.0) - 0.20 * @cos(4 * h - 63.0 * pi / 180.0);
    const middle = (l - 50) * (l - 50);
    const dl = (two[0] - one[0]) / (1 + 0.015 * middle / @sqrt(20 + middle));
    const dc = (c2 - c1) / (1 + 0.045 * c);
    const dH = 2 * @sqrt(c1 * c2) * @sin(dh / 2) / (1 + 0.015 * c * t);
    const bend = (h * 180 / pi - 275) / 25;
    const rotation = -2 * @sqrt(seventh(c)) * @sin(pi / 3.0 * @exp(-bend * bend));
    return @sqrt(dl * dl + dc * dc + dH * dH + rotation * dc * dH);
}

fn seventh(c: f64) f64 {
    const p = std.math.pow(f64, c, 7);
    return p / (p + std.math.pow(f64, 25, 7));
}

fn turn(angle: f64) f64 {
    return if (angle < 0) angle + 2 * std.math.pi else angle;
}

test "colour differences match the published pairs" {
    // Pairs 1, 7, 15, 17, 21 and 25 of the supplementary data.
    const pairs = [_]struct { Lab, Lab, f64 }{
        .{ .{ 50, 2.6772, -79.7751 }, .{ 50, 0, -82.7485 }, 2.0425 },
        .{ .{ 50, 0, 0 }, .{ 50, -1, 2 }, 2.3669 },
        .{ .{ 50, -0.001, 2.49 }, .{ 50, 0.0011, -2.49 }, 4.7461 },
        .{ .{ 50, 2.5, 0 }, .{ 73, 25, -18 }, 27.1492 },
        .{ .{ 50, 2.5, 0 }, .{ 50, 3.1736, 0.5854 }, 1.0000 },
        .{ .{ 60.2574, -34.0099, 36.2677 }, .{ 60.4626, -34.1751, 39.4387 }, 1.2644 },
    };
    for (pairs) |pair| try std.testing.expectApproxEqAbs(pair[2], between(pair[0], pair[1]), 5e-5);
}
