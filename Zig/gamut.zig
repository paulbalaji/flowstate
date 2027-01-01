//! The profile returns linear ProPhoto, and delivery keeps it there. The canvas
//! and exportRGB in preview.metal clip to sRGB or Display P3 after quantisation.
const std = @import("std");
const scene = @import("import_scene.zig");
const RGB = [3]f64;
const Linear = [3]f32;

/// The light of a colour, given its luminance and strongest channel. A camera
/// matrix can leave deep blue and violet lamps with almost no luminance, or
/// less than none. They still shone on the subject, so never count less than
/// 6% of the strongest channel. sRGB blue has the least of all colours a
/// screen can show, 7.0%. From 6.99% up nothing changes, below it the two
/// join smoothly. Every stage that divides or scales by the light of an
/// unbounded camera colour must use this. Keep preview.metal in step.
pub fn light(y: anytype, peak: @TypeOf(y)) @TypeOf(y) {
    const T = @TypeOf(y);
    const vector = @typeInfo(T) == .vector;
    const all = struct {
        fn all(x: comptime_float) T {
            return if (vector) @splat(x) else x;
        }
    }.all;
    const share = y / @max(all(1e-30), peak);
    const rise = @max(all(0), share - all(0.0501));
    const lifted = peak * (all(0.06) + rise * rise / all(4 * 0.0099));
    const enough = peak <= all(0);
    if (vector) return @select(@typeInfo(T).vector.child, @as(@Vector(@typeInfo(T).vector.len, bool), share >= all(0.0699)) | enough, y, lifted);
    return if (enough or share >= all(0.0699)) y else lifted;
}

// A negative matrix component must not pin a channel to black through
// the tone curve. Approach zero smoothly at constant Y and channel ratios
// about grey. Scale the knee with Y so exposure cannot change the hue.
pub fn sceneColour(input: RGB) RGB {
    const plain = scene.luminance(input);
    const y = light(plain, @max(input[0], input[1], input[2]));
    if (y <= 0) return @splat(y);
    // Adding the same light to all channels keeps the hue.
    var rgb = input;
    if (y != plain) for (&rgb) |*v| {
        v.* += y - plain;
    };
    const low = @min(rgb[0], rgb[1], rgb[2]);
    const knee = 0.04 * y;
    if (low >= knee) return rgb;
    const floor = knee * knee / (2 * knee - low);
    const gain = (y - floor) / (y - low);
    var result: RGB = undefined;
    for (&result, rgb) |*v, c| v.* = y + gain * (c - y);
    return result;
}

// ProPhoto includes imaginary greens and blues. Keep an inscribed polygon
// of the CIE 1931 locus, checked against the 5 nm observer used for the
// camera profiles. These planes pass through black. No upper exposure cap.
fn physical(rgb: RGB) bool {
    const r, const g, const b = rgb;
    return r >= 0 and g >= 0.0001 * r and b >= 0.008 * g and
        0.63 * r + 0.44 * g >= 0.09 * b and 0.82 * r + 0.27 * g >= 0.103 * b and
        0.20 * r + 0.81 * b >= 0.041 * g and 0.05 * r + 0.96 * b >= 0.025 * g;
}

fn inside(rgb: RGB) bool {
    return @min(rgb[0], rgb[1], rgb[2]) >= 0 and @max(rgb[0], rgb[1], rgb[2]) <= 1;
}

fn point(lab: RGB, drop: f64, scale: f64) RGB {
    return scene.fromLab(.{ lab[0] - (1 - scale) * drop, lab[1] * scale, lab[2] * scale });
}

const Limit = enum {
    colours, // real ones, at any exposure
    file, // 0 to 1 in ProPhoto

    fn fits(limit: Limit, rgb: RGB) bool {
        return if (limit == .file) inside(rgb) else physical(rgb);
    }
};

// Near white there may be no room for chroma at the original L*. In
// particular, red and green reaching white together can abruptly erase
// yellow. Allow the neutral end of the ray to move down by at most one
// L* at white. Join with unit slope and leave ordinary tones unchanged.
fn whiteDrop(lab: RGB) f64 {
    if (lab[0] <= 98) return 0;
    const knee = @min(2, 0.25 * @sqrt(lab[1] * lab[1] + lab[2] * lab[2]));
    const gap = 100 - lab[0];
    if (gap >= knee) return 0;
    return knee * knee / (2 * knee - gap) - gap;
}

