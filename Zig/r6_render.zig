//! Controlled R6 Mark III renders from an original CR3 or its lossless DNG conversion.
const std = @import("std");
const pages = @import("pages.zig");
const sdr = @import("sdr_profile.zig");
const profile = @import("profile_render.zig");
const headroom = @import("profile_headroom.zig");
const camera = @import("r6_camera.zig");
const detail = @import("r6_detail.zig");
const Pixel = @import("sample.zig").Camera;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;
const Mosaic = @import("mosaic.zig").Mosaic;
const RGB = [3]f64;
const count = camera.width * camera.height;

const clip = @import("raw_clip.zig");
const mosaic = @import("r6_mosaic.zig");
const cr3 = @import("r6_cr3.zig");
const crx = @import("r6_crx.zig");
const geometry = @import("r6_geometry.zig");

pub const Source = struct {
    cal: mosaic.Calibration,
    geometry: geometry.Geometry,
    planes: ?crx.Planes,
    illumination: []const u8 = &.{},
    general: ?@import("r6_container.zig").Layout = null,

    pub fn dimensions(self: *const Source) [2]usize {
        if (self.general) |area| return self.cal.rotation.size(area.width, area.height);
        return self.cal.rotation.size(camera.width, camera.height);
    }
};

pub fn inspect(data: []const u8) !Source {
    if (std.mem.startsWith(u8, data, "II") or std.mem.startsWith(u8, data, "MM")) {
        var cal = try mosaic.calibration(data);
        const map = geometry.read(data) catch null;
        cal.lens_warning = map == null;
        return .{ .cal = cal, .geometry = map orelse geometry.uncorrected, .planes = null };
    }
    const file = try cr3.read(data);
    return .{ .cal = file.cal, .geometry = file.geometry, .planes = file.planes, .general = file.general, .illumination = file.illumination };
}

pub export fn sg_r6_dimensions(bytes: [*]const u8, len: usize, width: *usize, height: *usize) bool {
    const file = inspect(bytes[0..len]) catch return false;
    width.*, height.* = file.dimensions();
    return true;
}

// The lens fit covers original CR3 files with three RF lenses.
fn correctionLens(file: cr3.Frame) !@import("r6_lens.zig").Lens {
    if (file.cal.levels.iso != 100 or file.cal.rotation != .none) return error.UnsupportedLens;
    return @import("r6_lens.zig").fit(file.calibrated_lens);
}

// Keep the extra four columns and two rows outside ActiveArea used in
// the original CR3 interpolation. Both offsets preserve the RGGB phase.
fn reconstruct(allocator: std.mem.Allocator, raw: []u16, cal: *mosaic.Calibration, shadows: ?*@import("raw_shadows.zig").Grid) ![]Pixel {
    defer pages.discard(allocator, raw);
    const w = mosaic.sensor_width - 158;
    const h = mosaic.sensor_height - 96;
    const levels = cal.levels;
    try mosaic.checkBlack(raw, mosaic.sensor_width, 96, levels.black);
    const active = raw[0 .. w * h];
    for (0..h) |y| {
        const row = raw[(y + 96) * mosaic.sensor_width + 158 ..][0..w];
        for (row, active[y * w ..][0..w]) |sample, *dst| dst.* = @min(sample, levels.white);
    }
    const rgb = try pages.buffer(allocator, Pixel, active.len);
    errdefer pages.discard(allocator, rgb);
    if (shadows) |grid| try grid.capture(allocator, active, w, w, h, levels.black, levels.white, false);
    const sensor = try Mosaic.init(allocator, active, w, h, levels.black, levels.white, cal.neutral, shadows);
    try @import("bayer.zig").r6(sensor, rgb);
    const noise = @import("raw_noise.zig");
    if (cal.noise == null and levels.iso >= noise.minimum_measured_iso) cal.noise = try noise.measure(sensor, rgb);
    return rgb;
}

