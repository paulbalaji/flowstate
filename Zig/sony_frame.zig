//! Apply the lens corrections before cropping the Sony Bayer frame.
const std = @import("std");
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

// At r = i/15 the signed lateral displacement is r * knot[i] /
// 2,048,000. The first knot contributes no displacement at the centre.
fn lateral(table: [16]i16) radial.Polynomial {
    return radial.fromKnots(table, 2_048_000);
}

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
        const camera = try allocator.alloc(Camera, width * height);
        errdefer allocator.free(camera);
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

fn lateralCrop(allocator: std.mem.Allocator, input: *const arw.Input, mode: render.Mode, border: usize, retained: ?[]u16, noise: ?*?@import("raw_noise.zig").Model, shadows: ?*@import("raw_shadows.zig").Grid, warning: *bool) ![]Camera {
    const area = input.defaultCrop();
    const w = area[2] + 2 * border;
    const h = area[3] + 2 * border;
    const Set = @import("lens_corrections.zig").Set;
    const requested = Set{
        .vignetting = enabled(input.raw, 0x7031),
        .chromatic = enabled(input.raw, 0x7034),
        .distortion = enabled(input.raw, 0x7036),
    };
    const light = input.curve(0x7032);
    const ca = input.lateralCA();
    const tables = ca catch @as([2][16]i16, @splat(@splat(0)));
    var planes = [3]radial.Polynomial{ lateral(tables[0]), .{ 1, 0, 0, 0 }, lateral(tables[1]) };
    const shape = distortion.embedded(input);
    const curve = shape catch null;
    if (curve) |common| {
        planes = .{ distortion.compose(common, planes[0]), common, distortion.compose(common, planes[2]) };
    }
    const frame = try render.cameraFrame(allocator, input, mode, retained, noise, shadows);
    defer allocator.free(frame);
    const camera = try allocator.alloc(Camera, w * h);
    errdefer allocator.free(camera);
    const g = input.optics();
    const projection = warp.Projection{
        .scale = if (shadows) |grid| grid.scale else .{},
        .width = input.visible[0],
        .height = @intFromFloat(2 * g.cy),
        .stride = input.visible[0],
        .left = area[0] - border,
        .top = area[1] - border,
        .cx = g.cx,
        .cy = g.cy,
        .radius = g.radius,
        .planes = planes,
    };
    try warp.cameraCrop(allocator, frame, camera, w, projection);
    if (shadows) |grid| {
        grid.map = projection;
        grid.setArea(allocator, try grid.area.part(allocator, .{ projection.width, projection.height }, .{ area[0], area[1] }, .{ area[2], area[3] }));
    }
    warning.* = requested.missingFrom(.{
        .vignetting = !std.meta.isError(light),
        .distortion = !std.meta.isError(shape),
        .chromatic = !std.meta.isError(ca),
    });
    return camera;
}

test "Sony projection preserves identity and recovers a signed quadratic" {
    var table: [16]i16 = @splat(0);
    table[0] = 123;
    try std.testing.expectEqual(radial.Polynomial{ 1, 0, 0, 0 }, lateral(table));
    for (1..16) |i| table[i] = -@as(i16, @intCast(64 * i * i));
    for (lateral(table), radial.Polynomial{ 1, -0.00703125, 0, 0 }) |actual, expected|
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
