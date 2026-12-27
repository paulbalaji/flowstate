//! Separable moving means for Develop. Each worker starts its own vertical
//! window from immutable rows. No seams or dependencies between strips.
const std = @import("std");
const develop = @import("develop.zig");
const Picture = develop.Picture;

pub const Guides = @import("guides.zig").Guides;
pub const RGB = @Vector(3, f32);

pub fn luminance(rgb: RGB) f32 {
    return @reduce(.Add, rgb * RGB{ 0.28804, 0.71187, 0.00009 });
}

pub fn light(rgb: RGB) f32 {
    return @sqrt(@max(0, luminance(rgb)));
}

pub fn moments(rgb: RGB) @Vector(2, f32) {
    const y = @max(0, luminance(rgb));
    return .{ @sqrt(y), y };
}

// Keep the vertical sums starting on exactly the same worker boundaries.
// A rolling plane retains the two overlapping radii of unedited samples.
fn bands(width: usize, height: usize) usize {
    return if (width * height > 8 * 1024 * 1024 and develop.stripCount(width, height) % 12 == 0) 12 else 1;
}

pub fn windowRows(width: usize, height: usize, radius: usize) usize {
    const count = bands(width, height);
    return @min(height, (height + count - 1) / count + 2 * radius);
}

// The guide is always measured on the whole input, including pixels
// outside the mask. Only the final adjustment sees the local controls.
pub inline fn adjust(op: anytype, pic: *const Picture, i: usize, rgb: RGB, mean: anytype) RGB {
    if (comptime @hasDecl(@TypeOf(op), "at")) {
        const selected = op.at(pic, i) orelse return rgb;
        return selected.adjust(rgb, mean);
    }
    return op.adjust(rgb, mean);
}

