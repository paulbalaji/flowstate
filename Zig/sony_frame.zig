//! Apply the lens corrections before cropping the Sony Bayer frame.
const std = @import("std");
const pages = @import("pages.zig");
const arw = @import("arw2_input.zig");
const render = @import("arw2_render.zig");
const warp = @import("warp_probe.zig");
const radial = @import("radial.zig");
const distortion = @import("sony_distortion.zig");
const lens = @import("sony_ca.zig");
const Camera = @import("sample.zig").Camera;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;

pub const width = arw.crop[2];
pub const height = arw.crop[3];

const Set = @import("lens_corrections.zig").Set;
const identity = radial.Polynomial{ 1, 0, 0, 0 };

/// Sample the visible camera margins before cropping. The optical centre
/// uses the full converted sensor, including the columns outside the
/// decoder's visible area. Never sample padding or invent missing columns.
pub fn corrected(allocator: std.mem.Allocator, input: *const arw.Input, mode: render.Mode, shading: ?*const [4]f64, retained: ?[]u16, noise: ?*?@import("raw_noise.zig").Model, shadows: ?*@import("raw_shadows.zig").Grid, warning: *bool) ![]Camera {
    if (shading != null and !input.reference()) return error.UnsupportedArw;
    const p = if (shading != null) try distortion.polynomial(input) else null;
    // The second, common-plane pass reads a two-pixel halo. Project the
    // extra rows and columns from real sensor samples in the first pass.
    const border: usize = if (p != null) 2 else 0;
    const intermediate = try lateralCrop(allocator, input, mode, border, retained, noise, shadows, warning);
    if (p) |coeffs| {
        const geometry = input.optics();
        defer allocator.free(intermediate);
        const camera = try pages.buffer(allocator, Camera, width * height);
        errdefer pages.discard(allocator, camera);
        if (lens.sg_lens_profile(bare(intermediate.ptr), width, height, bare(camera.ptr), 0, height, geometry.cx - @as(f64, arw.crop[0]), geometry.cy - @as(f64, arw.crop[1]), geometry.radius, &coeffs, shading, null, 0) != 0)
            return error.InvalidLensCorrection;
        return camera;
    }
    return intermediate;
}

// The low byte is the camera switch. The upper byte of 0x7031
// describes the table. 0xff means there are no lens parameters.
fn enabled(raw: @import("dng_warp.zig").Ifd, tag: u16) bool {
    if (raw.find(tag + 1) == null) return false;
    return switch ((raw.scalar(tag) catch return true) & 0xff) {
        0, 0xff => false,
        else => true,
    };
}

// A monotone radial warp reaches its outermost source coordinates on
// the crop boundary. Bound the scale there, including peaks between
// corners. A cubic sample needs one pixel before it and two after it.
fn fits(map: warp.Projection, w: usize, h: usize, plane: radial.Polynomial) bool {
    if (std.meta.eql(plane, identity)) return true;
    const left = map.cx - @as(f64, @floatFromInt(map.left));
    const top = map.cy - @as(f64, @floatFromInt(map.top));
    const right = @as(f64, @floatFromInt(w - 1)) - left;
    const bottom = @as(f64, @floatFromInt(h - 1)) - top;
    const dx = @max(left, right);
    const dy = @max(top, bottom);
    const corner = std.math.hypot(dx, dy);
    const extent = corner / map.radius;
    if (@min(left, right, top, bottom) < 0 or extent > 1 or !radial.increasing(radial.scaled(plane, extent))) return false;
    const limits = [4]f64{
        map.cx - 1, @as(f64, @floatFromInt(map.width)) - 2 - map.cx,
        map.cy - 1, @as(f64, @floatFromInt(map.height)) - 2 - map.cy,
    };
    const r2 = map.radius * map.radius;
    for ([_]f64{ left, right, top, bottom }, [_]f64{ dy, dy, dx, dx }, limits) |side, span, limit| {
        const scale = radial.maximum(plane, side * side / r2, (side * side + span * span) / r2);
        // Leave one interpolation phase for rounding on the GPU.
        if (side * scale > limit - 1.0 / 32.0) return false;
    }

    // Thirty intervals cover both the 11- and 16-knot grids. Check the
    // displacement at each radius up to the crop corner. The largest
    // shift in 129 ARWs was 0.0848% of the sensor radius.
    const green = map.planes[1];
    if (std.meta.eql(plane, green)) return true;
    for (1..31) |i| {
        const r = @min(extent, @as(f64, @floatFromInt(i)) / 30);
        const shift = r * (radial.value(plane, r * r) - radial.value(green, r * r));
        if (@abs(shift) > 3 * 0.000848) return false;
        if (r == extent) break;
    }
    return true;
}

