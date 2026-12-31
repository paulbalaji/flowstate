//! Two bands in square-root luminance. Detail boosts the finer band,
//! while Masking attenuates both below the local contrast threshold.
const std = @import("std");
const develop = @import("develop.zig");
const local = @import("neighbourhood.zig");
const Picture = develop.Picture;
const Field = @Vector(3, f32);

fn combine(a: Field, b: Field, c: Field, d: Field, e: Field) Field {
    const near = b + d;
    const far = a + e;
    const wide = far + near * @as(Field, @splat(4)) + c * @as(Field, @splat(6));
    return .{ (near[0] + 2 * c[0]) / 4, wide[1] / 16, wide[2] / 16 };
}

fn sample(rgb: local.RGB) Field {
    const y = local.light(rgb);
    return .{ y, y, y * y };
}

fn spacingFor(radius: f32) f32 {
    return 1 + 0.75 * @max(0, radius - 1);
}

pub fn support(radius: f32) usize {
    // Parameters.init rejects invalid radii after section planning.
    return @intFromFloat(@ceil(2 * spacingFor(@min(3, radius))));
}

pub const Parameters = extern struct {
    spacing: f32,
    fine: f32,
    broad: f32,
    boost: f32,
    balance: f32,
    suppress: f32,
    mask: f32,

    pub fn init(s: develop.Settings, scale: f32) !Parameters {
        if (!(s.radius >= 0.5 and s.radius <= 3 and s.detail >= 0 and s.detail <= 100 and s.sharpen > 0 and s.sharpen <= 150)) return error.InvalidPicture;
        const a = s.sharpen / 50;
        const t = s.detail / 25;
        const m = s.masking / 100;
        const threshold = m * (0.026 + 0.079 * m * m);
        const r = s.radius * scale;
        const strength = a * scale;
        return .{
            .spacing = spacingFor(r),
            .fine = strength * (0.65 + 0.75 * @min(1, t) + 0.55 * @max(0, t - 1)) / @max(1, r),
            .broad = strength * (1.15 - 0.37 * t - 2.9 * @max(0, 1 - s.radius)),
            .boost = 0.98 * std.math.pow(f32, strength, 2.79) * std.math.pow(f32, t, 0.61) / @max(1, r),
            .balance = 0.067 + 0.32 * a,
            .suppress = 41 * a * a,
            .mask = threshold * threshold,
        };
    }
};

