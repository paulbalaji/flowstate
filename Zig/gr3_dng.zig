// Original GR III DNG, with a single lossless RGGB strip. The
// default crop is relative to the active area, not the padded sensor.
const std = @import("std");
const dng = @import("dng_warp.zig");
const Ifd = dng.Ifd;

pub const sensor_width = 6112;
pub const sensor_height = 4064;
pub const active_width = 6020;
pub const active_height = 4024;
pub const left = 58;
pub const top = 28;
pub const crop_x = 10;
pub const crop_y = 12;
pub const width = 6000;
pub const height = 4000;

pub const Crop = struct {
    x: usize = crop_x,
    y: usize = crop_y,
    w: usize = width,
    h: usize = height,
};

pub const Input = struct {
    payload: []const u8,
    noise: ?@import("raw_noise.zig").Model = null,
    neutral: [3]f64,
    baseline: f64,
    black: u16,
    white: u16,
    orientation: u16,
    crop: Crop,

    pub fn dimensions(self: Input) [2]usize {
        return if (self.portrait()) .{ self.crop.h, self.crop.w } else .{ self.crop.w, self.crop.h };
    }

    pub fn portrait(self: Input) bool {
        return self.orientation == 6 or self.orientation == 8;
    }

    pub fn reverse(self: Input) bool {
        return self.orientation == 3 or self.orientation == 6;
    }
};

fn readCrop(raw: Ifd) !Crop {
    // Only centred 28, 35 and 50 mm frames on the full RGGB grid.
    inline for (.{ Crop{}, Crop{ .x = 610, .y = 412, .w = 4800, .h = 3200 }, Crop{ .x = 1330, .y = 892, .w = 3360, .h = 2240 } }) |area| {
        if (try longs(raw, 50719, &.{ @intCast(area.x), @intCast(area.y) }) and
            try longs(raw, 50720, &.{ @intCast(area.w), @intCast(area.h) })) return area;
    }
    return error.UnsupportedDng;
}

fn long(ifd: Ifd, tag: u16) !u32 {
    return dng.word(try ifd.read(tag, 4, 1), ifd.order);
}

fn longs(ifd: Ifd, tag: u16, comptime expected: []const u32) !bool {
    const bytes = try ifd.read(tag, 4, expected.len);
    for (expected, 0..) |v, i| if (dng.word(bytes[i * 4 ..], ifd.order) != v) return false;
    return true;
}

fn sensorLevels(raw: Ifd) ![2]u16 {
    const bytes = try raw.read(50714, 4, 4);
    const black = dng.word(bytes, raw.order);
    for (1..4) |i| if (dng.word(bytes[i * 4 ..], raw.order) != black) return error.UnsupportedDng;
    const white = try long(raw, 50717);
    // Uniform 14-bit RGGB. Digital gain raises the pedestal and
    // reserves roughly one to two pedestals at the bright end.
    if (black < 32 or black > 4096 or white > 16383 or white < black + 7680 or
        white + black > 16383 or white + 2 * black + 64 < 16383) return error.UnsupportedDng;
    return .{ @intCast(black), @intCast(white) };
}

fn asShot(root: Ifd) ![3]f64 {
    const bytes = try root.read(50728, 5, 3);
    var neutral: [3]f64 = undefined;
    for (&neutral, 0..) |*value, i| {
        const num = dng.word(bytes[i * 8 ..], root.order);
        const den = dng.word(bytes[i * 8 + 4 ..], root.order);
        if (num == 0 or num > den or (i == 1 and num != den)) return error.UnsupportedDng;
        // Match the probe's two single-precision roundings (DNG neutral,
        // then LibRaw cam_mul) before recovering the neutral in double.
        const ratio: f32 = @as(f32, @floatFromInt(num)) / @as(f32, @floatFromInt(den));
        if (ratio < 0.001) return error.UnsupportedDng;
        const gain: f32 = 1 / ratio;
        value.* = 1 / @as(f64, gain);
    }
    return neutral;
}

// Call after parse has verified A/D65 and unity AnalogBalance.
pub fn cameraProfile(data: []const u8) !@import("dcp.zig").Profile {
    const root = try Ifd.root(data);
    return .{
        .matrix1 = try dng.colourMatrix(root, 50721),
        .matrix2 = try dng.colourMatrix(root, 50722),
        .illuminant1 = 17,
        .illuminant2 = 21,
    };
}

