//! iPhone 18 Pro Bayer DNG. Synthetic coverage only. A single unsigned
//! 12-bit RGGB strip, either packed or stored in TIFF shorts.
const std = @import("std");
const dng = @import("dng_warp.zig");
const phone = @import("iphone_dng.zig");
const Rotation = @import("raw_rotation.zig").Rotation;
const Profile = @import("dcp.zig").Profile;
const Camera = [3]u16;
pub const width = 4032;
pub const height = 3024;

pub const Input = struct {
    rotation: Rotation,
    model: [:0]const u8,
    profile: Profile,
    neutral: [3]f64,
    baseline: f64,
    black: u16,
    strip: []const u8,
    order: std.lang.Endian,
    bits: u16,

    pub fn samples(self: Input, raw: []u16) !void {
        if (raw.len != width * height) return error.InvalidDimensions;
        try unpack(self.strip, self.order, self.bits, raw);
    }

    pub fn cameraFrame(self: Input, allocator: std.mem.Allocator) ![]Camera {
        const raw = try allocator.alloc(u16, width * height);
        defer allocator.free(raw);
        try self.samples(raw);
        const camera = try allocator.alloc(Camera, raw.len);
        errdefer allocator.free(camera);
        inline for (.{ 0, 64 }) |black| {
            if (self.black == black) {
                try @import("bayer.zig").rggb(raw, width, height, camera, self.neutral, black, 4095);
                return camera;
            }
        }
        return error.UnsupportedDng;
    }
};

fn unpack(bytes: []const u8, order: std.lang.Endian, bits: u16, raw: []u16) !void {
    if (bits == 12) {
        if (raw.len % 2 != 0 or bytes.len != raw.len / 2 * 3) return error.InvalidStrip;
        for (0..raw.len / 2) |i| {
            const pair = std.mem.readInt(u24, bytes[3 * i ..][0..3], .big);
            raw[i * 2] = @intCast(pair >> 12);
            raw[i * 2 + 1] = @intCast(pair & 4095);
        }
    } else {
        if (bits != 16 or bytes.len != raw.len * 2) return error.InvalidStrip;
        for (raw, 0..) |*sample, i| {
            sample.* = dng.short(bytes[i * 2 ..], order);
            if (sample.* > 4095) return error.InvalidSample;
        }
    }
}

fn number(ifd: dng.Ifd, tag: u16) !u32 {
    const field = ifd.find(tag) orelse return error.MissingTag;
    return switch (dng.short(field[2..], ifd.order)) {
        3 => dng.short(try ifd.read(tag, 3, 1), ifd.order),
        4 => dng.word(try ifd.read(tag, 4, 1), ifd.order),
        else => error.InvalidDirectory,
    };
}

pub fn parse(data: []const u8) !Input {
    return parseSize(data, width, height);
}

fn parseSize(data: []const u8, comptime w: usize, comptime h: usize) !Input {
    const order = try dng.byteOrder(data);
    const offset = dng.word(data[4..], order);
    const root = try dng.Ifd.init(data, order, offset);
    const end = @as(usize, offset) + 6 + root.rows.len * 12;
    const version = try root.read(50706, 1, 4);
    if (version[0] != 1 or version[1] < 3 or version[1] > 7 or
        dng.word(data[end - 4 ..], order) != 0 or
        !std.mem.eql(u8, try root.read(271, 2, 6), "Apple\x00") or
        !std.mem.eql(u8, try root.read(272, 2, 14), "iPhone 18 Pro\x00") or
        !try root.matches(50778, &.{17}) or !try root.matches(50779, &.{21}) or
        !try root.unit(50727, &.{ 1, 1, 1 })) return error.UnsupportedDng;
    const model = try phone.module(root);
    const rotation = try Rotation.fromRoot(root);
    var raw_end = end;
    const raw = if (root.find(330) != null) blk: {
        if (try number(root, 254) != 1) return error.UnsupportedDng;
        const child = dng.word(try root.read(330, 4, 1), order);
        const sub = try dng.Ifd.init(data, order, child);
        raw_end = @as(usize, child) + 6 + sub.rows.len * 12;
        if (child < end or dng.word(data[raw_end - 4 ..], order) != 0 or
            sub.find(274) != null or sub.find(330) != null) return error.UnsupportedDng;
        break :blk sub;
    } else root;
    // No embedded style, opcode lists, masked areas, additional calibration,
    // alternate CFA phase, cropping or gain correction in this layout.
    for ([_]dng.Ifd{ root, raw }) |ifd| {
        for (ifd.rows) |*row| switch (dng.short(row, order)) {
            254, 256...259, 262, 271...274, 277...279, 282, 283, 296, 305, 306, 330, 34665, 34853, 33421, 33422, 50706, 50707, 50708, 50714, 50717, 50721, 50722, 50727, 50728, 50730, 50778, 50779 => {},
            266, 284, 317, 339, 50711 => |tag| if (try number(ifd, tag) != 1) return error.UnsupportedDng,
            50713 => if (!try ifd.matches(50713, &.{ 1, 1 })) return error.UnsupportedDng,
            else => return error.UnsupportedDng,
        };
    }
    if ((raw.find(254) != null and try number(raw, 254) != 0) or
        try number(raw, 256) != w or try number(raw, 257) != h or try number(raw, 278) != h or
        !try raw.matches(259, &.{1}) or !try raw.matches(262, &.{32803}) or !try raw.matches(277, &.{1}) or
        !try raw.matches(33421, &.{ 2, 2 }) or !std.mem.eql(u8, try raw.read(33422, 1, 4), "\x00\x01\x01\x02") or
        try number(raw, 50717) != 4095) return error.UnsupportedDng;
    const black = if (raw.find(50714) != null) try number(raw, 50714) else 0;
    const bits = dng.short(try raw.read(258, 3, 1), order);
    if ((black != 0 and black != 64) or (bits != 12 and bits != 16)) return error.UnsupportedDng;
    const start = try number(raw, 273);
    const count = try number(raw, 279);
    if (start < raw_end or count != w * h * @as(usize, bits) / 8) return error.InvalidStrip;
    const strip = try dng.region(data, start, count);
    const neutral = try phone.rationals(root, 50728, u32, 3);
    const baseline = if (root.find(50730) != null) (try phone.rationals(root, 50730, i32, 1))[0] else 0;
    if (@abs(baseline) > 32 or neutral[1] != 1) return error.UnsupportedDng;
    for (neutral) |v| if (v < 0.001 or v > 1) return error.InvalidNeutral;
    const profile = Profile{
        .model = model,
        .matrix1 = try phone.rationals(root, 50721, i32, 9),
        .matrix2 = try phone.rationals(root, 50722, i32, 9),
        .illuminant1 = 17,
        .illuminant2 = 21,
    };
    _ = try @import("dcp_neutral.zig").adaptedForward(profile, neutral);
    return .{ .model = model, .profile = profile, .baseline = baseline, .neutral = neutral, .rotation = rotation, .black = @intCast(black), .bits = bits, .order = order, .strip = strip };
}

