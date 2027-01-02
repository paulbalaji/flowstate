// Ported from rawspeed src/librawspeed/decoders/OrfDecoder.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2009-2014 Klaus Post
// Copyright (C) 2014-2015 Pedro Côrte-Real
// Copyright (C) 2017 Roman Lebedev
// Ported from rawspeed src/librawspeed/decompressors/OlympusDecompressor.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2009-2014 Klaus Post
// Copyright (C) 2014-2015 Pedro Côrte-Real
// Copyright (C) 2017-2024 Roman Lebedev
// LGPL-2.0-or-later. Use the file's image processing directory and the
// existing bounded scan buffer. Count unary zeros directly.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const Ifd = tiff.Ifd;
const Rotation = @import("raw_rotation.zig").Rotation;
const Scan = @import("lossless_jpeg.zig").Scan;

pub fn recognises(data: []const u8) bool {
    return std.mem.startsWith(u8, data, "IIRO") or std.mem.startsWith(u8, data, "MMOR") or std.mem.startsWith(u8, data, "IIRS");
}

pub fn directory(data: []const u8) !Ifd {
    if (data.len < 8) return error.Truncated;
    const order: std.lang.Endian = if (data[0] == 'I') .little else .big;
    return Ifd.init(data, order, tiff.word(data[4..], order));
}

pub fn parse(data: []const u8) !Input {
    if (!recognises(data)) return error.UnsupportedOrf;
    return read(data) catch |err| switch (err) {
        error.UnsupportedOrf, error.MissingTag, error.UnsupportedType, error.InvalidOrientation => error.UnsupportedOrf,
        else => error.DamagedFile,
    };
}

const Layout = enum { words, packed32, control, fields, compressed };

pub const Input = struct {
    width: usize,
    height: usize,
    crop: [4]usize,
    rotation: Rotation,
    cfa: [4]u8,
    black: [4]u16,
    white: u16,
    neutral: [3]f64,
    // White-balanced camera colour to XYZ at D50.
    forward: ?[9]f64 = null,
    iso: u32,
    stream: []const u8,
    layout: Layout,
    order: std.lang.Endian,

    pub fn decode(self: *const Input, _: std.mem.Allocator, pixels: []u16) !void {
        if (pixels.len != self.width * self.height) return error.InvalidDimensions;
        switch (self.layout) {
            .words => {
                const shift: u4 = @intCast(@clz(self.white));
                for (pixels, 0..) |*site, i| site.* = tiff.short(self.stream[2 * i ..], self.order) >> shift;
                return;
            },
            .packed32 => return unpack32(self.stream, pixels),
            .control => return unpack(self.stream, pixels),
            .fields => return unpackFields(self.stream, self.width, self.height, pixels),
            .compressed => {},
        }
        var scan = Scan{ .rest = self.stream };
        for (0..self.height) |y| {
            var pair = [2]Carry{ .{}, .{} };
            for (0..self.width) |x| {
                const i = y * self.width + x;
                const delta = try pair[x & 1].difference(&scan);
                const value = predict(pixels, i, x, y, self.width) + delta;
                if (value < 0 or value > self.white) return error.InvalidSample;
                pixels[i] = @intCast(value);
            }
        }
    }
};

const Processing = struct {
    info: Ifd,
    gains: ?[2]u16 = null,
    legacy: bool = false,
};