const Transform = @import("profile_probe.zig").Transform;
pub fn cameraTransform(p: @import("dcp.zig").Profile, neutral: RGB, diagonal: RGB, signature: []const u8) !Transform {
    if (!std.mem.eql(u8, p.calibration_signature, signature) or p.curve != null or p.disable_black)
        return error.InvalidProfile;
    var reference: RGB = undefined;
    for (&reference, neutral, diagonal) |*n, v, factor| {
        if (!std.math.isFinite(factor) or factor <= 0) return error.InvalidProfile;
        n.* = v / factor;
    }
    const temperature = try @import("dcp_neutral.zig").infer(p, reference);
    return Transform.init(p, "Canon EOS R6 Mark III", temperature, neutral);
}
// Only mix in the hue projection near equal red and blue gains.
// Taper to the original projection at a five percent difference.
pub fn hueWeight(neutral: RGB) u32 {
    const red = neutral[0];
    const blue = neutral[2];
    const difference = @abs(red - blue) / @min(red, blue);
    return @intFromFloat(@round(4096 * @max(0, 1 - 20 * difference)));
}

test "R6 hue weight is symmetric and independent of white balance scale" {
    try std.testing.expectEqual(4096, hueWeight(.{ 0.55, 1, 0.55 }));
    try std.testing.expectEqual(2048, hueWeight(.{ 0.5125, 1, 0.5 }));
    try std.testing.expectEqual(2048, hueWeight(.{ 0.25, 0.5, 0.25625 }));
    try std.testing.expectEqual(0, hueWeight(.{ 0.5, 1, 0.525 }));
    try std.testing.expectEqual(0, hueWeight(.{ 0.65, 1, 0.5 }));
}

fn finish(pixels: []Pixel, g: geometry.Geometry, settings: sdr.Render) c_int {
    const allocator = std.heap.page_allocator;
    const mono = settings.treatment == .monochrome;
    const neutral = settings.recovery_neutral orelse settings.transform.neutral;
    var job = settings;
    job.pixels = &.{};
    // Use the same one-percent scene check as the 5D IV. Isolated
    // white sites can be real highlights and must not trigger a second pass.
    const patch = &job.sensor.r6;
    if (patch.extended) patch.extended = @import("canon_mono.zig").needsShoulder(bare(pixels), camera.width, neutral);
    const drops = if (!mono and patch.extended) allocator.alloc(u8, count) catch return 5 else null;
    defer if (drops) |values| allocator.free(values);
    if (!mono) patch.extended = false;
    if (job.look != null) job.pooled_black = sdr.prepareShadows(allocator, pixels, job.codes, camera.width, neutral, job.ramp, job.black, !mono) catch return 5;
    develop(allocator, bare(pixels), drops, job) catch return 5;
    if (!mono) detail.apply(allocator, bare(pixels), camera.width, g.planes, g.radius, g.wide) catch return 6;
    if (drops) |values| applyDrops(bare(pixels), values);
    return 0;
}

fn prepareGeneral(allocator: std.mem.Allocator, file: *Source, area: @import("r6_container.zig").Layout, raw: []u16, pixels: []Pixel, shadows: ?*@import("raw_shadows.zig").Grid) !void {
    const g = file.geometry;
    const margin: usize = if (g.corrected) cr3.correction_margin else 0;
    const w = area.width + 2 * margin;
    const h = area.height + 2 * margin;
    const stride: usize = area.sensor_width;
    var levels = file.cal.levels;
    if (area.masked >= 24) {
        mosaic.checkMasked(raw, stride, area.top, area.masked, levels.black) catch {
            levels.black = mosaic.estimateBlack(raw, stride, area.top, area.masked);
            levels.offsets = @splat(0);
        };
    }
    const active = raw[0 .. w * h];
    for (0..h) |y| {
        const row = raw[(y + area.top - margin) * stride + area.left - margin ..][0..w];
        for (row, active[y * w ..][0..w], 0..) |v, *dst, x| {
            const delta = levels.offsets[(y % 2) * 2 + x % 2];
            dst.* = if (v >= levels.white) levels.white else v -| delta;
        }
    }
    if (shadows) |grid| try grid.capture(allocator, active, w, w, h, levels.black, levels.white, false);
    const rgb = if (g.corrected) try pages.buffer(allocator, Pixel, active.len) else pixels;
    defer if (g.corrected) pages.discard(allocator, rgb);
    if (shadows) |grid| {
        grid.stop = try clip.level(allocator, .{ .raw = active, .stride = w, .width = w, .height = h }, levels.black, levels.white);
        grid.guessed_white = file.cal.estimated_white;
    }
    const sensor = try Mosaic.init(allocator, active, w, h, levels.black, levels.white, file.cal.neutral, shadows);
    try @import("bayer.zig").rggb(sensor, rgb);
    const noise = @import("raw_noise.zig");
    if (levels.iso >= noise.minimum_measured_iso) file.cal.noise = try noise.measure(sensor, rgb);
    if (!g.corrected) return;
    var projection = @import("warp_probe.zig").Projection{
        .scale = sensor.scale,
        .width = w,
        .height = h,
        .stride = w,
        .left = margin,
        .top = margin,
        .cx = @floatFromInt(w / 2),
        .cy = @floatFromInt(h / 2),
        .radius = g.radius,
        .planes = g.planes,
    };
    @import("warp_probe.zig").cameraCrop(allocator, rgb, pixels, area.width, projection) catch |err| {
        if (err != error.InvalidWarp) return err;
        file.cal.lens_warning = true;
        file.geometry = geometry.uncorrected;
        projection.planes = geometry.uncorrected.planes;
        // A bad optional displacement must not discard a complete image.
        for (0..area.height) |y| {
            @memcpy(pixels[y * area.width ..][0..area.width], rgb[(y + margin) * w + margin ..][0..area.width]);
        }
    };
    if (shadows) |grid| grid.map = projection;
}

