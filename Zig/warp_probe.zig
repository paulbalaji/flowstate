//! Offline WarpRectilinear probe. The caller resolves the active area,
//! crop and orientation, and rejects tangential terms before calling.
const std = @import("std");
const RGBA = [4]f32;
const RGB = [3]f32;
const Camera = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const Sample = @import("sample.zig").Sample;
const wrap = @import("sample.zig").wrap;
const Radial = [3][4]f64;

/// Cut camera light off at both ends, then round ties to even. From 2^52
/// on a float has no room for a fraction, so adding that much rounds and
/// leaves the whole number in the low bits. What is not a number is 0.
pub inline fn evenMany(comptime n: usize, light: @Vector(n, f64), limit: u32) @Vector(n, u32) {
    const V = @Vector(n, f64);
    const inside = @min(@max(light, @as(V, @splat(0))), @as(V, @splat(@floatFromInt(limit))));
    return @truncate(@as(@Vector(n, u64), @bitCast(inside + @as(V, @splat(1 << 52)))));
}

pub fn even(light: f64, limit: u32) u32 {
    return evenMany(1, @splat(light), limit)[0];
}

pub fn quantize(code: f64) u16 {
    return @intCast(even(code, 65535));
}

pub inline fn storeMany(comptime n: usize, scale: Scale, light: @Vector(n, f64)) [n]Sample {
    return @bitCast(scale.closeMany(n, evenMany(n, light, scale.limit())));
}

pub fn store(scale: Scale, light: f64) Sample {
    return storeMany(1, scale, @splat(light))[0];
}

fn mix(a: f64, b: f64, t: f64) f64 {
    return (1 - t) * a + t * b;
}

// Fit to neutral sinusoid sweeps with and without a 0.999 radial scale.
// Mitchell-Netravali family with B = 0.4, C = 0.9. Unlike Keys, even the
// zero phase has nonzero neighbours. Require the full source footprint.
fn inner(t: f64) f64 {
    return (5.2 + t * t * (3 * t - 7.8)) / 6;
}

fn outer(t: f64) f64 {
    return t * t * (t / 15 - 0.9 * (1 - t));
}

fn cubic(t: f64) [4]f64 {
    return .{ outer(1 - t), inner(t), inner(1 - t), outer(t) };
}

// Rotated camera rows round up and can reach phase 32.
const phases = blk: {
    var weights: [33][4]f64 = undefined;
    for (&weights, 0..) |*row, i| row.* = cubic(@as(f64, @floatFromInt(i)) / 32);
    break :blk weights;
};

pub fn sampleCubic(scale: Scale, input: [*]const Camera, width: usize, height: usize, c: usize, i: usize, j: usize, u: f64, v: f64) ?f64 {
    return sample4x4(scale, input, width, height, c, i, j, cubic(u), cubic(v));
}

pub fn sample4x4(scale: Scale, input: [*]const Camera, width: usize, height: usize, c: usize, i: usize, j: usize, wx: [4]f64, wy: [4]f64) ?f64 {
    return sample4x4Strided(scale, input, width, height, width, c, i, j, wx, wy);
}

const Pair = @Vector(2, f64);

fn pair(value: f64) Pair {
    return @splat(value);
}

inline fn sample4x4Strided(scale: Scale, input: [*]const Camera, width: usize, height: usize, stride: usize, c: usize, i: usize, j: usize, wx: [4]f64, wy: [4]f64) ?f64 {
    if (i == 0 or i + 2 >= width or j == 0 or j + 2 >= height) return null;
    // Each pair of RGB pixels contains the two wanted samples three
    // words apart. Load that span without reading beyond the last blue.
    // Combine two rows at a time, preserving the order of both sums.
    const first = input + (j - 1) * stride + (i - 1);
    var lines: [4]f64 = undefined;
    inline for (.{ 0, 2 }) |y| {
        const a: [*]const u16 = @ptrCast(&first[y * stride][c]);
        const b: [*]const u16 = @ptrCast(&first[(y + 1) * stride][c]);
        var sum: Pair = @splat(0);
        inline for (.{ 0, 2 }) |x| {
            const start = x * 3;
            const top: @Vector(4, u16) = a[start..][0..4].*;
            const bottom: @Vector(4, u16) = b[start..][0..4].*;
            const taps = scale.many(4, @shuffle(u16, top, bottom, @Vector(4, i32){ 0, -1, 3, -4 }));
            inline for (0..2) |k| {
                const column: @Vector(2, u32) = .{ taps[2 * k], taps[2 * k + 1] };
                sum += pair(wx[x + k]) * @as(Pair, @floatFromInt(column));
            }
        }
        lines[y..][0..2].* = sum;
    }
    var value: f64 = 0;
    inline for (wy, 0..) |weight, y| value += lines[y] * weight;
    // Negative cubic lobes can overshoot either end at a hard edge.
    return std.math.clamp(value, 0, @as(f64, @floatFromInt(scale.limit())));
}