const Filter = struct {
    buffer: []Field,
    p: Parameters,
    saved: ?[]Field = null,
    prepare_only: bool = false,
    variable: ?*const develop.Settings = null,
    // Three taps measure the finer band, five measure its surround.
    // Sample the same binomial kernels on rows and columns.
    fn field(data: anytype, i: usize) Field {
        if (@TypeOf(data[i]) == Field) return data[i];
        return sample(data[i]);
    }

    fn tap(self: Filter, data: anytype, i: usize, stride: usize, distance: f32) Field {
        const step = self.p.spacing * @abs(distance);
        const n: usize = @intFromFloat(step);
        const last = (data.len - 1) / stride;
        const start = if (distance < 0) i -| n else @min(i + n, last);
        const a = field(data, start * stride);
        const fraction = step - @as(f32, @floatFromInt(n));
        if (fraction == 0) return a;
        const next = if (distance < 0) start -| 1 else @min(start + 1, last);
        return a + (field(data, next * stride) - a) * @as(Field, @splat(fraction));
    }

    fn blur(self: Filter, data: anytype, i: usize, stride: usize) Field {
        return combine(
            self.tap(data, i, stride, -2),
            self.tap(data, i, stride, -1),
            field(data, i * stride),
            self.tap(data, i, stride, 1),
            self.tap(data, i, stride, 2),
        );
    }

    fn horizontal(self: Filter, pic: *Picture, first: usize, end: usize) void {
        for (first..end) |y| {
            const line = pic.rows(y, y + 1);
            for (0..line.len) |x| {
                self.buffer[y * pic.width + x] = self.blur(line, x, 1);
            }
        }
    }

    fn vertical(self: Filter, pic: *Picture, first: usize, end: usize) void {
        for (first..end) |y| {
            for (pic.rows(y, y + 1), 0..) |*rgb, x| {
                const root = local.light(rgb.*);
                if (root <= 0.038 or root >= 1) continue;
                const index = y * pic.width + x;
                const mean = if (self.buffer.len == 0) self.saved.?[index] else self.blur(self.buffer[x..], y, pic.width);
                if (self.saved) |saved| if (self.buffer.len != 0) {
                    saved[index] = mean;
                    if (self.prepare_only) continue;
                };
                var p = self.p;
                if (self.variable) |settings| {
                    const value = std.math.clamp(settings.sharpen + pic.local.delta("sharpness", y * pic.width + x), 0, 150);
                    if (value == 0) continue;
                    var selected = settings.*;
                    selected.sharpen = value;
                    p = Parameters.init(selected, pic.scale()) catch unreachable;
                }
                const variance = @max(0, mean[2] - mean[1] * mean[1]);
                const square = variance * variance;
                const edge = if (p.mask > 0) square / (square + p.mask * p.mask) else 1;
                // Distinguish fine ripples from strong structure. Apply the
                // extra contrast before limiting the final excursion.
                const contrast = 1 + 0.65 * variance * (variance - 0.004) / (square + 0.000009);
                const small = root - mean[0];
                const large = mean[0] - mean[1];
                const extra = p.boost * (small - p.balance * large);
                // Limit high-frequency gain on strong edges and taper
                // the result near black and white before restoring colour.
                const change = contrast * (p.fine * small + p.broad * large +
                    extra / @sqrt(1 + p.suppress * variance + 300 * extra * extra));
                const fade = std.math.clamp(@min((root - 0.038) / 0.267, (1 - root) / 0.234), 0, 1);
                const lift = fade * fade * (3 - 2 * fade) * edge * change / @sqrt(1 + 41 * change * change);
                const gain = @max(0, 1 + lift / root);
                for (rgb) |*c| c.* *= gain * gain;
            }
        }
    }
};

pub fn apply(pic: *Picture, s: develop.Settings, scratch: std.mem.Allocator) !void {
    const variable = pic.local.has("sharpness");
    if (!variable and s.sharpen == 0 and !local.Guides.preparing(pic)) return;
    var settings = s;
    if (settings.sharpen == 0) settings.sharpen = 1;
    var filter = Filter{ .buffer = &.{}, .p = try Parameters.init(settings, pic.scale()), .variable = if (variable) &s else null, .prepare_only = !variable and s.sharpen == 0 };
    if (pic.guides) |g| {
        if (g.phase == .section) {
            g.sharpen = try g.storage.allocator().alloc(Field, pic.width * pic.height);
            filter.saved = g.sharpen;
        } else if (g.reuse.sharpen) {
            filter.saved = g.sharpen;
            return develop.parallel(pic, filter, Filter.vertical);
        }
    }
    filter.buffer = try scratch.alloc(Field, pic.width * pic.height);
    defer scratch.free(filter.buffer);
    try develop.parallel(pic, filter, Filter.horizontal);
    try develop.parallel(pic, filter, Filter.vertical);
}

test "masking rejects weak ripples but sharpens a strong edge" {
    for ([_]f32{ 0, 100 }) |mask| {
        var data: [11 * 3]f32 = @splat(0.25);
        @memset(data[6..9], 0.251);
        @memset(data[21..], 0.6);
        var pic = develop.Picture{ .pixels = &data, .width = 11, .height = 1, .full_long_edge = 11 };
        try apply(&pic, .{ .sharpen = 100, .masking = mask, .radius = 1.5 }, std.testing.allocator);
        try std.testing.expect(if (mask == 0) data[6] > 0.2515 else data[6] < 0.25101);
        try std.testing.expect(data[18] < 0.24 and data[21] > 0.61);
        try std.testing.expectEqual(data[21], data[23]);
    }
}