test "CR3 keeps the lens sampling margin until after colour correction" {
    var source = Source{
        .cal = .{ .levels = .{ .iso = 100, .black = 512, .white = 15000 }, .neutral = @splat(1), .diagonal = @splat(1), .baseline = 0, .signature = "" },
        .geometry = geometry.uncorrected,
        .planes = null,
    };
    source.geometry.corrected = true;
    source.geometry.planes[0][0] = 1.001;
    var raw: [80 * 64]u16 = @splat(4096);
    for (0..64) |y| @memset(raw[y * 80 ..][0..24], 512);
    // A dark patch inside the crop still contributes its negative
    // measurements when the surrounding image has to be resampled.
    for (24..40) |y| @memset(raw[y * 80 + 40 ..][0..16], 500);
    var grid = @import("raw_shadows.zig").Grid{};
    defer grid.deinit(std.testing.allocator);
    var pixels: [32 * 32][3]u16 = undefined;
    const area = @import("r6_container.zig").Layout{
        .sensor_width = 80,
        .sensor_height = 64,
        .masked = 24,
        .left = 32,
        .top = 16,
        .width = 32,
        .height = 32,
    };
    try prepareGeneral(std.testing.allocator, &source, area, &raw, wrap(&pixels), &grid);
    try std.testing.expect(grid.cells.len == 9 and grid.cells[4][0] < 0 and grid.cells[4][3] == 1);
    try std.testing.expectEqual(source.geometry.planes, grid.map.?.planes);
    try std.testing.expect(pixels[0][0] > 0);
    try std.testing.expectEqual(pixels[0], pixels[pixels.len - 1]);
    try std.testing.expect(!source.cal.lens_warning);

    source.geometry.planes[0][0] = 2;
    @memset(&raw, 4096);
    try prepareGeneral(std.testing.allocator, &source, area, &raw, wrap(&pixels), null);
    try std.testing.expect(!source.geometry.corrected and source.cal.lens_warning);
}

test "a CR3 that stops below the last code is white there and the same everywhere else" {
    var source = Source{
        .cal = .{ .levels = .{ .iso = 640, .black = 2048, .white = 16383 }, .neutral = .{ 0.5, 1, 0.75 }, .diagonal = @splat(1), .baseline = 0, .signature = "" },
        .geometry = geometry.uncorrected,
        .planes = null,
    };
    var raw: [64 * 64]u16 = @splat(5000);
    for (0..32) |y| @memset(raw[y * 64 ..][0..64], 13416);
    var copy = raw;
    var plain: [raw.len]Pixel = undefined;
    var pixels: [raw.len]Pixel = undefined;
    const area: @import("r6_container.zig").Layout = .{ .masked = 0, .sensor_width = 64, .sensor_height = 64, .left = 0, .top = 0, .width = 64, .height = 64 };
    try prepareGeneral(std.testing.allocator, &source, area, &copy, &plain, null);
    var grid = @import("raw_shadows.zig").Grid{};
    defer grid.deinit(std.testing.allocator);
    try prepareGeneral(std.testing.allocator, &source, area, &raw, &pixels, &grid);
    const light: [3]u32 = grid.scale.openRgb(pixels[10 * 64 + 10]);
    for (light, source.cal.neutral) |v, n| try std.testing.expect(@as(f64, @floatFromInt(v)) >= 65535 * n);
    try std.testing.expectEqualSlices(Pixel, plain[40 * 64 ..], pixels[40 * 64 ..]);
}

