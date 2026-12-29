//! Camera-space correction for upright ZR controls.
const std = @import("std");
const Rotation = @import("raw_rotation.zig").Rotation;
const dng = @import("dng_warp.zig");
const ratio = dng.zrRatio;
const frame = @import("zr_frame.zig");
const Lens = @import("zr_lens.zig").Lens;
const warp = @import("nikon_warp.zig");
const quantize = @import("warp_probe.zig").quantize;
const Camera = [3]u16;

pub const Metadata = struct {
    area: frame.Area,
    rotation: Rotation = .none,
    root: dng.Ifd,
    raw: dng.Ifd,
    records: dng.Ifd,
    lens: Lens,
    skipped_lens: bool = false,
    black: u16,
    neutral: [3]f64,
    vignette: ?[5]f64,
};

pub fn parse(data: []const u8) !Metadata {
    return metadata(try dng.zrLayout(data, .profile));
}

// Recheck the original even if the catalogue reports a different ISO.
pub export fn sg_zr_profile_supported(bytes: [*]const u8, len: usize, imported: bool) bool {
    const layout = dng.zrLayout(bytes[0..len], if (imported) .mandatory else .profile) catch return false;
    if (!dng.isZr(layout.root) or layout.rotation != .none) return false;
    if (layout.area.w != frame.width or layout.area.h != frame.height) {
        if ((layout.records.read(5, 7, 84) catch return false)[4] != 2) return false;
    }
    const input = metadata(layout) catch return false;
    _ = losslessRecord(input) catch return false;
    return supportsProfile(dng.sensitivity(input.root) catch return false, imported, input.vignette != null);
}

pub fn supportsProfile(iso: u32, imported: bool, shading: bool) bool {
    return if (imported) iso == 100 and shading else iso >= 100 and iso <= 4000;
}

test "ZR profile range is independent of the ISO 100 import calibration" {
    for ([_]u16{ 0, 99, 100, 101, 200, 320, 400, 401, 1600, 4000, 4001 }) |iso| {
        try std.testing.expectEqual(iso >= 100 and iso <= 4000, supportsProfile(iso, false, false));
        try std.testing.expectEqual(iso == 100, supportsProfile(iso, true, true));
        try std.testing.expect(!supportsProfile(iso, true, false));
    }
    try std.testing.expect(!sg_zr_profile_supported("", 0, false));
}

fn metadata(layout: dng.ZrLayout) !Metadata {
    const records = layout.records;
    // NEFInfo offsets are relative to the inner TIFF. The records used
    // by this decoder must follow its directory and next-IFD pointer.
    const first = 14 + 12 * records.rows.len;
    for (records.rows) |*row| switch (dng.short(row, .little)) {
        9...11, 13, 14 => if (dng.word(row[8..], .little) < first) return error.InvalidOffset,
        else => {},
    };

    const black = try records.read(10, 7, 14);
    if (!std.mem.startsWith(u8, black, "0100")) return error.UnsupportedNef;
    const level = dng.short(black[4..], .little);
    if (level >= 16383 or (dng.isZr(layout.root) and level != 1008)) return error.UnsupportedNef;
    for (1..4) |i| if (dng.short(black[4 + 2 * i ..], .little) != level) return error.UnsupportedNef;

    // R, B, G, G gains. Both green sites have unit gain on this layout.
    const gains = try records.read(9, 7, 36);
    const red = try ratio(gains, 0);
    const blue = try ratio(gains, 8);
    if (red < 1 or blue < 1 or try ratio(gains, 16) != 1 or try ratio(gains, 24) != 1)
        return error.UnsupportedNef;

    return .{
        .black = level,
        .area = layout.area,
        .rotation = layout.rotation,
        .root = layout.root,
        .raw = layout.raw,
        .records = records,
        .lens = layout.lens,
        .neutral = .{ 1 / red, 1, 1 / blue },
        .skipped_lens = layout.skipped_lens,
        .vignette = vignetteInfo(records) catch null,
    };
}

fn vignetteInfo(records: dng.Ifd) !?[5]f64 {
    // VignetteInfo stores descending powers r^8 through r^0.
    const v = try records.read(6, 7, 116);
    const disabled = std.mem.startsWith(u8, v, "0100\x02\x01");
    if ((!disabled and !std.mem.startsWith(u8, v, "0100\x01\x01")) or v[16] != 8 or
        try ratio(v, 8) != 88474.0 / 4096.0 or try ratio(v, 84) != 1)
        return error.UnsupportedNef;
    for ([_]usize{ 28, 44, 60, 76 }) |offset| if (try ratio(v, offset) != 0) return error.UnsupportedNef;
    const strength = try ratio(v, 96);
    if (strength < 0 or strength > 1 or (strength == 0) != disabled) return error.UnsupportedNef;

    return if (strength == 0) null else .{ try ratio(v, 68), try ratio(v, 52), try ratio(v, 36), try ratio(v, 20), strength };
}

