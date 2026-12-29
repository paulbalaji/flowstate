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
    neutral: [3]f64,
};

fn short(bytes: []const u8, index: usize) u16 {
    return std.mem.readInt(u16, bytes[index * 2 ..][0..2], .little);
}

fn scalar(tiff: []const u8, tag: u16) !u16 {
    return short(try cr3.field(tiff, tag, 3, 1), 0);
}

fn long(tiff: []const u8, tag: u16) !u32 {
    return std.mem.readInt(u32, (try cr3.field(tiff, tag, 4, 1))[0..4], .little);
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
const Colour = struct { gains: usize, black: usize, ratio: u16 };

fn colourData(color: []const u8) !Colour {
    if (color.len < 2) return error.UnsupportedColorData;
    return switch (short(color, 0)) {
        17 => if (color.len == 1824 * 2) .{ .gains = 71, .black = 792, .ratio = 1100 } else error.UnsupportedColorData,
        18 => if (color.len == 1816 * 2) .{ .gains = 71, .black = 792, .ratio = 1100 } else error.UnsupportedColorData,
        33 => if (color.len == 3656 * 2) .{ .gains = 85, .black = 806, .ratio = 1100 } else error.UnsupportedColorData,
        48 => if (color.len == 3778 * 2) .{ .gains = 105, .black = 636, .ratio = 1100 } else error.UnsupportedColorData,
        64 => if (color.len == 4528 * 2) .{ .gains = 105, .black = 656, .ratio = 1100 } else error.UnsupportedColorData,
        66 => if (color.len == 3778 * 2) .{ .gains = 105, .black = 656, .ratio = 1060 } else error.UnsupportedColorData,
        else => error.UnsupportedColorData,
    };
}

fn sensorLevels(color: []const u8, iso: u32) !Levels {
    const record = try colourData(color);
    const i = record.black;
    var sites: [4]u16 = undefined;
    for (&sites, 0..) |*v, j| v.* = short(color, i + j);
    const black = std.mem.min(u16, &sites);
    const spread = std.mem.max(u16, &sites) - black;
    if (spread > 32 or (short(color, 0) == 66 and spread != 0)) return error.UnsupportedLevels;
    const normal = short(color, i + 4);
    const white = short(color, i + 5);
    if (normal <= black or normal > white or @abs(@as(i32, white) * 1000 - @as(i32, normal) * record.ratio) > normal) return error.UnsupportedLevels;
    var levels = try Levels.init(iso, black, white, normal);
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
    // The public TIFF directory can move inside CMT1. Maker records
    // keep their own fixed layout and offsets.
    const root = try @import("dng_warp.zig").Ifd.root(boxes.cmt1);
    const exif = boxes.cmt2;
    const maker = boxes.cmt3;
    const dng = @import("dng_warp.zig");
    const iso = if (dng.Ifd.init(exif, .little, 8)) |directory| dng.exifSensitivity(directory) catch 0 else |_| 0;
    if (!std.mem.eql(u8, try root.read(271, 2, 6), "Canon\x00")) return error.UnsupportedCamera;
    const settings = try cr3.shorts(maker, 1);
    if (settings.len < 8) return error.UnsupportedQuality;
    const quality: u16 = if (boxes.compressed) 7 else raw_quality;
    if (short(settings, 3) != quality) return error.UnsupportedQuality;
    const sensor = try cr3.field(maker, 0xe0, 3, 17);
    // SensorInfo stores inclusive left, top, right and bottom borders.
    const area = boxes.layout;
    if (short(sensor, 1) != area.sensor_width or short(sensor, 2) != area.sensor_height or
        short(sensor, 5) != area.left or short(sensor, 6) != area.top or
        short(sensor, 7) != area.left + area.width - 1 or short(sensor, 8) != area.top + area.height - 1 or
        try scalar(exif, 40962) != area.width or try scalar(exif, 40963) != area.height) return error.UnsupportedCrop;
    const levels = try sensorLevels(boxes.color, iso);
    const full = cr3.Layout{ .masked = 160, .sensor_width = 7144, .sensor_height = 4760, .top = 108, .left = 172, .width = 6960, .height = 4640 };
    const calibrated = std.meta.eql(area, full) and short(boxes.color, 0) == 66 and
        (long(maker, 0x10) catch 0) == model_id;
    const prime = if (calibrated) calibratedPrime(exif, maker, boxes.lens) catch null else null;
    return .{
        .calibrated = calibrated,
        .prime = prime,
        .neutral = try asShot(boxes.color),
        .levels = levels,
        .rotation = try Rotation.fromRoot(root),
    };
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
    try std.testing.expectEqual(14558, levels.white);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 2.0 / 3.0 }, try asShot(bytes));
    data[796] = 0;
    try std.testing.expectError(error.UnsupportedLevels, sensorLevels(bytes, 6400));
    data[72] = 0;
    try std.testing.expectError(error.UnsupportedNeutral, asShot(bytes));
    try std.testing.expectError(error.UnsupportedColorData, sensorLevels(bytes[0..1595], 100));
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
    data[809] = 0;
    try std.testing.expectError(error.UnsupportedLevels, sensorLevels(bytes, 100));
}
