//! Stored RGGB codes in lossless Canon DNG conversions.
//! Keep the entire sensor, including the margins outside ActiveArea.
const std = @import("std");
const dng = @import("dng_warp.zig");
const raw_noise = @import("raw_noise.zig");
const tile = @import("r6_tile.zig");
const Ifd = dng.Ifd;
const identity = @import("r6_identity.zig");
const Levels = identity.Levels;

pub const sensor_width = 7144;
pub const sensor_height = 4760;
const side = 256;
const model = "Canon EOS R6 Mark III\x00";

fn long(ifd: Ifd, tag: u16) !u32 {
    return dng.word(try ifd.read(tag, 4, 1), ifd.order);
}

// Crop and level tags are required here. Compare RATIONAL values exactly.
fn integers(ifd: Ifd, tag: u16, comptime expected: []const u32) !bool {
    const bytes = try ifd.read(tag, 5, expected.len);
    for (expected, 0..) |value, i| {
        const num = dng.word(bytes[i * 8 ..], ifd.order);
        const den = dng.word(bytes[i * 8 + 4 ..], ifd.order);
        if (den == 0 or num != @as(u64, value) * den) return false;
    }
    return true;
}

pub fn rawIfd(data: []const u8) !Ifd {
    const raw = try canonIfd(data, false);
    _ = try sensorLevels(try Ifd.root(data), raw);
    return raw;
}

const cr2 = @import("cr2_ifd.zig");

fn canonIfd(data: []const u8, comptime five: bool) !Ifd {
    const name = if (five) "Canon EOS 5D Mark IV\x00" else model;
    const root = try Ifd.root(data);
    if (try long(root, 254) != 1 or
        !std.mem.eql(u8, try root.read(271, 2, 6), "Canon\x00") or
        !std.mem.eql(u8, try root.read(272, 2, name.len), name) or
        !std.mem.eql(u8, try root.read(50708, 2, name.len), name) or
        !std.mem.eql(u8, try root.read(50706, 1, 4), if (five) "\x01\x04\x00\x00" else "\x01\x07\x00\x00")) return error.UnsupportedDng;
    _ = try @import("raw_rotation.zig").Rotation.fromRoot(root);

    for (root.rows) |*row| switch (dng.short(row, root.order)) {
        50706...50708, 50721...50724, 50727, 50728, 50730...50732, 50734, 50739, 50740, 50778, 50779, 50931, 50932, 50936...50939, 50964, 50965, 50981, 50982, 51041 => {},
        else => |tag| if (!dng.previewTag(tag)) return error.UnsupportedDng,
    };
    const children = try root.subIfds();
    const raw = try Ifd.init(data, root.order, dng.word(children, root.order));

    // Only the measured tiled layout. Exclude strips, reordered rows,
    // linearisation, masked areas and earlier opcode lists.
    for (raw.rows) |*row| switch (dng.short(row, raw.order)) {
        254, 256...259, 262, 277, 284, 322...325, 33421, 33422 => {},
        50710, 50711, 50713, 50714, 50717...50720, 50733, 50738, 50780, 50829, 51041 => {},
        51022 => if (five) try raw.optionalOpcodes(51022),
        else => |tag| if (!dng.descriptive(tag)) return error.UnsupportedDng,
    };

    const width = if (five) cr2.sensor_width else sensor_width;
    const height = if (five) cr2.sensor_height else sensor_height;
    if (try long(raw, 254) != 0 or try long(raw, 256) != width or try long(raw, 257) != height or
        !try raw.matches(258, &.{16}) or !try raw.matches(259, &.{7}) or !try raw.matches(262, &.{32803}) or
        !try raw.matches(277, &.{1}) or !try raw.matches(284, &.{1}) or
        try long(raw, 322) != side or try long(raw, 323) != side or
        !try raw.matches(33421, &.{ 2, 2 }) or !std.mem.eql(u8, try raw.read(33422, 1, 4), "\x00\x01\x01\x02") or
        !std.mem.eql(u8, try raw.read(50710, 1, 3), "\x00\x01\x02") or !try raw.matches(50711, &.{1}) or
        !try raw.matches(50713, &.{ 2, 2 }) or !try raw.unit(50718, &.{ 1, 1 }) or !try raw.unit(50780, &.{1}) or
        !try integers(raw, 50719, if (five) &.{ 0, 0 } else &.{ 10, 10 }) or !try integers(raw, 50720, if (five) &.{ cr2.width, cr2.height } else &.{ 6960, 4640 }))
        return error.UnsupportedDng;
    const active = try raw.read(50829, 4, 4);
    const bounds: [4]u32 = if (five) .{ cr2.top + cr2.crop_y, cr2.left + cr2.crop_x, cr2.sensor_height, cr2.sensor_width - cr2.crop_x } else .{ 98, 162, sensor_height, sensor_width };
    for (bounds, 0..) |v, i| {
        if (dng.word(active[i * 4 ..], raw.order) != v) return error.UnsupportedDng;
    }
    try readTiles(raw, ((width + side - 1) / side) * ((height + side - 1) / side), null);
    return raw;
}

