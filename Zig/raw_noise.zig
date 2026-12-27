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

// Fotopolis Q3 0162 and 0164, ISO 3200 and 6400. Fit variance of
// same-plane diagonal differences against local mean, excluding clips.
// At a fixed conversion gain shot noise scales with ISO, read variance
// with ISO squared. Do not extend that assumption into the low gain mode.
pub fn measured(body: Body, iso: u32) ?Model {
    if (body != .q3 or iso < 3200) return null;
    const q3 = Model{
        .a = .{ 0.001246, 0.001280, 0.001151 },
        .b = .{ 2.62e-6, 2.64e-6, 2.48e-6 },
    };
    const gain = @as(f64, @floatFromInt(iso)) / 3200;
    return q3.scaled(@splat(gain), 1);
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
