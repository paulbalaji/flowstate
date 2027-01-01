//! The light behind a finished picture, a JPEG for example: what our own Colour
//! would turn into that picture. This is the way back through all of Colour, not
//! only through its tone curve.
const std = @import("std");
const sdr = @import("sdr_profile.zig");
const develop = @import("raw_develop.zig");
const grid = @import("raw_preview.zig");
const RGB = @Vector(3, f32);

/// A camera without a colour or an exposure of its own: linear ProPhoto with its
/// white at 1, 1, 1.
pub const neutral = develop.Prepared{
    .model = .{ .dng = .linear },
    .camera_profile = .{
        .matrix1 = @import("dcp_matrix.zig").prophoto,
        .illuminant1 = 23, // D50
    },
    .input = .{ .built_in = true },
    .width = 0,
    .height = 0,
    .neutral = @splat(1),
    .baseline = 0,
};

fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

fn dot(a: [3]f64, b: [3]f64) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// Our own Colour for one camera and without edits, from light to picture and back.
/// Both are linear ProPhoto with white at 1.
pub const Colour = struct {
    tables: *develop.ProfileTables,
    job: sdr.Render,

    pub fn init(arena: std.mem.Allocator, frame: *const develop.Prepared) !Colour {
        const tables = try arena.create(develop.ProfileTables);
        return .{ .tables = tables, .job = try develop.profileJob(frame, .{}, tables, &.{}, null) };
    }

    pub fn at(self: *const Colour, light: [3]f64) [3]f64 {
        return self.job.colour(light, 1);
    }

    /// The tone curve for one channel.
    pub fn response(self: *const Colour, x: f64) f64 {
        return @import("profile_render.zig").lookup(&self.tables.tone, x);
    }

    pub fn unresponse(self: *const Colour, y: f64) f64 {
        const samples = &self.tables.tone;
        const i = std.sort.upperBound(f64, samples[1..4096], y, compare);
        return (number(i) + (y - samples[i]) / (samples[i + 1] - samples[i])) / 4096;
    }

    fn compare(y: f64, sample: f64) std.math.Order {
        return std.math.order(y, sample);
    }

    /// The light from 0 to 1 that Colour turns into `picture`, or into the closest
    /// colour it can make. The curve alone gets most of the way. The steps after it
    /// mix the channels, so Levenberg and Marquardt's method goes the rest, on cube
    /// roots as they are closer to what the eye sees.
    pub fn undo(self: *const Colour, picture: [3]f64) [3]f64 {
        var x = @import("dcp_curve.zig").applyTone(picture, self, unresponse);
        for (&x) |*v| v.* = std.math.cbrt(std.math.clamp(v.*, 0, 1));
        var rest = self.miss(x, picture);
        var damp: f64 = 1e-3;
        for (0..60) |_| {
            if (damp > 1e6 or @max(@abs(rest[0]), @abs(rest[1]), @abs(rest[2])) < 1e-5) break;
            var slopes: [3][3]f64 = undefined;
            for (&slopes, 0..) |*slope, i| {
                const h: f64 = if (x[i] < 0.5) 1e-4 else -1e-4;
                var near = x;
                near[i] += h;
                for (slope, self.miss(near, picture), rest) |*v, a, b| v.* = (a - b) / h;
            }
            var rows: [9]f64 = undefined;
            var right: [3]f64 = undefined;
            for (&right, slopes) |*v, slope| v.* = -dot(slope, rest);
            for (&rows, 0..) |*v, i| v.* = dot(slopes[i / 3], slopes[i % 3]) + if (i % 4 == 0) damp else 0;
            // A channel at the end of its range stays there.
            for (0..3) |i| if ((x[i] == 0 and right[i] < 0) or (x[i] == 1 and right[i] > 0)) {
                for (0..3) |j| {
                    rows[3 * i + j] = 0;
                    rows[3 * j + i] = 0;
                }
                rows[4 * i] = 1;
                right[i] = 0;
            };
            const move = @import("dcp_neutral.zig").solveLinear(rows, right) catch break;
            var next: [3]f64 = undefined;
            for (&next, x, move) |*v, c, m| v.* = std.math.clamp(c + m, 0, 1);
            const left = self.miss(next, picture);
            if (dot(left, left) < dot(rest, rest)) {
                x = next;
                rest = left;
                damp /= 4;
            } else damp *= 4;
        }
        for (&x) |*v| v.* = v.* * v.* * v.*;
        return x;
    }

    fn miss(self: *const Colour, roots: [3]f64, picture: [3]f64) [3]f64 {
        var out: [3]f64 = undefined;
        for (&out, roots) |*v, x| v.* = x * x * x;
        for (&out, self.at(out), picture) |*v, a, b| v.* = std.math.cbrt(a) - std.math.cbrt(b);
        return out;
    }
};