// Test the expanded colour first so the interior is bit-exact. Above
// the knee, t/(1+t) joins with unit slope and never reaches a flat clip.
fn compress(rgb: RGB, limit: Limit, knee: f64) RGB {
    const lab = scene.toLab(rgb);
    const drop = if (limit == .file) whiteDrop(lab) else 0;
    var high = 1 / knee;
    if (limit.fits(point(lab, drop, high)) and limit.fits(rgb)) return rgb;
    var low: f64 = 0;
    for (0..22) |_| {
        const mid = (low + high) * 0.5;
        if (limit.fits(point(lab, drop, mid))) low = mid else high = mid;
    }
    const excess = 1 - low * knee;
    const room = low * (1 - knee);
    return point(lab, drop, low * knee + room * excess / (room + excess));
}

pub fn working(rgb: RGB) RGB {
    if (rgb[0] == rgb[1] and rgb[1] == rgb[2]) return rgb;
    return compress(rgb, .colours, 0.96);
}

/// Bring a finished colour into ProPhoto's own range, for a picture that comes
/// from the camera pipeline. Finished pictures are only clipped.
pub fn deliver(pixel: Linear) Linear {
    const rgb = RGB{ pixel[0], pixel[1], pixel[2] };
    const y = scene.luminance(rgb);
    if (y <= 0) return @splat(0);
    if (rgb[0] == rgb[1] and rgb[1] == rgb[2]) return @splat(@min(1, pixel[0]));
    var out: Linear = undefined;
    for (&out, compress(rgb, .file, 0.8)) |*v, x| v.* = @floatCast(std.math.clamp(x, 0, 1));
    return out;
}

test "delivery keeps the interior exact and retains hue and detail near white" {
    // Two adjacent iPhone highlights. Losing the last fraction of
    // green headroom must not cause a large step in blue.
    const warm = deliver(.{ 1, 0.99988, 0.88410 });
    const next = deliver(.{ 1, 1, 0.88437 });
    try std.testing.expect(next[2] < 0.91 and @abs(next[2] - warm[2]) < 0.002);

    const plain = Linear{ 0.28, 0.25, 0.32 };
    try std.testing.expectEqual(plain, deliver(plain));

    var previous: f64 = 0;
    // Fixed Lab hue and lightness. The blue channel crosses white.
    for (1..161) |i| {
        const c: f64 = @as(f64, @floatFromInt(i)) / 2;
        const rgb = scene.fromLab(.{ 80, -c / 8, -c });
        const out = deliver(.{ @floatCast(rgb[0]), @floatCast(rgb[1]), @floatCast(rgb[2]) });
        for (out) |v| try std.testing.expect(v > 0 and v < 1);
        const lab = scene.toLab(.{ out[0], out[1], out[2] });
        try std.testing.expectApproxEqAbs(80, lab[0], 0.0001);
        try std.testing.expectApproxEqAbs(lab[1] * 8, lab[2], 0.0002);
        try std.testing.expect(-lab[2] > previous);
        previous = -lab[2];
    }
}

// Linear ProPhoto (ICC D50) to linear screen RGB for films and tests. Bradford-adapt
// the D65 primaries to the same D50 before solving for the three columns.
const Matrix = [3]RGB;
pub const srgb = Matrix{
    .{ 2.034218153, -0.727536473, -0.306681680 },
    .{ -0.228798056, 1.231730282, -0.002932226 },
    .{ -0.008555533, -0.153286575, 1.161842108 },
};
pub const display_p3 = Matrix{
    .{ 1.632446711, -0.379692111, -0.252754600 },
    .{ -0.153679046, 1.166693992, -0.013014946 },
    .{ 0.010395421, -0.062824598, 1.052429177 },
};
const adobe_rgb = Matrix{
    .{ 1.389542784, -0.169391545, -0.220151239 },
    srgb[1],
    .{ -0.017621144, -0.096276582, 1.113897727 },
};

fn convert(matrix: Matrix, rgb: RGB) RGB {
    var out: RGB = undefined;
    for (matrix, &out) |row, *v| v.* = row[0] * rgb[0] + row[1] * rgb[1] + row[2] * rgb[2];
    return out;
}

test "Colour keeps wide primaries and excludes imaginary matrix colours without losing lightness" {
    const wide = RGB{ 0.5, 0.08, 0.25 };
    try std.testing.expect(!inside(convert(srgb, wide)));
    try std.testing.expect(inside(convert(display_p3, wide)));
    try std.testing.expectEqual(wide, working(sceneColour(wide)));
    for ([_]RGB{ .{ 0.1, -0.01, 1.4 }, .{ -0.2, 1, 0.01 }, .{ 2, 0, 0 } }) |rgb| {
        const out = working(sceneColour(rgb));
        try std.testing.expect(physical(out));
        // The first colour is a lamp, so its light counts instead of its luminance.
        try std.testing.expectApproxEqAbs(light(scene.luminance(rgb), @max(rgb[0], rgb[1], rgb[2])), scene.luminance(out), 1e-10);
    }
}