test "paper with only green blown stays neutral when it is darkened" {
    // A photo at a scaled ISO. Its blown green stops at 13416, not at 16383.
    var source = Source{
        .cal = .{ .levels = .{ .iso = 640, .black = 2048, .white = 16383 }, .neutral = .{ 0.5, 1, 0.75 }, .diagonal = @splat(1), .baseline = 0, .signature = "" },
        .geometry = geometry.uncorrected,
        .planes = null,
    };
    const side = 96;
    const allocator = std.testing.allocator;
    var raw: [side * side]u16 = undefined;
    for (&raw, 0..) |*v, i| {
        const x = i % side;
        const y = i / side;
        // From half to 1.3 times what green can hold. Blue still holds.
        const light = 11368 * (0.5 + 0.8 * @as(f64, @floatFromInt(x)) / side) * source.cal.neutral[x % 2 + y % 2];
        v.* = @intFromFloat(@round(2048 + @min(11368, light)));
    }
    const pixels = try allocator.alloc(Pixel, raw.len);
    defer allocator.free(pixels);
    const area: @import("r6_container.zig").Layout = .{ .masked = 0, .sensor_width = side, .sensor_height = side, .left = 0, .top = 0, .width = side, .height = side };
    var grid = @import("raw_shadows.zig").Grid{};
    defer grid.deinit(allocator);
    try prepareGeneral(allocator, &source, area, &raw, pixels, &grid);
    try std.testing.expectEqual(4, grid.scale.headroom());
    const app = @import("raw_develop.zig");
    const frame = app.Prepared{
        .model = .{ .cr3 = .{ .headroom_ev = 0 } },
        .camera_profile = @import("camera_profiles.zig").cr3,
        .colour = .{ .storage = pixels, .scale = grid.scale },
        .input = .{ .built_in = true },
        .width = side,
        .height = side,
        .neutral = source.cal.neutral,
        .baseline = 0,
        .iso = 640,
    };
    const picture = try allocator.alloc([3]f32, raw.len);
    defer allocator.free(picture);
    try std.testing.expectEqual(0, app.sg_raw_profile_linear(&frame, 1, picture.ptr, 3 * raw.len, &.{ .exposure_ev = -1 }));
    for (picture, 0..) |p, i| {
        const x = i % side;
        if (x < 4 or x >= side - 4) continue;
        const high = @max(p[0], p[1], p[2]);
        try std.testing.expect(high - @min(p[0], p[1], p[2]) < 0.02 * high);
    }
}

/// Fill in the noise model of a file that has none.
pub fn prepare(data: []const u8, file: *Source, lens: bool, pixels: []Pixel, shadows: ?*@import("raw_shadows.zig").Grid) !f64 {
    const allocator = @import("pages.zig").heap;
    if (file.general) |area| {
        if (lens) return error.UnsupportedLens;
        const raw = try @import("raw_shadows.zig").unpack(shadows, crx.decodeSensor, .{ allocator, file.planes.?, area.sensor_width, area.sensor_height });
        defer pages.discard(allocator, raw);
        try prepareGeneral(allocator, file, area, raw, pixels, shadows);
        if (!try @import("canon_illumination.zig").correct(allocator, file.illumination, pixels, area.width, shadows, .{ .cr3 = file.geometry.corrected })) file.cal.lens_warning = true;
        return 0;
    }
    const correction = if (lens) try correctionLens(try cr3.read(data)) else null;
    const unpack = @import("raw_shadows.zig").unpack;
    const raw = if (file.planes) |planes| try unpack(shadows, crx.decode, .{ allocator, planes }) else try unpack(shadows, mosaic.decode, .{ allocator, data });
    const rgb = try reconstruct(allocator, raw, &file.cal, shadows);
    defer pages.discard(allocator, rgb);
    const g = file.geometry;
    if (correction) |value| {
        const warped = try allocator.alloc(Pixel, count);
        defer allocator.free(warped);
        try camera.correct(allocator, rgb, warped, g.planes, g.radius, value);
        const floor = try sdr.estimateBlack(allocator, warped, .{}, camera.width, file.cal.neutral);
        try @import("camera_chroma.zig").cross(bare(warped), bare(pixels), camera.width, 0, file.cal.neutral, true);
        return floor;
    }
    const scale: @import("sample.zig").Scale = if (shadows) |grid| grid.scale else .{};
    if (shadows) |grid| grid.map = camera.projection(camera.width, camera.height, 0, g.planes, g.radius, scale);
    return camera.prepare(allocator, rgb, pixels, scale, g.planes, g.radius, file.cal.neutral);
}

