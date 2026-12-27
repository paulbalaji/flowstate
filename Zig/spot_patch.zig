//! Rasterise only the bounds of the stroke, plus a one-pixel collar for
//! matching and interpolation. Pixel centres are half a pixel from the edge.
const std = @import("std");
const r = @import("spot_record.zig");
const map = @import("edit_coordinates.zig");
const V = map.V;
const Allocator = std.mem.Allocator;
pub const RGB = @Vector(3, f32);
pub const Image = struct {
    pixels: []const [3]f32,
    width: usize,
    height: usize,
    pub fn size(self: Image) V {
        return .{ @floatFromInt(self.width), @floatFromInt(self.height) };
    }
};

pub const Box = extern struct {
    x: usize,
    y: usize,
    width: usize,
    height: usize,

    // Where the donor's samples lie, held at the edges of the photo.
    pub fn moved(self: Box, shift: V, image: Image) Box {
        const last = image.size() - splat(1);
        const a = @min(last, @max(splat(0), offset(self.x, self.y) + shift));
        const b = @min(last, @max(splat(0), offset(self.x + self.width - 1, self.y + self.height - 1) + shift));
        return .{ .x = @intFromFloat(a[0]), .y = @intFromFloat(a[1]), .width = @intFromFloat(b[0] - a[0] + 1), .height = @intFromFloat(b[1] - a[1] + 1) };
    }

    pub fn meets(a: Box, b: Box) bool {
        return a.x < b.x + b.width and b.x < a.x + a.width and a.y < b.y + b.height and b.y < a.y + a.height;
    }

    fn bounds(lo: V, hi: V, image: Image) Box {
        const left = @floor(@min(image.size(), @max(V{ 0, 0 }, lo)));
        const right = @ceil(@min(image.size(), @max(V{ 0, 0 }, hi)));
        return .{ .x = @intFromFloat(left[0]), .y = @intFromFloat(left[1]), .width = @intFromFloat(right[0] - left[0]), .height = @intFromFloat(right[1] - left[1]) };
    }
};

fn dot(a: V, b: V) f64 {
    return @reduce(.Add, a * b);
}
fn splat(x: f64) V {
    return @splat(x);
}
fn offset(x: usize, y: usize) V {
    return .{ @floatFromInt(x), @floatFromInt(y) };
}

const Brush = struct {
    spot: r.Spot,
    orientation: u8,
    image: Image,
    radius: f64,

    fn position(b: Brush, relative: V) V {
        return map.upright(@as(V, b.spot.target) + relative, b.orientation) * b.image.size();
    }

    fn segment(b: Brush, patch: Patch, start: V, end: V, r0: f64, r1: f64, erase: bool) void {
        const radius = splat(@max(r0, r1));
        const box = Box.bounds(@min(start, end) - radius, @max(start, end) + radius, b.image);
        const ab = end - start;
        const inv = 1 / @max(1e-20, dot(ab, ab));
        for (box.y..box.y + box.height) |y| {
            for (box.x..box.x + box.width) |x| {
                const ap = offset(x, y) + splat(0.5) - start;
                const t = std.math.clamp(dot(ap, ab) * inv, 0, 1);
                const delta = ap - ab * splat(t);
                const distance = dot(delta, delta);
                const rad = std.math.lerp(r0, r1, t);
                if (distance >= rad * rad) continue;
                const f = @min(1, (1 - @sqrt(distance) / rad) / @max(1e-7, b.spot.feather));
                const weight: f32 = @floatCast(f * f * (3 - 2 * f));
                const alpha = &patch.alpha[(y - patch.box.y) * patch.box.width + x - patch.box.x];
                alpha.* = if (erase) @min(alpha.*, 1 - weight) else @max(alpha.*, weight);
            }
        }
    }
};