// Read EXIF for import defaults or Monochrome contrast after validating the layout.
pub fn importIso(data: []const u8) !u32 {
    return dng.sensitivity(try Ifd.root(data));
}

pub fn parse(data: []const u8) !Input {
    const root = try Ifd.root(data);
    const orientation = dng.short(try root.read(274, 3, 1), root.order);
    if (try long(root, 254) != 1 or (orientation != 1 and orientation != 3 and orientation != 6 and orientation != 8) or
        !std.mem.eql(u8, try root.read(271, 2, 30), "RICOH IMAGING COMPANY, LTD.  \x00") or
        !std.mem.eql(u8, try root.read(272, 2, 20), "RICOH GR III       \x00") or
        !std.mem.eql(u8, try root.read(50708, 2, 13), "RICOH GR III\x00") or
        !std.mem.eql(u8, try root.read(50706, 1, 4), "\x01\x02\x00\x00"))
        return error.UnsupportedDng;

    // Decline additional calibration and alternate white balance.
    for (root.rows) |*row| switch (dng.short(row, root.order)) {
        50706, 50708, 50721, 50722, 50727, 50728, 50730...50732, 50734, 50740, 50778, 50779 => {},
        50707 => {
            const version = dng.word(try root.read(50707, 1, 4), .big);
            if (version < 0x01000000 or version > 0x01020000) return error.UnsupportedDng;
        },
        else => |tag| if (!dng.previewTag(tag)) return error.UnsupportedDng,
    };
    if (!try root.matches(50778, &.{17}) or !try root.matches(50779, &.{21}) or
        !try root.unit(50727, &.{ 1, 1, 1 }) or !try root.unit(50731, &.{1}) or
        !try root.unit(50732, &.{1}) or !try root.unit(50734, &.{1})) return error.UnsupportedDng;
    const exposure = try root.read(50730, 10, 1);
    const num = std.mem.readInt(i32, exposure[0..4], root.order);
    const den = std.mem.readInt(i32, exposure[4..8], root.order);
    if (den <= 0) return error.UnsupportedDng;
    const baseline = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
    if (@abs(baseline) > 4) return error.UnsupportedDng;

    const raw = try Ifd.init(data, root.order, dng.word(try root.subIfds(), root.order));
    if (try long(raw, 254) != 0) return error.UnsupportedDng;
    // Reject tiles, reordering, linearisation, black deltas and required opcodes.
    for (raw.rows) |*row| switch (dng.short(row, raw.order)) {
        254, 256...259, 262, 273, 277...279, 284, 33421, 33422 => {},
        50711, 50713, 50714, 50717...50720, 50733, 50738, 50829, 51041 => {},
        51022 => try raw.optionalOpcodes(51022),
        else => |tag| if (!dng.descriptive(tag)) return error.UnsupportedDng,
    };
    if (try long(raw, 256) != sensor_width or try long(raw, 257) != sensor_height or
        !try raw.matches(258, &.{14}) or !try raw.matches(259, &.{7}) or
        !try raw.matches(262, &.{32803}) or !try raw.matches(277, &.{1}) or
        try long(raw, 278) != sensor_height or !try raw.matches(284, &.{1}) or
        !try raw.matches(33421, &.{ 2, 2 }) or !std.mem.eql(u8, try raw.read(33422, 1, 4), "\x00\x01\x01\x02") or
        !try raw.matches(50711, &.{1}) or !try raw.matches(50713, &.{ 2, 2 }) or
        !try raw.unit(50718, &.{ 1, 1 }) or try long(raw, 50733) != 0 or
        !try longs(raw, 50829, &.{ top, left, top + active_height, left + active_width }))
        return error.UnsupportedDng;

    const black, const white = try sensorLevels(raw);
    const payload = dng.region(data, try long(raw, 273), try long(raw, 279)) catch return error.DamagedFile;
    if (!std.mem.startsWith(u8, payload, "\xff\xd8") or !std.mem.endsWith(u8, payload, "\xff\xd9"))
        return error.DamagedFile;
    return .{
        .payload = payload,
        .noise = @import("raw_noise.zig").fromDng(raw) catch null,
        .neutral = try asShot(root),
        .baseline = baseline,
        .black = black,
        .white = white,
        .orientation = orientation,
        .crop = try readCrop(raw),
    };
}