// The conversions use white 15892. Active shading already returns
// integral camera codes. Without it the warp may overshoot either end.
fn scaleWhite(code: f64) u16 {
    const scale = (16383.0 - 1008.0) / (15892.0 - 1008.0);
    const sample: f64 = @floatFromInt(quantize(std.math.clamp(code, 0, 65535)));
    return quantize(@min(65535, sample * scale));
}

// High Efficiency NEFs share the strip and TIFF compression tag but have
// no F0 record. Check the format without judging the compressed data.
fn losslessRecord(input: Metadata) ![]const u8 {
    if (dng.word(try input.raw.read(278, 4, 1), input.raw.order) != input.area.h or
        !try input.raw.matches(284, &.{1})) return error.UnsupportedNef;
    const record = try input.records.read(14, 7, 52);
    if (!std.mem.startsWith(u8, record, "0100") or !frame.supported(record[4..50])) return error.UnsupportedNef;
    return record[4..50];
}

test "ZR preflight accepts only the lossless strip and compression record" {
    const cases = [_]struct { rows: u32, planar: u32, tag: u16, record: []const u8, supported: bool }{
        .{ .rows = 4040, .planar = 1, .tag = 14, .record = "0100F0", .supported = true },
        .{ .rows = 4039, .planar = 1, .tag = 14, .record = "0100F0", .supported = false },
        .{ .rows = 4040, .planar = 2, .tag = 14, .record = "0100F0", .supported = false },
        .{ .rows = 4040, .planar = 1, .tag = 15, .record = "0100F0", .supported = false }, // High Efficiency
        .{ .rows = 4040, .planar = 1, .tag = 14, .record = "0100D0", .supported = false },
        .{ .rows = 4040, .planar = 1, .tag = 14, .record = "0200F0", .supported = false },
    };
    for (cases) |case| {
        var data: [108]u8 = @splat(0);
        data[8] = 2;
        dng.field(&data, 10, .little, 278, 4, 1, case.rows);
        dng.field(&data, 22, .little, 284, 3, 1, case.planar);
        data[38] = 1;
        dng.field(&data, 40, .little, case.tag, 7, 52, 56);
        @memcpy(data[56..62], case.record);
        @memcpy(data[62..72], "\x00\x08\x00\x08\x00\x08\x00\x08\x22\x00");
        var input: Metadata = undefined;
        input.area = frame.Area.fx;
        input.raw = try dng.Ifd.init(&data, .little, 8);
        input.records = try dng.Ifd.init(&data, .little, 38);
        try std.testing.expectEqual(case.supported, if (losslessRecord(input)) |_| true else |_| false);
    }
}

fn strip(input: Metadata) ![]const u8 {
    const raw = input.raw;
    const offset = dng.word(try raw.read(273, 4, 1), raw.order);
    const size = dng.word(try raw.read(279, 4, 1), raw.order);
    return dng.region(raw.data, offset, size);
}

pub fn generalFrame(allocator: std.mem.Allocator, input: Metadata, noise: *?@import("raw_noise.zig").Model, iso: u32) ![]Camera {
    const n = @import("raw_noise.zig");
    const area = input.area;
    const compression = try losslessRecord(input);
    const payload = try strip(input);
    const raw = try allocator.alloc(u16, area.w * area.h);
    defer allocator.free(raw);
    try frame.decode(area, payload, compression, raw);
    const full = try allocator.alloc(Camera, raw.len);
    defer allocator.free(full);
    const white = 16383;
    try @import("bayer.zig").rggb(raw, area.w, area.h, full, input.neutral, input.black, white);
    noise.* = if (iso >= n.minimum_measured_iso) n.measure(raw, full, area.w, input.black, white) else n.estimate(raw, area.w, input.black, white);
    return corrected(allocator, area, full, input.lens, input.vignette, .general);
}

pub fn cameraFrame(allocator: std.mem.Allocator, input: Metadata, directions: frame.DirectionMode, noise: ?*?@import("raw_noise.zig").Model, iso: u32) ![]Camera {
    const compression = try losslessRecord(input);
    const payload = try strip(input);
    const full = try frame.cameraFrame(allocator, input.area, payload, compression, input.neutral, directions, noise, iso);
    defer allocator.free(full);
    return corrected(allocator, input.area, full, input.lens, input.vignette, .lossless);
}

pub fn heCameraFrame(allocator: std.mem.Allocator, raw: []const u16, neutral: [3]f64, lens: Lens, vignette: [5]f64) ![]Camera {
    const full = try frame.fromMosaic(allocator, frame.Area.fx, raw, neutral, .local);
    defer allocator.free(full);
    return corrected(allocator, frame.Area.fx, full, lens, vignette, .he_star);
}