/// Inverse map upright destination pixel indices to the source. Input is a
/// full, tightly packed linear RGBAf frame (may be memory mapped). Output is
/// a separate rows × width RGBf strip starting at absolute destination row
/// top. The centre and radius are in pixels, coefficients in RGB order.
/// Coordinates exactly on the last row or column use that sample alone.
/// No extrapolation or RGB clipping. Discard output on any nonzero status:
/// 1 invalid arguments, 2 outside source, 3 nonfinite or nonopaque samples.
pub export fn sg_warp_rectilinear(
    rgba: ?[*]const RGBA,
    width: usize,
    height: usize,
    rgb_out: ?[*]RGB,
    top: usize,
    rows: usize,
    cx: f64,
    cy: f64,
    radius: f64,
    k: ?*const Radial,
) c_int {
    return warp(RGBA, .{}, rgba, width, height, width, rgb_out, 0, top, width, rows, cx, cy, radius, k, false, false);
}

/// Camera RGB16 includes active margins. Crop and centre use the same
/// upright active coordinates. Return floating codes, saturated to the sensor range.
pub export fn sg_warp_camera(
    camera: ?[*]const [3]u16,
    width: usize,
    height: usize,
    rgb_out: ?[*]RGB,
    left: usize,
    top: usize,
    columns: usize,
    rows: usize,
    cx: f64,
    cy: f64,
    radius: f64,
    k: ?*const Radial,
    bicubic: bool,
    rotated: bool,
) c_int {
    return warp(Camera, .{}, wrap(camera orelse return 1), width, height, width, rgb_out, left, top, columns, rows, cx, cy, radius, k, bicubic, rotated);
}

// A camera correction reads the full source, including its bicubic
// margins. Workers take the next strip as they finish, so one slow
// worker cannot hold up an entire band of the destination.
pub fn correct(allocator: std.mem.Allocator, pixels: []Camera, width: usize, context: anytype, comptime project: anytype, scale: Scale, comptime code: anytype) !void {
    const strip = 4;
    const Crop = struct {
        ctx: @TypeOf(context),
        dst: []Camera,
        scale: Scale,
        pitch: usize,
        next: std.atomic.Value(usize) = .init(0),

        fn rows(self: *@This(), scratch: []RGB, _: usize, _: usize) !void {
            const height = self.dst.len / self.pitch;
            while (true) {
                const y = self.next.fetchAdd(strip, .monotonic);
                if (y >= height) return;
                const n = @min(strip, height - y);
                try project(self.ctx, scratch.ptr, y, n);
                const samples: []Sample = @ptrCast(self.dst[y * self.pitch ..][0 .. n * self.pitch]);
                const light: []const f32 = @ptrCast(scratch[0 .. n * self.pitch]);
                var i: usize = 0;
                while (i + 8 <= samples.len) : (i += 8) samples[i..][0..8].* = code(8, self.scale, @as(@Vector(8, f32), light[i..][0..8].*));
                while (i < samples.len) : (i += 1) samples[i..][0..1].* = code(1, self.scale, @as(@Vector(1, f32), light[i..][0..1].*));
            }
        }
    };
    var crop = Crop{ .ctx = context, .dst = pixels, .scale = scale, .pitch = width };
    const count = (pixels.len / width + strip - 1) / strip;
    try @import("raw_blocks.zig").run(RGB, allocator, width * strip, count, &crop, Crop.rows);
}

pub const Projection = struct {
    scale: Scale,
    width: usize,
    height: usize,
    stride: usize,
    first: usize = 0,
    left: usize,
    top: usize,
    cx: f64,
    cy: f64,
    radius: f64,
    planes: Radial,
    rotated: bool = false,
    turn_left: bool = false,
};

const Rectilinear = extern struct {
    width: u32,
    height: u32,
    stride: u32,
    first: u32,
    left: u32,
    top: u32,
    cx: f32,
    cy: f32,
    inv_radius_sq: f32,
    rotated: u32,
    knee: u32,
    turn_left: u32,
    coefficients: [3][4]f32,
    weights: [33][4]f32,
};