pub fn fixture() [660]u8 {
    var data: [660]u8 = @splat(0);
    @memcpy(data[0..8], "II*\x00\x08\x00\x00\x00");
    data[8] = 12;
    dng.field(&data, 10, .little, 254, 4, 1, 1);
    dng.field(&data, 22, .little, 271, 2, 30, 480);
    dng.field(&data, 34, .little, 272, 2, 20, 510);
    dng.field(&data, 46, .little, 274, 3, 1, 1);
    dng.field(&data, 58, .little, 330, 4, 2, 544);
    dng.field(&data, 70, .little, 50706, 1, 4, 0x201);
    dng.field(&data, 82, .little, 50708, 2, 13, 530);
    dng.field(&data, 94, .little, 50727, 5, 3, 552);
    dng.field(&data, 106, .little, 50728, 5, 3, 576);
    dng.field(&data, 118, .little, 50730, 10, 1, 600);
    dng.field(&data, 130, .little, 50778, 3, 1, 17);
    dng.field(&data, 142, .little, 50779, 3, 1, 21);
    data[176] = 21;
    dng.field(&data, 178, .little, 254, 4, 1, 0);
    dng.field(&data, 190, .little, 256, 4, 1, 6112);
    dng.field(&data, 202, .little, 257, 4, 1, 4064);
    dng.field(&data, 214, .little, 258, 3, 1, 14);
    dng.field(&data, 226, .little, 259, 3, 1, 7);
    dng.field(&data, 238, .little, 262, 3, 1, 32803);
    dng.field(&data, 250, .little, 273, 4, 1, 656);
    dng.field(&data, 262, .little, 277, 3, 1, 1);
    dng.field(&data, 274, .little, 278, 4, 1, 4064);
    dng.field(&data, 286, .little, 279, 4, 1, 4);
    dng.field(&data, 298, .little, 284, 3, 1, 1);
    dng.field(&data, 310, .little, 33421, 3, 2, 0x20002);
    dng.field(&data, 322, .little, 33422, 1, 4, 0x02010100);
    dng.field(&data, 334, .little, 50711, 3, 1, 1);
    dng.field(&data, 346, .little, 50713, 3, 2, 0x20002);
    dng.field(&data, 358, .little, 50714, 4, 4, 608);
    dng.field(&data, 370, .little, 50717, 4, 1, 16314);
    dng.field(&data, 382, .little, 50719, 4, 2, 624);
    dng.field(&data, 394, .little, 50720, 4, 2, 632);
    dng.field(&data, 406, .little, 50733, 4, 1, 0);
    dng.field(&data, 418, .little, 50829, 4, 4, 640);
    data[448] = 1;
    dng.field(&data, 450, .little, 254, 4, 1, 1);
    @memcpy(data[480..510], "RICOH IMAGING COMPANY, LTD.  \x00");
    @memcpy(data[510..530], "RICOH GR III       \x00");
    @memcpy(data[530..543], "RICOH GR III\x00");
    for ([_]u32{
        176, 448, 1,    1,    1,   1,   1,                          1,
        256, 678, 256,  256,  256, 442, @bitCast(@as(i32, -33177)), 65536,
        64,  64,  64,   64,   10,  12,  6000,                       4000,
        28,  58,  4052, 6078,
    }, 0..) |v, i| std.mem.writeInt(u32, data[544 + i * 4 ..][0..4], v, .little);
    @memcpy(data[656..], "\xff\xd8\xff\xd9");
    return data;
}

test "GR III reads the first SubIFD strip, signed baseline and probe camera neutral" {
    const data = fixture();
    const input = try parse(&data);
    try std.testing.expectEqualSlices(u8, data[656..], input.payload);
    try std.testing.expectEqual([3]f64{ 0.3775811209439528, 1, 0.5791855603514493 }, input.neutral);
    try std.testing.expectEqual(-0.5062408447265625, input.baseline);
    try std.testing.expectEqual(1, input.orientation);
    try std.testing.expectEqual([2]usize{ 6000, 4000 }, input.dimensions());
    try std.testing.expectEqual(64, input.black);
    try std.testing.expectEqual(16314, input.white);
    for (0..data.len) |end| {
        if (parse(data[0..end])) |_| return error.ExpectedRejection else |_| {}
    }
}

