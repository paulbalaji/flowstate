const std = @import("std");
const d = @import("develop.zig");
const transfer = @import("dcp_map.zig");
const Spline = @import("dcp_curve.zig").Curve;

// Interpolate the change on a quadratic grid to resolve the toe. Beyond
// either endpoint keep the endpoint change and preserve the excess.
const steps = 4096;
pub const Table = [steps + 1]f32;

fn lookup(table: *const Table, x: f32) f32 {
    const position = @sqrt(std.math.clamp(x, 0, 1)) * steps;
    const i: usize = @min(steps - 1, @as(usize, @intFromFloat(position)));
    const t = position - @as(f32, @floatFromInt(i));
    return x + (table[i] + t * (table[i + 1] - table[i]));
}

// The broad darks and lights overlap across the whole range. The two
// outer controls taper to zero at the middle split. Move the peaks with
// the splits, retaining a continuous join at each shared boundary.
fn parametric(x: f64, amounts: [4]f32, splits: [3]f32) f64 {
    const mid = @as(f64, splits[1]) / 100;
    var t = if (x < mid) 0.5 * x / mid else 1 - 0.5 * (1 - x) / (1 - mid);
    // Compose two monotonic adjustments for strong settings. Darkening
    // shadows and lifting lights reach further into the opposite half.
    for (0..2) |i| {
        const dark = portion(amounts[1], i);
        const light = portion(amounts[2], i);
        const left = if (dark < 0) 1 - 0.68 * t * t else 0.65;
        const right = if (light > 0) 1 - 0.68 * (1 - t) * (1 - t) else 0.65;
        t += t * (1 - t) * (dark * (1 - t) * left + light * t * right);
    }
    const lower = t < 0.5;
    const width = if (lower) mid else 1 - mid;
    const split = if (lower) @as(f64, splits[0]) / 100 else 1 - @as(f64, splits[2]) / 100;
    const position = 2 * (if (lower) t else 1 - t);
    const ratio = split / (width - split);
    var u = position / (position + (1 - position) * ratio);
    for (0..2) |i| {
        const amount = portion(if (lower) amounts[0] else -amounts[3], i);
        const strength = if (lower) 0.88 - 0.18 * u - 0.11 * amount else 0.90 - 0.2 * u - 0.09 * amount;
        u += amount * strength * u * (1 - u) * (1 - u);
    }
    const distance = width * u * ratio / (1 - u + u * ratio);
    return if (lower) distance else 1 - distance;
}

fn portion(value: f32, pass: usize) f64 {
    const amount = @as(f64, value) / 50;
    const first = std.math.clamp(amount, -1, 1);
    return if (pass == 0) first else amount - first;
}

pub const Curves = struct {
    tables: [4]?*const Table = @splat(null),

    fn rows(self: *const Curves, picture: *d.Picture, first: usize, end: usize) void {
        for (picture.rows(first, end)) |*rgb| {
            if (self.tables[0]) |table| {
                // The composite curve preserves the middle channel's relative position.
                const lo = @min(rgb[0], rgb[1], rgb[2]);
                const hi = @max(rgb[0], rgb[1], rgb[2]);
                const black = lookup(table, lo);
                const white = lookup(table, hi);
                const slope = if (lo == hi) 0 else (white - black) / (hi - lo);
                for (rgb) |*v| v.* = black + slope * (v.* - lo);
            }
            inline for (0..3) |c| if (self.tables[c + 1]) |table| {
                rgb[c] = lookup(table, rgb[c]);
            };
        }
    }
};

pub fn build(storage: *[4]Table, settings: d.Settings, scratch: std.mem.Allocator) !Curves {
    const regions = !std.mem.allEqual(f32, &settings.regions, 0);
    if (regions) {
        for (settings.regions) |v| if (!(@abs(v) <= 100)) return error.InvalidCurve;
        const a, const b, const c = settings.splits;
        if (!(a >= 1 and a < b and b < c and c <= 99)) return error.InvalidCurve;
    }
    var curves = Curves{};
    for (settings.curves, 0..) |input, c| {
        const use_regions = c == 0 and regions;
        if (input.count == 0 and !use_regions) continue;
        const spline = if (input.count == 0) null else blk: {
            const points = input.points orelse return error.InvalidCurve;
            if (input.count > (std.math.maxInt(usize) - @intFromPtr(points)) / @sizeOf(@import("curve.zig").Point)) return error.InvalidCurve;
            break :blk try Spline.fromPoints(scratch, points[0..input.count]);
        };
        defer if (spline) |curve| curve.deinit(scratch);
        for (&storage[c], 0..) |*entry, i| {
            const t = @as(f64, @floatFromInt(i)) / steps;
            const x = t * t;
            const encoded = transfer.encode(x);
            const adjusted = if (use_regions) parametric(encoded, settings.regions, settings.splits) else encoded;
            const y = if (spline) |curve| curve.eval(adjusted) else adjusted;
            entry.* = @floatCast(transfer.decode(y) - x);
        }
        curves.tables[c] = &storage[c];
    }
    return curves;
}

pub fn apply(picture: *d.Picture, settings: d.Settings, scratch: std.mem.Allocator) !void {
    var storage: [4]Table = undefined;
    const curves = try build(&storage, settings, scratch);
    for (curves.tables) |table| if (table != null) return d.parallel(picture, &curves, Curves.rows);
}
