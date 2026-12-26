//! The profile returns linear ProPhoto. Only delivery chooses the output
//! primaries. Transfer functions and quantisation follow this stage.
const std = @import("std");
const scene = @import("import_scene.zig");
const stages = @import("develop.zig");
const RGB = [3]f64;
const Linear = [3]f32;
pub const Matrix = [3]RGB;

// Linear ProPhoto (ICC D50) to linear destination RGB. Bradford-adapt the
// D65 primaries to the same D50 before solving for the three columns.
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
pub const adobe_rgb = Matrix{
    .{ 1.389542784, -0.169391545, -0.220151239 },
    srgb[1],
    .{ -0.017621144, -0.096276582, 1.113897727 },
};
pub const prophoto = Matrix{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

fn convert(matrix: Matrix, rgb: RGB) RGB {
    var out: RGB = undefined;
    inline for (matrix, &out) |row, *v| v.* = row[0] * rgb[0] + row[1] * rgb[1] + row[2] * rgb[2];
    return out;
}

// A negative matrix component must not pin a channel to black through
// the tone curve. Approach zero smoothly at constant Y and channel ratios
// about grey. Scale the knee with Y so exposure cannot change the hue.
pub fn sceneColour(rgb: RGB) RGB {
    const y = scene.luminance(rgb);
    if (y <= 0) return @splat(y);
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

fn fits(matrix: ?Matrix, rgb: RGB) bool {
    return if (matrix) |m| inside(convert(m, rgb)) else physical(rgb);
}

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
fn compress(rgb: RGB, matrix: ?Matrix, knee: f64) RGB {
    const lab = scene.toLab(rgb);
    const drop = if (matrix != null) whiteDrop(lab) else 0;
    var high = 1 / knee;
    if (fits(matrix, point(lab, drop, high)) and fits(matrix, rgb)) return rgb;
    var low: f64 = 0;
    for (0..22) |_| {
        const mid = (low + high) * 0.5;
        if (fits(matrix, point(lab, drop, mid))) low = mid else high = mid;
    }
    const excess = 1 - low * knee;
    const room = low * (1 - knee);
    return point(lab, drop, low * knee + room * excess / (room + excess));
}

pub fn working(rgb: RGB) RGB {
    if (rgb[0] == rgb[1] and rgb[1] == rgb[2]) return rgb;
    return compress(rgb, null, 0.96);
}

pub fn deliver(matrix: Matrix, pixel: Linear) Linear {
    const rgb = RGB{ pixel[0], pixel[1], pixel[2] };
    const y = scene.luminance(rgb);
    if (y <= 0) return @splat(0);
    if (rgb[0] == rgb[1] and rgb[1] == rgb[2]) return @splat(@min(1, pixel[0]));
    const mapped = compress(rgb, matrix, 0.8);
    var out: Linear = undefined;
    inline for (&out, convert(matrix, mapped)) |*v, x| v.* = @floatCast(std.math.clamp(x, 0, 1));
    return out;
}

fn rows(matrix: Matrix, picture: *stages.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end)) |*pixel| pixel.* = deliver(matrix, pixel.*);
}

const spaces = [_]Matrix{ srgb, display_p3, adobe_rgb, prophoto };

pub export fn sg_delivery_matrix(space: c_int, matrix: ?*Matrix) c_int {
    const output = matrix orelse return 1;
    if (space < 0 or space >= spaces.len) return 2;
    output.* = spaces[@intCast(space)];
    return 0;
}

pub export fn sg_deliver(pixels: ?[*]f32, count: usize, width: usize, height: usize, matrix: ?*const Matrix) c_int {
    const data = pixels orelse return 1;
    const m = (matrix orelse return 1).*;
    if (width == 0 or height == 0 or count % 3 != 0 or count / 3 / width != height or count / 3 % width != 0 or
        count > (std.math.maxInt(usize) - @intFromPtr(data)) / @sizeOf(f32)) return 2;
    for (m) |row| if (!(@abs(row[0] + row[1] + row[2] - 1) < 1e-6)) return 2;
    var picture = stages.Picture{ .pixels = data[0..count], .width = width, .height = height, .full_long_edge = @max(width, height) };
    stages.parallel(&picture, m, rows) catch return 7;
    return 0;
}

test "delivery keeps the interior exact and retains hue and detail near white" {
    // Two adjacent iPhone highlights. Losing the last fraction of
    // green headroom must not cause a large step in blue.
    const warm = deliver(prophoto, .{ 1, 0.99988, 0.88410 });
    const next = deliver(prophoto, .{ 1, 1, 0.88437 });
    try std.testing.expect(next[2] < 0.91 and @abs(next[2] - warm[2]) < 0.002);

    const solve = @import("dcp_neutral.zig").solveLinear;
    for (spaces) |matrix| {
        const plain = Linear{ 0.28, 0.25, 0.32 };
        const expected = convert(matrix, .{ plain[0], plain[1], plain[2] });
        for (expected, deliver(matrix, plain)) |a, b| try std.testing.expectEqual(@as(f32, @floatCast(a)), b);

        var previous: f64 = 0;
        // Fixed Lab hue and lightness. The blue channel crosses white
        // in every space, including ProPhoto.
        for (1..161) |i| {
            const c: f64 = @as(f64, @floatFromInt(i)) / 2;
            const rgb = scene.fromLab(.{ 80, -c / 8, -c });
            const out = deliver(matrix, .{ @floatCast(rgb[0]), @floatCast(rgb[1]), @floatCast(rgb[2]) });
            for (out) |v| try std.testing.expect(v > 0 and v < 1);
            const back = try solve(matrix[0] ++ matrix[1] ++ matrix[2], .{ out[0], out[1], out[2] });
            const lab = scene.toLab(back);
            try std.testing.expectApproxEqAbs(80, lab[0], 0.0001);
            try std.testing.expectApproxEqAbs(lab[1] * 8, lab[2], 0.0002);
            try std.testing.expect(-lab[2] > previous);
            previous = -lab[2];
        }
    }
}

test "Colour keeps wide primaries and excludes imaginary matrix colours without losing lightness" {
    const wide = RGB{ 0.5, 0.08, 0.25 };
    try std.testing.expect(!inside(convert(srgb, wide)));
    try std.testing.expect(inside(convert(display_p3, wide)));
    try std.testing.expectEqual(wide, working(sceneColour(wide)));
    for ([_]RGB{ .{ 0.1, -0.01, 1.4 }, .{ -0.2, 1, 0.01 }, .{ 2, 0, 0 } }) |rgb| {
        const out = working(sceneColour(rgb));
        try std.testing.expect(physical(out));
        try std.testing.expectApproxEqAbs(scene.luminance(rgb), scene.luminance(out), 1e-10);
    }
}