test "GR III accepts unmirrored rotations and rejects other orientations" {
    var data = fixture();
    for ([_]u8{ 6, 8 }) |orientation| {
        data[54] = orientation;
        const input = try parse(&data);
        try std.testing.expectEqual(orientation, input.orientation);
        try std.testing.expectEqual([2]usize{ 4000, 6000 }, input.dimensions());
    }
    data[54] = 3;
    try std.testing.expect((try parse(&data)).reverse());
    for ([_]u8{ 0, 2, 4, 5, 7, 9 }) |unsupported| {
        data[54] = unsupported;
        try std.testing.expectError(error.UnsupportedDng, parse(&data));
    }
}

test "GR III accepts intermediate gain but refuses implausible 14-bit spans" {
    var data = fixture();
    for ([_][2]u16{ .{ 64, 16313 }, .{ 128, 16253 }, .{ 768, 15000 }, .{ 4032, 12065 } }) |pair| {
        for (0..4) |i| std.mem.writeInt(u32, data[608 + i * 4 ..][0..4], pair[0], .little);
        dng.field(&data, 370, .little, 50717, 4, 1, pair[1]);
        const input = try parse(&data);
        try std.testing.expectEqual(pair[0], input.black);
        try std.testing.expectEqual(pair[1], input.white);
    }
    data = fixture();
    for ([_]u32{ 0, 64, 65, 12065, 16383, 16384, 0xffffffff }) |white| {
        dng.field(&data, 370, .little, 50717, 4, 1, white);
        try std.testing.expectError(error.UnsupportedDng, parse(&data));
    }
}

test "GR III rejects changed layout, calibration and strip bounds" {
    const original = fixture();
    var preview = original;
    preview[458] ^= 1;
    try std.testing.expectEqualSlices(u8, original[656..], (try parse(&preview)).payload);
    for ([_]usize{
        54,  78,  138, 150, 186, 198, 210, 222, 234, 246, 270, 282, 306,
        318, 330, 342, 354, 414, 480, 510, 530, 552, 584, 608, 620, 624,
        636, 640, 652,
    }) |offset| {
        var data = original;
        data[offset] ^= 1;
        try std.testing.expectError(error.UnsupportedDng, parse(&data));
    }
    for ([_]usize{ 576, 580, 604 }) |offset| {
        var data = original;
        @memset(data[offset..][0..4], 0);
        try std.testing.expectError(error.UnsupportedDng, parse(&data));
    }
    var data = original;
    dng.field(&data, 94, .little, 50723, 10, 9, 552);
    try std.testing.expectError(error.UnsupportedDng, parse(&data));
    data = original;
    data[176] += 1;
    for ([_]u16{ 700, 51041 }) |tag| {
        dng.field(&data, 430, .little, tag, 4, 1, 1);
        try std.testing.expectEqualSlices(u8, original[656..], (try parse(&data)).payload);
    }
    dng.field(&data, 430, .little, 51022, 7, 20, 448);
    @memset(data[448..468], 0);
    data[451] = 1;
    data[455] = 99;
    try std.testing.expectError(error.UnsupportedDng, parse(&data));
    data[463] = 1;
    _ = try parse(&data);
    for ([_]u16{ 50974, 51008, 51009, 52547 }) |tag| {
        dng.field(&data, 430, .little, tag, 4, 1, 1);
        try std.testing.expectError(error.UnsupportedDng, parse(&data));
    }
    data = original;
    data[659] = 0;
    try std.testing.expectError(error.DamagedFile, parse(&data));
    dng.field(&data, 250, .little, 273, 4, 1, 0xffffffff);
    try std.testing.expectError(error.DamagedFile, parse(&data));
    dng.field(&data, 250, .little, 273, 4, 2, 656);
    try std.testing.expectError(error.InvalidDirectory, parse(&data));
}

test "GR III ignores descriptive tags but rejects unknown adjustments and unsupported reader versions" {
    var data = fixture();
    data[8] += 1;
    @memmove(data[82..166], data[70..154]);
    dng.field(&data, 370, .little, 50717, 4, 1, 16312);
    const original = fixture();
    const control = try parse(&original);
    try std.testing.expectError(error.InvalidOffset, parse(data[0..165]));
    for ([_]u16{ 270, 315, 700, 33723, 34377, 50966, 50973, 51111, 59932 }) |tag| {
        dng.field(&data, 70, .little, tag, 1, 4, 1);
        const input = try parse(&data);
        try std.testing.expectEqualSlices(u8, control.payload, input.payload);
        try std.testing.expectEqual(control.neutral, input.neutral);
    }
    std.mem.writeInt(u32, data[544..548], 8, .little);
    try std.testing.expectError(error.InvalidOffset, parse(&data));
    @memcpy(data[544..548], original[544..548]);
    dng.field(&data, 70, .little, 65000, 1, 4, 1);
    try std.testing.expectError(error.UnsupportedDng, parse(&data));
    dng.field(&data, 70, .little, 274, 3, 1, 6);
    try std.testing.expectError(error.InvalidDirectory, parse(&data));
    @memcpy(data[70..82], data[82..94]);
    dng.field(&data, 82, .little, 50707, 1, 4, 0x201);
    _ = try parse(&data);
    data[91] = 3;
    try std.testing.expectError(error.UnsupportedDng, parse(&data));
    data[84] = 4;
    try std.testing.expectError(error.InvalidDirectory, parse(&data));
}

