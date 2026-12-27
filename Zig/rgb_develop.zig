//! Finished RGB pictures through the same Develop stages as RAW files.
const std = @import("std");
const stages = @import("develop.zig");
const sdr = @import("sdr_profile.zig");
const wb = @import("dcp_neutral.zig");
const Pixel = [4]u16;
const allocator = std.heap.page_allocator;

// Keep in sync with include/grain.h.
pub const Settings = extern struct {
    exposure_ev: f64 = 0,
    temperature: f64 = 6500,
    tint: f64 = 0,
    profile: ?*const stages.Settings = null,
    develop: ?*const stages.Settings = null,
    cancelled: ?*const fn () callconv(.c) bool = null,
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
    if (light == null and edits.profile == null and std.meta.eql(develop, stages.Settings{})) {
        @memcpy(output, input);
        return 0;
    }
    const pixels = allocator.alloc(f32, area * 3) catch return 5;
    defer allocator.free(pixels);
    var picture = stages.Picture{ .pixels = pixels, .width = w, .height = h, .full_long_edge = full_long_edge, .cancelled = edits.cancelled };
    const job = Source{ .pixels = input, .light = light };
    stages.parallel(&picture, &job, Source.rows) catch return 7;
    render(&picture, input, output, edits.profile, develop) catch |err| return switch (err) {
        error.Cancelled => 9,
        error.OutOfMemory => 5,
        else => 7,
    };
    return 0;
}

fn render(picture: *stages.Picture, input: []const Pixel, output: []Pixel, profile: ?*const stages.Settings, develop: stages.Settings) !void {
    // The profile is a step of its own, so the sliders keep their whole range.
    if (profile) |p| try stages.apply(picture, p.*, allocator);
    for (input) |pixel| {
        if (pixel[3] != 65535) break;
    } else {
        try stages.apply(picture, develop, allocator);
        return stages.parallel(picture, output, encodeRows);
    }

    // Colour and detail work on unmultiplied pixels. Geometry blends
    // neighbours, so give it premultiplied ones and move the alpha the same
    // way. Vignette and grain follow the crop.
    var before = develop;
    inline for (geometry_fields ++ .{ "vignette", "grain" }) |name| @field(before, name) = @field(stages.Settings{}, name);
    try stages.apply(picture, before, allocator);
    const values = try allocator.alloc(f32, picture.pixels.len);
    defer allocator.free(values);
    var alpha = picture.*;
    alpha.pixels = values;
    for (alpha.rows(0, alpha.height), picture.rows(0, picture.height), input) |*a, *rgb, pixel| {
        a.* = @splat(@as(f32, @floatFromInt(pixel[3])) / 65535);
        for (rgb) |*v| v.* *= a[0];
    }
    const geometry = @import("geometry.zig");
    try geometry.apply(picture, develop, allocator);
    try geometry.apply(&alpha, develop, allocator);
    for (alpha.rows(0, alpha.height), picture.rows(0, picture.height)) |*a, *rgb| {
        a.* = @splat(std.math.clamp(a[0], 0, 1));
        for (rgb) |*v| v.* = if (a[0] > 0) v.* / a[0] else 0;
    }
    try stages.applyFrom(picture, develop, allocator, null, .vignette, .calibration);
    try stages.parallel(picture, output, encodeRows);
    for (output, alpha.rows(0, alpha.height)) |*pixel, a| {
        for (pixel[0..3]) |*c| c.* = @intFromFloat(@round(@as(f32, @floatFromInt(c.*)) * a[0]));
        pixel[3] = @intFromFloat(@round(65535 * a[0]));
    }
}

const geometry_fields = .{
    "distortion", "vertical",   "horizontal",         "rotation", "aspect",     "scale",    "offset_x", "offset_y",
    "crop",       "straighten", "sensor_orientation", "turns",    "crop_ratio", "centre_x", "centre_y", "edge",
};

const to_xyz = [9]f64{
    0.797666111, 0.135192313, 0.031341576,
    0.288037048, 0.711877319, 0.000085633,
    0,           0,           0.8249,
};

// Exposure and white balance as one matrix, or null when neither moved. The
// picture is already balanced, so 6500 K and 0 mean as it is. Scaling the
// Bradford cones moves the chosen white to that point.
pub fn lighting(edits: Settings) !?[3]@Vector(3, f32) {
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

fn encodeRows(output: []Pixel, picture: *stages.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end), output[first * picture.width .. end * picture.width]) |rgb, *pixel| {
        for (rgb, pixel[0..3]) |v, *code| code.* = sdr.proPhoto(v);
        pixel[3] = 65535;
    }
}