fn processing(exif: Ifd) !Processing {
    const note = try exif.values(37500, 7);
    if (std.mem.startsWith(u8, note, "OLYMP\x00")) {
        const start = @intFromPtr(note.ptr) - @intFromPtr(exif.data.ptr);
        const maker = try Ifd.init(exif.data, exif.order, start + 8);
        const gains = [2]u16{ try pairValue(maker, 0x1017), try pairValue(maker, 0x1018) };
        if (maker.find(0x2040) == null and maker.find(0x3000) == null) {
            if (exif.order != .big and !std.mem.startsWith(u8, exif.data, "IIRS")) return error.UnsupportedOrf;
            return .{ .info = maker, .gains = gains, .legacy = true };
        }
        const block = try maker.values(if (maker.find(0x2040) != null) 0x2040 else 0x3000, 7);
        const pos = @intFromPtr(block.ptr) - @intFromPtr(exif.data.ptr);
        if (pos < start) return error.InvalidOffset;
        // The directory lives in the note, but its values use absolute file offsets.
        const child = try Ifd.init(exif.data, exif.order, pos);
        // Older 2040 records count just the entries. Some 3000 blocks extend
        // beyond the maker note. The directory itself must fit in the note.
        if (12 * child.rows.len > block.len or pos + 6 + 12 * child.rows.len > start + note.len) return error.InvalidOffset;
        // Original red and blue gains have finer precision than the
        // duplicate rounded pair in the image processing directory.
        return .{ .info = child, .gains = gains };
    }
    const offset: usize = if (std.mem.startsWith(u8, note, "OLYMPUS\x00II")) 12 else if (std.mem.startsWith(u8, note, "OM SYSTEM\x00\x00\x00II")) 16 else return error.UnsupportedOrf;
    const maker = try Ifd.init(note, .little, offset);
    const pos = tiff.word(try maker.read(0x2040, 13, 1), .little);
    const child = try Ifd.init(note, .little, pos);
    if (maker.overlaps(pos, 6 + child.rows.len * 12)) return error.InvalidOffset;
    return .{ .info = child };
}

// The camera's own matrix for this sensor and light. It takes white-balanced
// samples to the linear primaries of the JPEG, sRGB or Adobe RGB, in 256ths.
// Anything implausible keeps the general estimate.
fn cameraForward(info: Ifd, tag: u16, exif: Ifd) ?[9]f64 {
    const space = tiff.short(exif.read(40961, 3, 1) catch return null, exif.order);
    const bytes = info.read(tag, 3, 9) catch return null;
    // IEC 61966-2-1 and Adobe RGB (1998) primaries, adapted from D65 to D50 with Bradford.
    const primaries: [9]f64 = switch (space) {
        1 => .{ 0.43606575, 0.38515151, 0.14307842, 0.22249318, 0.71688701, 0.06061981, 0.01392392, 0.09708132, 0.71409936 },
        65535 => .{ 0.60977504, 0.2053, 0.14922063, 0.31112461, 0.62565323, 0.06322216, 0.0194706, 0.06087909, 0.74475492 },
        else => return null,
    };
    var m: [9]f64 = undefined;
    for (0..3) |row| {
        var sum: f64 = 0;
        for (m[3 * row ..][0..3], 0..) |*v, i| {
            v.* = @floatFromInt(@as(i16, @bitCast(tiff.short(bytes[6 * row + 2 * i ..], info.order))));
            if (@abs(v.*) > 1024) return null;
            sum += v.*;
        }
        // Greys stay grey. The oldest bodies round a row up to 4% away from one.
        if (@abs(sum - 256) > 16) return null;
        for (m[3 * row ..][0..3]) |*v| v.* /= sum;
        if (m[4 * row] < 0.5) return null;
    }
    const area = @import("dcp_neutral.zig").determinant(m[0..3].*, m[3..6].*, m[6..9].*);
    if (area < 0.5 or area > 8) return null;
    return @import("perspective.zig").product(primaries, m);
}

fn pairValue(dir: Ifd, tag: u16) !u16 {
    return tiff.short(try dir.read(tag, 3, 2), dir.order);
}

fn processingBalance(info: Ifd) ![3]u16 {
    const row = info.find(0x100) orelse return error.UnsupportedOrf;
    if (tiff.short(row[2..], info.order) != 3) return error.UnsupportedOrf;
    const count = tiff.word(row[4..], info.order);
    if (count != 2 and count != 4) return error.UnsupportedOrf;
    const bytes = try info.read(0x100, 3, count);
    return .{ tiff.short(bytes, info.order), if (count == 2) 256 else tiff.short(bytes[4..], info.order), tiff.short(bytes[2..], info.order) };
}

