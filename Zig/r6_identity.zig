//! CR3 sensor metadata. Calibration is selected after checking the file.
//! The container parser checks the 14-bit RGGB CMP1 and CDI1 crop boxes.
const std = @import("std");
const cr3 = @import("r6_container.zig");

pub const model_id = 0x80000518;
pub const raw_quality = 4;

// The RF20 has a measured detail adjustment. The optional distortion
// and shading experiment has calibration for three primes only.
const Prime = struct { name: [:0]const u8, mm: u16, id: u16 };
pub const rf20 = Prime{ .name = "RF20mm F1.4 L VCM", .mm = 20, .id = 327 };
const primes = [_]Prime{
    rf20,
    .{ .name = "RF45mm F1.2 STM", .mm = 45, .id = 330 },
    .{ .name = "RF50mm F1.4 L VCM", .mm = 50, .id = 325 },
};

// Canon switches optical black independently of specular white. Use
// the file's measured span, including at intermediate exposure indices.
// BaselineExposure is common to conversions with the same level pair.
pub const Levels = struct {
    iso: u32,
    black: u16,
    white: u16,
    headroom_ev: f64 = 0,
    offsets: [4]u16 = @splat(0),

    pub fn parse(iso: u32, black: u16, white: u16) !Levels {
        // Lossless DNGs retain specular white only. Recover normal white
        // for level pairs measured in the original version 66 files.
        const normal: u16 = if (black == 512 and white == 13995)
            13200
        else if ((black == 512 or black == 2048) and white == 14351)
            13535
        else
            white;
        return init(iso, black, white, normal);
    }

    fn init(iso: u32, black: u16, white: u16, normal: u16) !Levels {
        if (black < 256 or black > 4096 or white > 16383 or white < black + 10000) return error.UnsupportedLevels;
        // Meter diffuse tones against normal white after removing the pedestal.
        const headroom = @log2(@as(f64, @floatFromInt(white - black)) / @as(f64, @floatFromInt(normal - black)));
        return .{ .iso = iso, .black = black, .white = white, .headroom_ev = headroom };
    }

    pub fn baseline(self: Levels) f64 {
        if (self.black == 512 and self.white == 13995) return 0.26;
        return if (self.black < 1024) 0.30 else 0.28;
    }
};

const Rotation = @import("raw_rotation.zig").Rotation;

pub const Identity = struct {
    calibrated: bool,
    levels: Levels,
    rotation: Rotation,
    prime: ?u16,
    neutral: ?[3]f64,
};

fn short(bytes: []const u8, index: usize) u16 {
    return std.mem.readInt(u16, bytes[index * 2 ..][0..2], .little);
}

fn calibratedPrime(exif: []const u8, maker: []const u8, lens: []const u8) !?u16 {
    if (lens.len == 0) return null;
    if (lens.len != 1500) return error.UnsupportedLens;
    const file = try cr3.optionalField(maker, 0x93, 3, 91) orelse return null;
    const id = short(file, 61);
    inline for (primes) |prime| {
        if (id == prime.id) {
            const focal = try cr3.field(exif, 37386, 5, 1);
            const numerator = std.mem.readInt(u32, focal[0..4], .little);
            const denominator: u64 = std.mem.readInt(u32, focal[4..8], .little);
            if (denominator == 0 or numerator != prime.mm * denominator) return error.UnsupportedLens;
            const model = try cr3.field(exif, 42036, 2, prime.name.len + 1);
            if (short(lens, 598) != prime.mm or !std.mem.eql(u8, model, prime.name ++ "\x00"))
                return error.UnsupportedLens;
            return id;
        }
    }
    return null;
}

// Offsets in words, not bytes. Versions with different lengths must
// establish the locations independently before reading any gain or level.
const Colour = struct { words: usize, gains: usize, black: usize };