// A lens-corrected import has already run the cross filter in preparation.
pub fn finishPrepared(settings: sdr.Render, g: geometry.Geometry, plus: bool) c_int {
    const allocator = std.heap.page_allocator;
    const pixels = allocator.dupe(Pixel, settings.camera) catch return 5;
    defer allocator.free(pixels);
    const status = finish(pixels, g, settings);
    if (status != 0) return status;
    for (settings.rgba, pixels) |*dst, rgb| dst.* = bare(rgb) ++ [1]u16{65535};
    if (settings.treatment == .monochrome)
        @import("mono_contrast.zig").finish(allocator, settings.rgba, camera.width, if (plus) .r6_plus else .r6) catch return 7;
    return 0;
}

// A shared drop alone loses colour gradients. Fade over the last
// 256 codes, using one part peak and two parts individual channel.
// The peak moves the most and equal channels stay equal.
fn applyDrops(pixels: [][3]u16, drops: []const u8) void {
    const width = 256;
    const start = 65535 - width;
    for (pixels, drops) |*rgb, drop| {
        if (drop == 0) continue;
        const peak: u32 = @max(rgb[0], rgb[1], rgb[2]) -| start;
        for (rgb) |*code| {
            const weight = peak + 2 * (code.* -| start);
            code.* -|= @intCast((weight * drop + 3 * width / 2) / (3 * width));
        }
    }
}

// The cross needs one original row on each side. Green recovery needs
// one filtered row. Delay replacing two original rows at each seam
// until the following strip has finished reading them.
fn develop(allocator: std.mem.Allocator, pixels: [][3]u16, drops: ?[]u8, settings: sdr.Render) !void {
    const w = settings.width;
    const strip = 256 * w;
    const filtered = try allocator.alloc([3]u16, strip + 2 * w);
    defer allocator.free(filtered);
    const rgba = try allocator.alloc([4]u16, strip + 2 * w);
    defer allocator.free(rgba);
    var pending: []const [4]u16 = &.{};
    var start: usize = 0;
    while (start < pixels.len) : (start += strip) {
        const end = @min(start + strip, pixels.len);
        const first = start -| w;
        const last = @min(end + w, pixels.len);
        var job = settings;
        job.camera = wrap(filtered[0 .. last - first]);
        job.rgba = rgba[0 .. last - first];
        try @import("camera_chroma.zig").cross(pixels, bare(job.camera), w, first / w, job.recovery_neutral orelse job.transform.neutral, true);
        for (pixels[start - pending.len .. start], pending) |*dst, src| dst.* = src[0..3].*;
        try job.render();
        if (drops) |values| {
            job.sensor.r6.extended = true;
            for (values[start..end], start - first..) |*drop, i| drop.* = try job.r6ColorDrop(i);
        }
        const stop = if (end == pixels.len) end else end - 2 * w;
        for (pixels[start..stop], rgba[start - first .. stop - first]) |*dst, src| dst.* = src[0..3].*;
        pending = rgba[stop - first .. end - first];
    }
}

