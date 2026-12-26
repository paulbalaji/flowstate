// Apple linear RGB SubIFD in sensor order, before the embedded profile.
const std = @import("std");
const Rotation = @import("raw_rotation.zig").Rotation;
const dng = @import("dng_warp.zig");
const Ifd = dng.Ifd;
const models = @import("dcp_neutral.zig").iphone_models;

pub const Input = struct {
    rotation: Rotation,
    model: [:0]const u8,
    first: [9]f64,
    second: [9]f64,
    analog: [3]f64,
    baseline: f64,
    lut: [1024]u16,
    tiles: Tiles,
    jxl: bool,
    noise_profile: ?[2]f64,
};

fn long(ifd: Ifd, tag: u16) !u32 {
    return dng.word(try ifd.read(tag, 4, 1), .big);
}

// The image and each complete tile are bounded before allocation.
// Offsets remain borrowed only until the sensor has been unpacked.
pub const Tiles = struct {
    width: usize,
    height: usize,
    tw: usize,
    th: usize,
    count: usize,
    bytes: []const u8,
    offsets: []const u8,
    sizes: []const u8,

    pub fn init(raw: Ifd) !Tiles {
        const w: usize = try long(raw, 256);
        const h: usize = try long(raw, 257);
        const tw: usize = try long(raw, 322);
        const th: usize = try long(raw, 323);
        if (w < 8 or h < 8 or w > 65535 or h > 65535 or w * h > 100_000_000 or
            tw == 0 or th == 0 or w % tw != 0 or h % th != 0) return error.InvalidDimensions;
        const count: u32 = @intCast(w / tw * (h / th));
        const tiles = Tiles{ .width = w, .height = h, .tw = tw, .th = th, .count = count, .bytes = raw.data, .offsets = try raw.read(324, 4, count), .sizes = try raw.read(325, 4, count) };
        var end: usize = 0;
        for (0..count) |i| {
            const start: usize = dng.word(tiles.offsets[i * 4 ..], .big);
            const size: usize = dng.word(tiles.sizes[i * 4 ..], .big);
            if (start < end or size == 0) return error.InvalidOffset;
            _ = try dng.region(raw.data, start, size);
            end = start + size;
        }
        return tiles;
    }

    pub fn get(self: Tiles, i: usize) []const u8 {
        const start: usize = dng.word(self.offsets[i * 4 ..], .big);
        return self.bytes[start..][0..dng.word(self.sizes[i * 4 ..], .big)];
    }
};

pub fn noise(raw: Ifd) !?[2]f64 {
    if (raw.find(51041) == null) return null;
    const values = try raw.read(51041, 12, 2);
    var result: [2]f64 = undefined;
    for (&result, 0..) |*v, i| {
        v.* = @bitCast(std.mem.readInt(u64, values[i * 8 ..][0..8], .big));
        if (!std.math.isFinite(v.*) or v.* < 0) return error.UnsupportedDng;
    }
    return result;
}

pub fn module(root: Ifd) ![:0]const u8 {
    const entry = root.find(50708) orelse return error.MissingTag;
    const n = dng.word(entry[4..], root.order);
    if (n < 2 or n > 128) return error.UnsupportedDng;
    const bytes = try root.read(50708, 2, n);
    if (bytes[n - 1] != 0 or !std.mem.startsWith(u8, bytes, "iPhone")) return error.UnsupportedDng;
    // The comparison tool uses this as one component of a profile filename.
    for (bytes[0 .. n - 1]) |c| if (!std.ascii.isAlphanumeric(c) and c != ',' and c != ' ' and c != '-') return error.UnsupportedDng;
    return bytes[0 .. n - 1 :0];
}
pub fn rationals(root: Ifd, tag: u16, comptime T: type, comptime count: u32) ![count]f64 {
    const bytes = try root.read(tag, if (T == i32) 10 else 5, count);
    var values: [count]f64 = undefined;
    for (&values, 0..) |*value, i| {
        const num = std.mem.readInt(T, bytes[8 * i ..][0..4], root.order);
        const den = std.mem.readInt(T, bytes[8 * i + 4 ..][0..4], root.order);
        if (den <= 0) return error.UnsupportedDng;
        value.* = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
    }
    return values;
}