fn colourData(color: []const u8) !Colour {
    if (color.len < 2) return error.UnsupportedColorData;
    const layout: Colour = switch (short(color, 0)) {
        16 => .{ .words = 1820, .gains = 71, .black = 792 },
        17 => .{ .words = 1824, .gains = 71, .black = 792 },
        18, 19 => .{ .words = 1816, .gains = 71, .black = 792 },
        32 => .{ .words = 2024, .gains = 85, .black = 806 },
        33 => .{ .words = 3656, .gains = 85, .black = 806 },
        34 => .{ .words = 3973, .gains = 105, .black = 636 },
        48 => .{ .words = 3778, .gains = 105, .black = 636 },
        64 => .{ .words = 4528, .gains = 105, .black = 656 },
        65, 66 => .{ .words = 3778, .gains = 105, .black = 656 },
        0, 0xffff => return error.UnsupportedColorData,
        else => return error.UnsupportedVersion,
    };
    if (color.len != layout.words * 2) return error.UnsupportedColorData;
    return layout;
}

fn sensorLevels(color: []const u8, iso: u32) !Levels {
    const record = try colourData(color);
    const i = record.black;
    var sites: [4]u16 = undefined;
    for (&sites, 0..) |*v, j| v.* = short(color, i + j);
    const black = std.mem.min(u16, &sites);
    const strict = short(color, 0) == 66;
    const spread = std.mem.max(u16, &sites) - black;
    if (spread > 32 or (strict and spread != 0)) return error.UnsupportedLevels;
    const normal = short(color, i + 4);
    const white = short(color, i + 5);
    if (normal <= black or normal > white) return error.UnsupportedLevels;
    // Version 66 has a fixed 6% margin. Earlier records vary with
    // sensitivity, from identical whites up to a 10% margin.
    const margin = @as(u32, white - normal) * 1000;
    const scale: u32 = normal;
    if (margin > scale * 101 or (strict and (margin < scale * 59 or margin > scale * 61)))
        return error.UnsupportedLevels;
    // Earlier files contain detail above specular white. Keep every code
    // and meter against normal white. Equal whites give no headroom cue.
    if (white > 16383 or normal - black < 8192) return error.UnsupportedLevels;
    const limit = if (strict) white else 16383;
    var levels = try Levels.init(iso, black, limit, if (white == normal) limit else normal);
    for (&levels.offsets, sites) |*offset, v| offset.* = v - black;
    return levels;
}

fn asShot(color: []const u8) ![3]f64 {
    const i = (try colourData(color)).gains;
    const red = short(color, i);
    const blue = short(color, i + 3);
    if (short(color, i + 1) != 1024 or short(color, i + 2) != 1024 or
        red < 1024 or blue < 1024 or red > 16383 or blue > 16383) return error.UnsupportedNeutral;
    return .{ 1024 / @as(f64, @floatFromInt(red)), 1, 1024 / @as(f64, @floatFromInt(blue)) };
}

pub fn read(boxes: cr3.Container) !Identity {
    const dng = @import("dng_warp.zig");
    const exif = boxes.cmt2;
    const maker = boxes.cmt3;
    const iso = if (exif.len == 0) 0 else try dng.cameraIso(dng.Ifd.init(exif, .little, 8) catch return error.DamagedFile);
    const orientation = if (boxes.cmt1.len == 0) null else try dng.cameraSetting(Rotation.fromRoot(dng.Ifd.root(boxes.cmt1) catch return error.DamagedFile));
    const levels = if (boxes.color.len == 0) null else sensorLevels(boxes.color, iso) catch |err| switch (err) {
        error.UnsupportedVersion => return err,
        else => return error.DamagedFile,
    };
    const neutral = if (boxes.color.len == 0) null else asShot(boxes.color) catch return error.DamagedFile;
    const model = if (maker.len == 0) null else cr3.optionalField(maker, 0x10, 4, 1) catch return error.DamagedFile;
    const id = if (model) |v| dng.word(v, .little) else null;
    if (id == 0 or id == 0xffffffff) return error.DamagedFile;
    const full = cr3.Layout{ .masked = 160, .sensor_width = 7144, .sensor_height = 4760, .top = 108, .left = 172, .width = 6960, .height = 4640 };
    const calibrated = levels != null and neutral != null and orientation != null and
        std.meta.eql(boxes.layout, full) and short(boxes.color, 0) == 66 and
        id == model_id;
    return .{
        .calibrated = calibrated,
        .prime = if (calibrated) calibratedPrime(exif, maker, boxes.lens) catch null else null,
        .neutral = neutral,
        // A zero pedestal requests measurement from masked sensor sites.
        .levels = levels orelse .{ .iso = iso, .black = 0, .white = 16383 },
        .rotation = orientation orelse .none,
    };
}