pub const Patch = struct {
    box: Box,
    alpha: []f32,

    // Eligibility is a property of the original, independent of the
    // rendering grid and its interpolation collar.
    fn bounds(b: Brush, paths: []const r.Path) [2]V {
        const centre = b.position(.{ 0, 0 });
        var lo = centre - splat(b.radius);
        var hi = centre + splat(b.radius);
        for (paths) |path| {
            const radius = splat(b.radius * path.stroke.scale);
            for (path.stroke.points) |p| {
                const pos = b.position(p);
                lo = @min(lo, pos - radius);
                hi = @max(hi, pos + radius);
            }
        }
        return .{ lo, hi };
    }

    pub fn validate(image: Image, set: *const r.Set, index_in_set: usize, check_source: bool) !void {
        const spot = set.record.spots[index_in_set];
        const paths = set.paths[index_in_set];
        const orientation = set.record.orientation;
        const full = if (set.record.original) |size| Image{ .width = size[0], .height = size[1], .pixels = &.{} } else image;
        const native = Brush{ .spot = spot, .orientation = orientation, .image = full, .radius = 0.5 * spot.size * @reduce(.Max, full.size()) };
        const start, const end = bounds(native, paths);
        if (@reduce(.Mul, end - start) > @reduce(.Mul, full.size()) * (0.01 + std.math.floatEps(f64))) return error.SpotTooLarge;
        if (check_source and spot.opacity > 0) {
            const source = spot.source orelse return error.NoSource;
            const delta = (map.upright(source, orientation) - map.upright(spot.target, orientation)) * full.size();
            if (@reduce(.Or, @max(start, splat(0)) + delta < splat(-1e-7)) or
                @reduce(.Or, @min(end, full.size()) + delta > full.size() + splat(1e-7))) return error.NoSource;
        }
    }

    fn brush(image: Image, set: *const r.Set, index_in_set: usize) Brush {
        const spot = set.record.spots[index_in_set];
        return .{ .spot = spot, .orientation = set.record.orientation, .image = image, .radius = 0.5 * spot.size * @reduce(.Max, image.size()) };
    }

    // Everything a repair reads or writes: its own box and the donor's.
    pub fn reach(image: Image, set: *const r.Set, index_in_set: usize) ![2]Box {
        const spot = set.record.spots[index_in_set];
        try validate(image, set, index_in_set, true);
        const lo, const hi = bounds(brush(image, set, index_in_set), set.paths[index_in_set]);
        const box = Box.bounds(lo - splat(1), hi + splat(1), image);
        return .{ box, if (spot.source == null) box else box.moved(donor(image, spot, set.record.orientation), image) };
    }

    pub fn init(a: Allocator, image: Image, set: *const r.Set, index_in_set: usize, check_source: bool) !Patch {
        const paths = set.paths[index_in_set];
        try validate(image, set, index_in_set, check_source);
        const b = brush(image, set, index_in_set);
        const centre = b.position(.{ 0, 0 });
        const lo, const hi = bounds(b, paths);
        const box = Box.bounds(lo - splat(1), hi + splat(1), image);
        const patch = Patch{ .box = box, .alpha = try a.alloc(f32, box.width * box.height) };
        @memset(patch.alpha, 0);
        if (paths.len == 0) b.segment(patch, centre, centre, b.radius, b.radius, false);
        for (paths) |path| {
            const stroke = path.stroke;
            const radius = b.radius * stroke.scale;
            var prev = b.position(stroke.points[0]);
            var prev_radius = radius * (if (stroke.pressure.len == 0) 1 else stroke.pressure[0]);
            for (stroke.points, 0..) |p, i| {
                const pos = b.position(p);
                const rad = radius * (if (stroke.pressure.len == 0) 1 else stroke.pressure[i]);
                b.segment(patch, prev, pos, prev_radius, rad, stroke.erase);
                prev = pos;
                prev_radius = rad;
            }
        }
        return patch;
    }

    pub fn collar(self: Patch, i: usize) bool {
        const w = self.box.width;
        const m = self.alpha;
        return m[i] == 0 and ((i % w > 0 and m[i - 1] > 0) or (i % w + 1 < w and m[i + 1] > 0) or
            (i >= w and m[i - w] > 0) or (i + w < m.len and m[i + w] > 0));
    }

    pub fn index(self: Patch, i: usize, stride: usize) usize {
        return (self.box.y + i / self.box.width) * stride + self.box.x + i % self.box.width;
    }

    pub fn donor(image: Image, spot: r.Spot, orientation: u8) V {
        return @round((map.upright(spot.source.?, orientation) - map.upright(spot.target, orientation)) * image.size());
    }

    pub fn sample(self: Patch, i: usize, image: Image, shift: V) usize {
        const p = offset(self.box.x + i % self.box.width, self.box.y + i / self.box.width);
        const src = @min(image.size() - splat(1), @max(splat(0), p + shift));
        return @as(usize, @intFromFloat(src[1])) * image.width + @as(usize, @intFromFloat(src[0]));
    }
};

pub fn shifted(i: usize, delta: isize) usize {
    return @intCast(@as(isize, @intCast(i)) + delta);
}

// Estimate the common surface without letting a short intersection (such
// as the end of a cable) set the colour or contrast of the entire rim.
pub const Rim = struct {
    centre: RGB,
    limit: f32,

    fn distance(a: RGB, b: RGB) f32 {
        return @reduce(.Add, (a - b) * (a - b)) / 3;
    }

    fn median(values: []f32) f32 {
        std.mem.sort(f32, values, {}, std.sort.asc(f32));
        return (values[values.len / 2] + values[(values.len - 1) / 2]) * 0.5;
    }

    pub fn init(a: Allocator, samples: []const RGB) !Rim {
        const values = try a.alloc(f32, samples.len);
        var centre: RGB = undefined;
        inline for (0..3) |c| {
            for (samples, values) |v, *f| f.* = v[c];
            centre[c] = median(values);
        }
        for (samples, values) |v, *f| f.* = distance(v, centre);
        // Four median deviations, with a floor for noise in flat areas.
        return .{ .centre = centre, .limit = 0.0004 + 16 * median(values) };
    }

    pub fn weight(self: Rim, value: RGB) f32 {
        const t = distance(value, self.centre) / self.limit;
        return std.math.clamp(2 - 2 * t, 0, 1);
    }
};