// Older Canon conversions store NoiseProfile only in IFD0. Prefer the
// sensor's own coefficients when the converter writes both.
fn noiseProfile(root: Ifd, raw: Ifd) ?raw_noise.Model {
    return (raw_noise.fromDng(raw) catch null) orelse (raw_noise.fromDng(root) catch null);
}

pub const Calibration = struct {
    noise: ?raw_noise.Model = null,
    levels: Levels,
    rotation: @import("raw_rotation.zig").Rotation = .none,
    neutral: [3]f64,
    estimated_white: bool = false,
    diagonal: [3]f64,
    baseline: f64,
    signature: [:0]const u8,
};

fn rationals(root: Ifd, tag: u16, comptime T: type, comptime count: u32) ![count]f64 {
    const bytes = try root.read(tag, if (T == i32) 10 else 5, count);
    var values: [count]f64 = undefined;
    for (&values, 0..) |*value, i| {
        const num = std.mem.readInt(T, bytes[i * 8 ..][0..4], root.order);
        const den = std.mem.readInt(T, bytes[i * 8 + 4 ..][0..4], root.order);
        if (den <= 0) return error.UnsupportedDng;
        value.* = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
    }
    return values;
}

// Read IFD0 separately from the sensor layout and optical corrections.
pub fn calibration(data: []const u8) !Calibration {
    const root = try Ifd.root(data);
    const raw = try Ifd.init(data, root.order, dng.word(try root.subIfds(), root.order));
    var cal = try readCalibration(root, try sensorLevels(root, raw));
    cal.noise = noiseProfile(root, raw);
    cal.rotation = try @import("raw_rotation.zig").Rotation.fromRoot(root);
    return cal;
}

fn sensorLevels(root: Ifd, raw: Ifd) !Levels {
    return Levels.parse(dng.sensitivity(root) catch 0, try pedestal(raw), dng.short(try raw.read(50717, 3, 1), raw.order));
}

fn pedestal(raw: Ifd) !u16 {
    const tags = try raw.read(50714, 5, 4);
    const num = dng.word(tags, raw.order);
    const den = dng.word(tags[4..], raw.order);
    if (den == 0 or num % den != 0 or num / den > 65535) return error.UnsupportedDng;
    const black = num / den;
    for (1..4) |i| {
        const site = tags[i * 8 ..];
        const divisor = dng.word(site[4..], raw.order);
        if (divisor == 0 or dng.word(site, raw.order) != @as(u64, black) * divisor) return error.UnsupportedDng;
    }
    return @intCast(black);
}

