//! Nikon strip decoding and calibrated ZR reconstruction. Keep the full mosaic for lens correction.
const std = @import("std");
const pages = @import("pages.zig");
const bayer = @import("bayer.zig");
const Camera = @import("sample.zig").Camera;
const wrap = @import("sample.zig").wrap;
const Mosaic = @import("mosaic.zig").Mosaic;

pub const DirectionMode = bayer.DirectionMode;
pub const width = 6064;
pub const height = 4040;
pub const crop = Area.fx.active();

// The active area and the requested output size are independent.
pub const Area = struct {
    w: usize,
    h: usize,
    top: usize,
    left: usize = 8,

    pub const fx = Area{ .w = width, .h = height, .top = 4 };
    pub fn checked(w: usize, h: usize, bounds: [4]usize) !Area {
        const left, const top, const width_active, const height_active = bounds;
        // The projection and RGGB reconstruction both require a centred,
        // even crop. Bound work before allocating from untrusted TIFF sizes.
        if (w > 12000 or h > 12000 or w * h > 64000000 or
            width_active < 64 or height_active < 64 or
            (width_active | height_active) & 1 != 0 or
            width_active + 2 * left != w or height_active + 2 * top != h)
            return error.UnsupportedNef;
        return .{ .w = w, .h = h, .top = top, .left = left };
    }

    pub fn active(self: Area) [4]usize {
        return .{ self.left, self.top, self.w - 2 * self.left, self.h - 2 * self.top };
    }
};

// Nikon F0, 14-bit lossless. Each row gives the signed difference
// categories for canonical prefixes of the same length, from 2 to 8 bits.
const jpeg = @import("lossless_jpeg.zig");
const codes = blk: {
    const groups = [_][]const u4{
        &.{7}, &.{ 6, 8, 5, 9 }, &.{ 4, 10 }, &.{ 3, 11 }, &.{ 12, 2, 0 }, &.{1}, &.{ 13, 14 },
    };
    var table: [256]jpeg.Code = undefined;
    var start: usize = 0;
    for (groups, 2..) |group, bits| {
        for (group) |category| {
            const end = start + (table.len >> bits);
            @memset(table[start..end], jpeg.Code.init(bits, category));
            start = end;
        }
    }
    std.debug.assert(start == table.len);
    break :blk table;
};

// NEFInfo record 14 carries the same F0 data as MakerNote 0x96.
// Accept four 2048 predictors and a 34-byte trailer on this layout.
pub fn supported(compression: []const u8) bool {
    return compression.len == 46 and std.mem.startsWith(u8, compression, "F0\x00\x08\x00\x08\x00\x08\x00\x08\x22\x00");
}

fn unpack(payload: []const u8, compression: []const u8, w: usize, raw: []u16) !void {
    if (!supported(compression)) return error.UnsupportedNef;
    try jpeg.decodeF0(&codes, payload, w, raw);
}

pub fn decode(area: Area, payload: []const u8, compression: []const u8, raw: []u16) !void {
    if (raw.len != area.w * area.h) return error.InvalidDimensions;
    try unpack(payload, compression, area.w, raw);
}

fn reconstruct(allocator: std.mem.Allocator, mosaic: Mosaic, pixels: []Camera, directions: DirectionMode) !void {
    try bayer.demosaic(mosaic, pixels);
    const relative = try pages.buffer(allocator, Camera, pixels.len);
    defer pages.discard(allocator, relative);
    try bayer.relativeWithDirections(mosaic, relative, directions);
    bayer.restore(mosaic, pixels, @splat(1008), relative);
}

