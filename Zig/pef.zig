// Ported from rawspeed src/librawspeed/decompressors/PentaxDecompressor.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2009-2014 Klaus Post
// LGPL-2.0-or-later. Validate the supplied prefixes directly and use
// our JPEG difference reader for the two interleaved predictors.
// Ported from rawspeed src/librawspeed/decoders/PefDecoder.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2009-2014 Klaus Post
// Copyright (C) 2015 Pedro Côrte-Real
// LGPL-2.0-or-later. Read compression 32773 as packed big-endian pairs.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const Ifd = tiff.Ifd;
const Rotation = @import("raw_rotation.zig").Rotation;
const jpeg = @import("lossless_jpeg.zig");

const Layout = union(enum) { words, packed12, prefix: [4096]jpeg.Code };

pub fn recognises(data: []const u8) bool {
    const root = Ifd.root(data) catch return false;
    if (root.find(50706) != null) return false;
    if ((root.scalar(259) catch return false) == 65535 and (root.scalar(262) catch return false) == 32803) return true;
    const exif = root.exif() catch return false;
    const note = exif.values(37500, 7) catch return false;
    return std.mem.startsWith(u8, note, "PENTAX \x00") or std.mem.startsWith(u8, note, "AOC\x00");
}

pub fn parse(data: []const u8) !Input {
    return read(data) catch |err| switch (err) {
        error.UnsupportedPef, error.MissingTag, error.UnsupportedType, error.InvalidOrientation => error.UnsupportedPef,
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
    layout: Layout,
    primary_only: bool,

    pub fn decode(self: *const Input, _: std.mem.Allocator, pixels: []u16) !void {
        if (pixels.len != self.width * self.height) return error.InvalidDimensions;
        const table = switch (self.layout) {
            .words => return words(self.stream, pixels),
            .packed12 => return packed12(self.stream, pixels),
            .prefix => |*lut| lut,
        };
        var scan = jpeg.Scan{ .rest = self.stream };
        for (0..self.height) |y| {
            const start = y * self.width;
            for (0..self.width) |x| {
                const i = start + x;
                const prediction: i32 = if (x >= 2) pixels[i - 2] else if (y >= 2) pixels[i - 2 * self.width] else 0;
                const value = prediction + try scan.difference(false, 12, 14, table);
                if (value < 0 or value > self.white) return error.InvalidSample;
                pixels[i] = @intCast(value);
            }
        }
    }
};

fn words(bytes: []const u8, pixels: []u16) !void {
    for (pixels, 0..) |*sample, i| {
        sample.* = tiff.short(bytes[2 * i ..], .big);
        if (sample.* > 4095) return error.InvalidSample;
    }
}

fn packed12(bytes: []const u8, pixels: []u16) void {
    for (0..pixels.len / 2) |i| {
        const pair = bytes[3 * i ..][0..3];
        pixels[2 * i] = tiff.short(pair, .big) >> 4;
        pixels[2 * i + 1] = tiff.short(pair[1..], .big) & 4095;
    }
}

fn rectangle(bytes: []const u8, order: std.lang.Endian) [4]usize {
    var rect: [4]usize = undefined;
    for (&rect, 0..) |*a, i| a.* = tiff.short(bytes[i * 2 ..], order);
    return rect;
}

fn cropRect(maker: Ifd, w: usize, h: usize) ![4]usize {
    var crop: [4]usize = undefined;
    if (maker.find(0x23d) != null) {
        const rects = try maker.values(0x23d, 7);
        if (rects.len < 16) return error.InvalidCrop;
        const limits = rectangle(rects, maker.order);
        crop = rectangle(rects[8..], maker.order);
        if (limits[0] + limits[2] > w or limits[1] + limits[3] > h) return error.InvalidCrop;
        for (0..2) |i| if (crop[i] < limits[i] or crop[i] + crop[i + 2] > limits[i] + limits[i + 2]) return error.InvalidCrop;
    } else {
        if (maker.find(0x38) == null and maker.find(0x39) == null) return error.UnsupportedPef;
        for (0..2) |i| {
            const pair = try maker.read(@intCast(0x38 + i), 3, 2);
            crop[2 * i] = tiff.short(pair, maker.order);
            crop[2 * i + 1] = tiff.short(pair[2..], maker.order);
        }
    }
    const x, const y, const cw, const ch = crop;
    if (cw == 0 or ch == 0 or (cw | ch) & 1 != 0) return error.UnsupportedPef;
    if (x + cw > w or y + ch > h) return error.InvalidCrop;
    return crop;
}

fn codes(raw: []const u8, order: std.lang.Endian, bits: u16) ![4096]jpeg.Code {
    if (raw.len < 14) return error.InvalidTable;
    const n: usize = 12 + @as(usize, tiff.short(raw, order));
    if (n != bits + 1 or raw.len != 14 + 3 * n) return error.InvalidTable;
    var result: [4096]jpeg.Code = @splat(.{});
    for (0..n) |i| {
        const len = raw[14 + 2 * n + i];
        const code: usize = tiff.short(raw[14 + 2 * i ..], order);
        if (len == 0 or len > 12 or code >= 4096) return error.InvalidTable;
        const step = @as(usize, 4096) >> @intCast(len);
        if (code % step != 0) return error.InvalidTable;
        for (result[code..][0..step]) |*cell| {
            if (cell.total != 0) return error.InvalidTable;
            cell.* = jpeg.Code.init(len, @intCast(i));
        }
    }
    return result;
}

// The main IFD has the primary exposure. The other exposures live
// after it in separate directories. Account for all their sensor data
// before accepting a multi-shot file, even when displaying only one.
fn otherFrames(root: Ifd, w: usize, h: usize, end: usize) !bool {
    if (root.find(330) == null) return false;
    const offsets = try root.subIfds();
    if (offsets.len > 12) return error.UnsupportedPef;
    var previous = end;
    for (0..offsets.len / 4) |i| {
        const offset = tiff.word(offsets[4 * i ..], root.order);
        if (offset < previous) return error.InvalidOffset;
        const frame = try Ifd.init(root.data, root.order, offset);
        if (try frame.scalar(256) != w or try frame.scalar(257) != h or try frame.scalar(258) != 14 or try frame.scalar(259) != 65535 or try frame.scalar(262) != 32803) return error.UnsupportedPef;
        const start: usize = try frame.scalar(273);
        const len: usize = try frame.scalar(279);
        if (start < frame.offset + 6 + 12 * frame.rows.len or len < w * h / 8 or len > 4 * w * h) return error.InvalidStrip;
        _ = try tiff.region(root.data, start, len);
        previous = start + len;
    }
    return true;
}

// Like the balance gains, the black levels are in R, Gr, Gb, B order.
// The decoder subtracts them by site, starting at the uncropped origin.
fn bySite(levels: [4]u16, cfa: [4]u8) [4]u16 {
    return if (cfa[0] == 2) .{ levels[3], levels[2], levels[1], levels[0] } else levels;
}

test "PEF black levels follow the Bayer phase including the two greens" {
    try std.testing.expectEqual([4]u16{ 69, 69, 68, 68 }, bySite(.{ 68, 68, 69, 69 }, .{ 2, 1, 1, 0 }));
    try std.testing.expectEqual([4]u16{ 128, 128, 127, 128 }, bySite(.{ 128, 128, 127, 128 }, .{ 0, 1, 1, 2 }));
}

fn read(data: []const u8) !Input {
    var root = try Ifd.root(data);
    if (root.find(50706) != null or try root.scalar(262) != 32803 or try root.scalar(277) != 1) return error.UnsupportedPef;
    const bits = try root.scalar(258);
    const compression = try root.scalar(259);
    const packing: std.meta.Tag(Layout) = switch (compression) {
        1 => if (bits == 12 and root.order == .big) .words else return error.UnsupportedPef,
        32773 => if (bits == 12 and root.order == .big) .packed12 else return error.UnsupportedPef,
        65535 => if (bits == 12 or bits == 14) .prefix else return error.UnsupportedPef,
        else => return error.UnsupportedPef,
    };
    const white: u16 = if (bits == 12) 4095 else 16383;
    const w: usize = try root.scalar(256);
    const h: usize = try root.scalar(257);
    if (w == 0 or h == 0 or w > 65535 or h > 65535 or w % 2 != 0 or w > @import("raw_support.zig").maximum_sites / h) return error.InvalidDimensions;
    const start = try root.scalar(273);
    const len: usize = try root.scalar(279);
    if (start < root.offset + 6 + 12 * root.rows.len or len < w * h / 8 or len > 4 * w * h) return error.InvalidStrip;
    if (packing == .words and len != 2 * w * h or packing == .packed12 and len != w * h / 2 * 3) return error.InvalidStrip;
    const stream = try tiff.region(data, start, len);
    const primary_only = try otherFrames(root, w, h, start + len);
    root.data = data[0..start];
    const exif = try root.exif();
    const note = try exif.values(37500, 7);
    const order = root.order;
    const maker = if (std.mem.startsWith(u8, note, "AOC\x00MM") and order == .big)
        try Ifd.init(root.data, order, @intFromPtr(note.ptr) - @intFromPtr(data.ptr) + 6)
    else if (std.mem.startsWith(u8, note, "PENTAX \x00II") and order == .little)
        try Ifd.init(note, order, 10)
    else
        return error.UnsupportedPef;
    const pattern = try exif.read(41730, 7, 8);
    if (!std.mem.eql(u8, pattern[0..4], "\x00\x02\x00\x02")) return error.UnsupportedPef;
    const cfa = pattern[4..8].*;
    if (!std.mem.eql(u8, &cfa, &.{ 0, 1, 1, 2 }) and !std.mem.eql(u8, &cfa, &.{ 2, 1, 1, 0 })) return error.UnsupportedPef;
    const levels = try maker.read(0x200, 3, 4);
    var black: [4]u16 = undefined;
    for (&black, 0..) |*v, i| {
        v.* = tiff.short(levels[2 * i ..], order);
        if (v.* >= white) return error.UnsupportedPef;
    }
    const wb = try maker.read(0x201, 3, 4);
    const r: f64 = @floatFromInt(tiff.short(wb, order));
    const g: f64 = @floatFromInt(tiff.short(wb[2..], order));
    const b: f64 = @floatFromInt(tiff.short(wb[6..], order));
    if (r == 0 or g == 0 or b == 0 or g / r > 8 or g / b > 8 or g / r < 0.001 or g / b < 0.001) return error.UnsupportedPef;
    return .{
        .width = w,
        .height = h,
        .crop = try cropRect(maker, w, h),
        .rotation = try Rotation.fromRoot(root),
        .cfa = cfa,
        .black = bySite(black, cfa),
        .white = white,
        .neutral = .{ g / r, 1, g / b },
        .iso = if (exif.find(34855) != null) try exif.scalar(34855) else 0,
        .stream = stream,
        .primary_only = primary_only,
        .layout = switch (packing) {
            .words => .words,
            .packed12 => .packed12,
            .prefix => .{ .prefix = try codes(try maker.values(0x220, 7), order, @intCast(bits)) },
        },
    };
}

test "PEF rejects a prefix inside another prefix and a short table" {
    var table: [59]u8 = @splat(0);
    table[0] = 3;
    @memset(table[44..], 4);
    for (0..15) |i| table[15 + 2 * i] = @intCast(i);
    _ = try codes(&table, .little, 14);
    try std.testing.expectError(error.InvalidTable, codes(table[0..58], .little, 14));
    table[44] = 3;
    try std.testing.expectError(error.InvalidTable, codes(&table, .little, 14));
}

test "PEF refuses a truncated additional exposure even with an intact primary strip" {
    var bytes: [168]u8 = @splat(0);
    bytes[8] = 1;
    tiff.field(&bytes, 10, .little, 330, 4, 1, 64);
    bytes[64] = 7;
    const fields = [_][2]u32{ .{ 256, 4 }, .{ 257, 4 }, .{ 258, 14 }, .{ 259, 65535 }, .{ 262, 32803 }, .{ 273, 160 }, .{ 279, 8 } };
    for (fields, 0..) |field, i| tiff.field(&bytes, 66 + 12 * i, .little, @intCast(field[0]), 4, 1, field[1]);
    const root = try Ifd.init(&bytes, .little, 8);
    try std.testing.expect(try otherFrames(root, 4, 4, 64));
    const cut = try Ifd.init(bytes[0..167], .little, 8);
    try std.testing.expectError(error.InvalidOffset, otherFrames(cut, 4, 4, 64));
    try std.testing.expectError(error.InvalidOffset, otherFrames(root, 4, 4, 65));
}

test "PEF keeps uncompressed 12-bit samples right-aligned and rejects a high bit" {
    var out: [2]u16 = undefined;
    try words(&.{ 0, 0xe6, 1, 0x1c }, &out);
    try std.testing.expectEqualSlices(u16, &.{ 230, 284 }, &out);
    try std.testing.expectError(error.InvalidSample, words(&.{ 0, 0xe6, 0x10, 0 }, &out));
    packed12(&.{ 0x0e, 0x61, 0x1c }, &out);
    try std.testing.expectEqualSlices(u16, &.{ 230, 284 }, &out);
}