extern fn sg_metal_lens(source: [*]const Camera, bytes: usize, target: [*]Camera, columns: usize, rows: usize, map: *const Rectilinear, map_bytes: usize, features: u32, valid: *bool) bool;

fn metalCrop(source: []const Camera, target: []Camera, columns: usize, map: Projection) !void {
    if (source.len > std.math.maxInt(i32) / 3 or !(map.radius > 0) or !std.math.isFinite(map.radius)) return error.InvalidWarp;
    var p = Rectilinear{
        .width = @intCast(map.width),
        .height = @intCast(map.height),
        .stride = @intCast(map.stride),
        .first = @intCast(map.first),
        .left = @intCast(map.left),
        .top = @intCast(map.top),
        .cx = @floatCast(map.cx),
        .cy = @floatCast(map.cy),
        .inv_radius_sq = @floatCast(1 / (map.radius * map.radius)),
        .rotated = @intFromBool(map.rotated),
        .knee = map.scale.knee,
        .turn_left = @intFromBool(map.turn_left),
        .coefficients = undefined,
        .weights = undefined,
    };
    for (map.planes, &p.coefficients) |plane, *dst| {
        if (!(plane[0] > 0)) return error.InvalidWarp;
        for (plane, dst, 0..) |v, *d, i| {
            if (!std.math.isFinite(v)) return error.InvalidWarp;
            d.* = @floatCast(if (i == 0) v - 1 else v);
        }
    }
    for (phases, &p.weights) |phase, *dst| {
        for (phase, dst) |w, *value| value.* = @floatCast(w);
    }
    var valid: bool = undefined;
    if (!sg_metal_lens(source.ptr, std.mem.sliceAsBytes(source).len, target.ptr, columns, target.len / columns, &p, @sizeOf(Rectilinear), @import("preview.zig").unbent(p.knee), &valid)) return error.Metal;
    if (!valid) return error.InvalidWarp;
}

pub fn cameraCrop(allocator: std.mem.Allocator, source: []const Camera, target: []Camera, columns: usize, map: Projection) !void {
    if (columns == 0 or target.len % columns != 0 or map.width == 0 or map.height == 0 or map.stride < map.width or
        map.width > source.len or map.first > source.len - map.width or map.height - 1 > (source.len - map.first - map.width) / map.stride or
        columns > map.width or map.left > map.width - columns or target.len / columns > map.height or map.top > map.height - target.len / columns)
        return error.InvalidDimensions;
    if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test) {
        return metalCrop(source, target, columns, map);
    }
    const Job = struct {
        src: [*]const Camera,
        cols: usize,
        p: Projection,

        fn rows(self: *const @This(), dst: [*]RGB, y: usize, n: usize) !void {
            const p = self.p;
            if (warp(Camera, p.scale, self.src, p.width, p.height, p.stride, dst, p.left, p.top + y, self.cols, n, p.cx, p.cy, p.radius, &p.planes, true, p.rotated) != 0)
                return error.InvalidWarp;
        }
    };
    const job = Job{ .src = source.ptr + map.first, .cols = columns, .p = map };
    try correct(allocator, target, columns, &job, Job.rows, map.scale, storeMany);
}

/// Copy the crop in upright order without changing a sensor code.
pub fn turnCrop(allocator: std.mem.Allocator, source: []const Camera, target: []Camera, stride: usize, left: usize, top: usize, columns: usize, rows: usize) !void {
    if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test) {
        return cameraCrop(allocator, source, target, columns, .{
            .scale = .{},
            .width = stride,
            .height = source.len / stride,
            .stride = stride,
            .left = left,
            .top = top,
            .cx = 0,
            .cy = 0,
            .radius = 1,
            .planes = @splat(.{ 1, 0, 0, 0 }),
            .turn_left = true,
        });
    }
    @import("raw_blocks.zig").rotateLeft(source[top * stride + left ..], target, stride, columns, rows);
}

/// Upright bicubic camera warp. The source starts at the active origin.
/// Stride counts camera pixels, including columns outside the active area.
pub fn warpCameraStrided(
    scale: Scale,
    camera: [*]const Camera,
    width: usize,
    height: usize,
    stride: usize,
    rgb_out: [*]RGB,
    left: usize,
    top: usize,
    columns: usize,
    rows: usize,
    cx: f64,
    cy: f64,
    radius: f64,
    k: *const Radial,
) c_int {
    return warp(Camera, scale, camera, width, height, stride, rgb_out, left, top, columns, rows, cx, cy, radius, k, true, false);
}