fn readCalibration(root: Ifd, levels: Levels) !Calibration {
    for (root.rows) |*row| switch (dng.short(row, root.order)) {
        50729, 52530 => return error.UnsupportedDng, // AsShotWhiteXY or CameraCalibration3
        else => {},
    };
    if (!try root.unit(50727, &.{ 1, 1, 1 })) return error.UnsupportedDng;
    const first = try rationals(root, 50723, i32, 9);
    const second = try rationals(root, 50724, i32, 9);
    for (first, second, 0..) |a, b, i| {
        if (a != b or (if (i % 4 == 0) a <= 0 else a != 0)) return error.UnsupportedDng;
    }

    // The converter rounds AsShotNeutral to six places. Recover Canon's
    // integer gains relative to green exactly as in profile-probe.cpp.
    var neutral = try rationals(root, 50728, u32, 3);
    if (neutral[1] != 1) return error.UnsupportedDng;
    for ([_]usize{ 0, 2 }) |i| {
        if (neutral[i] == 0) return error.UnsupportedDng;
        const gain = @round(1024 / neutral[i]);
        if (gain < 1024 or gain > 16383 or @abs(1024 / gain - neutral[i]) > 6e-7) return error.UnsupportedDng;
        neutral[i] = 1024 / gain;
    }
    const signature = "com.adobe";
    if (!std.mem.eql(u8, try root.read(50931, 2, signature.len + 1), signature ++ "\x00")) return error.UnsupportedDng;
    const baseline = (try rationals(root, 50730, i32, 1))[0];
    if (baseline != levels.baseline()) return error.UnsupportedDng;
    return .{
        .levels = levels,
        .neutral = neutral,
        .diagonal = .{ first[0], first[4], first[8] },
        .baseline = baseline,
        .signature = signature,
    };
}

// All JPEGs decode to a full tile. Only the last column and row contain
// padding, beyond 232 valid columns and 152 valid rows respectively.
fn copyTile(pixels: []u16, width: usize, x: usize, y: usize, scratch: []const u16) void {
    const w = @min(side, width - x);
    const h = @min(side, pixels.len / width - y);
    for (0..h) |i| {
        @memcpy(pixels[(y + i) * width + x ..][0..w], scratch[i * side ..][0..w]);
    }
}

pub fn decode(allocator: std.mem.Allocator, data: []const u8) ![]u16 {
    return decodeTiles(allocator, try rawIfd(data), sensor_width, sensor_height);
}

fn readTiles(raw: Ifd, comptime n: usize, payloads: ?*[n][]const u8) !void {
    const offsets = try raw.read(324, 4, n);
    const counts = try raw.read(325, 4, n);
    var end: usize = 0;
    for (0..n) |i| {
        const start: usize = dng.word(offsets[i * 4 ..], raw.order);
        const count: usize = dng.word(counts[i * 4 ..], raw.order);
        // Offsets increase in raster order. TIFF alignment bytes after
        // the JPEG end marker are outside the recorded tile byte count.
        if (start < end or count == 0) return error.InvalidTiles;
        const jpeg = dng.region(raw.data, start, count) catch return error.DamagedFile;
        end = start + count;
        if (payloads) |out| out[i] = jpeg;
    }
}

fn decodeTiles(allocator: std.mem.Allocator, raw: Ifd, comptime width: usize, comptime height: usize) ![]u16 {
    const columns = (width + side - 1) / side;
    const rows = (height + side - 1) / side;
    const pixels = try allocator.alloc(u16, width * height);
    errdefer allocator.free(pixels);
    const Jobs = struct {
        payloads: [columns * rows][]const u8 = undefined,
        out: []u16,

        fn group(self: *const @This(), scratch: []u16, first: usize, stop: usize) !void {
            for (first..stop) |i| {
                try tile.decode(self.payloads[i], scratch);
                copyTile(self.out, width, i % columns * side, i / columns * side, scratch);
            }
        }
    };
    var jobs = Jobs{ .out = pixels };
    try readTiles(raw, jobs.payloads.len, &jobs.payloads);
    try @import("raw_blocks.zig").run(u16, allocator, side * side, jobs.payloads.len, &jobs, Jobs.group);
    return pixels;
}