pub const Source = struct {
    pixels: []const Pixel,
    light: ?[3]@Vector(3, f32),

    pub fn rows(self: *const Source, picture: *stages.Picture, first: usize, end: usize) void {
        const table = &sdr.tables().decode;
        for (picture.rows(first, end), self.pixels[first * picture.width .. end * picture.width]) |*rgb, pixel| {
            for (rgb, pixel[0..3]) |*v, code| v.* = @floatCast(table[code]);
        }
        for (picture.rows(first, end), self.pixels[first * picture.width .. end * picture.width]) |*rgb, pixel| {
            // Codes are premultiplied after encoding, and the encoding is a power.
            if (pixel[3] == 65535 or pixel[3] == 0) continue;
            const gain = std.math.pow(f32, 65535 / @as(f32, @floatFromInt(pixel[3])), 461.0 / 256.0);
            for (rgb) |*v| v.* = @min(1, v.* * gain);
        }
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

test "transparent RGB keeps its alpha, its edge colour and the picture that an opaque one has" {
    // Half of a row is transparent. Black hides under it, as after premultiplying.
    var source: [64]Pixel = undefined;
    var solid: [64]Pixel = undefined;
    for (&source, &solid, 0..) |*pixel, *full, i| {
        const alpha: u32 = if (i % 8 < 3) 0 else if (i % 8 == 3) 32768 else 65535;
        full.* = .{ 40000, 20000, 10000, 65535 };
        for (pixel[0..3], full[0..3]) |*c, v| c.* = @intCast((@as(u32, v) * alpha + 32767) / 65535);
        pixel[3] = @intCast(alpha);
    }
    var clear: [64]Pixel = undefined;
    var opaque_out: [64]Pixel = undefined;
    const colour = stages.Settings{ .contrast = 40, .saturation = 30, .vignette = -40 };
    try std.testing.expectEqual(0, sg_rgb_look(&source, 8, 8, 8, &.{ .exposure_ev = 0.5, .develop = &colour }, &clear, 8, 8));
    try std.testing.expectEqual(0, sg_rgb_look(&solid, 8, 8, 8, &.{ .exposure_ev = 0.5, .develop = &colour }, &opaque_out, 8, 8));
    for (clear, opaque_out, source) |a, b, original| {
        try std.testing.expectEqual(original[3], a[3]);
        for (a[0..3], b[0..3]) |c, v| {
            const expected = @as(f32, @floatFromInt(v)) * @as(f32, @floatFromInt(original[3])) / 65535;
            try std.testing.expectApproxEqAbs(expected, @as(f32, @floatFromInt(c)), 3);
        }
    }
    // Half size mixes a clear and a half clear column. Its colour must not turn dark.
    const small = stages.Settings{ .edge = 4 };
    var reduced: [16]Pixel = undefined;
    try std.testing.expectEqual(0, sg_rgb_look(&source, 8, 8, 8, &.{ .develop = &small }, &reduced, 4, 4));
    for (reduced) |pixel| {
        if (pixel[3] < 2000) continue;
        const red = @as(f32, @floatFromInt(pixel[0])) / @as(f32, @floatFromInt(pixel[3]));
        try std.testing.expectApproxEqAbs(@as(f32, 40000.0 / 65535.0), red, 0.01);
    }
}

test "a profile acts before the sliders and leaves them their whole range" {
    const source = [_]Pixel{.{ 40000, 20000, 10000, 65535 }};
    const vivid = stages.Settings{ .saturation = 16, .contrast = 16 };
    var last: ?u16 = null;
    var out: [1]Pixel = undefined;
    for ([_]f32{ -100, -90, 0, 90, 100 }) |amount| {
        const develop = stages.Settings{ .saturation = amount };
        try std.testing.expectEqual(0, sg_rgb_look(&source, 1, 1, 1, &.{ .profile = &vivid, .develop = &develop }, &out, 1, 1));
        const spread = out[0][0] - out[0][2];
        if (last) |previous| try std.testing.expect(spread > previous) else try std.testing.expectEqual(0, spread);
        last = spread;
    }
}

test "a cancelled render stops between stages" {
    const S = struct {
        fn yes() callconv(.c) bool {
            return true;
        }
    };
    const source = [_]Pixel{.{ 40000, 20000, 10000, 65535 }};
    var out: [1]Pixel = undefined;
    const develop = stages.Settings{ .contrast = 10 };
    try std.testing.expectEqual(9, sg_rgb_look(&source, 1, 1, 1, &.{ .develop = &develop, .cancelled = S.yes }, &out, 1, 1));
}