fn warp(
    comptime Pixel: type,
    codes: Scale,
    source: ?[*]const Pixel,
    width: usize,
    height: usize,
    stride: usize,
    rgb_out: ?[*]RGB,
    left: usize,
    top: usize,
    columns: usize,
    rows: usize,
    cx: f64,
    cy: f64,
    radius: f64,
    k: ?*const Radial,
    bicubic: bool,
    rotated: bool,
) c_int {
    const input = source orelse return 1;
    const output = rgb_out orelse return 1;
    const coeffs = k orelse return 1;
    if (columns == 0 or left >= width or columns > width - left or rows == 0 or top >= height or rows > height - top or
        width > std.math.maxInt(u32) or height > std.math.maxInt(u32) or
        stride < width or stride > std.math.maxInt(usize) / @sizeOf(RGBA) / height) return 1;
    const r2 = radius * radius;
    if (!std.math.isFinite(cx) or !std.math.isFinite(cy) or radius <= 0 or
        !std.math.isFinite(r2) or r2 == 0) return 1;
    for (coeffs) |plane| {
        if (plane[0] <= 0) return 1;
        for (plane) |v| if (!std.math.isFinite(v)) return 1;
    }

    const last_x: f64 = @floatFromInt(width - 1);
    const last_y: f64 = @floatFromInt(height - 1);
    for (top..top + rows) |y| {
        const fy: f64 = @floatFromInt(y);
        const dy = fy - cy;
        const row = output + (y - top) * columns;
        for (coeffs, 0..) |p, c| {
            // Only an identity plane skips the phase-zero neighbours.
            if (Pixel == Camera and bicubic and p[0] == 1 and p[1] == 0 and p[2] == 0 and p[3] == 0) {
                const src = input + y * stride + left;
                for (0..columns) |x| row[x][c] = @floatFromInt(codes.open(src[x][c]));
                continue;
            }
            var x: usize = 0;
            while (x < columns) : (x += 2) {
                const fx = Pair{ @floatFromInt(left + x), @floatFromInt(left + x + 1) };
                const dx = fx - pair(cx);
                const r = (dx * dx + pair(dy * dy)) / pair(r2);
                // Keep the intermediate rounding. Fusing a multiply and add
                // can move one of the two positions into the next phase.
                const scale = pair(p[0]) + r * (pair(p[1]) + r * (pair(p[2]) + r * pair(p[3])));
                const shift = scale - pair(1);
                const sx = fx + dx * shift;
                const sy = pair(fy) + pair(dy) * shift;
                inline for (0..2) |lane| {
                    if (lane == 0 or x + 1 < columns) {
                        if (!(scale[lane] > 0) or !std.math.isFinite(scale[lane])) return 1;
                        const u = sx[lane];
                        const v = sy[lane];
                        if (!(u >= 0 and u <= last_x and v >= 0 and v <= last_y)) return 2;
                        const dst = &row[x + lane][c];
                        if (Pixel == Camera and bicubic) {
                            // Scaling by a power of two is exact. The low five
                            // bits give the phase without a float round trip.
                            const px: usize = @intFromFloat(u * 32);
                            const py: usize = @intFromFloat(v * 32);
                            // Orientation 8 rounds y up, including phase 32.
                            const ty = if (rotated) @as(usize, @intFromFloat(@ceil((v - @floor(v)) * 32))) else py & 31;
                            dst.* = @floatCast(sample4x4Strided(codes, input, width, height, stride, c, px >> 5, py >> 5, phases[px & 31], phases[ty]) orelse return 2);
                        } else {
                            const i: usize = @intFromFloat(u);
                            const j: usize = @intFromFloat(v);
                            const du = u - @floor(u);
                            const dv = v - @floor(v);
                            const right = i + @as(usize, @intFromBool(du != 0));
                            const bottom = j + @as(usize, @intFromBool(dv != 0));
                            const a = input[j * stride + i];
                            const b = input[j * stride + right];
                            const d = input[bottom * stride + i];
                            const e = input[bottom * stride + right];
                            if (Pixel == RGBA and (a[3] != 1 or b[3] != 1 or d[3] != 1 or e[3] != 1)) return 3;
                            const value = if (Pixel == RGBA)
                                mix(mix(a[c], b[c], du), mix(d[c], e[c], du), dv)
                            else
                                mix(mix(@floatFromInt(codes.open(a[c])), @floatFromInt(codes.open(b[c])), du), mix(@floatFromInt(codes.open(d[c])), @floatFromInt(codes.open(e[c])), du), dv);
                            if (!std.math.isFinite(value)) return 3;
                            dst.* = @floatCast(value);
                        }
                    }
                }
            }
        }
    }
    return 0;
}