pub fn cameraFrame(allocator: std.mem.Allocator, area: Area, payload: []const u8, compression: []const u8, neutral: [3]f64, directions: DirectionMode, noise: ?*?@import("raw_noise.zig").Model, iso: u32, found: ?*@import("raw_shadows.zig").Grid) ![]Camera {
    const sensor = @import("raw_shadows.zig");
    const raw = try sensor.unpack(found, sensor.filled, .{ allocator, area.w * area.h, decode, .{ area, payload, compression } });
    defer pages.discard(allocator, raw);
    const mosaic = try Mosaic.init(allocator, raw, area.w, area.h, 1008, 16383, neutral, found);
    const pixels = try fromMosaic(allocator, mosaic, directions);
    errdefer pages.discard(allocator, pixels);
    if (noise) |model| {
        const n = @import("raw_noise.zig");
        model.* = if (iso >= n.minimum_measured_iso) try n.measure(mosaic, pixels) else n.estimate(mosaic);
    }
    return pixels;
}

pub fn fromMosaic(allocator: std.mem.Allocator, mosaic: Mosaic, directions: DirectionMode) ![]Camera {
    const pixels = try pages.buffer(allocator, Camera, mosaic.samples.len);
    errdefer pages.discard(allocator, pixels);
    try reconstruct(allocator, mosaic, pixels, directions);
    return pixels;
}

const fixture = blk: {
    var record: [46]u8 = @splat(0);
    @memcpy(record[0..12], "F0\x00\x08\x00\x08\x00\x08\x00\x08\x22\x00");
    break :blk record;
};

test "ZR F0 decodes all fifteen difference categories and predicts both row phases" {
    var bytes: [36]u8 = undefined;
    const data = try std.fmt.hexToBytes(&bytes, "fbf7d793223d403f7015ffb0075fff9001fd000ff8003fe7feff7ffffc001fdfcfbefbef");
    var raw: [24]u16 = undefined;
    try unpack(data, &fixture, 6, &raw);
    try std.testing.expectEqualSlices(u16, &.{
        2048, 2049, 2046,  2053,  2054, 2037,
        2080, 1984, 2208,  1728,  2720, 704,
        4096, 6145, 12288, 16383, 4096, 1,
        2081, 1983, 2081,  1983,  2081, 1983,
    }, &raw);
    for (0..data.len) |n| try std.testing.expectError(error.Truncated, unpack(data[0..n], &fixture, 6, &raw));
    bytes[bytes.len - 1] &= 0xfe;
    try std.testing.expectError(error.InvalidPadding, unpack(data, &fixture, 6, &raw));
}

test "ZR F0 requires the known record, complete strip and valid photosites" {
    var raw: [4]u16 = undefined;
    const flat = "\xfb\xef\xbe";
    try unpack(flat, &fixture, 2, &raw);
    try std.testing.expectEqual([4]u16{ 2048, 2048, 2048, 2048 }, raw);
    try std.testing.expectError(error.InvalidDimensions, decode(Area.fx, flat, &fixture, &raw));
    try std.testing.expectError(error.UnsupportedNef, unpack(flat, fixture[0..45], 2, &raw));
    for ([_]usize{ 0, 3, 5, 7, 9, 10 }) |i| {
        var bad = fixture;
        bad[i] ^= 1;
        try std.testing.expectError(error.UnsupportedNef, unpack(flat, &bad, 2, &raw));
    }
    try std.testing.expectError(error.InvalidPadding, unpack(flat ++ "\xff", &fixture, 2, &raw));
    try std.testing.expectError(error.InvalidSample, unpack("\xf1\xff\xfe\xfb\xef", &fixture, 2, &raw));
    try std.testing.expectError(error.InvalidSample, unpack("\xff\xe0\x03\xef\xbe", &fixture, 2, &raw));
}

