//! Per-channel correction from the R6 Mark III conversion when present.
const std = @import("std");
const dng = @import("dng_warp.zig");
const identity = @import("r6_identity.zig");
const container = @import("r6_container.zig");
const mosaic = @import("r6_mosaic.zig");

pub const Geometry = struct {
    planes: [3][4]f64,
    radius: f64,
    wide: bool,
    corrected: bool = true,
};

pub const uncorrected = Geometry{
    .planes = @splat(.{ 1, 0, 0, 0 }),
    .radius = std.math.hypot(@as(f64, 3492), 2332),
    .wide = false,
    .corrected = false,
};

pub fn read(data: []const u8) !Geometry {
    // rawIfd checks the model, ISO, orientation, active area and default crop.
    const raw = try mosaic.rawIfd(data);
    const root = try dng.Ifd.init(data, .little, 8);
    const exif = try dng.Ifd.init(data, .little, dng.word(try root.read(34665, 4, 1), .little));
    try checkIndex(exif, try dng.importIso(root));
    const wide = try wideLens(exif, maker(root));
    if (raw.find(51022) == null) return uncorrected;
    return geometry(try raw.read(51022, 7, 184), wide);
}

// SensitivityType 2 identifies RecommendedExposureIndex as the ISO source.
fn checkIndex(exif: dng.Ifd, iso: u16) !void {
    if (!(exif.matches(34864, &.{2}) catch false)) return;
    const index = exif.read(34866, 4, 1) catch return;
    if (dng.word(index, .little) != iso) return error.UnsupportedDng;
}

// Only interpret the observed Adobe MakN wrapper, little-endian with original
// offset 8. Other conversions may omit private data or store a different block.
fn maker(root: dng.Ifd) ?[]const u8 {
    const bytes = root.read(50740, 1, 23052) catch return null;
    if (!std.mem.startsWith(u8, bytes, "Adobe\x00MakN\x00\x00\x59\xfeII\x00\x00\x00\x08")) return null;
    return bytes[12..];
}

fn checkMaker(tiff: []const u8, wide: bool) !void {
    if (try container.optionalField(tiff, 0x10, 4, 1)) |model|
        if (dng.word(model, .little) != identity.model_id) return error.UnsupportedDng;
    if (try container.optionalField(tiff, 1, 3, 73)) |settings|
        if (dng.short(settings[6..], .little) != identity.raw_quality) return error.UnsupportedQuality;
    if (try container.optionalField(tiff, 0x93, 3, 91)) |file|
        if (wide != (dng.short(file[122..], .little) == identity.rf20.id)) return error.UnsupportedLens;
}

fn wideLens(exif: dng.Ifd, note: ?[]const u8) !bool {
    const name = identity.rf20.name ++ "\x00";
    const wide = std.mem.eql(u8, exif.read(42036, 2, name.len) catch "", name);
    if (note) |tiff| try checkMaker(tiff, wide);
    if (wide) {
        const focal = try exif.read(37386, 5, 1);
        const den: u64 = dng.word(focal[4..], .little);
        if (den == 0 or dng.word(focal, .little) != identity.rf20.mm * den) return error.UnsupportedLens;
    }
    return wide;
}

fn parameter(op: []const u8, index: usize) f64 {
    return @bitCast(std.mem.readInt(u64, op[24 + index * 8 ..][0..8], .big));
}

const header = [_]u32{ 1, 1, 0x01030000, 0, 164, 3 };

fn geometry(op: []const u8, wide: bool) !Geometry {
    for (header, 0..) |word, i| {
        if (dng.word(op[i * 4 ..], .big) != word) return error.InvalidWarp;
    }
    var planes: [3][4]f64 = undefined;
    for (&planes, 0..) |*plane, channel| {
        for (0..6) |j| {
            const value = parameter(op, channel * 6 + j);
            if (!std.math.isFinite(value)) return error.InvalidWarp;
            if (j < 4) plane[j] = value else if (value != 0) return error.InvalidWarp;
        }
    }
    if (!std.mem.eql(f64, &planes[1], &.{ 1, 0, 0, 0 })) return error.InvalidWarp;

    // The 6960 x 4640 crop starts at (10, 10) inside the active area.
    // Measure the radius to the farthest active corner, not the crop edge.
    const cx = parameter(op, 18) * 6982;
    const cy = parameter(op, 19) * 4662;
    if (cx != 3490 or cy != 2330) return error.InvalidCenter;
    return .{ .planes = planes, .radius = std.math.hypot(6982 - cx, 4662 - cy), .wide = wide };
}