// Commit both colours together. If either fails, the common distortion
// map still applies to all three planes.
fn colourPlanes(input: *const arw.Input, map: warp.Projection, w: usize, h: usize) ![3]radial.Polynomial {
    var planes = map.planes;
    const common = planes[1];
    for (try input.lateralCA(), [_]usize{ 0, 2 }) |table, c| {
        // At r = i/(count - 1) the signed displacement is r * knot[i] / 2,048,000.
        const p = table.polynomial(2_048_000);
        if (std.meta.eql(p, identity)) continue;
        planes[c] = if (std.meta.eql(common, identity)) p else distortion.compose(common, p);
        if (!fits(map, w, h, planes[c])) return error.InvalidLensCorrection;
    }
    return planes;
}

const Plan = struct {
    map: warp.Projection,
    applied: Set,
    warning: bool,
};

pub fn plan(input: *const arw.Input, border: usize) Plan {
    const area = input.defaultCrop();
    const g = input.optics();
    const shape = distortion.embedded(input);
    const common = (shape catch null) orelse identity;
    var map = warp.Projection{
        .scale = .{},
        .width = input.visible[0],
        .height = @intFromFloat(2 * g.cy),
        .stride = input.visible[0],
        .left = area[0] - border,
        .top = area[1] - border,
        .cx = g.cx,
        .cy = g.cy,
        .radius = g.radius,
        .planes = @splat(common),
    };
    const w = area[2] + 2 * border;
    const h = area[3] + 2 * border;
    const shape_ok = !std.meta.isError(shape) and fits(map, w, h, common);
    if (!shape_ok) map.planes = @splat(identity);
    const distorted = !std.meta.eql(map.planes[1], identity);
    const colour = colourPlanes(input, map, w, h);
    const planes = colour catch map.planes;
    const shifted = !std.meta.eql(planes, map.planes);
    map.planes = planes;
    const requested = Set{
        .vignetting = enabled(input.raw, 0x7031),
        .chromatic = enabled(input.raw, 0x7034),
        .distortion = enabled(input.raw, 0x7036),
    };
    return .{
        .map = map,
        .applied = .{ .distortion = distorted, .chromatic = shifted },
        .warning = requested.missingFrom(.{
            .vignetting = !std.meta.isError(input.curve(0x7032)),
            .distortion = shape_ok,
            .chromatic = !std.meta.isError(colour),
        }),
    };
}

fn lateralCrop(allocator: std.mem.Allocator, input: *const arw.Input, mode: render.Mode, border: usize, retained: ?[]u16, noise: ?*?@import("raw_noise.zig").Model, shadows: ?*@import("raw_shadows.zig").Grid, warning: *bool) ![]Camera {
    const area = input.defaultCrop();
    const w = area[2] + 2 * border;
    const h = area[3] + 2 * border;
    const frame = try render.cameraFrame(allocator, input, mode, retained, noise, shadows);
    defer pages.discard(allocator, frame);
    const camera = try pages.buffer(allocator, Camera, w * h);
    errdefer pages.discard(allocator, camera);
    var corrections = plan(input, border);
    if (shadows) |grid| corrections.map.scale = grid.scale;
    try warp.cameraCrop(allocator, frame, camera, w, corrections.map);
    if (shadows) |grid| {
        grid.map = corrections.map;
        grid.setArea(allocator, try grid.area.part(allocator, .{ corrections.map.width, corrections.map.height }, .{ area[0], area[1] }, .{ area[2], area[3] }));
    }
    warning.* = corrections.warning;
    return camera;
}

test "Sony projection preserves identity and recovers a signed quadratic" {
    var table = arw.Input.Curve{ .count = 16, .knots = @splat(0) };
    table.knots[0] = 123;
    try std.testing.expectEqual(radial.Polynomial{ 1, 0, 0, 0 }, table.polynomial(2_048_000));
    for (1..16) |i| table.knots[i] = -@as(i16, @intCast(64 * i * i));
    for (table.polynomial(2_048_000), radial.Polynomial{ 1, -0.00703125, 0, 0 }) |actual, expected|
        try std.testing.expectApproxEqAbs(expected, actual, 1e-13);
    table.count = 11;
    for (table.polynomial(2_048_000), radial.Polynomial{ 1, -0.003125, 0, 0 }) |actual, expected|
        try std.testing.expectApproxEqAbs(expected, actual, 1e-13);
}

test "Sony threaded lateral crop matches serial strips with uneven tails and import margins" {
    var source: [64 * 164][3]u16 = undefined;
    for (&source, 0..) |*p, i| p.* = .{ @truncate(1777 * i), @truncate(71 * i), @truncate(i * i) };
    const g = arw.Optics{ .cx = 32, .cy = 82, .radius = @sqrt(@as(f64, 32 * 32 + 82 * 82)) };
    inline for (.{ 0, 2 }) |border| {
        const w = 36 + 2 * border;
        const h = 139 + 2 * border;
        var expected: [w * h][3]u16 = undefined;
        var actual: [w * h][3]u16 = undefined;
        var temp: [h * w][3]f32 = undefined;
        var job = warp.Projection{
            .scale = .{},
            .width = 64,
            .height = 164,
            .stride = 64,
            .left = arw.crop[0] - border,
            .top = arw.crop[1] - border,
            .planes = .{ .{ 1.01, -0.02, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 0.99, 0.002, 0, 0 } },
            .cx = g.cx,
            .cy = g.cy,
            .radius = g.radius,
        };
        try std.testing.expectEqual(0, warp.sg_warp_camera(&source, 64, 164, &temp, job.left, job.top, w, h, g.cx, g.cy, g.radius, &job.planes, true, false));
        for (&expected, &temp) |*pixel, src| {
            for (pixel, src) |*v, value| v.* = warp.quantize(value);
        }
        try warp.cameraCrop(std.testing.allocator, wrap(&source), wrap(&actual), w, job);
        try std.testing.expectEqualSlices([3]u16, &expected, &actual);
        job.planes[0][0] = 3;
        try std.testing.expectError(error.InvalidWarp, warp.cameraCrop(std.testing.allocator, wrap(&source), wrap(&actual), w, job));
    }
}