test "ZR paired reconstruction truncates only measured sites and rounds missing channels half up" {
    const neutral = [3]f64{ 0.55, 1, 0.72 };
    var raw: [12 * 8]u16 = undefined;
    for (&raw, 0..) |*sample, i| sample.* = @intCast(1008 + (937 * i) % 15376);
    // 3279 scales to 9680 in single precision and 9679 after double truncation.
    raw[0..4].* = .{ 1007, 1008, 1010, 3279 };
    raw[12..14].* = .{ 1012, 16383 };
    var pixels: [raw.len][3]u16 = undefined;
    try reconstruct(std.testing.allocator, .of(&raw, 12, raw.len / 12, 1008, 16383, neutral), wrap(&pixels), .local);
    try std.testing.expectEqual(0, pixels[0][0]);
    try std.testing.expectEqual(0, pixels[1][1]);
    try std.testing.expectEqual(8, pixels[2][0]);
    try std.testing.expectEqual(9680, pixels[3][1]);
    try std.testing.expectEqual(17, pixels[12][1]);
    try std.testing.expectEqual(65535, pixels[13][2]);
    var a: [raw.len][3]u16 = undefined;
    var b: [raw.len][3]u16 = undefined;
    const mosaic = @import("mosaic.zig").Mosaic.of(&raw, 12, 8, 1008, 16383, neutral);
    try bayer.demosaic(mosaic, wrap(&a));
    try bayer.relativeWithDirections(mosaic, wrap(&b), .local);
    var odd = false;
    for (pixels, a, b, 0..) |pixel, first, second, i| {
        for (0..3) |c| {
            if (c == (i & 1) + ((i / 12) & 1)) continue;
            const sum = @as(u32, first[c]) + second[c];
            odd = odd or sum & 1 != 0;
            try std.testing.expectEqual((sum + 1) / 2, @as(u32, pixel[c]));
        }
    }
    try std.testing.expect(odd);
}

test "ZR shared directions preserve red curvature and measured sites" {
    const w = 10;
    const r = 4 * w + 4;
    const neutral = [3]f64{ 0.40, 1, 0.72 };
    var raw: [w * w]u16 = @splat(3000);
    var local: [raw.len][3]u16 = undefined;
    var shared: [raw.len][3]u16 = undefined;

    // Identical horizontal and vertical proposals isolate the curvature
    // term. Applying the Q3 red floor would change the shared result.
    raw[r] += 300;
    try reconstruct(std.testing.allocator, .of(&raw, w, raw.len / w, 1008, 16383, neutral), wrap(&local), .local);
    try reconstruct(std.testing.allocator, .of(&raw, w, raw.len / w, 1008, 16383, neutral), wrap(&shared), .shared);
    try std.testing.expectEqual(local[r][1], shared[r][1]);

    // A green impulse on one axis separates the two proposals.
    raw[r + 1] += 4000;
    try reconstruct(std.testing.allocator, .of(&raw, w, raw.len / w, 1008, 16383, neutral), wrap(&local), .local);
    try reconstruct(std.testing.allocator, .of(&raw, w, raw.len / w, 1008, 16383, neutral), wrap(&shared), .shared);
    try std.testing.expect(shared[r][1] > local[r][1]);
    for (local, shared, 0..) |a, b, i| {
        const channel = (i & 1) + ((i / w) & 1);
        try std.testing.expectEqual(a[channel], b[channel]);
    }
}

test "NEF 12-bit F0 takes its prediction from each site in the record" {
    var record = fixture;
    record[10] = 32;
    for (0..4) |i| std.mem.writeInt(u16, record[2 + 2 * i ..][0..2], @intCast(512 + i), .little);
    var raw: [8]u16 = undefined;
    // Eight zero differences (11110) in two phases.
    const flat = "\xf7\xbd\xef\x7b\xde";
    try predict(flat, &record, 4, &raw, 4095);
    try std.testing.expectEqual([8]u16{ 512, 513, 512, 513, 514, 515, 514, 515 }, raw);
    // With zero differences a narrower raster still predicts valid samples.
    try std.testing.expectError(error.InvalidStrip, predict(flat ++ flat, &record, 4, &raw, 4095));
    for (0..flat.len) |n| try std.testing.expectError(error.Truncated, predict(flat[0..n], &record, 4, &raw, 4095));
}