fn read(data: []const u8) !Input {
    var root = try directory(data);
    const order = root.order;
    const w: usize = try root.scalar(256);
    const h: usize = try root.scalar(257);
    if (w == 0 or h == 0 or w > 65535 or h > 65535 or w % 2 != 0 or w > @import("raw_support.zig").maximum_sites / h) return error.InvalidDimensions;
    const fields = std.mem.startsWith(u8, data, "IIRS");
    const stored_bits = try root.scalar(258);
    if ((stored_bits != 12 and stored_bits != 16) or (fields and stored_bits != 12) or try root.scalar(259) != 1 or try root.scalar(277) != 1) return error.UnsupportedOrf;
    const offsets = try root.values(273, 4);
    const lengths = try root.values(279, 4);
    if (offsets.len == 0 or offsets.len != lengths.len or offsets.len / 4 > h) return error.InvalidStrip;
    const offset: usize = tiff.word(offsets, order);
    var len: usize = tiff.word(lengths, order);
    if (fields) {
        const rows: usize = try root.scalar(278);
        if (rows == 0 or rows > h) return error.InvalidStrip;
        // Check every row count and the single alignment gap between fields.
        var index: usize = 0;
        len = 0;
        for ([_]usize{ (h + 1) / 2, h / 2 }) |count| {
            len = std.mem.alignForward(usize, len, 2048);
            var remaining = count;
            while (remaining > 0) {
                const lines = @min(rows, remaining);
                const bytes = lines * w * 3 / 2;
                if (index >= offsets.len or tiff.word(offsets[index..], .little) != offset + len or tiff.word(lengths[index..], .little) != bytes) return error.InvalidStrip;
                len += bytes;
                index += 4;
                remaining -= lines;
            }
        }
        if (index != offsets.len) return error.InvalidStrip;
    } else if (offsets.len > 4) {
        const rows: usize = try root.scalar(278);
        if (rows == 0 or (h + rows - 1) / rows != offsets.len / 4) return error.InvalidStrip;
        len = 0;
        for (0..offsets.len / 4) |i| {
            const size = @min(rows, h - i * rows) * w * 2;
            const start = tiff.word(offsets[4 * i ..], order);
            const length = tiff.word(lengths[4 * i ..], order);
            _ = try tiff.region(data, start, length);
            if (start != offset + len or length != size) return error.UnsupportedOrf;
            len += size;
        }
    }
    if (offset < root.offset + 6 + root.rows.len * 12 or len < 8) return error.InvalidStrip;
    const strip = try tiff.region(data, offset, len);
    root.data = data[0..offset];
    const exif = try root.exif();
    const pattern = try exif.read(41730, 7, 8);
    const cfa = pattern[4..8].*;
    const bggr = std.mem.eql(u8, &cfa, &.{ 2, 1, 1, 0 });
    if (tiff.short(pattern, order) != 2 or tiff.short(pattern[2..], order) != 2 or
        (!bggr and !std.mem.eql(u8, &cfa, &.{ 0, 1, 1, 2 }) and !std.mem.eql(u8, &cfa, &.{ 1, 0, 2, 1 }))) return error.UnsupportedOrf;
    const settings = try processing(exif);
    const info = settings.info;
    const bits = try pairValue(info, if (settings.legacy) 0x102c else 0x611);
    const white: u16 = switch (bits) {
        10 => 1023,
        12 => 4095,
        14 => 16383,
        else => return error.UnsupportedOrf,
    };
    const control = bits == 12 and w % 10 == 0 and len == w * h / 10 * 16;
    const words = stored_bits == 16 and (bits == 10 or bits == 12) and len == w * h * 2;
    const packed32 = stored_bits == 12 and !fields and bits == 12 and w % 8 == 0 and len == w * h * 3 / 2;
    if ((fields and bits != 12) or (order == .big and !words) or (bits == 10 and !words)) return error.UnsupportedOrf;
    if (stored_bits == 12 and !fields and !packed32) return error.UnsupportedOrf;
    const layout: Layout = if (fields) .fields else if (words) .words else if (control) .control else if (packed32) .packed32 else .compressed;
    var skip: usize = 0;
    if (layout == .compressed) {
        skip = if (bits == 12) 7 else 8;
        if (len >= w * h * 3 / 2) return error.UnsupportedOrf;
        if (len < skip + w * h * 6 / 8 or !std.mem.eql(u8, strip[0..skip], if (bits == 12) "\x00\x00\x00\x00\x01\x00\x00" else "\x00\x00\x00\x00\x00\x01\x00\x00")) return error.InvalidStrip;
    }
    const cw: usize = try info.scalar(if (settings.legacy) 0x102e else 0x614);
    const ch: usize = try info.scalar(if (settings.legacy) 0x102f else 0x615);
    if (cw == 0 or ch == 0 or (cw | ch) & 1 != 0) return error.UnsupportedOrf;
    if (cw > w or ch > h) return error.InvalidCrop;
    // The earliest notes carry only the output size. Centre it on complete Bayer pairs.
    const x: usize = if (settings.legacy) (w - cw) / 4 * 2 else if (fields) try info.scalar(0x612) else try pairValue(info, 0x612);
    const y: usize = if (settings.legacy) (h - ch) / 4 * 2 else if (fields) try info.scalar(0x613) else try pairValue(info, 0x613);
    if (x + cw > w or y + ch > h) return error.InvalidCrop;
    const levels = try info.read(if (settings.legacy) 0x1012 else 0x600, 3, 4);
    var black: [4]u16 = undefined;
    for (&black, 0..) |*v, i| {
        const raw = tiff.short(levels[2 * (if (bggr) 3 - i else i) ..], info.order);
        if (raw >= if (bits == 14) @as(u16, 4095) else white) return error.UnsupportedOrf;
        v.* = if (bits == 14) raw * 4 else raw;
    }
    const wb = if (settings.gains) |gains| [3]u16{ gains[0], 256, gains[1] } else try processingBalance(info);
    const r: f64 = @floatFromInt(wb[0]);
    const g: f64 = @floatFromInt(wb[1]);
    const b: f64 = @floatFromInt(wb[2]);
    if (r == 0 or g == 0 or b == 0 or g / r > 8 or g / b > 8 or g / r < 0.001 or g / b < 0.001) return error.UnsupportedOrf;
    return .{
        .width = w,
        .height = h,
        .crop = .{ x, y, cw, ch },
        .rotation = try Rotation.fromRoot(root),
        .cfa = cfa,
        .black = black,
        .white = white,
        .neutral = .{ g / r, 1, g / b },
        .forward = cameraForward(info, if (settings.legacy) 0x1011 else 0x200, exif),
        .iso = if (exif.find(34855) != null) try exif.scalar(34855) else 0,
        .stream = strip[skip..],
        .layout = layout,
        .order = order,
    };
}