const testing = std.testing;
const identity: Radial = @splat(.{ 1, 0, 0, 0 });

test "camera phase table matches the cubic polynomial bit for bit" {
    for (phases, 0..) |weights, i| {
        const expected = cubic(@as(f64, @floatFromInt(i)) / 32);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&weights));
    }
}

test "Metal camera crop matches strided Zig sampling and rejects an out-of-bounds warp" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const allocator = std.heap.page_allocator;
    const source = try allocator.alloc([3]u16, 13 + 103 * 84);
    defer allocator.free(source);
    for (source, 0..) |*pixel, i| pixel.* = .{ @truncate(1777 * i), @truncate(71 * i), @truncate(i * i) };
    const width = 65;
    const expected = try allocator.alloc([3]u16, width * 61);
    defer allocator.free(expected);
    const actual = try allocator.alloc([3]u16, expected.len);
    defer allocator.free(actual);
    var map = Projection{
        .scale = .{},
        .width = 96,
        .height = 84,
        .stride = 103,
        .first = 13,
        .left = 14,
        .top = 11,
        .cx = 47.5,
        .cy = 42,
        .radius = 64,
        .planes = .{ .{ 1.015625, -0.03125, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 0.984375, 0.0078125, 0, 0 } },
    };
    for ([_]bool{ false, true }) |rotated| {
        map.rotated = rotated;
        try cameraCrop(allocator, wrap(source), wrap(expected), width, map);
        try metalCrop(wrap(source), wrap(actual), width, map);
        for (expected, actual) |pixel, other| {
            for (pixel, other) |a, b| try std.testing.expect(@abs(@as(i32, a) - b) <= 1);
        }
    }
    map.planes[0][0] = 3;
    try std.testing.expectError(error.InvalidWarp, cameraCrop(allocator, wrap(source), wrap(expected), width, map));
    try std.testing.expectError(error.InvalidWarp, metalCrop(wrap(source), wrap(actual), width, map));
}

test "upright and rotated camera phases match direct cubic samples" {
    var input: [6 * 6][3]u16 = undefined;
    for (&input, 0..) |*p, i| p.* = @splat(@intCast(i * i * 137 % 65536));
    const planes: Radial = .{ .{ 1.5, 0, 0, 0 }, identity[1], identity[2] };
    // Moving the centre by twice the requested fraction places (2,2)
    // at exactly (2+u,2+v). Visit boundaries and midpoints of all bins.
    for (0..64) |x| {
        const u = @as(f64, @floatFromInt(x)) / 64;
        for (0..64) |y| {
            const v = @as(f64, @floatFromInt(y)) / 64;
            for ([_]bool{ false, true }) |rotated| {
                var out: [1]RGB = undefined;
                try testing.expectEqual(0, sg_warp_camera(&input, 6, 6, &out, 2, 2, 1, 1, 2 - 2 * u, 2 - 2 * v, 4, &planes, true, rotated));
                const tx = @floor(u * 32) / 32;
                const ty = (if (rotated) @ceil(v * 32) else @floor(v * 32)) / 32;
                const expected: f32 = @floatCast(sampleCubic(.{}, wrap(&input), 6, 6, 0, 2, 2, tx, ty).?);
                try testing.expectEqual(expected, out[0][0]);
            }
        }
    }
}

test "camera warp uses active margins and rejects unsupported footprints" {
    var input: [8 * 6][3]u16 = undefined;
    for (&input, 0..) |*pixel, i| pixel.* = @splat(@intCast(i));
    var out: [5]RGB = undefined;
    var k = identity;
    k[0][0] = 1.25;
    k[2][1] = -0.5;
    const radius = @sqrt(@as(f64, 45));
    try testing.expectEqual(0, sg_warp_camera(&input, 8, 6, &out, 2, 3, 5, 1, 2, 3, radius, &k, false, false));
    try testing.expectEqual(@as(f32, 28.7), out[3][2]);
    try testing.expectEqual(@as(f32, 31), out[4][0]);
    try testing.expectEqual(@as(f32, 30), out[4][1]);
    k[0][0] = 1.3;
    try testing.expectEqual(2, sg_warp_camera(&input, 8, 6, &out, 2, 3, 5, 1, 2, 3, radius, &k, false, false));
    k[0][0] = 1.1;
    try testing.expectEqual(2, sg_warp_camera(&input, 8, 6, &out, 2, 3, 5, 1, 2, 3, radius, &k, true, false));
    try testing.expectEqual(1, sg_warp_camera(&input, 8, 6, &out, 4, 0, 5, 1, 2, 3, radius, &k, false, false));
}