test "iPhone Bayer preserves native sites across packed and short strips and refuses partial pairs" {
    const expected = [_]u16{ 0, 4095, 64, 0xabc };
    var raw: [4]u16 = undefined;
    for ([_][]const u8{ "\x00\x0f\xff\x04\x0a\xbc", "\x00\x00\xff\x0f\x40\x00\xbc\x0a", "\x00\x00\x0f\xff\x00\x40\x0a\xbc" }, 0..) |bytes, index| {
        const order: std.lang.Endian = if (index == 2) .big else .little;
        const bits: u16 = if (index == 0) 12 else 16;
        for (0..bytes.len) |len| try std.testing.expectError(error.InvalidStrip, unpack(bytes[0..len], order, bits, &raw));
        try unpack(bytes, order, bits, &raw);
        try std.testing.expectEqual(expected, raw);
    }
    try std.testing.expectError(error.InvalidSample, unpack("\x10\x00\x00\x00\x00\x00\x00\x00", .big, 16, &raw));
}

test "iPhone Bayer DNG binds the strip, CFA and white point to the selected module" {
    const name = @import("dcp_neutral.zig").iphone_models[0];
    var data: [524]u8 = @splat(0);
    @memcpy(data[0..8], "II*\x00\x08\x00\x00\x00");
    const tags = [_][4]u32{
        .{ 256, 4, 1, 4 },                .{ 257, 4, 1, 2 },      .{ 258, 3, 1, 12 },        .{ 259, 3, 1, 1 },            .{ 262, 3, 1, 32803 },
        .{ 271, 2, 6, 300 },              .{ 272, 2, 14, 306 },   .{ 273, 4, 1, 512 },       .{ 274, 3, 1, 6 },            .{ 277, 3, 1, 1 },
        .{ 278, 4, 1, 2 },                .{ 279, 4, 1, 12 },     .{ 33421, 3, 2, 0x20002 }, .{ 33422, 1, 4, 0x02010100 }, .{ 50706, 1, 4, 0x401 },
        .{ 50708, 2, name.len + 1, 320 }, .{ 50717, 4, 1, 4095 }, .{ 50721, 10, 9, 344 },    .{ 50722, 10, 9, 416 },       .{ 50728, 5, 3, 488 },
        .{ 50778, 3, 1, 17 },             .{ 50779, 3, 1, 21 },
    };
    data[8] = tags.len;
    for (tags, 0..) |tag, i| dng.field(&data, 10 + 12 * i, .little, @intCast(tag[0]), @intCast(tag[1]), tag[2], tag[3]);
    @memcpy(data[300..320], "Apple\x00iPhone 18 Pro\x00");
    @memcpy(data[320..][0..name.len], name);
    for (0..21) |i| {
        data[344 + 8 * i] = @intFromBool(i >= 18 or i % 9 % 4 == 0);
        data[348 + 8 * i] = 1;
    }
    @memcpy(data[512..524], "\x00\x0f\xff\x04\x0a\xbc\x00\x0f\xff\x04\x0a\xbc");
    const input = try parseSize(&data, 4, 2);
    var samples: [8]u16 = undefined;
    try unpack(input.strip, input.order, input.bits, &samples);
    try std.testing.expectEqual([_]u16{ 0, 4095, 64, 0xabc, 0, 4095, 64, 0xabc }, samples);
    for (0..data.len) |i| {
        const expected: anyerror = if (i < 8) error.InvalidHeader else error.InvalidOffset;
        try std.testing.expectError(expected, parseSize(data[0..i], 4, 2));
    }
    for ([_]usize{ 3, 13, 16 }) |i| {
        var other = data;
        other[18 + 12 * i] ^= 1;
        try std.testing.expectError(error.UnsupportedDng, parseSize(&other, 4, 2));
    }
    data[18 + 12 * 7] = 1;
    data[19 + 12 * 7] = 0;
    try std.testing.expectError(error.InvalidStrip, parseSize(&data, 4, 2));
}