pub fn linearImage(root: Ifd) !Ifd {
    // Ignore any semantic masks, never treat one as a colour image.
    const sub_ifds = root.find(330) orelse return error.MissingTag;
    const count = dng.word(sub_ifds[4..], .big);
    if (count == 0 or count > 64) return error.InvalidDirectory;
    const children = try root.read(330, 4, count);
    const raw = try Ifd.init(root.data, .big, dng.word(children, .big));
    for (1..count) |i| {
        const mask = try Ifd.init(root.data, .big, dng.word(children[i * 4 ..], .big));
        if (try long(mask, 254) != 65540) return error.UnsupportedDng;
    }
    if (try long(raw, 254) != 0 or
        !try raw.matches(258, &.{ 10, 10, 10 }) or (!try raw.matches(259, &.{7}) and !try raw.matches(259, &.{52546})) or
        !try raw.matches(262, &.{34892}) or !try raw.matches(277, &.{3}) or
        !try raw.matches(284, &.{1}) or try long(raw, 322) != try long(raw, 323) or
        !try raw.matches(50714, &.{ 0, 0, 0 }) or !try raw.matches(50717, &.{ 65535, 65535, 65535 }))
        return error.UnsupportedDng;

    // Decline crops, opcodes, extra transforms and non-unsigned samples.
    for (raw.rows) |*row| switch (dng.short(row, .big)) {
        254, 256...259, 262, 277, 284, 322...325, 50712, 50714, 50717, 51041, 51110, 52525 => {},
        274 => if (try Rotation.fromRoot(raw) != try Rotation.fromRoot(root)) return error.UnsupportedDng,
        317 => if (!try raw.matches(317, &.{1})) return error.UnsupportedDng,
        339 => if (!try raw.matches(339, &.{ 1, 1, 1 })) return error.UnsupportedDng,
        else => return error.UnsupportedDng,
    };
    return raw;
}

// The name borrows the original bytes for the duration of the host lookup.
pub export fn sg_iphone_profile_model(bytes: [*]const u8, len: usize) ?[*:0]const u8 {
    if (parse(bytes[0..len])) |input| return input.model.ptr else |_| {}
    return (@import("iphone_mosaic.zig").parse(bytes[0..len]) catch return null).model.ptr;
}

pub export fn sg_iphone_dimensions(bytes: [*]const u8, len: usize, w: *usize, h: *usize) bool {
    const mosaic = @import("iphone_mosaic.zig");
    if (parse(bytes[0..len])) |input| {
        w.*, h.* = input.rotation.size(input.tiles.height, input.tiles.width);
    } else |_| {
        const input = mosaic.parse(bytes[0..len]) catch return false;
        w.*, h.* = input.rotation.size(input.width, input.height);
    }
    return true;
}

pub fn parse(data: []const u8) !Input {
    if (data.len < 8 or !std.mem.startsWith(u8, data, "MM\x00*")) return error.InvalidHeader;
    const offset: usize = dng.word(data[4..], .big);
    const root = try Ifd.init(data, .big, offset);
    const rotation = Rotation.fromRoot(root) catch return error.UnsupportedDng;
    if (dng.word(data[offset + 2 + root.rows.len * 12 ..], .big) != 0 or
        try long(root, 254) != 1 or
        (try root.read(50706, 1, 4))[0] != 1 or
        !std.mem.eql(u8, try root.read(271, 2, 6), "Apple\x00") or
        !std.mem.eql(u8, try root.read(50936, 2, 29), "Apple Embedded Color Profile\x00") or
        !try root.matches(50778, &.{17}) or !try root.matches(50779, &.{21}))
        return error.UnsupportedDng;
    for (root.rows) |*row| switch (dng.short(row, .big)) {
        254, 256...259, 262, 271...274, 277...279, 305, 306, 330, 34665, 34853 => {},
        50707 => {
            const version = dng.word(try root.read(50707, 1, 4), .big);
            if (version < 0x01000000 or version > 0x01070000) return error.UnsupportedDng;
        },
        50706, 50708, 50721, 50722, 50727, 50728, 50730, 50732, 50778, 50779, 50935, 50936, 50940 => {},
        else => return error.UnsupportedDng,
    };

    var input: Input = undefined;
    input.rotation = rotation.afterClockwise();
    input.model = try module(root);
    // iphoneNeutral validates both matrices before interpolating the white.
    input.first = try rationals(root, 50721, i32, 9);
    input.second = try rationals(root, 50722, i32, 9);
    input.analog = try rationals(root, 50727, u32, 3);
    input.baseline = (try rationals(root, 50730, i32, 1))[0];
    const neutral = try rationals(root, 50728, u32, 3);
    if (input.analog[0] <= 0 or input.analog[1] != 1 or input.analog[2] <= 0 or
        !std.mem.eql(f64, &neutral, &.{ 1, 1, 1 }) or @abs(input.baseline) > 32)
        return error.UnsupportedDng;

    const raw = try linearImage(root);
    const bytes = try raw.read(50712, 3, input.lut.len);
    for (&input.lut, 0..) |*entry, i| {
        entry.* = dng.short(bytes[2 * i ..], .big);
        if (i != 0 and entry.* <= input.lut[i - 1]) return error.UnsupportedDng;
    }
    if (input.lut[0] != 0 or input.lut[1023] != 65535) return error.UnsupportedDng;

    input.tiles = try Tiles.init(raw);
    input.jxl = try raw.matches(259, &.{52546});
    input.noise_profile = try noise(raw);
    return input;
}