pub fn window(pic: *Picture, scratch: std.mem.Allocator, native_radius: f32, op: anytype) !void {
    const Op = @TypeOf(op);
    const Field = @TypeOf(Op.measure(@as(RGB, @splat(0))));
    const Sum = @Vector(@typeInfo(Field).vector.len, f64);
    const Pass = struct {
        horizontal: []Field,
        rows: usize,
        begin: usize = 0,
        limit: usize = 0,
        saved: ?[]Field = null,
        r: usize,
        trim: Sum,
        factor: Sum,
        filter: Op,

        fn replay(self: @This(), picture: *Picture, first: usize, end: usize) void {
            const start = first * picture.width;
            for (picture.rows(first, end), self.saved.?[start .. end * picture.width], start..) |*rgb, mean, i|
                rgb.* = adjust(self.filter, picture, i, rgb.*, mean);
        }

        fn sample(pixels: []const f32, x: usize) Sum {
            return @floatCast(Op.measure(pixels[x * 3 ..][0..3].*));
        }

        fn across(self: @This(), picture: *Picture, first: usize, end: usize) void {
            const w = picture.width;
            const r = self.r;
            const start = if (self.begin == 0) first else @max(first, self.begin + r);
            const stop = @min(end, self.limit + r);
            if (start >= stop) return;
            for (start..stop) |y| {
                const src = picture.pixels[3 * w * y ..][0 .. 3 * w];
                const dst = self.horizontal[w * (y % self.rows) ..][0..w];
                var sum = sample(src, 0) * @as(Sum, @splat(@floatFromInt(r)));
                for (0..r) |i| sum += sample(src, @min(i, w - 1));
                for (dst, 0..) |*p, x| {
                    const incoming = sample(src, @min(w - 1, x + r));
                    const outgoing = sample(src, x -| r);
                    sum += incoming;
                    p.* = @floatCast((sum - self.trim * (incoming + outgoing)) * self.factor);
                    sum -= outgoing;
                }
            }
        }

        fn down(self: @This(), picture: *Picture, first: usize, end: usize) void {
            const w = picture.width;
            if (first < self.begin or first >= self.limit) return;
            const h = picture.height;
            const r = self.r;
            var sums: [128]Sum = undefined;
            var left: usize = 0;
            while (left < w) : (left += sums.len) {
                const strip = sums[0..@min(sums.len, w - left)];
                @memset(strip, @splat(0));
                for (0..2 * r) |i| {
                    const row = @min(h - 1, (first + i) -| r) % self.rows * w + left;
                    for (strip, 0..) |*s, x| s.* += @as(Sum, @floatCast(self.horizontal[row + x]));
                }
                for (first..end) |y| {
                    const add = @min(h - 1, y + r) % self.rows * w + left;
                    const sub = (y -| r) % self.rows * w + left;
                    for (strip, 0..) |*s, x| {
                        const incoming: Sum = @floatCast(self.horizontal[add + x]);
                        const outgoing: Sum = @floatCast(self.horizontal[sub + x]);
                        s.* += incoming;
                        const mean: Field = @floatCast((s.* - self.trim * (incoming + outgoing)) * self.factor);
                        const i = y * w + left + x;
                        s.* -= outgoing;
                        if (self.saved) |saved| {
                            saved[i] = mean;
                            if (comptime @hasDecl(Op, "guide_name")) if (self.filter.amount == 0 and picture.local.layers.len == 0) continue;
                        }
                        const rgb = picture.pixels[i * 3 ..][0..3];
                        rgb.* = adjust(self.filter, picture, i, rgb.*, mean);
                    }
                }
            }
        }
    };
    // Partial outer taps let subpixel preview radii taper continuously.
    if (!(native_radius > 0 and native_radius <= 2048)) return error.InvalidPicture;
    const r: f64 = native_radius * pic.scale();
    var pass = Pass{ .horizontal = undefined, .rows = undefined, .r = @intFromFloat(@ceil(r)), .trim = @splat(@ceil(r) - r), .factor = @splat(1 / (2 * r + 1)), .filter = op };
    if (comptime @hasDecl(Op, "guide_name")) {
        if (pic.guides) |g| {
            const saved = &@field(g, Op.guide_name);
            if (g.phase == .section) {
                saved.* = try g.storage.allocator().alloc(Field, pic.width * pic.height);
                pass.saved = saved.*;
            } else if (g.phase == .drag and @field(g.reuse, Op.guide_name)) {
                pass.saved = saved.*;
                return develop.parallel(pic, pass, Pass.replay);
            }
        }
    }
    pass.rows = windowRows(pic.width, pic.height, pass.r);
    pass.horizontal = try scratch.alloc(Field, pic.width * pass.rows);
    defer scratch.free(pass.horizontal);
    const count = bands(pic.width, pic.height);
    for (0..count) |i| {
        pass.begin = pass.limit;
        pass.limit = (i + 1) * pic.height / count;
        try develop.parallel(pic, pass, Pass.across);
        try develop.parallel(pic, pass, Pass.down);
    }
}

// Change lightness and chroma independently. The chroma gain compensates
// for converting the new lightness back from square root to linear.
pub fn relight(rgb: RGB, y: f32, delta: f32, saturation: f32) RGB {
    if (y <= 0) return rgb;
    const target = @max(0, y + delta);
    if (y < 0.01) {
        // Fade the correction with smoothstep in linear Y. Factor out the
        // division by root Y so opposing channels stay finite at black.
        const t = y * 100;
        const u = t * t;
        const slope = t * u * (3 - 2 * u);
        const weight = slope * t;
        const chroma = rgb - @as(RGB, @splat(y * y));
        return rgb + chroma * @as(RGB, @splat(saturation * target * 100 * slope - weight)) +
            @as(RGB, @splat(weight * (target * target - y * y)));
    }
    const gain: RGB = @splat(saturation * target / y);
    return (rgb - @as(RGB, @splat(y * y))) * gain + @as(RGB, @splat(target * target));
}

test "opposing channels stay continuous through black and the relighting transition" {
    const rgb = RGB{ 0.71187, -0.28804, 0 };
    for ([_]f32{ -0.2, 0.2 }) |delta| {
        const limit = relight(rgb, 0.01, delta, 1);
        inline for (0..3) |i| {
            try std.testing.expectApproxEqAbs(rgb[i], relight(rgb, 1e-7, delta, 1)[i], 1e-6);
            try std.testing.expectApproxEqAbs(limit[i], relight(rgb, 0.009999999, delta, 1)[i], 1e-5);
        }
    }
}