// Clipped light can fill both fields. Ignore the alignment gap between them.
pub fn erasedField(bytes: []const u8, w: usize, h: usize) bool {
    const pitch = w * 3 / 2;
    const first = bytes[0 .. ((h + 1) / 2) * pitch];
    const second = bytes[bytes.len - (h / 2) * pitch ..];
    return std.mem.allEqual(u8, first, 0xff) != std.mem.allEqual(u8, second, 0xff);
}

fn unpackFields(bytes: []const u8, w: usize, h: usize, pixels: []u16) void {
    const pitch = w * 3 / 2;
    const second = std.mem.alignForward(usize, ((h + 1) / 2) * pitch, 2048);
    for (0..h) |y| {
        const row = (y & 1) * second + y / 2 * pitch;
        for (0..w / 2) |x| {
            const pair = bytes[row + 3 * x ..][0..3];
            pixels[y * w + 2 * x] = tiff.short(pair, .big) >> 4;
            pixels[y * w + 2 * x + 1] = tiff.short(pair[1..], .big) & 4095;
        }
    }
}

fn unpack(bytes: []const u8, pixels: []u16) void {
    for (0..pixels.len / 10) |j| {
        const block = bytes[j * 16 ..][0..16];
        for (0..5) |i| {
            const a = block[i * 3 ..][0..3];
            pixels[j * 10 + i * 2] = tiff.short(a, .little) & 4095;
            pixels[j * 10 + i * 2 + 1] = tiff.short(a[1..], .little) >> 4;
        }
    }
}

fn predict(pixels: []const u16, i: usize, x: usize, y: usize, w: usize) i32 {
    if (y < 2) return if (x < 2) 0 else pixels[i - 2];
    const up: i32 = pixels[i - 2 * w];
    if (x < 2) return up;
    const left: i32 = pixels[i - 2];
    const corner: i32 = pixels[i - 2 * w - 2];
    const a = left - corner;
    const b = up - corner;
    if ((a < 0 and b > 0) or (a > 0 and b < 0)) return if (@abs(a) > 32 or @abs(b) > 32) left + b else (left + up) >> 1;
    return if (@abs(a) > @abs(b)) left else up;
}