test "lamp light leaves every screen colour alone and joins without a step" {
    const solve = @import("dcp_neutral.zig").solveLinear;
    for ([_]Matrix{ srgb, display_p3, adobe_rgb }) |matrix| {
        const blue = try solve(matrix[0] ++ matrix[1] ++ matrix[2], .{ 0, 0, 1 });
        const y = scene.luminance(blue);
        try std.testing.expectEqual(y, light(y, @max(blue[0], blue[1], blue[2])));
    }
    var before = light(@as(f64, -0.5), 1);
    try std.testing.expectEqual(0.06, before);
    for (1..100001) |i| {
        const y = -0.5 + @as(f64, @floatFromInt(i)) * 1e-5;
        const now = light(y, 1);
        // Never falls, never rises faster than the luminance itself.
        try std.testing.expect(now >= before and now - before < 1.001e-5);
        try std.testing.expect(now >= y);
        before = now;
    }
    // No lamp, no light.
    try std.testing.expectEqual(0, light(@as(f64, 0), 0));
    try std.testing.expectEqual(-0.1, light(@as(f64, -0.1), -0.05));
    const ys = [4]f32{ -0.2, 0.055, 0.0698, 0.3 };
    const lanes: [4]f32 = light(@as(@Vector(4, f32), ys), @splat(1));
    for (ys, lanes) |y, lane| try std.testing.expectEqual(light(y, 1), lane);
}

// 8-bit codes of a file, not rounded, in ProPhoto, sRGB and Display P3.
fn codes(rgb: Linear) [3]RGB {
    const out = RGB{ rgb[0], rgb[1], rgb[2] };
    var file: [3]RGB = .{ out, convert(srgb, out), convert(display_p3, out) };
    for (&file, 0..) |*space, i| for (space) |*v| {
        const x = std.math.clamp(v.*, 0, 1);
        v.* = 255 * if (i == 0) std.math.pow(f64, x, 256.0 / 461.0) else if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
    };
    return file;
}

// The furthest any code moves between two hues, in degrees.
fn step(lightness: f64, chroma: f64, from: f64, to: f64) f64 {
    var ends: [2][3]RGB = undefined;
    for (&ends, [_]f64{ from, to }) |*end, hue| {
        const angle = std.math.degreesToRadians(hue);
        const rgb = scene.fromLab(.{ lightness, chroma * @cos(angle), chroma * @sin(angle) });
        end.* = codes(deliver(.{ @floatCast(rgb[0]), @floatCast(rgb[1]), @floatCast(rgb[2]) }));
    }
    var most: f64 = 0;
    for (ends[0], ends[1]) |a, b| {
        for (a, b) |x, y| most = @max(most, @abs(x - y));
    }
    return most;
}

// Strong colours change fast with hue near a limit, so a large step alone is no
// fault and a limit on it means nothing. Halve the distance: the change shrinks
// with it, a jump stays.
fn jump(lightness: f64, chroma: f64, first: f64, last: f64) f64 {
    var worst: f64 = 0;
    var hue = first;
    while (hue < last) : (hue += 0.25) {
        var from = hue;
        var to = hue + 0.25;
        var size = step(lightness, chroma, from, to);
        if (size < 2 or size < worst) continue;
        for (0..20) |_| {
            const mid = (from + to) / 2;
            const low = step(lightness, chroma, from, mid);
            const high = step(lightness, chroma, mid, to);
            if (low > high) to = mid else from = mid;
            size = @max(low, high);
        }
        worst = @max(worst, size);
    }
    return worst;
}

test "halving the distance between two colours leaves no new jump in a file" {
    var chroma: f64 = 20;
    while (chroma <= 200) : (chroma += 20) {
        var lightness: f64 = 8;
        while (lightness < 98) : (lightness += 6) try std.testing.expect(jump(lightness, chroma, 0, 360) < 1);
        while (lightness <= 104) : (lightness += 0.25) {
            try std.testing.expect(jump(lightness, chroma, 0, 90) < 1);
            try std.testing.expect(jump(lightness, chroma, 93, 360) < 1);
            // Red leaves the range, comes back, and blue ends the ray further out.
            const known = lightness >= 99 and lightness <= 100.5 and chroma >= 120;
            try std.testing.expect(jump(lightness, chroma, 90, 93) < @as(f64, if (known) 87 else 1));
        }
        // The same in a violet that only sliders at their ends reach.
        lightness = 1;
        while (lightness <= 6) : (lightness += 1) try std.testing.expect(jump(lightness, chroma, 270, 310) < 163);
    }
}