pub const Five = struct {
    raw: Ifd,
    noise: ?raw_noise.Model,
    iso: u32,
    rotation: @import("raw_rotation.zig").Rotation,
    black: u16,
    white: u16,
    neutral: [3]f64,
    baseline: f64,

    pub fn read(data: []const u8) !Five {
        const raw = try canonIfd(data, true);
        const root = try Ifd.root(data);
        const black = try pedestal(raw);
        const white = dng.short(try raw.read(50717, 3, 1), raw.order);
        const neutral = try rationals(root, 50728, u32, 3);
        const baseline = (try rationals(root, 50730, i32, 1))[0];
        if (black < 256 or black > 4096 or white > cr2.white or white < black + 8192 or
            neutral[1] != 1 or @abs(baseline) > 2 or !try root.unit(50727, &.{ 1, 1, 1 })) return error.UnsupportedDng;
        for (neutral) |v| if (v < 0.05 or v > 2) return error.UnsupportedDng;
        return .{ .raw = raw, .noise = noiseProfile(root, raw), .iso = dng.sensitivity(root) catch 0, .rotation = try @import("raw_rotation.zig").Rotation.fromRoot(root), .black = black, .white = white, .neutral = neutral, .baseline = baseline };
    }

    /// Fill in the noise model of a file that has none.
    pub fn cameraFrame(self: *Five, allocator: std.mem.Allocator, shadows: ?*@import("raw_shadows.zig").Grid) ![][3]u16 {
        const raw = try decodeTiles(allocator, self.raw, cr2.sensor_width, cr2.sensor_height);
        defer allocator.free(raw);
        try checkBlack(raw, cr2.sensor_width, cr2.top, self.black);
        for (0..cr2.active_height) |y| {
            const start = (y + cr2.top) * cr2.sensor_width + cr2.left;
            for (raw[start..][0..cr2.active_width], raw[y * cr2.active_width ..][0..cr2.active_width]) |v, *dst| {
                if (v > cr2.white) return error.InvalidSample;
                dst.* = @min(v, self.white);
            }
        }
        const rgb = try allocator.alloc([3]u16, cr2.active_width * cr2.active_height);
        defer allocator.free(rgb);
        const bayer = @import("bayer.zig");
        if (shadows) |grid| try grid.capture(allocator, raw[cr2.crop_y * cr2.active_width + cr2.crop_x ..], cr2.active_width, cr2.width, cr2.height, self.black, self.white, self.rotation.sideways());
        try bayer.rggb(raw[0..rgb.len], cr2.active_width, cr2.active_height, rgb, self.neutral, self.black, self.white);
        bayer.restore(raw[0..rgb.len], rgb, cr2.active_width, @splat(self.black), self.white, null);
        if (self.noise == null and self.iso >= raw_noise.minimum_measured_iso) self.noise = raw_noise.measure(raw[0..rgb.len], rgb, cr2.active_width, self.black, self.white);
        const out = try allocator.alloc([3]u16, cr2.width * cr2.height);
        @import("canon_frame.zig").crop(rgb, cr2.active_width, out, cr2.width, cr2.height, if (self.rotation.sideways()) 8 else 1);
        return out;
    }
};

// Check optical black before compacting. Allow for wavelet rounding
// in C-RAW and isolated hot sites in either compression mode.
pub fn checkBlack(raw: []const u16, stride: usize, top: usize, black: u16) !void {
    return strip(raw, stride, top, 24, black);
}

// The outermost covered columns may have their own offset. Use a strip
// inside the recorded optical black boundary, before compacting the crop.
pub fn checkMasked(raw: []const u16, stride: usize, top: usize, end: usize, black: u16) !void {
    if (end < 24 or end > stride) return error.InvalidBlack;
    // Cropped samples can already contain image data at the inner edge.
    strip(raw, stride, top, end, black) catch return checkBlack(raw, stride, top, black);
}

fn strip(raw: []const u16, stride: usize, top: usize, end: usize, black: u16) !void {
    if (end > stride or top >= raw.len / stride) return error.InvalidBlack;
    // Test the median. At extended ISO individual covered sites can
    // be hundreds of codes from black, even with a stable pedestal.
    var below: usize = 0;
    var above: usize = 0;
    const height = raw.len / stride;
    for (top..height) |y| {
        for (raw[y * stride ..][end - 20 .. end]) |v| {
            below += @intFromBool(v < black -| 32);
            above += @intFromBool(v > black +| 32);
        }
    }
    if (@max(below, above) >= (height - top) * 10) return error.InvalidBlack;
}

// Only consult covered sites when the colour record is absent or
// inconsistent. A crop starting at the sensor origin has no such strip.
pub fn estimateBlack(raw: []const u16, stride: usize, top: usize, end: usize) u16 {
    if (end < 24 or end > stride or top >= raw.len / stride) return 0;
    // The inner edge can already contain subject detail. Measure the
    // same covered columns as checkBlack, skipping the four border sites.
    var histogram: [4097]u32 = @splat(0);
    const height = raw.len / stride;
    for (top..height) |y| {
        for (raw[y * stride ..][4..24]) |v| {
            if (v < histogram.len) histogram[v] += 1;
        }
    }
    var count: usize = 0;
    for (histogram, 0..) |n, code| {
        count += n;
        if (count > (height - top) * 10) return @intCast(code);
    }
    return 0;
}