const Carry = struct {
    last: u16 = 0,
    bias: i32 = 0,
    small: u8 = 0,

    fn difference(self: *Carry, scan: *Scan) !i32 {
        const adjust: u5 = if (self.small < 3) 2 else 0;
        const n: u5 = @max(2 + adjust, (16 - @clz(self.last)) -| adjust);
        if (n > 15) return error.InvalidCode;
        try scan.fill(false, 31);
        const head: u16 = @intCast(scan.buffer >> 49);
        const sign: i32 = -@as(i32, head >> 14);
        const low: i32 = (head >> 12) & 3;
        const zeros = @clz(@as(u12, @truncate(head)));
        const count: u6 = if (zeros == 12) 31 else @as(u6, zeros) + 4 + n;
        if (count > scan.available) return error.Truncated;
        const word: u32 = @intCast(scan.buffer >> (0 -% count));
        const high: u32 = if (zeros == 12) (word & 65535) >> (n + 1) else zeros;
        const magnitude = (high << n) | (word & ((@as(u32, 1) << n) - 1));
        if (magnitude > 65535) return error.InvalidCode;
        scan.available -= count;
        scan.buffer <<= count;
        self.last = @intCast(magnitude);
        const delta = (@as(i32, self.last) ^ sign) + self.bias;
        self.bias = (3 * delta + self.bias) >> 5;
        self.small = if (self.last > 16) 0 else self.small +| 1;
        return 4 * delta + low;
    }
};

// Eight 12-bit sites occupy three little-endian words, read high bits first.
fn unpack32(bytes: []const u8, pixels: []u16) void {
    for (0..pixels.len / 8) |i| {
        const words = bytes[i * 12 ..][0..12];
        var packed_sites = (@as(u96, tiff.word(words, .little)) << 64) |
            (@as(u96, tiff.word(words[4..], .little)) << 32) |
            tiff.word(words[8..], .little);
        for (pixels[i * 8 ..][0..8]) |*sample| {
            sample.* = @intCast(packed_sites >> 84);
            packed_sites <<= 12;
        }
    }
}

test "ORF control bytes do not enter the next ten sites" {
    var block: [32]u8 = @splat(0);
    @memcpy(block[0..3], &[_]u8{ 0x5c, 0xc2, 0x49 });
    block[15] = 255;
    var out: [20]u16 = undefined;
    unpack(&block, &out);
    try std.testing.expectEqualSlices(u16, &.{ 604, 1180 }, out[0..2]);
    try std.testing.expect(std.mem.allEqual(u16, out[2..], 0));
}

test "ORF packed words keep sample order across both word boundaries" {
    var pixels: [8]u16 = undefined;
    unpack32(&.{ 0x21, 0x65, 0x34, 0x12, 0x9a, 0x78, 0x10, 0x87, 0xff, 0xea, 0xbc, 0x0d }, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 0x123, 0x465, 0x218, 0x710, 0x789, 0xa0d, 0xbce, 0xaff }, &pixels);
}

test "ORF checks escape length before consuming a difference" {
    var state = Carry{};
    var scan = Scan{ .rest = &.{ 0, 0, 0 } };
    try std.testing.expectError(error.Truncated, state.difference(&scan));
    scan = .{ .rest = &.{ 0, 0, 0, 2 } };
    try std.testing.expectEqual(@as(i32, 4), try state.difference(&scan));
}

test "ORF legacy processing block can end after its maker note" {
    var bytes: [224]u8 = @splat(0);
    bytes[8] = 1;
    tiff.field(&bytes, 10, .little, 37500, 7, 80, 128);
    @memcpy(bytes[128..136], "OLYMP\x00\x02\x01");
    bytes[136] = 3;
    tiff.field(&bytes, 138, .little, 0x1017, 3, 2, 256);
    tiff.field(&bytes, 150, .little, 0x1018, 3, 2, 256);
    tiff.field(&bytes, 162, .little, 0x3000, 7, 44, 180);
    bytes[180] = 1;
    tiff.field(&bytes, 182, .little, 0x0611, 3, 2, 12);
    const exif = try Ifd.init(&bytes, .little, 8);
    const valid = try processing(exif);
    try std.testing.expectEqual(12, try pairValue(valid.info, 0x0611));
    const cut = try Ifd.init(bytes[0 .. bytes.len - 1], .little, 8);
    try std.testing.expectError(error.InvalidOffset, processing(cut));
    // The directory itself must still fit in the maker note.
    tiff.field(&bytes, 162, .little, 0x3000, 7, 28, 196);
    bytes[196] = 1;
    try std.testing.expectError(error.InvalidOffset, processing(exif));
}