test "strided camera warp skips the four extra columns and excludes them from the footprint" {
    var tight: [8 * 6][3]u16 = undefined;
    var padded: [12 * 6][3]u16 = @splat(@splat(65535));
    const active = padded[4..];
    for (&tight, 0..) |*pixel, i| {
        pixel.* = @splat(@intCast(i * i));
        active[i / 8 * 12 + i % 8] = pixel.*;
    }
    var k = identity;
    k[0][0] = 1.125;
    var expected: [6]RGB = undefined;
    var actual: [6]RGB = undefined;
    try testing.expectEqual(0, sg_warp_camera(&tight, 8, 6, &expected, 2, 2, 3, 2, 3, 2.5, 5, &k, true, false));
    try testing.expectEqual(0, warpCameraStrided(.{}, wrap(active), 8, 6, 12, &actual, 2, 2, 3, 2, 3, 2.5, 5, &k));
    try testing.expectEqual(expected, actual);
    try testing.expectEqual(2, warpCameraStrided(.{}, wrap(active), 8, 6, 12, &actual, 6, 2, 1, 1, 3, 2.5, 5, &k));
    try testing.expectEqual(1, warpCameraStrided(.{}, wrap(active), 8, 6, 7, &actual, 2, 2, 1, 1, 3, 2.5, 5, &k));
}

test "camera cubic uses neighbours even at phase zero and clips undershoot" {
    const row = [_][3]u16{ .{ 0, 48, 0 }, .{ 48, 0, 15 }, .{ 48, 0, 0 }, .{ 0, 48, 0 } };
    var input: [16][3]u16 = undefined;
    for (&input, 0..) |*pixel, i| pixel.* = row[i % 4];
    var out: [1]RGB = undefined;
    try testing.expectEqual(0, sg_warp_camera(&input, 4, 4, &out, 0, 1, 1, 1, 0, 1, 2, &identity, true, false));
    try testing.expectEqual(RGB{ 0, 48, 0 }, out[0]);
    var near = identity;
    near[2][0] = 0.999999;
    try testing.expectEqual(2, sg_warp_camera(&input, 4, 4, &out, 0, 1, 1, 1, 0, 1, 2, &near, true, false));
    try testing.expectEqual(0, sg_warp_camera(&input, 4, 4, &out, 1, 1, 1, 1, 1, 1, 2, &near, true, false));
    try testing.expectEqual(RGB{ 48, 0, 13 }, out[0]);
    const k: Radial = .{ .{ 1.5, 0, 0, 0 }, .{ 1.5, 0, 0, 0 }, .{ 1, 0, 0, 0 } };
    try testing.expectEqual(0, sg_warp_camera(&input, 4, 4, &out, 1, 1, 1, 1, 0, 1, 2, &k, true, false));
    try testing.expectEqual(RGB{ 58, 0, 15 }, out[0]);
}

test "identity preserves extended linear values at exact edges including one-column frames" {
    const input = [_]RGBA{ .{ -1, 3, 0, 1 }, .{ 2, 0.5, -0.125, 1 } };
    var out: [2]RGB = undefined;
    for (1..3) |w| {
        try testing.expectEqual(0, sg_warp_rectilinear(&input, w, 2 / w, &out, 0, 2 / w, 0.3, 0.7, 2, &identity));
        for (out, input) |actual, source| try testing.expectEqualSlices(f32, source[0..3], &actual);
    }
}