test "CR3 unknown ColorData versions are unsupported, broken known ones are damaged" {
    var boxes = std.mem.zeroes(cr3.Container);
    boxes.color = &.{ 67, 0, 1, 0 };
    try std.testing.expectError(error.UnsupportedVersion, read(boxes));
    for ([_]u8{ 0, 66, 255 }) |v| {
        boxes.color = &.{ v, if (v == 255) @as(u8, 255) else 0, 1, 0 };
        try std.testing.expectError(error.DamagedFile, read(boxes));
    }
}

test "R6 version 66 retains As Shot integer gain precision and requires all four recorded black levels" {
    var bytes: [3778 * 2]u8 = @splat(0);
    bytes[0] = 66;
    for ([_]u16{ 1949, 1024, 1024, 1833 }, 105..) |value, i|
        std.mem.writeInt(u16, bytes[i * 2 ..][0..2], value, .little);
    for (656..660) |i| bytes[i * 2 + 1] = 2;
    std.mem.writeInt(u16, bytes[1320..1322], 13200, .little);
    std.mem.writeInt(u16, bytes[1322..1324], 13995, .little);
    try std.testing.expectEqual([3]f64{ 1024.0 / 1949.0, 1, 1024.0 / 1833.0 }, try asShot(&bytes));
    try std.testing.expectError(error.UnsupportedColorData, sensorLevels(bytes[0..1324], 100));
    try std.testing.expectEqual(0.26, (try sensorLevels(&bytes, 100)).baseline());
    for (656..662) |i| {
        bytes[i * 2 + 1] ^= 1;
        try std.testing.expectError(error.UnsupportedLevels, sensorLevels(&bytes, 100));
        bytes[i * 2 + 1] ^= 1;
    }
    for (656..660) |i| bytes[i * 2 + 1] = 8;
    std.mem.writeInt(u16, bytes[1320..1322], 13535, .little);
    std.mem.writeInt(u16, bytes[1322..1324], 14351, .little);
    for ([_]u32{ 0, 50, 100, 640, 8000, 12800, 102400 }) |iso| {
        const levels = try sensorLevels(&bytes, iso);
        try std.testing.expectEqual(iso, levels.iso);
        try std.testing.expectEqual(0.28, levels.baseline());
    }
}

test "R6 lossless conversions meter diffuse white like the original CR3" {
    var bytes: [3778 * 2]u8 = @splat(0);
    bytes[0] = 66;
    for ([_][4]u16{
        .{ 100, 512, 13200, 13995 },
        .{ 160, 512, 13535, 14351 },
        .{ 640, 2048, 13535, 14351 },
    }) |row| {
        const iso, const black, const normal, const white = row;
        for ([_]u16{ black, black, black, black, normal, white }, 656..) |v, i|
            std.mem.writeInt(u16, bytes[i * 2 ..][0..2], v, .little);
        const original = try sensorLevels(&bytes, iso);
        const converted = try Levels.parse(iso, black, white);
        try std.testing.expect(original.headroom_ev > 0);
        try std.testing.expectEqual(original.headroom_ev, converted.headroom_ev);
    }
    try std.testing.expectEqual(0, (try Levels.parse(640, 2048, 13995)).headroom_ev);
}

test "R6 CMT1 cannot read the camera model from its own directory or beyond the box" {
    const dng = @import("dng_warp.zig");
    var bytes: [48]u8 = @splat(0);
    @memcpy(bytes[0..8], "II*\x00\x1e\x00\x00\x00");
    bytes[30] = 1;
    dng.field(&bytes, 32, .little, 272, 2, 22, 8);
    const root = try dng.Ifd.root(&bytes);
    _ = try root.read(272, 2, 22);
    try std.testing.expectError(error.InvalidOffset, dng.Ifd.root(bytes[0..47]));
    bytes[40] = 9;
    try std.testing.expectError(error.InvalidOffset, root.read(272, 2, 22));
}