pub fn fixture(name: []const u8) [3548]u8 {
    var data: [3548]u8 = @splat(0);
    @memcpy(data[0..8], "MM\x00*\x00\x00\x00\x08");
    data[9] = 15;
    dng.field(&data, 10, .big, 254, 4, 1, 1);
    dng.field(&data, 22, .big, 271, 2, 6, 420);
    dng.field(&data, 34, .big, 272, 2, 14, 426);
    dng.field(&data, 46, .big, 274, 3, 1, 6 << 16);
    dng.field(&data, 58, .big, 330, 4, 2, 504);
    dng.field(&data, 70, .big, 50706, 1, 4, 0x01060000);
    dng.field(&data, 82, .big, 50708, 2, @intCast(name.len + 1), 440);
    dng.field(&data, 94, .big, 50721, 10, 9, 512);
    dng.field(&data, 106, .big, 50722, 10, 9, 584);
    dng.field(&data, 118, .big, 50727, 5, 3, 656);
    dng.field(&data, 130, .big, 50728, 5, 3, 680);
    dng.field(&data, 142, .big, 50730, 10, 1, 704);
    dng.field(&data, 154, .big, 50778, 3, 1, 17 << 16);
    dng.field(&data, 166, .big, 50779, 3, 1, 21 << 16);
    dng.field(&data, 178, .big, 50936, 2, 29, 475);
    data[201] = 16;
    dng.field(&data, 202, .big, 254, 4, 1, 0);
    dng.field(&data, 214, .big, 256, 4, 1, 8064);
    dng.field(&data, 226, .big, 257, 4, 1, 6048);
    dng.field(&data, 238, .big, 258, 3, 3, 712);
    dng.field(&data, 250, .big, 259, 3, 1, 7 << 16);
    dng.field(&data, 262, .big, 262, 3, 1, 34892 << 16);
    dng.field(&data, 274, .big, 277, 3, 1, 3 << 16);
    dng.field(&data, 286, .big, 284, 3, 1, 1 << 16);
    dng.field(&data, 298, .big, 322, 4, 1, 1008);
    dng.field(&data, 310, .big, 323, 4, 1, 1008);
    dng.field(&data, 322, .big, 324, 4, 48, 2780);
    dng.field(&data, 334, .big, 325, 4, 48, 2972);
    dng.field(&data, 346, .big, 50712, 3, 1024, 730);
    dng.field(&data, 358, .big, 50714, 3, 3, 718);
    dng.field(&data, 370, .big, 50717, 3, 3, 724);
    dng.field(&data, 382, .big, 51110, 4, 1, 0);
    data[401] = 1;
    dng.field(&data, 402, .big, 254, 4, 1, 65540);

    @memcpy(data[420..426], "Apple\x00");
    @memcpy(data[426..440], "iPhone 18 Pro\x00");
    @memcpy(data[440..][0..name.len], name);
    @memcpy(data[475..504], "Apple Embedded Color Profile\x00");
    @memcpy(data[504..512], "\x00\x00\x00\xc8\x00\x00\x01\x90");
    for ([_]i32{
        1, -1, 0, 0, 1, 0, 0,  0, 1,
        1, 0,  0, 0, 1, 0, 0,  0, 2,
        2, 1,  3, 1, 1, 1, -1,
    }, 0..) |num, i| {
        std.mem.writeInt(i32, data[512 + 8 * i ..][0..4], num, .big);
        data[519 + 8 * i] = 1;
    }
    data[711] = 2;
    @memcpy(data[712..718], "\x00\x0a\x00\x0a\x00\x0a");
    @memset(data[724..730], 255);
    for (0..1024) |i| std.mem.writeInt(u16, data[730 + 2 * i ..][0..2], @intCast(i * 65535 / 1023), .big);
    for (0..48) |i| {
        std.mem.writeInt(u32, data[2780 + 4 * i ..][0..4], @intCast(3164 + 8 * i), .big);
        data[2975 + 4 * i] = 8;
        data[3164 + 8 * i] = @intCast(i);
    }
    return data;
}