/// The light of a picture's pixels, fast enough for all of them.
pub const PictureLight = struct {
    /// That of `neutral`
    colour: Colour,
    /// The least that a burnt place counts as, as a picture doesn't tell how bright
    /// it was. White is 1. At 0 a burnt place is as bright as it looks.
    burnt: f32,

    /// The cube root of the light on a grid. All pictures share it, and a place is
    /// worked out when a picture first needs it.
    var roots: [grid.side * grid.side * grid.side]u128 = @splat(0);
    // Where a picture starts to count as burnt, as in an 8-bit JPEG
    const nearly = 249.0 / 255.0;

    pub fn init(arena: std.mem.Allocator, burnt: f32) !PictureLight {
        return .{ .colour = try .init(arena, &neutral), .burnt = burnt };
    }

    fn root(self: *const PictureLight, index: usize) RGB {
        var word = @atomicLoad(u128, &roots[index], .monotonic);
        if (word == 0) {
            var picture: [3]f64 = undefined;
            for (&picture, [_]usize{ index % grid.side, index / grid.side % grid.side, index / (grid.side * grid.side) }) |*v, i| v.* = number(grid.knot(i)) / 65535;
            var cube = [4]f32{ 0, 0, 0, 1 };
            for (cube[0..3], self.colour.undo(picture)) |*v, x| v.* = @floatCast(std.math.cbrt(x));
            word = @bitCast(cube);
            @atomicStore(u128, &roots[index], word, .monotonic);
        }
        return @as([4]f32, @bitCast(word))[0..3].*;
    }

    /// `code` is a pixel as the app keeps finished pictures, 16-bit ProPhoto RGB with
    /// its gamma, divided by 65535. The light is linear ProPhoto with white at 1.
    pub fn at(self: *const PictureLight, code: RGB) RGB {
        const decode = &sdr.tables().decode;
        var shown: [3]u16 = undefined;
        var low: f64 = 1;
        for (&shown, @as([3]f32, code)) |*v, x| {
            const linear = decode[@round(x * 65535)];
            v.* = @round(linear * 65535);
            low = @min(low, linear);
        }
        var light: RGB = @splat(0);
        for (grid.corners(shown)) |corner| light += self.root(corner.index) * @as(RGB, @splat(corner.weight));
        light *= light * light;
        if (low > 0.94) {
            const near: f32 = @floatCast((1.055 * std.math.pow(f64, low, 1.0 / 2.4) - 0.055 - nearly) / (1 - nearly));
            if (near > 0) light += (@max(light, @as(RGB, @splat(self.burnt))) - light) * @as(RGB, @splat(near));
        }
        return light;
    }
};

const t = std.testing;

const Test = struct {
    colour: Colour,
    /// The furthest channel in steps of 8-bit sRGB, worked out exactly and on the grid
    exact: f64 = 0,
    fast: f64 = 0,
    /// Whether Colour can make a blue this bright beside the other channels
    end: bool = false,

    // gamut.srgb the other way round
    const rows = [3][3]f64{ .{ 0.529280, 0.330095, 0.140625 }, .{ 0.098377, 0.873468, 0.028155 }, .{ 0.016873, 0.117679, 0.865448 } };

    fn run(self: *Test, rgb: [3]usize) void {
        var linear: [3]f64 = undefined;
        for (&linear, rgb) |*v, c| {
            const x = number(c) / 255;
            v.* = if (x > 0.04045) std.math.pow(f64, (x + 0.055) / 1.055, 2.4) else x / 12.92;
        }
        var picture: [3]f64 = undefined;
        for (&picture, rows) |*v, row| v.* = @min(1, dot(row, linear));
        const light = self.colour.undo(picture);
        self.end = light[2] == 1;
        self.exact = self.steps(light, rgb);
        const pixels = PictureLight{ .colour = self.colour, .burnt = 0 };
        const codes: @Vector(3, u16) = @import("import_scene.zig").proPhotoCodes(picture);
        const fast: [3]f32 = pixels.at(@as(RGB, @floatFromInt(codes)) / @as(RGB, @splat(65535)));
        self.fast = self.steps(.{ fast[0], fast[1], fast[2] }, rgb);
    }

    fn steps(self: *const Test, light: [3]f64, rgb: [3]usize) f64 {
        const shown = self.colour.at(light);
        var far: f64 = 0;
        for (@import("gamut.zig").srgb, rgb) |row, c| {
            const x = std.math.clamp(dot(row, shown), 0, 1);
            far = @max(far, @abs(255 * (if (x > 0.0031308) 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055 else 12.92 * x) - number(c)));
        }
        return far;
    }
};

test "every colour goes back through Colour to light and shows the same again" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var one = Test{ .colour = try .init(arena.allocator(), &neutral) };
    for (0..256) |i| {
        one.run(@splat(i));
        errdefer std.debug.print("grey {d}: {d:.3}, on the grid {d:.3}\n", .{ i, one.exact, one.fast });
        try t.expect(one.exact < 0.01 and one.fast < 0.15);
    }
    for (0..16 * 16 * 16) |i| {
        const rgb = [3]usize{ i % 16, i / 16 % 16, i / 256 };
        one.run(rgb);
        errdefer std.debug.print("dark {any}: {d:.3}, on the grid {d:.3}\n", .{ rgb, one.exact, one.fast });
        try t.expect(one.exact < 0.01 and one.fast < 0.5);
    }
    const side = 18;
    var off: usize = 0;
    for (0..side * side * side) |i| {
        const rgb = [3]usize{ 15 * (i % side), 15 * (i / side % side), 15 * (i / (side * side)) };
        one.run(rgb);
        errdefer std.debug.print("{any}: {d:.3}, on the grid {d:.3}\n", .{ rgb, one.exact, one.fast });
        // Colour has no cyan as strong as the brightest that a screen shows.
        try t.expect(one.exact < 1 or (rgb[2] == 255 and rgb[1] > 210 and rgb[0] < 100 and one.end));
        if (one.fast >= 1) off += 1;
    }
    errdefer std.debug.print("{d} of {d} on the grid are off by more than one step\n", .{ off, side * side * side });
    try t.expect(off * 100 < side * side * side);
}

test "burnt places count as bright as asked, without an edge" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]f32{ 0, 1.5 }) |burnt| {
        const pixels = try PictureLight.init(arena.allocator(), burnt);
        var before: f32 = 0;
        for (0..65536) |i| {
            const light = pixels.at(@splat(@as(f32, @floatFromInt(i)) / 65535));
            try t.expect(light[0] >= before and light[0] - before < 0.01);
            before = light[0];
        }
        try t.expectApproxEqAbs(@max(1, burnt), before, 1e-4);
    }
}