// Nikon predictive streams carry four starting samples in row-phase order.
// F0 predicts sample codes. D-space predicts indices into a piecewise
// linear curve, switching to coarser differences partway down the strip.
// Prefixes derived from signed differences in public 12-bit and 14-bit mosaics.
const lossless12 = prefixes(&.{ &.{5}, &.{ 4, 6, 3, 7 }, &.{ 2, 8 }, &.{ 1, 9, 0 }, &.{10}, &.{ 11, 12 } });
const curved14 = prefixes(&.{ &.{5}, &.{ 6, 4, 7, 8 }, &.{ 3, 9, 2 }, &.{1}, &.{0}, &.{10}, &.{11}, &.{12} });
const curved = prefixes(&.{ &.{5}, &.{ 4, 3, 6, 2, 7 }, &.{1}, &.{0}, &.{8}, &.{9}, &.{15}, &.{10} });
const coarse = prefixes(&.{ &.{6}, &.{ 5, 5, 5, 5, 5 }, &.{4}, &.{3}, &.{2}, &.{1}, &.{0} });

const coarse14 = prefixes(&.{ &.{8}, &.{ 7, 7, 7, 7, 7 }, &.{6}, &.{5}, &.{4}, &.{3}, &.{2}, &.{1}, &.{0} });

fn prefixes(comptime groups: []const []const u4) [1024]jpeg.Code {
    var result: [1024]jpeg.Code = @splat(.{});
    var start: usize = 0;
    for (groups, 2..) |group, bits| {
        const size = result.len >> bits;
        for (group) |category| {
            if (category != 15) @memset(result[start..][0..size], jpeg.Code.init(bits, category));
            start += size;
        }
    }
    return result;
}

const Curve = struct { count: usize, split: usize };

fn linearise(record: []const u8, curve: *[16384]u16, rows: usize, white: u16, order: std.lang.Endian) !Curve {
    // Both early records store every output code. DX puts another
    // header before its four seeds.
    if (record.len == 3290 or record.len == 1412) {
        const dx = record.len == 3290;
        const count: usize = if (dx) 567 else 683;
        const start: usize = if (dx) 2122 else 12;
        if (white != 4095 or !std.mem.startsWith(u8, record, if (dx) "DX" else "D\x10") or
            std.mem.readInt(u16, record[start - 2 ..][0..2], order) != count) return error.UnsupportedNef;
        var last: u16 = 0;
        for (curve[0..count], 0..) |*entry, i| {
            const code = std.mem.readInt(u16, record[start + 2 * i ..][0..2], order);
            if (code < last or code > white) return error.InvalidCurve;
            entry.* = code;
            last = code;
        }
        if (curve[0] != 0 or last != white) return error.InvalidCurve;
        return .{ .count = count, .split = rows };
    }
    if (record.len != 624 or record[0] != 'D' or (record[1] != 32 and record[1] != 64) or
        std.mem.readInt(u16, record[10..12], order) != 257) return error.UnsupportedNef;
    const split = std.mem.readInt(u16, record[562..564], order);
    if (split > rows) return error.UnsupportedNef;
    // D@ has one quarter as many possible indices as sensor codes.
    const range = @as(usize, white) + 1;
    const count = if (record[1] == 64) range / 4 else range;
    const stride = count / 256;
    var last = std.mem.readInt(u16, record[12..14], order);
    if (last != 0) return error.InvalidCurve;
    for (0..256) |i| {
        const next = std.mem.readInt(u16, record[14 + i * 2 ..][0..2], order);
        if (next < last or next > white) return error.InvalidCurve;
        for (0..stride) |j| curve[i * stride + j] = @intCast(last + (next - last) * j / stride);
        last = next;
    }
    if (last != white and !(white == 16383 and record[1] == 32 and last == 16380)) return error.InvalidCurve;
    return .{ .count = count, .split = if (split == 0) rows else split };
}

fn predict(bytes: []const u8, record: []const u8, w: usize, raw: []u16, white: u16) !void {
    return predictOrdered(bytes, record, w, raw, white, .little, 0);
}

const Predictor = struct {
    lossless: bool,
    split: usize,
    last: i32,
    seed: [2][2]i32,
};