test "CR3 reads v18 As Shot and sensor levels at their own offsets" {
    var data: [1816]u16 = @splat(0);
    data[0] = 18;
    data[71..75].* = .{ 2048, 1024, 1024, 1536 };
    data[792..798].* = .{ 513, 513, 513, 513, 13235, 14558 };
    const bytes = std.mem.asBytes(&data);
    const levels = try sensorLevels(bytes, 6400);
    try std.testing.expectEqual(513, levels.black);
    try std.testing.expectEqual(16383, levels.white);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 2.0 / 3.0 }, try asShot(bytes));
    data[796] = 0;
    try std.testing.expectError(error.UnsupportedLevels, sensorLevels(bytes, 6400));
    data[72] = 0;
    try std.testing.expectError(error.UnsupportedNeutral, asShot(bytes));
    try std.testing.expectError(error.UnsupportedColorData, sensorLevels(bytes[0..1595], 100));
}

test "CR3 meters normal white even with a smaller specular margin" {
    var data: [3778]u16 = @splat(0);
    data[0] = 48;
    data[636..642].* = .{ 512, 512, 512, 512, 12535, 13036 };
    const bytes = std.mem.asBytes(&data);
    const levels = try sensorLevels(bytes, 100);
    try std.testing.expectEqual(16383, levels.white);
    try std.testing.expectApproxEqAbs(@as(f64, 12535 - 512), (16383 - 512) / @exp2(levels.headroom_ev), 1e-8);
    data[640] = 10000;
    try std.testing.expectError(error.UnsupportedLevels, sensorLevels(bytes, 100));
}

test "CR3 v33 normalises individual black levels in RGGB order" {
    var data: [3656]u16 = @splat(0);
    data[0] = 33;
    data[85..89].* = .{ 2048, 1024, 1024, 2048 };
    data[806..812].* = .{ 510, 508, 509, 510, 12735, 14008 };
    const bytes = std.mem.asBytes(&data);
    const levels = try sensorLevels(bytes, 100);
    try std.testing.expectEqual(508, levels.black);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 0.5 }, try asShot(bytes));
    // A pair of identical white codes gives no measured headroom.
    data[811] = data[810];
    const fallback = try sensorLevels(bytes, 100);
    try std.testing.expectEqual(16383, fallback.white);
    try std.testing.expectEqual(levels.offsets, fallback.offsets);
    try std.testing.expectEqual(levels.black, fallback.black);
    data[809] = 0;
    try std.testing.expectError(error.UnsupportedLevels, sensorLevels(bytes, 100));
}

test "CR3 missing maker records leave As Shot for estimation" {
    const file = try read(.{
        .layout = .{ .masked = 0, .sensor_width = 80, .sensor_height = 64, .left = 0, .top = 0, .width = 80, .height = 64 },
        .compressed = false,
        .tiles = 1,
        .grid = false,
        .cmt1 = "",
        .cmt2 = "",
        .cmt3 = "",
        .color = "",
        .lens = "",
        .corrections = "",
        .raw = "",
    });
    try std.testing.expect(!file.calibrated);
    try std.testing.expect(file.neutral == null);
    try std.testing.expectEqual(16383, file.levels.white);
    try std.testing.expectEqual(.none, file.rotation);
}

test "CR3 checks the gain and black records independently" {
    const layouts = [_][3]u16{
        .{ 16, 1820, 71 },  .{ 17, 1824, 71 },  .{ 18, 1816, 71 },  .{ 19, 1816, 71 },
        .{ 32, 2024, 85 },  .{ 33, 3656, 85 },  .{ 34, 3973, 105 }, .{ 48, 3778, 105 },
        .{ 64, 4528, 105 }, .{ 65, 3778, 105 }, .{ 66, 3778, 105 },
    };
    for (layouts) |layout| {
        const version, const length, const start = layout;
        var data: [4528]u16 = @splat(0);
        data[0] = version;
        data[start..][0..4].* = .{ 2048, 1024, 1024, 1536 };
        const bytes = std.mem.sliceAsBytes(data[0..length]);
        try std.testing.expectEqual([3]f64{ 0.5, 1, 2.0 / 3.0 }, try asShot(bytes));
        try std.testing.expectError(error.UnsupportedLevels, sensorLevels(bytes, 100));
        try std.testing.expectError(error.UnsupportedColorData, asShot(bytes[0 .. bytes.len - 2]));
        data[start + 2] = 0;
        try std.testing.expectError(error.UnsupportedNeutral, asShot(bytes));
    }
}
