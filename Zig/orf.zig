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

pub fn parse(data: []const u8) !Input {
    if (!recognises(data) or data[0] != 'I') return error.UnsupportedOrf;
    return read(data) catch |err| switch (err) {
        error.UnsupportedOrf, error.MissingTag, error.UnsupportedType => error.UnsupportedOrf,
        else => error.DamagedFile,
    };
}

pub const Input = struct {
    width: usize,
    height: usize,
    crop: [4]usize,
    rotation: Rotation,
    cfa: [4]u8,
    black: [4]u16,
    white: u16,
    neutral: [3]f64,
    iso: u32,
    stream: []const u8,
    layout: enum { words, control, fields, compressed },

    pub fn decode(self: *const Input, _: std.mem.Allocator, pixels: []u16) !void {
        if (pixels.len != self.width * self.height) return error.InvalidDimensions;
        switch (self.layout) {
            .words => {
                for (pixels, 0..) |*site, i| site.* = tiff.short(self.stream[2 * i ..], .little) >> 4;
                return;
            },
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
        const maker = try Ifd.init(exif.data, .little, start + 8);
        const gains = [2]u16{ try pairValue(maker, 0x1017), try pairValue(maker, 0x1018) };
        if (maker.find(0x2040) == null and maker.find(0x3000) == null) {
            if (!std.mem.startsWith(u8, exif.data, "IIRS")) return error.UnsupportedOrf;
            return .{ .info = maker, .gains = gains, .legacy = true };
        }
        const block = try maker.values(if (maker.find(0x2040) != null) 0x2040 else 0x3000, 7);
        const pos = @intFromPtr(block.ptr) - @intFromPtr(exif.data.ptr);
        if (pos < start or pos + block.len > start + note.len) return error.InvalidOffset;
        // The directory lives in the note, but its values use absolute file offsets.
        const child = try Ifd.init(exif.data, .little, pos);
        // Older 2040 records count just the entries, without the header or next pointer.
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

fn pairValue(dir: Ifd, tag: u16) !u16 {
    return tiff.short(try dir.read(tag, 3, 2), .little);
}

fn read(data: []const u8) !Input {
    if (data.len < 8) return error.Truncated;
    var root = try Ifd.init(data, .little, tiff.word(data[4..], .little));
    const w: usize = try root.scalar(256);
    const h: usize = try root.scalar(257);
    if (w == 0 or h == 0 or w > 65535 or h > 65535 or w % 2 != 0 or w > @import("raw_support.zig").maximum_sites / h) return error.InvalidDimensions;
    const fields = std.mem.startsWith(u8, data, "IIRS");
    if (try root.scalar(258) != @as(u32, if (fields) 12 else 16) or try root.scalar(259) != 1 or try root.scalar(277) != 1) return error.UnsupportedOrf;
    const offsets = try root.values(273, 4);
    const lengths = try root.values(279, 4);
    if (offsets.len == 0 or offsets.len != lengths.len or offsets.len / 4 > h) return error.InvalidStrip;
    const offset: usize = tiff.word(offsets, .little);
    var len: usize = tiff.word(lengths, .little);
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
            const start = tiff.word(offsets[4 * i ..], .little);
            const length = tiff.word(lengths[4 * i ..], .little);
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
    if (!std.mem.eql(u8, pattern[0..4], "\x02\x00\x02\x00") or
        (!std.mem.eql(u8, &cfa, &.{ 0, 1, 1, 2 }) and !std.mem.eql(u8, &cfa, &.{ 1, 0, 2, 1 }))) return error.UnsupportedOrf;
    const settings = try processing(exif);
    const info = settings.info;
    const bits = try pairValue(info, if (settings.legacy) 0x102c else 0x611);
    const skip: usize = switch (bits) {
        12 => 7,
        14 => 8,
        else => return error.UnsupportedOrf,
    };
    const control = bits == 12 and w % 10 == 0 and len == w * h / 10 * 16;
    const words = bits == 12 and len == w * h * 2;
    if (fields and bits != 12) return error.UnsupportedOrf;
    if (!fields and !control and !words) {
        if (len >= w * h * 3 / 2) return error.UnsupportedOrf;
        if (len < skip + w * h * 6 / 8 or !std.mem.eql(u8, strip[0..skip], if (bits == 12) "\x00\x00\x00\x00\x01\x00\x00" else "\x00\x00\x00\x00\x00\x01\x00\x00")) return error.InvalidStrip;
    }
    const cw: usize = try info.scalar(if (settings.legacy) 0x102e else 0x614);
    const ch: usize = try info.scalar(if (settings.legacy) 0x102f else 0x615);
    if (cw == 0 or ch == 0 or (cw | ch) & 1 != 0 or cw > w or ch > h) return error.InvalidCrop;
    // The earliest notes carry only the output size. Centre it on complete Bayer pairs.
    const x: usize = if (settings.legacy) (w - cw) / 4 * 2 else if (fields) try info.scalar(0x612) else try pairValue(info, 0x612);
    const y: usize = if (settings.legacy) (h - ch) / 4 * 2 else if (fields) try info.scalar(0x613) else try pairValue(info, 0x613);
    if (x + cw > w or y + ch > h) return error.InvalidCrop;
    const levels = try info.read(if (settings.legacy) 0x1012 else 0x600, 3, 4);
    var black: [4]u16 = undefined;
    for (&black, 0..) |*v, i| {
        const raw = tiff.short(levels[2 * i ..], .little);
        if (raw >= 4095) return error.InvalidLevels;
        v.* = if (bits == 14) raw * 4 else raw;
    }
    const wb = if (settings.gains) |gains| [3]u16{ gains[0], 256, gains[1] } else blk: {
        const bytes = try info.read(0x100, 3, 4);
        break :blk [3]u16{ tiff.short(bytes, .little), tiff.short(bytes[4..], .little), tiff.short(bytes[2..], .little) };
    };
    const r: f64 = @floatFromInt(wb[0]);
    const g: f64 = @floatFromInt(wb[1]);
    const b: f64 = @floatFromInt(wb[2]);
    if (r == 0 or g == 0 or b == 0 or g / r > 8 or g / b > 8 or g / r < 0.001 or g / b < 0.001) return error.InvalidNeutral;
    return .{
        .width = w,
        .height = h,
        .crop = .{ x, y, cw, ch },
        .rotation = try Rotation.fromRoot(root),
        .cfa = cfa,
        .black = black,
        .white = if (bits == 14) 16383 else 4095,
        .neutral = .{ g / r, 1, g / b },
        .iso = if (exif.find(34855) != null) try exif.scalar(34855) else 0,
        .stream = if (control or words or fields) strip else strip[skip..],
        .layout = if (fields) .fields else if (words) .words else if (control) .control else .compressed,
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

test "ORF control bytes do not enter the next ten sites" {
    var block: [32]u8 = @splat(0);
    @memcpy(block[0..3], &[_]u8{ 0x5c, 0xc2, 0x49 });
    block[15] = 255;
    var out: [20]u16 = undefined;
    unpack(&block, &out);
    try std.testing.expectEqualSlices(u16, &.{ 604, 1180 }, out[0..2]);
    try std.testing.expect(std.mem.allEqual(u16, out[2..], 0));
}

test "ORF checks escape length before consuming a difference" {
    var state = Carry{};
    var scan = Scan{ .rest = &.{ 0, 0, 0 } };
    try std.testing.expectError(error.Truncated, state.difference(&scan));
    scan = .{ .rest = &.{ 0, 0, 0, 2 } };
    try std.testing.expectEqual(@as(i32, 4), try state.difference(&scan));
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