fn corrected(allocator: std.mem.Allocator, area: frame.Area, camera: []const Camera, lens: Lens, vignette: ?[5]f64, compression: warp.Compression) ![]Camera {
    if (camera.len != area.w * area.h) return error.InvalidDimensions;
    _, _, const width, const height = area.active();
    const crop = try allocator.alloc(Camera, width * height);
    errdefer allocator.free(crop);
    const Projection = struct {
        source: [*]const Camera,
        sensor: frame.Area,
        optics: Lens,
        shading: ?*const [5]f64,
        mode: warp.Compression,

        fn rows(self: *const @This(), dst: [*][3]f32, y: usize, n: usize) !void {
            const x, const first, _, _ = self.sensor.active();
            if (warp.warpRows(self.source, self.sensor.w, self.sensor.h, x, first, dst, y, n, &self.optics, self.shading, self.mode) != 0)
                return error.InvalidLensCorrection;
        }
    };
    const shading = if (vignette) |*v| v else null;
    const projection = Projection{ .source = camera.ptr, .sensor = area, .optics = lens, .shading = shading, .mode = compression };
    const project = @import("warp_probe.zig").correct;
    if (compression == .general)
        try project(allocator, crop, width, &projection, Projection.rows, quantize)
    else
        try project(allocator, crop, width, &projection, Projection.rows, scaleWhite);
    return crop;
}

test "ZR white scaling rounds half to even and saturates after shading" {
    try std.testing.expectEqual(0, scaleWhite(-1.5));
    try std.testing.expectEqual(65535, scaleWhite(65600));
    try std.testing.expectEqual(7688, scaleWhite(7442));
    try std.testing.expectEqual(23062, scaleWhite(22326));
    try std.testing.expectEqual(15375, scaleWhite(14884));
    try std.testing.expectEqual(65535, scaleWhite(65535));
}

test "ZR controls require matched levels, gains and active even-power shading" {
    var info: [216]u8 = @splat(0);
    info[8] = 3;
    dng.field(&info, 10, .little, 6, 7, 116, 50);
    dng.field(&info, 22, .little, 9, 7, 36, 166);
    dng.field(&info, 34, .little, 10, 7, 14, 202);
    const v = info[50..166];
    @memcpy(v[0..6], "0100\x01\x01");
    dng.zrPair(v, 8, 88474, 4096);
    v[16] = 8;
    for ([_]i32{ 4, 0, -3, 0, 2, 0, 1, 0, 16 }, 0..) |n, i| dng.zrPair(v, 20 + 8 * i, n, 16);
    dng.zrPair(v, 96, 3, 8);
    @memcpy(info[202..206], "0100");
    for ([_]i32{ 10, 8, 5, 5 }, 0..) |gain, i| {
        dng.zrPair(&info, 166 + 8 * i, gain, 5);
        std.mem.writeInt(u16, info[206 + 2 * i ..][0..2], 1008, .little);
    }

    const records = try dng.Ifd.init(&info, .little, 8);
    const layout = dng.ZrLayout{ .root = records, .raw = records, .records = records, .lens = std.mem.zeroes(Lens) };
    const input = try metadata(layout);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 0.625 }, input.neutral);
    try std.testing.expectEqual([5]f64{ 1.0 / 16.0, 2.0 / 16.0, -3.0 / 16.0, 4.0 / 16.0, 3.0 / 8.0 }, input.vignette.?);
    try std.testing.expectError(error.InvalidDimensions, corrected(std.testing.allocator, frame.Area.fx, &.{}, input.lens, input.vignette, .lossless));

    v[4] = 2;
    try std.testing.expectError(error.UnsupportedNef, vignetteInfo(records));
    dng.zrPair(v, 96, 0, 1);
    try std.testing.expect((try metadata(layout)).vignette == null);
    v[4] = 1;
    try std.testing.expectError(error.UnsupportedNef, vignetteInfo(records));
    dng.zrPair(v, 96, 3, 8);

    // Unsupported shading is optional. Green and black levels are not.
    for ([_]usize{ 190, 212 }) |offset| {
        info[offset] ^= 1;
        try std.testing.expectError(error.UnsupportedNef, metadata(layout));
        info[offset] ^= 1;
    }
    for ([_]usize{ 54, 66, 78, 94, 110, 126, 134 }) |offset| {
        info[offset] ^= 1;
        const fallback = try metadata(layout);
        try std.testing.expect(fallback.vignette == null);
        info[offset] ^= 1;
    }
    dng.zrPair(v, 96, 9, 8);
    try std.testing.expectError(error.UnsupportedNef, vignetteInfo(records));
    dng.zrPair(v, 96, 1, 0);
    try std.testing.expectError(error.InvalidWarp, vignetteInfo(records));
    info[18] = 49;
    try std.testing.expect((try metadata(layout)).vignette == null);
    info[30] = 49;
    try std.testing.expectError(error.InvalidOffset, metadata(layout));
}