test "three plane coefficients use active radius and bilinear samples" {
    var input: [25]RGBA = undefined;
    for (&input, 0..) |*pixel, index| {
        const x: f32 = @floatFromInt(index % 5);
        const y: f32 = @floatFromInt(index / 5);
        pixel.* = .{ x + y + x * y, x - y, x + 2 * y, 1 };
    }
    const radial: Radial = .{
        .{ 0.5, 0.125, 0.25, 0.5 },
        .{ 1, 0, 0, 0 },
        .{ 0.5, 0, 0, 0 },
    };
    var out: [25]RGB = undefined;
    try testing.expectEqual(0, sg_warp_rectilinear(&input, 5, 5, &out, 0, 5, 2, 2, 4, &radial));
    // Corner r² = 1/2, red scale 11/16. Red samples at (5/8, 5/8).
    try testing.expectEqual(RGB{ 1.640625, 0, 3 }, out[0]);
    try testing.expectEqual(RGB{ 6.109375, 4, 5 }, out[4]);
    try testing.expectEqual(RGB{ 8, 0, 6 }, out[12]);
    try testing.expectEqual(RGB{ 6.109375, -4, 7 }, out[20]);
}

test "unequal strips use absolute positions and can read beyond strip boundaries" {
    var input: [35]RGBA = undefined;
    for (&input, 0..) |*pixel, i| {
        const f: f32 = @floatFromInt(i);
        pixel.* = .{ f, -f, 2 * f, 1 };
    }
    const radial: Radial = @splat(.{ 0.5, 0, 0, 0 });
    var full: [35]RGB = undefined;
    var strips: [35]RGB = undefined;
    try testing.expectEqual(0, sg_warp_rectilinear(&input, 5, 7, &full, 0, 7, 1.5, 4, 8, &radial));
    try testing.expectEqual(RGB{ 10.75, -10.75, 21.5 }, full[0]);
    for ([_]usize{ 0, 2, 6 }, [_]usize{ 2, 4, 1 }) |top, rows| {
        try testing.expectEqual(0, sg_warp_rectilinear(&input, 5, 7, strips[top * 5 ..].ptr, top, rows, 1.5, 4, 8, &radial));
    }
    try testing.expectEqualSlices(RGB, &full, &strips);
}

test "reject malformed dimensions, radial parameters and samples without clamping coordinates" {
    var input: [4]RGBA = @splat(.{ 0, 0, 0, 1 });
    var out: [4]RGB = undefined;
    const max = std.math.maxInt(usize);
    try testing.expectEqual(1, sg_warp_rectilinear(&input, max, 2, &out, 0, 2, 1, 1, 2, &identity));
    try testing.expectEqual(1, sg_warp_rectilinear(&input, 2, 2, &out, 1, max, 1, 1, 2, &identity));
    try testing.expectEqual(1, sg_warp_rectilinear(&input, 2, 2, &out, 0, 2, 1, 1, 0, &identity));
    var radial = identity;
    radial[1][2] = std.math.nan(f64);
    try testing.expectEqual(1, sg_warp_rectilinear(&input, 2, 2, &out, 0, 2, 1, 1, 2, &radial));
    radial[1][2] = 0.0001;
    try testing.expectEqual(2, sg_warp_rectilinear(&input, 2, 2, &out, 0, 2, 1, 1, 2, &radial));
    input[3][3] = 0;
    try testing.expectEqual(3, sg_warp_rectilinear(&input, 2, 2, &out, 0, 2, 1, 1, 2, &identity));
    input[3] = .{ 1, 1, std.math.inf(f32), 1 };
    try testing.expectEqual(3, sg_warp_rectilinear(&input, 2, 2, &out, 0, 2, 1, 1, 2, &identity));
}

test "high contrast stripes saturate on both camera phase grids, strided and direct warps" {
    var stripes: [16][3]u16 = undefined;
    for (&stripes, 0..) |*pixel, i| pixel.* = if (i % 4 == 1 or i % 4 == 2) .{ 65535, 0, 1234 } else .{ 0, 65535, 1234 };
    const map: Radial = @splat(.{ 1.5, 0, 0, 0 });
    var out: [1]RGB = undefined;
    for ([_]bool{ false, true }) |turned| {
        try testing.expectEqual(0, sg_warp_camera(&stripes, 4, 4, &out, 1, 1, 1, 1, 0, 1, 2, &map, true, turned));
        try testing.expectEqual(RGB{ 65535, 0, 1234 }, out[0]);
    }
    try testing.expectEqual(0, warpCameraStrided(.{}, wrap(&stripes), 4, 4, 4, &out, 1, 1, 1, 1, 0, 1, 2, &map));
    try testing.expectEqual(RGB{ 65535, 0, 1234 }, out[0]);
    try testing.expectEqual(0, sampleCubic(.{}, wrap(&stripes), 4, 4, 1, 1, 1, 0.5, 0).?);
    try testing.expectEqual(65535, sample4x4(.{}, wrap(&stripes), 4, 4, 0, 1, 1, cubic(0.5), cubic(0)).?);
    for ([_]f64{ -7573.218, std.math.nan(f64), -std.math.inf(f64), 0.5, 1.5, 65535.5, std.math.inf(f64) }, [_]u16{ 0, 0, 0, 0, 2, 65535, 65535 }) |v, expected|
        try testing.expectEqual(expected, quantize(v));
    try testing.expectEqual([4]u32{ 0, 2, 2, 262135 }, @as([4]u32, evenMany(4, .{ std.math.nan(f64), 1.5, 2.5, 3e5 }, 262135)));
}