test "GR III reference import reads extended EXIF separately from sensor data" {
    var data: [702]u8 = @splat(0);
    data[0..660].* = fixture();
    _ = try parse(&data);
    try std.testing.expectError(error.MissingTag, importIso(&data));

    data[8] += 1;
    @memmove(data[82..166], data[70..154]);
    dng.field(&data, 70, .little, 34665, 4, 1, 660);
    data[660] = 1;
    dng.field(&data, 662, .little, 34855, 3, 1, 100);
    _ = try parse(&data);
    try std.testing.expectEqual(100, try importIso(&data));
    for ([_]u16{ 0, 65535 }) |bad| {
        dng.field(&data, 662, .little, 34855, 3, 1, bad);
        try std.testing.expectError(error.UnsupportedDng, importIso(&data));
        _ = try parse(&data);
    }
    data[660] = 2;
    dng.field(&data, 674, .little, 34866, 4, 1, 102400);
    try std.testing.expectEqual(102400, try importIso(&data));
    data[660] = 3;
    dng.field(&data, 686, .little, 34867, 4, 1, 80000);
    try std.testing.expectEqual(80000, try importIso(&data));
    dng.field(&data, 662, .little, 34855, 3, 2, 100);
    try std.testing.expectError(error.InvalidDirectory, importIso(&data));
    _ = try parse(&data);
    dng.field(&data, 70, .little, 34665, 4, 1, 0xffffffff);
    try std.testing.expectError(error.InvalidOffset, importIso(&data));
    _ = try parse(&data);
}

test "GR III requires unit DNG baseline sharpness when present" {
    var data = fixture();
    data[8] += 1;
    @memmove(data[142..166], data[130..154]);
    dng.field(&data, 130, .little, 50732, 5, 1, 468);
    data[468] = 1;
    data[472] = 1;
    _ = try parse(&data);
    data[468] = 2;
    try std.testing.expectError(error.UnsupportedDng, parse(&data));
}

test "GR III reads only centred recorded crops and swaps the cropped dimensions" {
    var data = fixture();
    for ([_][4]u32{ .{ 610, 412, 4800, 3200 }, .{ 1330, 892, 3360, 2240 } }) |area| {
        for (area, 0..) |v, i| std.mem.writeInt(u32, data[624 + 4 * i ..][0..4], v, .little);
        data[54] = 3;
        try std.testing.expectEqual([2]usize{ area[2], area[3] }, (try parse(&data)).dimensions());
        data[54] = 6;
        try std.testing.expectEqual([2]usize{ area[3], area[2] }, (try parse(&data)).dimensions());
        data[624] ^= 1;
        try std.testing.expectError(error.UnsupportedDng, parse(&data));
    }
}

test "GR III camera profile needs two signed matrices even when external rendering is possible" {
    const original = fixture();
    _ = try parse(&original);
    try std.testing.expectError(error.MissingTag, cameraProfile(&original));
    var bytes: [184]u8 = @splat(0);
    @memcpy(bytes[0..8], original[0..8]);
    bytes[8] = 2;
    dng.field(&bytes, 10, .little, 50721, 10, 9, 40);
    dng.field(&bytes, 22, .little, 50722, 10, 9, 112);
    for (0..18) |i| {
        const pos = 40 + 8 * i;
        bytes[pos] = if (i % 9 % 4 == 0) 1 else 0;
        bytes[pos + 4] = 1;
    }
    bytes[112] = 2;
    const p = try cameraProfile(&bytes);
    try std.testing.expectEqual(1.0, p.matrix1.?[0]);
    try std.testing.expectEqual(2.0, p.matrix2.?[0]);
    bytes[116] = 0;
    try std.testing.expectError(error.UnsupportedDng, cameraProfile(&bytes));
}