fn put(op: []u8, index: usize, value: f64) void {
    std.mem.writeInt(u64, op[24 + index * 8 ..][0..8], @bitCast(value), .big);
}

test "R6 warp keeps the Bayer grid and uses the far active corner" {
    var op: [184]u8 = @splat(0);
    for (header, 0..) |word, i| std.mem.writeInt(u32, op[i * 4 ..][0..4], word, .big);
    for (0..3) |i| put(&op, i * 6, 1);
    put(&op, 1, -0.0002);
    put(&op, 15, 0.0001);
    put(&op, 18, 3490.0 / 6982.0);
    put(&op, 19, 2330.0 / 4662.0);
    const result = try geometry(&op, true);
    try std.testing.expect(result.wide);
    try std.testing.expectEqual(@as(f64, -0.0002), result.planes[0][1]);
    try std.testing.expectEqual(@as(f64, 0.0001), result.planes[2][3]);
    try std.testing.expectApproxEqAbs(@as(f64, 4199.081804394861), result.radius, 1e-10);

    for ([_]usize{ 4, 7, 17 }) |index| {
        var bad = op;
        put(&bad, index, 0.001);
        try std.testing.expectError(error.InvalidWarp, geometry(&bad, false));
    }
    var bad = op;
    put(&bad, 2, std.math.nan(f64));
    try std.testing.expectError(error.InvalidWarp, geometry(&bad, false));
    bad = op;
    bad[15] = 1; // Optional opcode.
    try std.testing.expectError(error.InvalidWarp, geometry(&bad, false));
    put(&op, 18, 0.5);
    try std.testing.expectError(error.InvalidCenter, geometry(&op, false));
}

test "R6 conversion selects RF20 detail without requiring a listed lens" {
    var data: [80]u8 = @splat(0);
    data[8] = 2;
    dng.field(&data, 10, .little, 37386, 5, 1, 38);
    data[38] = 20;
    data[42] = 1;
    const name = identity.rf20.name ++ "\x00";
    dng.field(&data, 22, .little, 42036, 2, name.len, 46);
    @memcpy(data[46..][0..name.len], name);
    const exif = try dng.Ifd.init(&data, .little, 8);
    try std.testing.expect(try wideLens(exif, null));
    data[38] = 24;
    try std.testing.expectError(error.UnsupportedLens, wideLens(exif, null));
    data[46] = 'X';
    try std.testing.expect(!try wideLens(exif, null));
    data[8] = 0;
    try std.testing.expect(!try wideLens(try dng.Ifd.init(&data, .little, 8), null));
}

test "R6 conversion rejects contradictory Canon quality, body and RF lens metadata" {
    var note: [374]u8 = @splat(0);
    try checkMaker(&note, false); // Optional tags omitted.
    note[8] = 3;
    dng.field(&note, 10, .little, 1, 3, 73, 46);
    dng.field(&note, 22, .little, 0x10, 4, 1, 0x80000518);
    dng.field(&note, 34, .little, 0x93, 3, 91, 192);
    note[52] = 4;
    std.mem.writeInt(u16, note[314..316], 330, .little);
    try checkMaker(&note, false);
    try std.testing.expectError(error.UnsupportedLens, checkMaker(&note, true));
    note[52] = 7;
    try std.testing.expectError(error.UnsupportedQuality, checkMaker(&note, false));
    note[52] = 4;
    note[30] ^= 1;
    try std.testing.expectError(error.UnsupportedDng, checkMaker(&note, false));
}

test "R6 checks a declared RecommendedExposureIndex when present" {
    var data: [38]u8 = @splat(0);
    data[8] = 1;
    dng.field(&data, 10, .little, 34864, 3, 1, 2);
    try checkIndex(try dng.Ifd.init(&data, .little, 8), 100);
    data[8] = 2;
    dng.field(&data, 22, .little, 34866, 4, 1, 100);
    const exif = try dng.Ifd.init(&data, .little, 8);
    try checkIndex(exif, 100);
    try std.testing.expectError(error.UnsupportedDng, checkIndex(exif, 640));
    std.mem.writeInt(u32, data[30..34], 640, .little);
    try checkIndex(exif, 640);
    try std.testing.expectError(error.UnsupportedDng, checkIndex(exif, 100));
    data[18] = 0;
    try checkIndex(exif, 100);
}