// Add checks the same seeds, knots and split row without reading any differences.
pub fn predictor(record: []const u8, white: u16, order: std.lang.Endian, rows: usize, curve: *[16384]u16) !Predictor {
    if (white != 4095 and white != 16383) return error.UnsupportedNef;
    const lossless = record.len == 46 and std.mem.startsWith(u8, record, "F0") and std.mem.readInt(u16, record[10..12], order) == @as(u16, if (white == 16383) 34 else 32);
    const bounds = if (lossless) Curve{ .count = @as(usize, white) + 1, .split = rows } else try linearise(record, curve, rows, white, order);
    const seeds = if (record.len == 3290) record[2112..] else record[2..];
    const last: i32 = @intCast(bounds.count);
    const split = bounds.split;
    var seed: [2][2]i32 = undefined;
    for (0..4) |i| {
        const sample = std.mem.readInt(u16, seeds[2 * i ..][0..2], order);
        if (sample >= last) return error.InvalidSample;
        seed[i / 2][i % 2] = sample;
    }
    return .{ .lossless = lossless, .split = split, .last = last, .seed = seed };
}

pub fn predictOrdered(bytes: []const u8, record: []const u8, w: usize, raw: []u16, white: u16, order: std.lang.Endian, extra_rows: usize) !void {
    if (w == 0 or w % 2 != 0 or raw.len % w != 0) return error.InvalidDimensions;
    var curve: [16384]u16 = undefined;
    const rows = raw.len / w;
    const layout = try predictor(record, white, order, rows, &curve);
    const lossless = layout.lossless;
    const split = layout.split;
    const last = layout.last;
    var seed = layout.seed;
    var scan = jpeg.Scan{ .rest = bytes };
    for (0..rows) |y| {
        const table = if (lossless) &lossless12 else if (white == 16383)
            (if (y < split) &curved14 else &coarse14)
        else if (y < split) &curved else &coarse;
        // After the split, the prefix selects both the stored amplitude
        // and the number of omitted low bits. Restore the bin midpoint.
        const shifts: [8]u3 = if (white == 16383) .{ 0, 0, 5, 4, 3, 2, 0, 0 } else .{ 3, 3, 5, 3, 2, 1, 0, 0 };
        var prior = seed[y % 2];
        for (raw[y * w ..][0..w], 0..) |*sample, x| {
            const shift = if (y < split) 0 else shifts[try scan.prefix(3)];
            const value = if (lossless and white == 16383) try scan.difference(false, 8, 14, &codes) else try scan.difference(false, 10, 12, table);
            const step = @as(i32, 1) << shift;
            const half = @divTrunc(step, 2);
            const delta = value * step + (if (value < 0) -half else half);
            const prediction = prior[x % 2] + delta;
            const margin: i32 = if (y < split) 0 else 16;
            if (prediction < -margin or prediction >= last + margin) return error.InvalidSample;
            prior[x % 2] = prediction;
            if (x < 2) seed[y % 2][x] = prediction;
            sample.* = if (lossless) @intCast(prediction) else if (prediction >= last) white else curve[@intCast(@max(0, prediction))];
        }
    }
    // A shorter width can still predict valid samples on a flat image.
    // Allow final word padding and only the extra rows declared by the
    // strip. A difference takes at most 22 bits including its prefix.
    if (scan.rest.len * 8 + scan.available > 31 + extra_rows * w * 22) return error.InvalidStrip;
}

// Nikon stores the low-order bits first, including the high bits of
// a sample shared with the next one. Row padding is outside the samples.
pub fn packedPitch(comptime bits: u5, aligned: bool, length: usize, w: usize, h: usize) !usize {
    const group = if (bits == 14) 4 else 2;
    const unit = if (bits == 14) 7 else 3;
    if (w == 0 or w % group != 0) return error.InvalidDimensions;
    const size = w / group * unit;
    const pitch = if (aligned) std.mem.alignForward(usize, size, 16) else size;
    const expected = pitch * h;
    // A whole extra group could belong to a longer row.
    if (length < expected or length - expected >= unit) return error.InvalidStrip;
    return pitch;
}

