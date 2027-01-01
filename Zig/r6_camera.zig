//! Upright ISO 100 EOS R6 Mark III camera RGB from the lossless DNG probe.
const std = @import("std");
const warp = @import("warp_probe.zig");
const sdr = @import("sdr_profile.zig");
const Camera = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;

pub const width = 6960;
pub const height = 4640;
/// Input and output must be disjoint. Return the black estimate before filtering.
pub fn prepare(allocator: std.mem.Allocator, camera: []const Camera, pixels: []Camera, scale: Scale, planes: [3][4]f64, radius: f64, neutral: [3]f64) !f64 {
    return prepareCrop(allocator, camera, pixels, scale, width, height, planes, radius, neutral);
}

fn prepareCrop(allocator: std.mem.Allocator, camera: []const Camera, pixels: []Camera, scale: Scale, comptime w: usize, comptime h: usize, planes: [3][4]f64, radius: f64, neutral: [3]f64) !f64 {
    try warpCrop(allocator, camera, pixels, scale, w, h, 0, planes, radius);
    return sdr.estimateBlack(allocator, pixels, scale, w, neutral);
}

// The second, common-plane warp needs two actual neighbours beyond each crop edge.
pub fn correct(allocator: std.mem.Allocator, camera: []const Camera, pixels: []Camera, planes: [3][4]f64, radius: f64, lens: @import("r6_lens.zig").Lens) !void {
    if (pixels.len != width * height) return error.InvalidDimensions;
    const padded = try allocator.alloc(Camera, (width + 4) * (height + 4));
    defer allocator.free(padded);
    try warpCrop(allocator, camera, padded, .{}, width, height, 2, planes, radius);
    const r = std.math.hypot(@as(f64, width / 2), height / 2);
    if (@import("sony_ca.zig").sg_lens_profile(bare(padded.ptr), width, height, bare(pixels.ptr), 0, height, width / 2, height / 2, r, &lens.radial, null, &lens.points, lens.count) != 0)
        return error.InvalidWarp;
}

fn warpCrop(allocator: std.mem.Allocator, camera: []const Camera, pixels: []Camera, scale: Scale, comptime w: usize, comptime h: usize, comptime margin: usize, planes: [3][4]f64, radius: f64) !void {
    const map = projection(w, h, margin, planes, radius, scale);
    const cols = w + 2 * margin;
    const rows = h + 2 * margin;
    if (pixels.len != cols * rows or camera.len != map.stride * (map.height + 2)) return error.InvalidDimensions;
    try warp.cameraCrop(allocator, camera, pixels, cols, map);
}

pub fn projection(comptime w: usize, comptime h: usize, comptime margin: usize, planes: [3][4]f64, radius: f64, scale: Scale) warp.Projection {
    // The crop has 10 active pixels above and left, 12 below and right.
    // DHT/DCB used another four columns and two rows outside ActiveArea.
    const origin = 10;
    const aw = w + origin + 12;
    const ah = h + origin + 12;
    const stride = aw + 4;
    // Limit the cubic footprint to ActiveArea while retaining the original stride.
    return .{
        .scale = scale,
        .width = aw,
        .height = ah,
        .stride = stride,
        .first = 2 * stride + 4,
        .left = origin - margin,
        .top = origin - margin,
        .cx = origin + w / 2,
        .cy = origin + h / 2,
        .radius = radius,
        .planes = planes,
    };
}

const identity: [3][4]f64 = @splat(.{ 1, 0, 0, 0 });

test "R6 black samples start at (8,8) in the cropped camera frame" {
    const alloc = std.testing.allocator;
    const stride = 52;
    var input: [stride * 34][3]u16 = @splat(.{ 500, 500, 500 });
    input[12 * stride + 14] = .{ 1, 2, 3 };
    input[(12 + 8) * stride + 14 + 8][0] = 100;
    var pixels: [26 * 10][3]u16 = undefined;
    const black = try prepareCrop(alloc, wrap(&input), wrap(&pixels), .{}, 26, 10, identity, 32, .{ 1, 2, 2 });
    try std.testing.expectEqual([3]u16{ 1, 2, 3 }, pixels[0]);
    // Two samples with white-balanced minima of 200 and 500 codes.
    try std.testing.expectApproxEqAbs(300 * (0.01 - 0.0005) / 65535.0, black, 1e-16);
    try std.testing.expectError(error.InvalidDimensions, prepare(alloc, wrap(&input), wrap(&pixels), .{}, identity, 32, .{ 1, 2, 2 }));
}

test "R6 cubic rounds ties to even and clamps overshoot before camera filtering" {
    const alloc = std.testing.allocator;
    var input: [30 * 28][3]u16 = @splat(.{ 0, 0, 0 });
    for (0..28) |y| {
        const row = input[y * 30 ..][0..30];
        row[14] = .{ 24, 0, 72 };
        row[15][1] = 103;
        row[17][0] = 65535;
        row[18][0] = 65535;
        row[19][2] = 65535;
    }
    var planes = identity;
    planes[0][0] = 1.5;
    planes[2][0] = 1.5;
    var pixels: [4 * 4][3]u16 = undefined;
    _ = try prepareCrop(alloc, wrap(&input), wrap(&pixels), .{}, 4, 4, planes, 20, @splat(1));
    // At half phase, 24 and 72 contribute 14.5 and 43.5 respectively.
    try std.testing.expectEqual([3]u16{ 14, 103, 44 }, pixels[1]);
    try std.testing.expectEqual([3]u16{ 65535, 0, 0 }, pixels[3]);
    planes[0][0] = 6;
    try std.testing.expectError(error.InvalidWarp, prepareCrop(alloc, wrap(&input), wrap(&pixels), .{}, 4, 4, planes, 20, @splat(1)));
}

test "R6 common warp reads real margins without moving the optical centre" {
    const stride = 52;
    var input: [stride * 34][3]u16 = undefined;
    for (&input, 0..) |*p, i| p.* = @splat(@intCast(i));
    var crop: [26 * 10][3]u16 = undefined;
    var padded: [30 * 14][3]u16 = undefined;
    var planes = identity;
    planes[0][0] = 1.05;
    planes[2][1] = -0.01;
    try warpCrop(std.testing.allocator, wrap(&input), wrap(&crop), .{}, 26, 10, 0, planes, 32);
    try warpCrop(std.testing.allocator, wrap(&input), wrap(&padded), .{}, 26, 10, 2, planes, 32);
    for (0..10) |row| {
        try std.testing.expectEqualSlices([3]u16, crop[26 * row ..][0..26], padded[30 * (row + 2) + 2 ..][0..26]);
    }
    try std.testing.expectEqual(input[10 * stride + 12][1], padded[0][1]);
    try std.testing.expectEqual(input[23 * stride + 41][1], padded[padded.len - 1][1]);
}