test "camera lens profiles preserve every float through odd crops, strips and rotations" {
    // Radial fits from public Q3, ZR, R6 Mark III and a7 IV samples.
    // From fotopolis_L1000161, Nikon_ZR_FX_L, ddddavid_95A1895 and the
    // ILCE-7M4 ISO 100 14-bit compressed RAW.
    // Keep the crop corners, the final unpaired column and a short last strip.
    const profiles = [_]Radial{
        .{ .{ 0.9997102874459332, -0.054183748633154775, -0.08020577284887227, 0.043826331181022526 }, .{ 0.999265877659388, -0.05308225189021238, -0.0811073473260897, 0.043940101288855615 }, .{ 0.9991384192820073, -0.05201410323640301, -0.08128633555895337, 0.04342493455312281 } },
        .{ .{ 1.0001907566460528, 0.0002883075429148102, -0.0003094935861921369, 0.00007135074545858356 }, .{ 1, 0, 0, 0 }, .{ 1.0001121330925222, 0.0002819730798888554, -0.0004292975550400207, 0.00009897038886137787 } },
        .{ .{ 1.0000130364358832, 0.000020547475259491373, -0.000027468972629096094, 0.00003172729786938368 }, .{ 1, 0, 0, 0 }, .{ 0.9999888209064743, 0.00010084730702431639, -0.0001341910693489989, 0.000028548177281360888 } },
        .{ .{ 0.9998316084009906, -0.0005174903955676587, 0.00013985383954551872, 0.00017605145582161742 }, .{ 1, 0, 0, 0 }, .{ 1.0000975623044113, -0.0002005528140285445, 0.00033614792404019697, -0.00017175933496671003 } },
    };
    const w = 119;
    const h = 79;
    const Job = struct {
        source: [*]const [3]u16,
        stride: usize,
        output: [*]RGB,
        planes: *const Radial,
        rotated: bool,
        failed: std.atomic.Value(bool) = .init(false),

        fn rows(self: *@This(), first: usize, end: usize) void {
            const status = warp(Camera, .{}, wrap(self.source), w + 6, h + 6, self.stride, self.output + first * w, 3, first + 3, w, end - first, 62.5, 42.5, 76, self.planes, true, self.rotated);
            if (status != 0) self.failed.store(true, .monotonic);
        }
    };
    var input: [(w + 10) * (h + 6)][3]u16 = undefined;
    for (&input, 0..) |*p, i| p.* = .{ @truncate(1777 * i), @truncate(71 * i), @truncate(i * i) };
    var pixels: [w * h]RGB = undefined;
    var upright: [w * h]RGB = undefined;
    const expected = [_]u64{ 0xf3693eacc5b6c228, 0xadb5b56aba256084, 0x6fcb95d8be9e88b9, 0x8ebbc968f1bb8ebc };
    for (&profiles, 0..) |*planes, index| {
        for ([_]usize{ 1, 3, 5 }) |workers| {
            var hash = std.hash.Wyhash.init(0);
            for ([_]bool{ false, true }) |rotated| {
                @memset(&pixels, @splat(-1));
                var job = Job{ .source = &input, .stride = if (index == 2) w + 10 else w + 6, .output = &pixels, .planes = planes, .rotated = rotated };
                @import("develop.zig").strips(&job, h, workers, Job.rows);
                try testing.expect(!job.failed.load(.monotonic));
                // The app turns the corrected sensor plane after filtering.
                // The stored digest covers the four unmirrored turns, in this order.
                for ([_]@import("raw_rotation.zig").Rotation{ .none, .right, .half, .left }) |rotation| {
                    rotation.turn(RGB, &pixels, &upright, w);
                    hash.update(std.mem.sliceAsBytes(&upright));
                }
            }
            try testing.expectEqual(expected[index], hash.final());
        }
    }
}