pub fn packedRows(comptime bits: u5, aligned: bool, bytes: []const u8, w: usize, pixels: []u16) !void {
    const group = if (bits == 14) 4 else 2;
    const unit = if (bits == 14) 7 else 3;
    if (w == 0 or pixels.len % w != 0) return error.InvalidDimensions;
    const pitch = try packedPitch(bits, aligned, bytes.len, w, pixels.len / w);
    const Block = if (bits == 14) u56 else u24;
    for (0..pixels.len / w) |y| {
        for (0..w / group) |i| {
            const block = std.mem.readInt(Block, bytes[y * pitch + i * unit ..][0..unit], .little);
            inline for (0..group) |j| pixels[y * w + i * group + j] = @intCast((block >> (j * @as(usize, bits))) & ((1 << bits) - 1));
        }
    }
}

test "NEF packed strips keep row alignment and reject a cut last block" {
    // The same three low bytes are two 12-bit values or part of a
    // 14-bit quartet. The latter rows pad to a 16-byte boundary.
    var samples: [8]u16 = undefined;
    const twelve = "\xff\x1f\x00\x02\xf0\xff";
    try packedRows(12, false, twelve, 2, samples[0..4]);
    try std.testing.expectEqual([4]u16{ 4095, 1, 2, 4095 }, samples[0..4].*);
    const row = "\xff\x7f\x00\x20\x00\xfc\xff" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    const two = row ++ row;
    try packedRows(14, true, two, 4, &samples);
    try std.testing.expectEqual([8]u16{ 16383, 1, 2, 16383, 16383, 1, 2, 16383 }, samples);
    for (0..two.len) |n| try std.testing.expectError(error.InvalidStrip, packedRows(14, true, two[0..n], 4, &samples));
}

test "NEF compressed samples use the file curve and change precision at the split row" {
    var record: [624]u8 = @splat(0);
    @memcpy(record[0..2], "D ");
    for (0..4) |i| record[2 + i * 2] = 64;
    record[10..12].* = .{ 1, 1 };
    for (0..257) |i| std.mem.writeInt(u16, record[12 + 2 * i ..][0..2], @intCast(@min(4095, 16 * i)), .little);
    record[562] = 1;
    var raw: [4]u16 = undefined;
    // Two unchanged sites, then +33 and -33. Both omit one bit.
    const split = "\xf7\xac\x2b\xff";
    try predict(split, &record, 2, &raw, 4095);
    try std.testing.expectEqual([4]u16{ 64, 64, 97, 31 }, raw);
    for (0..split.len) |n| try std.testing.expectError(error.Truncated, predict(split[0..n], &record, 2, &raw, 4095));
    try std.testing.expectError(error.UnsupportedNef, predict(split, record[0..562], 2, &raw, 4095));
    record[562] = 0;
    record[1] = '@';
    try predict("\xf7\xbd\xef", &record, 2, &raw, 4095);
    try std.testing.expectEqual([4]u16{ 256, 256, 256, 256 }, raw);
    // Extra scan rows are outside the image.
    try predict("\xf7\xbd\xee\xf3\xde", &record, 2, &raw, 4095);
    try std.testing.expectEqual([4]u16{ 256, 256, 256, 256 }, raw);
    try predict("\xf7\xbd\xee\xf3", &record, 2, &raw, 4095);
    // A coarse difference can overshoot the last D@ knot. Saturate,
    // never return a non-linear index as the sensor code.
    record[562] = 1;
    std.mem.writeInt(u16, record[6..8], 992, .little);
    try predict(split, &record, 2, &raw, 4095);
    try std.testing.expectEqual(@as(u16, 4095), raw[2]);
    record[16] = 1;
    try std.testing.expectError(error.InvalidCurve, predict(split, &record, 2, &raw, 4095));
}