test "iPhone modules preserve signed calibration and all 48 sensor-order tile spans" {
    for (models) |name| {
        const data = fixture(name);
        const input = try parse(&data);
        // A valid linear image alone lacks the embedded gain map and tone curve.
        try std.testing.expectEqual(@as(c_int, 1), @import("iphone_import.zig").sg_iphone_import_check(&data, data.len));
        try std.testing.expectEqualStrings(name, input.model);
        try std.testing.expectEqualStrings(name, std.mem.span(sg_iphone_profile_model(&data, data.len).?));
        try std.testing.expectEqual(-1, input.first[1]);
        try std.testing.expectEqual(2, input.second[8]);
        try std.testing.expectEqual([3]f64{ 2, 1, 3 }, input.analog);
        try std.testing.expectEqual(-0.5, input.baseline);
        try std.testing.expectEqual(64, input.lut[1]);
        try std.testing.expectEqual(65535, input.lut[1023]);
        for (0..input.tiles.count) |i| try std.testing.expectEqualSlices(u8, data[3164 + i * 8 ..][0..8], input.tiles.get(i));
    }
}

test "iPhone rejects unsafe module names, transforms, invalid calibration and non-increasing linearisation" {
    const front = fixture("iPhone19,2 ../camera");
    try std.testing.expectError(error.UnsupportedDng, parse(&front));
    try std.testing.expect(sg_iphone_profile_model(&front, front.len) == null);
    try std.testing.expect(sg_iphone_profile_model("", 0) == null);
    const valid = fixture(models[0]);
    for ([_]usize{ 55, 519, 671, 683, 711, 713, 719, 725, 733, 2777 }) |index| {
        var data = valid;
        data[index] = if (data[index] == 0) 1 else 0;
        try std.testing.expectError(error.UnsupportedDng, parse(&data));
    }
    var opcode = valid;
    dng.field(&opcode, 382, .big, 51009, 7, 4, 0);
    try std.testing.expectError(error.UnsupportedDng, parse(&opcode));
}

test "iPhone rejects truncated, overlapping or empty final tile" {
    var data = fixture(models[0]);
    try std.testing.expectError(error.InvalidOffset, parse(data[0 .. data.len - 1]));
    data[2971] -= 1;
    try std.testing.expectError(error.InvalidOffset, parse(&data));
    data[2971] += 1;
    data[3163] = 0;
    try std.testing.expectError(error.InvalidOffset, parse(&data));
}

test "iPhone checks the optional minimum reader version against DNG 1.7" {
    // Move the root to leave room for an extra directory entry.
    const base = fixture(models[0]);
    var data = base ++ @as([198]u8, @splat(0));
    const start = base.len;
    std.mem.writeInt(u32, data[4..8], start, .big);
    data[start + 1] = 16;
    @memcpy(data[start + 2 ..][0..72], base[10..82]);
    @memcpy(data[start + 86 ..][0..108], base[82..190]);
    dng.field(&data, start + 74, .big, 50707, 1, 4, 0x01030000);
    _ = try parse(&data);
    data[start + 82] = 2;
    try std.testing.expectError(error.UnsupportedDng, parse(&data));
}

test "iPhone checks the preview and raw orientation before using the clockwise gain map" {
    var bytes = fixture(models[0]);
    for ([_]u8{ 1, 3, 6, 8 }) |tag| {
        bytes[55] = tag;
        const input = try parse(&bytes);
        try std.testing.expectEqual((try Rotation.fromTag(tag)).afterClockwise(), input.rotation);
        try std.testing.expectEqual(tag == 6 or tag == 8, @import("raw_rotation.zig").sg_raw_portrait(&bytes, bytes.len));
    }
    bytes[55] = 7;
    try std.testing.expectError(error.UnsupportedDng, parse(&bytes));
}
