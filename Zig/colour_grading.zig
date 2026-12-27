const std = @import("std");
const d = @import("develop.zig");
const colour = @import("colour.zig");
const scene = @import("import_scene.zig");

const RGB = [3]f32;
const steps = 1024;
pub const Table = [steps + 1]RGB;

// A wheel shifts log(x / (1 - x)). Multiplying the odds preserves
// black and white. Precompute the gains across the channel range.
pub fn gains(settings: d.Settings) !Table {
    const blend = settings.blending;
    if (!(blend >= 0 and blend <= 100 and @abs(settings.balance) <= 100)) return error.InvalidGrading;
    var wheels: [4][3]f64 = undefined;
    for (settings.grading, &wheels, 0..) |zone, *wheel, i| {
        if (!(zone.hue >= 0 and zone.hue <= 360 and zone.saturation >= 0 and zone.saturation <= 100 and @abs(zone.luminance) <= 100)) return error.InvalidGrading;
        const tint = colour.hueVector(zone.hue);
        const outer = i == 0 or i == 2;
        const centre = if (outer) scene.luminance(tint) else 0.5;
        inline for (wheel, 0..) |*out, c| out.* = (tint[c] - centre) * zone.saturation *
            @as(f64, if (outer) 0.019 else 0.0112) + zone.luminance * @as(f64, if (outer) 0.0095 else 0.0048);
    }
    const bias = @exp2(@as(f64, settings.balance) / 30);
    const power = @exp2((50 - @as(f64, blend)) / 55);
    var table: Table = undefined;
    for (&table, 0..) |*out, i| {
        const x = @as(f64, @floatFromInt(i)) / steps;
        const y = x * bias / (1 + x * (bias - 1));
        const low = 0.8 / (1 + std.math.pow(f64, y / 0.071, 2.4)) + 0.2 * (1 - y) * (1 - y);
        const high = 0.32 * @sqrt(y) + 0.68 * colour.smooth((y - 0.19) / 0.66);
        const p = y / (0.29 + 0.71 * y);
        const weights = [_]f64{ low, 16 * p * p * (1 - p) * (1 - p), high };
        var delta = wheels[3];
        for (weights, 0..) |weight, j| {
            // With the wheels isolated, Blending changed the overlap of
            // Shadows and Highlights much more than the Midtones peak.
            const w = std.math.pow(f64, weight, if (j == 1) @exp2((50 - @as(f64, blend)) / 300) else power);
            for (&delta, wheels[j]) |*v, shift| v.* += w * shift;
        }
        for (out, delta) |*v, shift| v.* = @floatCast(@exp(shift) - 1);
    }
    // For gain g = 1 + k, output x*g/(1+x*k) rises when
    // g + x*(1-x)*g' > 0. With falling linear gain the minimum is
    // at the right knot. Bound the drop there in both directions,
    // then average the envelopes to share the correction between
    // opposing wheels. Retain 5% of the constant-gain slope.
    var upper = table;
    for (1..steps) |i| {
        const f = 0.95 / (0.95 + slopeFactor(i));
        for (&upper[i], upper[i - 1]) |*k, prev| k.* = @max(k.*, prev - f * (1 + prev));
    }
    var lower = table[steps - 1];
    for (1..steps) |offset| {
        const i = steps - offset;
        for (&table[i], lower, upper[i]) |*k, lo, hi| k.* = 0.5 * (lo + hi);
        const f = 0.95 / slopeFactor(i);
        for (&lower, table[i - 1]) |*next, k| next.* = @min(k, next.* + f * (1 + next.*));
    }
    for (&table[0], lower, upper[0]) |*k, lo, hi| k.* = 0.5 * (lo + hi);
    return table;
}

fn slopeFactor(i: usize) f32 {
    return @as(f32, @floatFromInt(i * (steps - i))) / steps;
}

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    for (settings.grading) |zone| {
        if (zone.saturation != 0 or zone.luminance != 0) {
            const table = try gains(settings);
            return d.parallel(picture, &table, rows);
        }
    }
}

fn rows(table: *const Table, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end)) |*rgb| {
        inline for (0..3) |c| {
            const value = rgb[c];
            if (value > 0 and value < 1) {
                const x = value * steps;
                const i: usize = @intFromFloat(x);
                const f = x - @as(f32, @floatFromInt(i));
                const k = table[i][c] + f * (table[i + 1][c] - table[i][c]);
                rgb[c] = value * (1 + k) / (1 + value * k);
            }
        }
    }
}

test "opposing grading wheels preserve order on neutral ramps even at maximum balance" {
    var ramp: [4097][3]f32 = undefined;
    var picture = d.Picture{ .pixels = @ptrCast(&ramp), .width = ramp.len, .height = 1, .full_long_edge = ramp.len };
    for ([_]f32{ -100, 0, 100 }) |balance| {
        for ([_]f32{ 0, 50, 100 }) |blend| {
            var settings = d.Settings{ .balance = balance, .blending = blend };
            for (&settings.grading, 0..) |*zone, i| {
                zone.* = .{ .hue = if (i % 2 == 0) 0 else 180, .saturation = 100, .luminance = if (i % 2 == 0) -100 else 100 };
            }
            for (&ramp, 0..) |*v, i| v.* = @splat(@as(f32, @floatFromInt(i)) / (ramp.len - 1));
            try apply(&picture, settings, std.testing.allocator);
            for (ramp[1..], ramp[0 .. ramp.len - 1]) |after, before| {
                for (after, before) |y, x| try std.testing.expect(y >= x);
            }
            try std.testing.expect(ramp[ramp.len / 2][0] != ramp[ramp.len / 2][1]);
        }
    }
}