test "NEF 14-bit compressed strip switches precision at the recorded row" {
    var record: [624]u8 = @splat(0);
    @memcpy(record[0..2], "D@");
    for (0..4) |i| std.mem.writeInt(u16, record[2 + i * 2 ..][0..2], 1024, .little);
    record[10..12].* = .{ 1, 1 };
    for (0..257) |i| std.mem.writeInt(u16, record[12 + 2 * i ..][0..2], @intCast(@min(16383, 64 * i)), .little);
    record[562] = 1;
    var raw: [4]u16 = undefined;
    // Two unchanged samples, then +258 and -258 with two bits omitted.
    try predict("\xfb\xeb\x02\xbf", &record, 2, &raw, 16383);
    try std.testing.expectEqual([4]u16{ 4096, 4096, 5128, 3064 }, raw);
    // D-space has four times as many indices as D@ at the same precision.
    record[1] = ' ';
    std.mem.writeInt(u16, record[524..526], 16380, .little);
    try predict("\xfb\xeb\x02\xbf", &record, 2, &raw, 16383);
    try std.testing.expectEqual([4]u16{ 1024, 1024, 1282, 766 }, raw);
}

test "NEF packed strips allow a final fragment but not another coding unit" {
    var raw: [4]u16 = undefined;
    const bytes = "\xff\x1f\x00\x02\xf0\xff" ++ "\x00\x00\x00";
    try packedRows(12, false, bytes[0..8], 2, &raw);
    try std.testing.expectEqual([4]u16{ 4095, 1, 2, 4095 }, raw);
    try std.testing.expectError(error.InvalidStrip, packedRows(12, false, bytes, 2, &raw));
    const aligned: [48]u8 = @splat(0);
    var wide: [16]u16 = undefined;
    try std.testing.expectError(error.InvalidStrip, packedRows(14, true, &aligned, 8, &wide));
}

test "NEF DX uses four row seeds and a direct 12-bit code table" {
    var record: [3290]u8 = @splat(0);
    @memcpy(record[0..2], "DX");
    for (0..4) |i| std.mem.writeInt(u16, record[2112 + 2 * i ..][0..2], @intCast(10 + i), .big);
    std.mem.writeInt(u16, record[2120..2122], 567, .big);
    for (0..567) |i| std.mem.writeInt(u16, record[2122 + 2 * i ..][0..2], @intCast(i * 4095 / 566), .big);
    var raw: [8]u16 = undefined;
    const flat = "\xf7\xbd\xef\x7b\xde";
    try predictOrdered(flat, &record, 4, &raw, 4095, .big, 0);
    try std.testing.expectEqual([8]u16{ 72, 79, 72, 79, 86, 94, 86, 94 }, raw);
    try std.testing.expectError(error.UnsupportedNef, predictOrdered(flat, record[0..3255], 4, &raw, 4095, .big, 0));
    record[2121] = 0;
    try std.testing.expectError(error.UnsupportedNef, predictOrdered(flat, &record, 4, &raw, 4095, .big, 0));
}

test "NEF short direct curve follows its seeds without a second header" {
    var record: [1412]u8 = @splat(0);
    @memcpy(record[0..2], "D\x10");
    for (0..4) |i| std.mem.writeInt(u16, record[2 + 2 * i ..][0..2], @intCast(679 + i), .big);
    std.mem.writeInt(u16, record[10..12], 683, .big);
    for (0..683) |i| std.mem.writeInt(u16, record[12 + 2 * i ..][0..2], @intCast(i * 4095 / 682), .big);
    var raw: [4]u16 = undefined;
    const flat = "\xf7\xbd\xef";
    try predictOrdered(flat, &record, 2, &raw, 4095, .big, 0);
    try std.testing.expectEqual([4]u16{ 4076, 4082, 4088, 4095 }, raw);
    record[11] += 1;
    try std.testing.expectError(error.UnsupportedNef, predictOrdered(flat, &record, 2, &raw, 4095, .big, 0));
}