test "Canon masked columns reject a false pedestal despite a plausible span" {
    var raw: [64 * 16]u16 = @splat(2048);
    for (0..16) |y| {
        for (4..12) |x| raw[y * 64 + x] -= 300;
        for (12..20) |x| raw[y * 64 + x] += 300;
        raw[y * 64 + 20] = 16000;
    }
    try std.testing.expectEqual(2048, estimateBlack(&raw, 64, 0, 24));
    try std.testing.expectEqual(0, estimateBlack(&raw, 64, 0, 0));
    try checkBlack(&raw, 64, 0, 2048);
    try std.testing.expectError(error.InvalidBlack, checkBlack(&raw, 64, 0, 512));
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.ExpectedDngAndNewOutputPath;
    const dir = std.Io.Dir.cwd();
    const data = try dir.readFileAlloc(init.io, args[1], arena, .limited(256 << 20));
    const pixels = try decode(arena, data);
    if (@import("builtin").target.cpu.arch.endian() == .big) {
        for (pixels) |*v| v.* = @byteSwap(v.*);
    }
    const file = try dir.createFile(init.io, args[2], .{ .exclusive = true });
    defer file.close(init.io);
    errdefer dir.deleteFile(init.io, args[2]) catch {};
    try file.writeStreamingAll(init.io, std.mem.sliceAsBytes(pixels));
}

test "R6 mosaic copies interleaved rows and drops right and bottom tile padding" {
    const w = side + sensor_width % side;
    const h = side + sensor_height % side;
    const pixels = try std.testing.allocator.alloc(u16, w * h);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0);
    var scratch: [side * side]u16 = undefined;
    for (&scratch, 0..) |*v, i| v.* = @intCast(i);
    copyTile(pixels, w, side, side, &scratch);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 3 }, pixels[side * w + side ..][0..4]);
    try std.testing.expectEqual(0, pixels[(h - 1) * w + side - 1]);
    try std.testing.expectEqual(151 * side + 231, pixels[pixels.len - 1]);
}

test "Canon DNG variance uses the sensor profile before the older file-wide profile" {
    var data: [76]u8 = @splat(0);
    for ([_]usize{ 8, 42 }, [_]f64{ 0.125, 0.25 }) |offset, shot| {
        data[offset] = 1;
        dng.field(&data, offset + 2, .little, 51041, 12, 2, @intCast(offset + 18));
        std.mem.writeInt(u64, data[offset + 18 ..][0..8], @bitCast(shot), .little);
    }
    const root = try Ifd.init(&data, .little, 8);
    const raw = try Ifd.init(&data, .little, 42);
    try std.testing.expectEqual(@as(f64, 0.125), noiseProfile(root, raw).?.variance(@splat(0.5))[1]);
    data[42] = 0;
    const unprofiled = try Ifd.init(&data, .little, 42);
    try std.testing.expectEqual(@as(f64, 0.0625), noiseProfile(root, unprofiled).?.variance(@splat(0.5))[1]);
}

test "R6 crop requires exact rational coordinates and rejects a missing tag" {
    var data: [42]u8 = @splat(0);
    data[8] = 1;
    dng.field(&data, 10, .little, 50719, 5, 2, 26);
    data[26] = 20;
    data[30] = 2;
    data[34] = 10;
    data[38] = 1;
    const raw = try Ifd.init(&data, .little, 8);
    try std.testing.expect(try integers(raw, 50719, &.{ 10, 10 }));
    data[26] = 21;
    try std.testing.expect(!try integers(raw, 50719, &.{ 10, 10 }));
    data[26] = 20;
    data[38] = 0;
    try std.testing.expect(!try integers(raw, 50719, &.{ 10, 10 }));
    try std.testing.expectError(error.MissingTag, integers(raw, 50720, &.{ 6960, 4640 }));
    try std.testing.expectError(error.InvalidHeader, decode(std.testing.allocator, &data));
}