test "ORF interleaved fields keep the final even row before the gap" {
    var bytes: [2051]u8 = @splat(0);
    @memcpy(bytes[0..6], &[_]u8{ 0x12, 0x34, 0x56, 0x45, 0x67, 0x89 });
    @memcpy(bytes[2048..], &[_]u8{ 0x23, 0x45, 0x67 });
    var pixels: [6]u16 = undefined;
    unpackFields(&bytes, 2, 3, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 0x123, 0x456, 0x234, 0x567, 0x456, 0x789 }, &pixels);
    try std.testing.expect(!erasedField(&bytes, 2, 3));
    @memset(bytes[2048..], 0xff);
    try std.testing.expect(erasedField(&bytes, 2, 3));
    @memset(bytes[0..6], 0xff);
    try std.testing.expect(!erasedField(&bytes, 2, 3));
    bytes[2048] = 0;
    try std.testing.expect(erasedField(&bytes, 2, 3));
}

test "ORF processing balance accepts the older red and blue pair" {
    var bytes: [64]u8 = @splat(0);
    bytes[8] = 1;
    tiff.field(&bytes, 10, .little, 0x100, 3, 2, 492 | (@as(u32, 364) << 16));
    try std.testing.expectEqual([3]u16{ 492, 256, 364 }, try processingBalance(try Ifd.init(&bytes, .little, 8)));
    tiff.field(&bytes, 10, .little, 0x100, 3, 4, 32);
    for ([_]u16{ 492, 364, 256, 320 }, 0..) |v, i| std.mem.writeInt(u16, bytes[32 + 2 * i ..][0..2], v, .little);
    try std.testing.expectEqual([3]u16{ 492, 256, 364 }, try processingBalance(try Ifd.init(&bytes, .little, 8)));
    tiff.field(&bytes, 10, .little, 0x100, 3, 3, 32);
    try std.testing.expectError(error.UnsupportedOrf, processingBalance(try Ifd.init(&bytes, .little, 8)));
}

test "ORF takes the camera's matrix in either colour space and drops a damaged one" {
    const t = std.testing;
    const good = [9]i16{ 440, -152, -32, -68, 384, -60, 14, -124, 366 };
    var bytes: [66]u8 = undefined;
    const Plant = struct {
        fn in(out: *[66]u8, order: std.lang.Endian, space: u16, count: u32, m: [9]i16) !?[9]f64 {
            out.* = @splat(0);
            for ([_]usize{ 8, 26 }) |at| std.mem.writeInt(u16, out[at..][0..2], 1, order);
            tiff.field(out, 10, order, 40961, 3, 1, 0);
            std.mem.writeInt(u16, out[18..20], space, order);
            tiff.field(out, 28, order, 0x200, 3, count, 48);
            for (m, 0..) |v, i| std.mem.writeInt(i16, out[48 + 2 * i ..][0..2], v, order);
            return cameraForward(try Ifd.init(out, order, 26), 0x200, try Ifd.init(out, order, 8));
        }
    };
    for ([_]std.lang.Endian{ .little, .big, .little, .big }, [_]u16{ 1, 1, 65535, 65535 }) |order, space| {
        const m = (try Plant.in(&bytes, order, space, 9, good)).?;
        // Grey lands on D50.
        for ([_]f64{ 0.9642957, 1, 0.8251046 }, 0..) |white, row|
            try t.expectApproxEqAbs(white, m[3 * row] + m[3 * row + 1] + m[3 * row + 2], 1e-6);
    }
    try t.expect(try Plant.in(&bytes, .little, 2, 9, good) == null);
    try t.expect(try Plant.in(&bytes, .little, 1, 8, good) == null);
    for ([_][9]i16{
        @splat(0),
        @splat(-1),
        .{ 32767, -32767, 256, -68, 384, -60, 14, -124, 366 },
        .{ 440, -152, 32, -68, 384, -60, 14, -124, 366 },
        .{ 129, 64, 63, 63, 129, 64, 64, 63, 129 }, // Almost no colour left.
    }) |bad| try t.expect(try Plant.in(&bytes, .little, 1, 9, bad) == null);
    _ = try Plant.in(&bytes, .little, 1, 9, good);
    try t.expect(cameraForward(try Ifd.init(bytes[0..60], .little, 26), 0x200, try Ifd.init(&bytes, .little, 8)) == null);
}
