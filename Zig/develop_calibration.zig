//! Calibration in linear ProPhoto, before the camera profile tables and tone.
const std = @import("std");
const develop = @import("develop.zig");
const matrix = @import("dcp_matrix.zig");

pub const Settings = extern struct {
    shadow_tint: f32 = 0,
    hue: [3]f32 = @splat(0),
    saturation: [3]f32 = @splat(0),

    pub fn validate(self: Settings) !void {
        for (self.hue ++ self.saturation ++ [1]f32{self.shadow_tint}) |v| {
            if (!(@abs(v) <= 100)) return error.InvalidAmount;
        }
    }

    // Apply the same primary change to each column once per RAW render.
    // The DCP forward matrix outputs XYZ, the embedded matrix ProPhoto.
    pub fn fold(self: Settings, original: [9]f64, comptime space: enum { xyz, prophoto }) ![9]f64 {
        if (std.mem.allEqual(f32, &self.hue, 0) and std.mem.allEqual(f32, &self.saturation, 0)) return original;
        const primaries = Primaries.init(self);
        var result: [9]f64 = undefined;
        for (0..3) |i| {
            const column = [3]f64{ original[i], original[i + 3], original[i + 6] };
            const rgb = if (space == .xyz) matrix.transform(matrix.prophoto, column) else column;
            const changed = primaries.adjust(rgb);
            const values = if (space == .xyz) try @import("dcp_neutral.zig").solveLinear(matrix.prophoto, changed) else changed;
            for (values, 0..) |v, j| result[3 * j + i] = v;
        }
        return result;
    }
};

// The measured hue shifts have opposite signs on the two other channels.
// Saturation moves both away from the primary. Differences preserve every
// grey, including signed shadows and values above diffuse white.
const Primaries = struct {
    next: [3]f32,
    previous: [3]f32,

    fn init(s: Settings) Primaries {
        var p: Primaries = undefined;
        for (0..3) |i| {
            const h = s.hue[i] / 300;
            const sat = s.saturation[i] / 250;
            p.next[i] = h - sat;
            p.previous[i] = -h - sat;
        }
        return p;
    }

    fn adjust(p: Primaries, rgb: anytype) @TypeOf(rgb) {
        const r, const g, const b = rgb;
        return .{
            r + (g - r) * p.previous[1] + (b - r) * p.next[2],
            g + (b - g) * p.previous[2] + (r - g) * p.next[0],
            b + (r - b) * p.previous[0] + (g - b) * p.next[1],
        };
    }
};

// A signed tint darkens different channels in the two directions. Fit in
// scene light, fading before white and limiting the loss close to black.
pub fn shadows(rgb: anytype, amount: f32) @TypeOf(rgb) {
    if (amount == 0) return rgb;
    const weights = if (amount < 0) [3]f32{ 0.033, 0.012, 0.028 } else [3]f32{ 0.004, 0.024, 0.008 };
    var result = rgb;
    inline for (&result, weights) |*v, w| {
        const x = std.math.clamp(v.*, 0, 2.0 / 3.0);
        const drop = (@abs(amount) / 100 * w) * @sqrt(x) * (1 - 1.5 * x);
        v.* -= @min(0.9 * x, drop);
    }
    return result;
}

const Stage = struct {
    primaries: Primaries,
    tint: f32,

    fn rows(self: Stage, picture: *develop.Picture, first: usize, end: usize) void {
        for (picture.rows(first, end)) |*rgb| rgb.* = shadows(self.primaries.adjust(rgb.*), self.tint);
    }
};

pub fn apply(picture: *develop.Picture, settings: develop.Settings, _: std.mem.Allocator) !void {
    const s = settings.calibration;
    if (std.meta.eql(s, Settings{})) return;
    try s.validate();
    try develop.parallel(picture, Stage{ .primaries = Primaries.init(s), .tint = s.shadow_tint }, Stage.rows);
}

test "calibrating camera columns matches signed linear pixels and preserves greys" {
    const forward = [9]f64{ 0.62, 0.21, 0.13, 0.2, 0.72, 0.08, 0.01, 0.04, 0.78 };
    const camera = [3]f64{ 1.5, 0.12, -0.04 };
    const white = [3]f64{ 1, 1, 1 };
    const source = try matrix.applyForward(forward, white, camera);
    for ([_]Settings{
        .{ .hue = .{ 100, -50, -100 }, .saturation = .{ -50, 100, 50 } },
        .{ .hue = .{ -100, 100, 50 }, .saturation = .{ 100, -50, -100 } },
    }) |s| {
        const expected = try matrix.applyForward(try s.fold(forward, .xyz), white, camera);
        var strip = [_][3]f32{ @splat(-0.25), @splat(0.6), @splat(1.5), .{ @floatCast(source[0]), @floatCast(source[1]), @floatCast(source[2]) } };
        const before = strip;
        var picture = develop.Picture{ .pixels = @ptrCast(&strip), .width = strip.len, .height = 1, .full_long_edge = 8 };
        try apply(&picture, .{ .calibration = s }, std.testing.allocator);
        try std.testing.expectEqualSlices([3]f32, before[0..3], strip[0..3]);
        for (strip[3], expected) |v, w| try std.testing.expectApproxEqAbs(w, @as(f64, v), 1e-6);
    }
    const grey = [3]f32{ 0.04, 0.04, 0.04 };
    const green = shadows(grey, -100);
    const magenta = shadows(grey, 100);
    try std.testing.expect(green[1] > green[0] and green[1] > green[2]);
    try std.testing.expect(magenta[1] < magenta[0] and magenta[1] < magenta[2]);
}