test "R6 calibration recovers rounded gains and rejects inconsistent metadata" {
    var data: [296]u8 = @splat(0);
    @memcpy(data[0..8], "II*\x00\x08\x00\x00\x00");
    data[8] = 6;
    dng.field(&data, 10, .little, 50723, 10, 9, 86);
    dng.field(&data, 22, .little, 50724, 10, 9, 158);
    dng.field(&data, 34, .little, 50727, 5, 3, 230);
    dng.field(&data, 46, .little, 50728, 5, 3, 254);
    dng.field(&data, 58, .little, 50730, 10, 1, 278);
    dng.field(&data, 70, .little, 50931, 2, 10, 286);
    for (0..9) |i| {
        data[86 + i * 8] = if (i % 4 == 0) 10 else 0;
        data[90 + i * 8] = 10;
    }
    data[86] = 9;
    data[150] = 11;
    @memcpy(data[158..230], data[86..158]);
    for (0..6) |i| data[230 + 4 * i] = 1;
    for ([_]u32{ 500000, 1000000, 615385 }, 0..) |num, i| {
        std.mem.writeInt(u32, data[254 + i * 8 ..][0..4], num, .little);
        std.mem.writeInt(u32, data[258 + i * 8 ..][0..4], 1000000, .little);
    }
    data[278] = 26;
    data[282] = 100;
    @memcpy(data[286..], "com.adobe\x00");

    var moved = data ++ @as([78]u8, @splat(0));
    @memcpy(moved[296..], data[8..86]);
    @memset(moved[8..86], 0);
    std.mem.writeInt(u32, moved[4..8], 296, .little);
    try std.testing.expectError(error.InvalidOffset, calibration(moved[0 .. moved.len - 1]));
    dng.field(&moved, 298, .little, 330, 4, 1, 296);
    try std.testing.expectError(error.InvalidOffset, calibration(&moved));
    const result = try readCalibration(try Ifd.init(&data, .little, 8), try Levels.parse(100, 512, 13995));
    try std.testing.expectEqual([3]f64{ 0.5, 1, 1024.0 / 1664.0 }, result.neutral);
    try std.testing.expectEqual([3]f64{ 0.9, 1, 1.1 }, result.diagonal);
    try std.testing.expectEqual(@as(f64, 0.26), result.baseline);
    try std.testing.expectEqualStrings("com.adobe", result.signature);
    // Mismatched matrices, non-unit balance, wrong green, inexact gain,
    // zero baseline denominator and a missing signature terminator.
    for ([_]usize{ 86, 230, 262, 270, 282, 295 }, [_]u8{ 1, 1, 1, 2, 100, 1 }) |i, mask| {
        var bad = data;
        bad[i] ^= mask;
        try std.testing.expectError(error.UnsupportedDng, readCalibration(try Ifd.init(&bad, .little, 8), try Levels.parse(100, 512, 13995)));
    }
    const root = try Ifd.init(&data, .little, 8);
    try std.testing.expectError(error.UnsupportedDng, readCalibration(root, try Levels.parse(800, 2048, 14351)));
    data[278] = 36;
    try std.testing.expectError(error.UnsupportedDng, readCalibration(root, try Levels.parse(100, 512, 13995)));
    data[278] = 28;
    try std.testing.expectEqual(0.28, (try readCalibration(root, try Levels.parse(800, 2048, 14351))).baseline);
    data[278] = 30;
    try std.testing.expectEqual(0.30, (try readCalibration(root, try Levels.parse(160, 512, 14351))).baseline);
    data[278] = 26;
    data[94] = 1;
    data[166] = 1;
    try std.testing.expectError(error.UnsupportedDng, readCalibration(try Ifd.init(&data, .little, 8), try Levels.parse(100, 512, 13995)));
}

test "Canon cropped C-RAW checks the outer masked strip when inner columns have another offset" {
    var raw: [96 * 16]u16 = @splat(1990);
    for (0..16) |y| @memset(raw[y * 96 + 4 ..][0..20], 2048);
    try checkMasked(&raw, 96, 0, 60, 2048);
    try std.testing.expectEqual(2048, estimateBlack(&raw, 96, 0, 60));
    try std.testing.expectError(error.InvalidBlack, checkMasked(&raw, 96, 0, 60, 512));
}
