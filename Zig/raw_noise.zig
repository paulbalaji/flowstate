//! Camera noise before white balance. Signal is black-subtracted and
//! normalised to sensor white. Variance is in squared normalised units.
const std = @import("std");
const Body = @import("camera_profiles.zig").Body;
const RGB = [3]f64;

pub const Model = struct {
    a: RGB,
    b: RGB,

    pub fn variance(self: Model, signal: RGB) RGB {
        var v: RGB = undefined;
        for (&v, self.a, self.b, signal) |*out, a, b, x| out.* = a * @max(0, x) + b;
        return v;
    }

    /// Express the model in the new signal units. For an area average,
    /// weight_power is the sum of the squared normalised sample weights.
    pub fn scaled(self: Model, gains: RGB, weight_power: f64) Model {
        var result = self;
        for (&result.a, &result.b, gains) |*a, *b, gain| {
            a.* *= gain * weight_power;
            b.* *= gain * gain * weight_power;
        }
        return result;
    }
};

// Median fits to public mosaics, expressed at ISO 3200. Fit diagonal
// differences on each colour plane against the block mean. Exclude clips
// and use the lower 30th percentile within each signal band to limit
// texture. Shot noise scales with gain, read variance with gain squared.
// Do not extrapolate down into unmeasured conversion gain modes.
pub fn measured(body: Body, iso: u32) ?Model {
    if (iso < 1600) return null;
    const reference: Model = switch (body) {
        // Fotopolis church series, ISO 1600 to 50000.
        .q3 => if (iso >= 25000) .{
            .a = .{ 0.000898, 0.000829, 0.000877 },
            .b = .{ 9.23e-7, 1.05e-6, 9.16e-7 },
        } else .{
            .a = .{ 0.001246, 0.001282, 0.001151 },
            .b = .{ 2.62e-6, 2.64e-6, 2.48e-6 },
        },
        // Photography Blog, FroKnowsPhoto and the ISO 6400 CR2.
        .canon5d4 => if (iso >= 2000) .{
            .a = .{ 0.000451, 0.000463, 0.000528 },
            .b = .{ 7.22e-7, 7.70e-7, 1.03e-6 },
        } else return null,
        // Four lossless CR3s, black 2048, white 14351.
        .r6 => if (iso >= 3200) .{
            .a = .{ 0.000566, 0.000554, 0.000588 },
            .b = .{ 8.49e-7, 9.34e-7, 1.15e-6 },
        } else return null,
        // Ten full-size ARWs across all three compression settings.
        .a7iv => .{
            .a = .{ 0.000524, 0.000523, 0.000386 },
            .b = .{ 3.40e-7, 2.48e-7, 2.79e-7 },
        },
        // Six c't frames. The two highest sensitivities use a much
        // narrower recorded span. Below them no positive intercept was
        // resolved reliably in the chart shadows.
        .gr3 => if (iso >= 51200) .{
            .a = .{ 0.000752, 0.001008, 0.000784 },
            .b = .{ 1.91e-6, 3.11e-6, 2.04e-6 },
        } else if (iso >= 25600) .{
            .a = .{ 0.000647, 0.001153, 0.000677 },
            .b = .{ 9.76e-7, 1.26e-6, 1.34e-6 },
        } else .{
            .a = .{ 0.000492, 0.001181, 0.000549 },
            .b = @splat(0),
        },
        .iphone, .zr => return null,
    };
    return reference.scaled(@splat(@as(f64, @floatFromInt(iso)) / 3200), 1);
}

test "white balance and two-pixel reduction predict the variance of all independent sign pairs" {
    const model = measured(.q3, 6400).?;
    const signal = RGB{ 0.01, 0.04, 0.02 };
    const gains = RGB{ 2, 1, 1.5 };
    const v = model.variance(signal);
    const expected = model.scaled(gains, 0.5).variance(.{ 0.02, 0.04, 0.03 });
    for (gains, 0..) |gain, c| {
        const noise = @sqrt(v[c]);
        var sum: f64 = 0;
        for ([_]f64{ -noise, noise }) |x| {
            for ([_]f64{ -noise, noise }) |y| {
                const pixel = ((signal[c] + x) + (signal[c] + y)) * gain / 2;
                const diff = pixel - signal[c] * gain;
                sum += diff * diff;
            }
        }
        try std.testing.expectApproxEqRel(expected[c], sum / 4, 1e-10);
    }
}

const dng = @import("dng_warp.zig");

/// NoiseProfile lists (shot, read) once or in DNG colour plane order.
pub fn fromDng(raw: dng.Ifd) !?Model {
    const tag = raw.find(51041) orelse return null;
    const n = dng.word(tag[4..], raw.order);
    if (n != 2 and n != 6) return error.UnsupportedDng;
    const bytes = try raw.read(51041, 12, n);
    var model: Model = undefined;
    for (&model.a, &model.b, 0..) |*a, *b, c| {
        const pair = bytes[if (n == 2) 0 else 16 * c..];
        a.* = @bitCast(std.mem.readInt(u64, pair[0..8], raw.order));
        b.* = @bitCast(std.mem.readInt(u64, pair[8..16], raw.order));
        if (!(a.* >= 0 and b.* >= 0 and std.math.isFinite(a.* + b.*))) return error.UnsupportedDng;
    }
    return model;
}

test "NoiseProfile distinguishes three planes, a shared pair and malformed metadata" {
    inline for (.{ std.lang.Endian.little, std.lang.Endian.big }) |order| {
        var data: [74]u8 = @splat(0);
        std.mem.writeInt(u16, data[8..10], 1, order);
        dng.field(&data, 10, order, 51041, 12, 6, 26);
        for ([_]f64{ 0.125, 0.0, 0.25, 0.0625, 0.5, 0.03125 }, 0..) |x, i|
            std.mem.writeInt(u64, data[26 + i * 8 ..][0..8], @bitCast(x), order);
        const raw = try dng.Ifd.init(&data, order, 8);
        try std.testing.expectEqual(RGB{ 0.0625, 0.1875, 0.28125 }, (try fromDng(raw)).?.variance(@splat(0.5)));
        dng.field(&data, 10, order, 51041, 12, 4, 26);
        try std.testing.expectError(error.UnsupportedDng, fromDng(raw));
        dng.field(&data, 10, order, 51041, 12, 2, 26);
        try std.testing.expectEqual(RGB{ 0.0625, 0.0625, 0.0625 }, (try fromDng(raw)).?.variance(@splat(0.5)));
        std.mem.writeInt(u64, data[34..42], @bitCast(std.math.nan(f64)), order);
        try std.testing.expectError(error.UnsupportedDng, fromDng(raw));
    }
}