test "R6 cross and recovery retain two rows of context through a one-row final strip" {
    const matrix = [9]f64{ 0.7977, 0.1352, 0.0313, 0.2880, 0.7119, 0.0001, 0, 0, 0.8249 };
    const p = @import("dcp.zig").Profile{ .model = "Test", .matrix1 = matrix, .forward1 = matrix };
    const transform = try @import("profile_probe.zig").Transform.init(p, "Test", 5000, .{ 0.5, 1, 0.5 });
    const w = 5;
    var original: [w * 513][3]u16 = undefined;
    for (&original, 0..) |*v, i| {
        const offset: u16 = @intCast(613 * i % 10000);
        v.* = .{ 28000 + offset, 65535 - offset, 34500 };
    }
    var response: profile.Response = undefined;
    profile.sg_fitted_response(&response);
    var filtered: [original.len][3]u16 = undefined;
    try @import("camera_chroma.zig").cross(&original, &filtered, w, 0, transform.neutral, true);
    const seam = 256 * w;
    const sample = headroom.unpack(filtered[seam]);
    const continuous = headroom.recoverAt(&filtered, w, seam, sample, transform.neutral);
    const clipped = headroom.recoverAt(filtered[seam..], w, 0, sample, transform.neutral);
    try std.testing.expect(continuous[1] != clipped[1]);
    var reference: [original.len][4]u16 = undefined;
    var job = sdr.Render{
        .codes = .{},
        .camera = wrap(&filtered),
        .rgba = &reference,
        .width = w,
        .transform = transform,
        .ramp = 1,
        .sensor = .{ .r6 = try headroom.PatchShoulder.init(transform.neutral, 1) },
        .response = &response,
        .treatment = .prophoto,
    };
    for (0..3) |mode| {
        if (mode == 1) job.treatment = .monochrome;
        if (mode == 2) {
            job.ramp = 2.4;
            job.sensor.r6 = headroom.PatchShoulder.atPeak(4);
            job.sensor.r6.extended = true;
        }
        try job.render();
        var actual = original;
        try develop(std.testing.allocator, &actual, null, job);
        for (reference, actual) |expected, value| try std.testing.expectEqual(expected[0..3].*, value);
    }
    // Include both ends of each strip and the single-row tail.
    for (&original, 0..) |*v, i| v.* = if (i % 3 == 0) .{ 49151, 65535, 49151 } else .{ 30000, 60000, 30000 };
    try @import("camera_chroma.zig").cross(&original, &filtered, w, 0, transform.neutral, true);
    job.treatment = .prophoto;
    job.sensor.r6.extended = false;
    try job.render();
    var actual = original;
    var drops: [original.len]u8 = undefined;
    try develop(std.testing.allocator, &actual, &drops, job);
    job.sensor.r6.extended = true;
    for (reference, actual, drops, 0..) |expected, value, drop, i| {
        try std.testing.expectEqual(expected[0..3].*, value);
        try std.testing.expectEqual(try job.r6ColorDrop(i), drop);
    }
    try std.testing.expect(std.mem.max(u8, &drops) > 0);
    job.treatment = .monochrome;
    @memset(&filtered, .{ 49151, 65535, 49151 });
    job.sensor.r6.extended = false;
    try job.render();
    try std.testing.expectEqual(@as([4]u16, @splat(65535)), reference[seam]);
    job.sensor.r6.extended = true;
    try job.render();
    const gray = reference[seam][0];
    try std.testing.expect(gray < 65535);
    try std.testing.expectEqual([4]u16{ gray, gray, gray, 65535 }, reference[seam]);
}

test "R6 Color bounds the post-detail change and preserves channel order" {
    var pixels = [_][3]u16{ .{ 65535, 65407, 65279 }, @splat(65535), @splat(65535), .{ 65534, 65535, 65535 }, .{ 0, 61440, 65279 } };
    applyDrops(&pixels, &.{ 16, 0, 16, 16, 16 });
    try std.testing.expectEqual([3]u16{ 65519, 65396, 65274 }, pixels[0]);
    try std.testing.expectEqual(@as([3]u16, @splat(65535)), pixels[1]);
    try std.testing.expectEqual(@as([3]u16, @splat(65519)), pixels[2]);
    try std.testing.expectEqual([3]u16{ 65518, 65519, 65519 }, pixels[3]);
    try std.testing.expectEqual([3]u16{ 0, 61440, 65279 }, pixels[4]);
}