test "Sony correction tables require a switch and available parameters" {
    const tiff = @import("dng_warp.zig");
    var data: [38]u8 = @splat(0);
    data[8] = 2;
    for ([_]u16{ 0x7031, 0x7034, 0x7036 }) |tag| {
        tiff.field(&data, 22, .little, tag + 1, 8, 1, 0);
        const base: u16 = if (tag == 0x7031) 256 else 0;
        for ([_]u16{ 0, 1, 255 }) |setting| {
            tiff.field(&data, 10, .little, tag, 3, 1, base + setting);
            try std.testing.expectEqual(setting == 1, enabled(try tiff.Ifd.init(&data, .little, 8), tag));
        }
    }
}

test "Sony fringe correction at the RX100 crop origin opens with a warning" {
    const tiff = @import("dng_warp.zig");
    var bytes: [104]u8 = @splat(0);
    bytes[8] = 2;
    tiff.field(&bytes, 10, .little, 0x7034, 3, 1, 1);
    tiff.field(&bytes, 22, .little, 0x7035, 8, 33, 38);
    bytes[38] = 22;
    bytes[83] = 4;
    const strip: [64 * 48]u16 = @splat(2048);
    const input = arw.Input{
        .root = tiff.Ifd.empty,
        .raw = try tiff.Ifd.init(&bytes, .little, 8),
        .payload = std.mem.asBytes(&strip),
        .layout = .uncompressed,
        .neutral = @splat(1),
        .iso = 100,
        .size = .{ 64, 48 },
        .visible = .{ 64, 48 },
        .area = .{ 0, 0, 64, 48 },
    };
    var warning = false;
    const pixels = try corrected(std.testing.allocator, &input, .directional, null, null, null, null, &warning);
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(warning);

    // Move the crop inside the sensor so the same table can be used.
    // Green clips on the lamp. Its rebuilt value must survive the warp.
    var lamp = input;
    lamp.area = .{ 4, 4, 56, 40 };
    lamp.neutral = .{ 0.5, 1, 0.65 };
    var samples = strip;
    for (12..36) |y| for (20..44) |x| {
        samples[y * 64 + x] = ([_]u16{ 12000, arw.white, 15000 })[x % 2 + y % 2];
    };
    lamp.payload = std.mem.asBytes(&samples);
    var grid = @import("raw_shadows.zig").Grid{};
    defer grid.deinit(std.testing.allocator);
    const cropped = try corrected(std.testing.allocator, &lamp, .directional, null, null, null, &grid, &warning);
    defer std.testing.allocator.free(cropped);
    try std.testing.expect(!warning and plan(&lamp, 0).applied.chromatic);
    try std.testing.expectEqual(grid.scale, grid.map.?.scale);
    const centre = 20 * 56 + 28;
    try std.testing.expect(grid.scale.open(cropped[centre][1]) > 65535);
    try std.testing.expect(grid.area.at(centre, 56, 40) > 0);
}

test "Sony fringe correction limits displacement relative to the sensor radius" {
    const map = warp.Projection{
        .scale = .{},
        .width = 9600,
        .height = 6376,
        .stride = 9600,
        .left = 32,
        .top = 20,
        .cx = 4800,
        .cy = 3188,
        .radius = @sqrt(4800.0 * 4800 + 3188.0 * 3188),
        .planes = @splat(identity),
    };
    // A mid-frame peak of 0.154% is nearly nine pixels on this sensor.
    try std.testing.expect(fits(map, 9504, 6336, .{ 1.004, -0.004, 0, 0 }));
    try std.testing.expect(!fits(map, 9504, 6336, .{ 1.008, -0.008, 0, 0 }));
}

test "Sony fringe correction checks monotonicity only through the crop" {
    const barrel = radial.Polynomial{ 1, -0.34, 0, 0 };
    const map = warp.Projection{
        .scale = .{},
        .width = 400,
        .height = 300,
        .stride = 400,
        .left = 4,
        .top = 3,
        .cx = 200,
        .cy = 150,
        .radius = 250,
        .planes = @splat(barrel),
    };
    try std.testing.expect(fits(map, 392, 294, barrel));
    try std.testing.expect(!fits(map, 396, 297, barrel));
}
