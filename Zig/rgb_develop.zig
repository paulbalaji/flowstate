//! Finished RGB pictures through the same Develop stages as RAW files.
const std = @import("std");
const stages = @import("develop.zig");
const raw = @import("raw_develop.zig");
const wb = @import("dcp_neutral.zig");
const Pixel = [4]u16;
const allocator = std.heap.page_allocator;

// Keep in sync with include/grain.h.
pub const Settings = extern struct {
    exposure_ev: f64 = 0,
    temperature: f64 = 6500,
    tint: f64 = 0,
    develop: ?*const stages.Settings = null,
};

pub export fn sg_rgb_look(source: ?[*]const Pixel, w: usize, h: usize, full_long_edge: usize, options: ?*const Settings, out: ?[*]Pixel, out_w: usize, out_h: usize) c_int {
    if (source == null or options == null or out == null) return 1;
    const area = std.math.mul(usize, w, h) catch return 2;
    if (area == 0 or full_long_edge < @max(w, h)) return 2;
    const edits = options.?.*;
    const develop = if (edits.develop) |d| d.* else stages.Settings{};
    if (!(@abs(edits.exposure_ev) <= 5) or !(edits.temperature >= 2000)) return 8;
    var width: usize = 0;
    var height: usize = 0;
    if (stages.sg_develop_size(w, h, &develop, &width, &height) != 0) return 8;
    if (width != out_w or height != out_h) return 2;
    const input = source.?[0..area];
    const output = out.?[0 .. width * height];
    const light = lighting(edits) catch return 8;
    if (light == null and std.meta.eql(develop, stages.Settings{})) {
        @memcpy(output, input);
        return 0;
    }
    const pixels = allocator.alloc(f32, area * 3) catch return 5;
    defer allocator.free(pixels);
    var picture = stages.Picture{ .pixels = pixels, .width = w, .height = h, .full_long_edge = full_long_edge };
    const job = Source{ .pixels = input, .light = light };
    stages.parallel(&picture, &job, Source.rows) catch return 7;
    stages.apply(&picture, develop, allocator) catch return 7;
    stages.parallel(&picture, output, raw.encodeRows) catch return 7;
    return 0;
}

const to_xyz = [9]f64{
    0.797666111, 0.135192313, 0.031341576,
    0.288037048, 0.711877319, 0.000085633,
    0,           0,           0.8249,
};

// Exposure and white balance as one matrix, or null when neither moved. The
// picture is already balanced, so 6500 K and 0 mean as it is. Scaling the
// Bradford cones moves the chosen white to that point.
fn lighting(edits: Settings) !?[3]@Vector(3, f32) {
    const gain = @exp2(edits.exposure_ev);
    if (gain == 1 and edits.temperature == 6500 and edits.tint == 0) return null;
    const from = try wb.sliderCones(edits.temperature, edits.tint);
    const to = try wb.sliderCones(6500, 0);
    var columns: [3]@Vector(3, f32) = undefined;
    for (&columns, 0..) |*column, i| {
        var unit = [3]f64{ 0, 0, 0 };
        unit[i] = 1;
        var cone = wb.multiply(wb.bradford_matrix, wb.multiply(to_xyz, unit));
        for (&cone, from, to) |*c, a, b| c.* *= gain * b / a;
        const rgb = try wb.solveLinear(to_xyz, try wb.solveLinear(wb.bradford_matrix, cone));
        column.* = .{ @floatCast(rgb[0]), @floatCast(rgb[1]), @floatCast(rgb[2]) };
    }
    return columns;
}

const Source = struct {
    pixels: []const Pixel,
    light: ?[3]@Vector(3, f32),

    fn rows(self: *const Source, picture: *stages.Picture, first: usize, end: usize) void {
        raw.decodeRows(self.pixels, picture, first, end);
        const light = self.light orelse return;
        for (picture.rows(first, end)) |*rgb| {
            var sum: @Vector(3, f32) = @splat(0);
            for (light, rgb.*) |column, v| sum += column * @as(@Vector(3, f32), @splat(v));
            rgb.* = sum;
        }
    }
};

test "RGB pictures keep every code without edits, and exposure scales light before the stages" {
    const source = [_]Pixel{ .{ 1, 20000, 65535, 65535 }, .{ 9000, 9000, 9000, 65535 } };
    var out: [2]Pixel = undefined;
    try std.testing.expectEqual(0, sg_rgb_look(&source, 2, 1, 2, &.{}, &out, 2, 1));
    try std.testing.expectEqual(source, out);
    // The matrix must give grey back as grey. Two stops of exposure, then a crop to the right pixel.
    var settings = stages.Settings{ .crop = .{ 0.5, 0, 1, 1 } };
    var one: [1]Pixel = undefined;
    try std.testing.expectEqual(2, sg_rgb_look(&source, 2, 1, 2, &.{ .develop = &settings }, &out, 2, 1));
    try std.testing.expectEqual(0, sg_rgb_look(&source, 2, 1, 2, &.{ .exposure_ev = 2, .develop = &settings }, &one, 1, 1));
    try std.testing.expectApproxEqAbs(9000 * std.math.pow(f64, 4, 256.0 / 461.0), @as(f64, @floatFromInt(one[0][0])), 1);
    try std.testing.expectEqual(8, sg_rgb_look(&source, 2, 1, 2, &.{ .exposure_ev = 5.1 }, &out, 2, 1));
}

test "RGB white balance warms with Temp, turns magenta with Tint and holds at the ends" {
    const grey = [_]Pixel{.{ 20000, 20000, 20000, 65535 }};
    var out: [1]Pixel = undefined;
    try std.testing.expectEqual(0, sg_rgb_look(&grey, 1, 1, 1, &.{ .temperature = 9000 }, &out, 1, 1));
    try std.testing.expect(out[0][0] > out[0][1] and out[0][1] > out[0][2]);
    try std.testing.expectEqual(0, sg_rgb_look(&grey, 1, 1, 1, &.{ .tint = 60 }, &out, 1, 1));
    try std.testing.expect(out[0][0] > out[0][1] and out[0][2] > out[0][1]);
    for ([_]f64{ 2000, 50000 }) |kelvin| for ([_]f64{ -150, 150 }) |tint| {
        try std.testing.expectEqual(0, sg_rgb_look(&grey, 1, 1, 1, &.{ .temperature = kelvin, .tint = tint }, &out, 1, 1));
    };
    try std.testing.expectEqual(8, sg_rgb_look(&grey, 1, 1, 1, &.{ .temperature = 1900 }, &out, 1, 1));
}
