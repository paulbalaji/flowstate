// Ported from rawspeed src/librawspeed/decoders/Rw2Decoder.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2009-2014 Klaus Post
// Copyright (C) 2014 Pedro Côrte-Real
// Ported from rawspeed src/librawspeed/decompressors/PanasonicV4Decompressor.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2009-2014 Klaus Post
// Copyright (C) 2014 Pedro Côrte-Real
// Copyright (C) 2017-2018 Roman Lebedev
// LGPL-2.0-or-later. Read the sensor description from the file, and rotate
// each split block once before extracting its little-endian packets.
// Ported from rawspeed src/librawspeed/decompressors/PanasonicV6Decompressor.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2019 LibRaw LLC (info@libraw.org)
// Copyright (C) 2020 Roman Lebedev
// LGPL-2.1-or-later. Consume 12- and 14-bit pages directly as single integers.
// Ported from rawspeed src/librawspeed/decompressors/PanasonicV8Decompressor.cpp f04002f5e698dd81e994959dfb88806e345901b3
// Copyright (C) 2022-2024 LibRaw LLC (info@libraw.org)
// Copyright (C) 2024 Daniel Vogelbacher
// Copyright (C) 2025 Kolton Yager
// LGPL-2.1-or-later. Validate a bounded tile directory and reuse our JPEG
// difference reader after reversing the bits of each input byte.
// Ported from LibRaw src/metadata/tiff.cpp 9646d776c7c61976080a8f2be67928df0750493e
// Copyright 2019-2021 LibRaw LLC (info@libraw.org)
// dcraw.c is copyright 1997-2018 by Dave Coffin, dcoffin a cybercom o net.
// LGPL-2.1-only. Apply the linearity reserve only for V6 and V8.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const Rotation = @import("raw_rotation.zig").Rotation;
const jpeg = @import("lossless_jpeg.zig");
const Ifd = tiff.Ifd;

pub fn recognises(data: []const u8) bool {
    return std.mem.startsWith(u8, data, "IIU\x00");
}

pub fn parse(data: []const u8) !Input {
    if (!recognises(data)) return error.UnsupportedRw2;
    return read(data) catch |err| switch (err) {
        error.UnsupportedRw2, error.MissingTag, error.UnsupportedType, error.InvalidOrientation => error.UnsupportedRw2,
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
    layout: union(enum) { packets: []const u8, pages12: []const u8, pages: []const u8, tiles: Tiles },

    pub fn decode(self: *const Input, allocator: std.mem.Allocator, pixels: []u16) !void {
        if (pixels.len != self.width * self.height) return error.InvalidDimensions;
        switch (self.layout) {
            .packets => |stream| try unpack(stream, pixels),
            .pages12 => |stream| unpackPages(12, stream, pixels),
            .pages => |stream| unpackPages(14, stream, pixels),
            .tiles => |*tiles| try tiles.decode(allocator, self.width, pixels),
        }
    }
};

fn scalar(root: Ifd, tag: u16) !u16 {
    const field = root.find(tag) orelse return error.MissingTag;
    if (tiff.short(field[2..], .little) != 3) return error.UnsupportedType;
    if (tiff.word(field[4..], .little) != 1) return error.InvalidDirectory;
    return tiff.short(field[8..], .little);
}

fn bounds(root: Ifd, first: u16, width: usize, height: usize, fallback: ?[4]usize) ![4]usize {
    const y = try scalar(root, first);
    const x = try scalar(root, first + 1);
    const bottom = try scalar(root, first + 2);
    const right = try scalar(root, first + 3);
    if (fallback) |active| if ((x | y | right | bottom) == 0) return active;
    if (bottom <= y or right <= x or right > width or bottom > height) return error.InvalidCrop;
    return .{ x, y, right - x, bottom - y };
}

fn read(data: []const u8) !Input {
    if (data.len < 8) return error.Truncated;
    const root = try Ifd.init(data, .little, tiff.word(data[4..], .little));
    const w: usize = try scalar(root, 2);
    const h: usize = try scalar(root, 3);
    if (w == 0 or h == 0) return error.InvalidDimensions;
    if (w * h > @import("raw_support.zig").maximum_sites) return error.UnsupportedRw2;
    const active = try bounds(root, 4, w, h, null);
    const crop = if (root.find(47) != null) try bounds(root, 47, w, h, active) else active;
    if (crop[0] < active[0] or crop[1] < active[1] or crop[0] + crop[2] > active[0] + active[2] or crop[1] + crop[3] > active[1] + active[3]) return error.InvalidCrop;
    if (crop[2] % 2 != 0 or crop[3] % 2 != 0) return error.UnsupportedRw2;
    const version = try scalar(root, 45);
    const bits = try scalar(root, 10);
    const offset = try root.long(280);
    if (offset < root.offset + 6 + root.rows.len * 12 or offset >= data.len) return error.InvalidOffset;
    const cfa: [4]u8 = switch (try scalar(root, 9)) {
        1 => .{ 0, 1, 1, 2 },
        2 => .{ 1, 0, 2, 1 },
        3 => .{ 1, 2, 0, 1 },
        4 => .{ 2, 1, 1, 0 },
        else => return error.UnsupportedRw2,
    };
    const limit = try scalar(root, 14);
    if (limit == 0) return error.UnsupportedRw2;
    if (limit != try scalar(root, 15) or limit != try scalar(root, 16)) return error.UnsupportedRw2;
    // V6 and V8 linearity limits reserve the upper 1/256 of the 12- and 14-bit ranges.
    const white = if ((version == 6 or version == 8) and limit == 16383) limit - 64 else if ((version == 6 or version == 8) and limit == 4095) limit - 16 else limit;
    var black: [4]u16 = undefined;
    for (&black, cfa) |*level, c| {
        const value: u32 = try scalar(root, 28 + @as(u16, c));
        const corrected = if (version == 4) value + 15 else value;
        if (corrected >= white) return error.UnsupportedRw2;
        level.* = @intCast(corrected);
    }
    const r: f64 = @floatFromInt(try scalar(root, 36));
    const g: f64 = @floatFromInt(try scalar(root, 37));
    const b: f64 = @floatFromInt(try scalar(root, 38));
    if (r == 0 or g == 0 or b == 0 or g / r > 8 or g / b > 8 or g / r < 0.001 or g / b < 0.001) return error.UnsupportedRw2;
    const iso = if (root.find(23) != null) try root.scalar(23) else 0;
    var input = Input{
        .width = w,
        .height = h,
        .crop = crop,
        .rotation = try Rotation.fromRoot(root),
        .cfa = cfa,
        .white = white,
        .black = black,
        .neutral = .{ g / r, 1, g / b },
        .iso = if ((iso == 0 or iso == 65535) and root.find(55) != null) try root.scalar(55) else iso,
        .layout = undefined,
    };
    switch (version) {
        4 => {
            if (bits != 12 or try scalar(root, 11) != 34316) return error.UnsupportedRw2;
            if (w % 14 != 0 or limit > 4095) return error.InvalidDimensions;
            const size = (w * h / 14 + 1023) / 1024 * 16384;
            const count = try root.scalar(279);
            // Older files give the *unpacked* count, or zero.
            if (count != 0 and count != size and count != w * h * 2) return error.InvalidStrip;
            if (data.len - offset != size) return error.InvalidStrip;
            input.layout = .{ .packets = data[offset..] };
        },
        6 => {
            if (bits != 12 and bits != 14) return error.UnsupportedRw2;
            if (root.find(11) != null and try scalar(root, 11) != 34316) return error.UnsupportedRw2;
            const available = data.len - offset;
            const count = if (root.find(279) != null) try root.scalar(279) else available;
            if (count > available) return error.InvalidStrip;
            const per_page: usize = if (bits == 12) 14 else 11;
            if (limit > (if (bits == 12) @as(u16, 4095) else 16383)) return error.InvalidDimensions;
            if (w % per_page != 0) return error.UnsupportedRw2;
            const size = w / per_page * 16 * h;
            if (count < size) return error.InvalidStrip;
            if (available > size) return error.UnsupportedRw2;
            input.layout = if (bits == 12) .{ .pages12 = data[offset..] } else .{ .pages = data[offset..] };
        },
        8 => {
            if (bits != 12 and bits != 14 and bits != 16) return error.UnsupportedRw2;
            input.layout = .{ .tiles = try Tiles.readDirectory(root, w, h, bits, offset) };
        },
        else => return error.UnsupportedRw2,
    }
    return input;
}

fn take(packet: *u128, comptime n: u7) u16 {
    const result: u16 = @intCast(packet.* >> (0 -% n));
    packet.* <<= n;
    return result;
}

fn unpack(stream: []const u8, pixels: []u16) !void {
    var block: [16384]u8 = undefined;
    var dst = pixels;
    while (dst.len != 0) {
        const base = (pixels.len - dst.len) / 14 * 16;
        const src = stream[base..][0..16384];
        @memcpy(block[0..8200], src[8184..]);
        @memcpy(block[8200..], src[0..8184]);
        for (0..@min(1024, dst.len / 14)) |i| {
            var packet = std.mem.readInt(u128, block[16 * i ..][0..16], .little);
            var prev = [2]u16{ 0, 0 };
            var shift: u4 = 0;
            for (dst[0..14], 0..) |*site, x| {
                if (x % 3 == 2) shift = @as(u4, 4) >> @as(u2, @intCast(3 - take(&packet, 2)));
                const value = &prev[x % 2];
                const hi = take(&packet, 8);
                if (value.* == 0) {
                    if (hi != 0 or x >= 12) value.* = hi << 4 | take(&packet, 4);
                } else if (hi != 0) {
                    const bias = @as(u16, 128) << shift;
                    const floor = if (value.* < bias or shift == 4) value.* & ((@as(u16, 1) << shift) - 1) else value.* - bias;
                    value.* = floor + (hi << shift);
                }
                // A prediction can exceed the recorded white level. Keep it for the next delta.
                site.* = value.*;
            }
            dst = dst[14..];
        }
    }
}

fn unpackPages(comptime depth: u7, stream: []const u8, pixels: []u16) void {
    const per_page = if (depth == 12) 14 else 11;
    for (0..pixels.len / per_page) |i| {
        var page = std.mem.readInt(u128, stream[i * 16 ..][0..16], .little);
        var prev = [2]u16{ 0, 0 };
        var started = [2]bool{ false, false };
        var shift: u4 = 0;
        for (pixels[i * per_page ..][0..per_page], 0..) |*site, x| {
            if (x % 3 == 2) {
                const code = take(&page, 2);
                shift = if (code == 3) 4 else @intCast(code);
            }
            const parity = x % 2;
            var value = if (x < 2) take(&page, depth) else take(&page, if (depth == 12) 8 else 10);
            if (started[parity]) {
                const base = @as(u16, if (depth == 12) 128 else 512) << shift;
                value = (value << shift) + (if (shift == 4) 0 else prev[parity] -| base);
            } else started[parity] = value != 0;
            prev[parity] = value;
            // A delta can carry a valid predictor above 14-bit white.
            // Preserve it for the next site. Normalisation clips highlights.
            site.* = value -| 15;
        }
    }
}

const Tile = struct { x: usize, y: usize, w: usize, h: usize, bits: usize, bytes: []const u8 };

fn vector(root: Ifd, tag: u16, n: usize, size: usize) ![]const u8 {
    const bytes = try root.values(tag, 7);
    if (bytes.len < 2 + size * n or tiff.short(bytes, .little) != n) return error.InvalidTable;
    return bytes[2..][0 .. n * size];
}

const Tiles = struct {
    count: usize,
    entries: [12]Tile,
    initial: [4]u16,
    lut: [4096]jpeg.Code,

    fn readDirectory(root: Ifd, w: usize, h: usize, depth: u16, offset: usize) !Tiles {
        const columns: usize = try scalar(root, 66);
        const rows: usize = try scalar(root, 67);
        const n = columns * rows;
        if (n == 0 or n > 12) return error.InvalidTable;
        if (try scalar(root, 59) != 65535 or !std.mem.allEqual(u8, try vector(root, 65, 17, 2), 0)) return error.UnsupportedRw2;
        const slopes = try vector(root, 57, 6, 4);
        for (0..6) |i| if (tiff.word(slopes[i * 4 ..], .little) != 65536) return error.UnsupportedRw2;
        if (!std.mem.allEqual(u8, try vector(root, 58, 6, 4), 0)) return error.UnsupportedRw2;
        var result: Tiles = undefined;
        result.count = n;
        for (&result.initial, [_]u16{ 60, 62, 61, 63 }) |*v, tag| v.* = try scalar(root, tag);
        @memset(&result.lut, .{});
        const codes = try vector(root, 64, 17, 4);
        // Lower depths still include unused longer codes under
        // the last live prefix. Only the representable differences count.
        for (0..depth + 1) |category| {
            const length = tiff.short(codes[4 * category ..], .little);
            const code: usize = tiff.short(codes[4 * category + 2 ..], .little);
            if (length == 0 or length > 12 or code >= @as(usize, 1) << @intCast(length)) return error.InvalidTable;
            const step = @as(usize, 4096) >> @intCast(length);
            for (result.lut[code * step ..][0..step]) |*cell| {
                if (cell.total != 0) return error.InvalidTable;
                cell.* = jpeg.Code.init(length, @intCast(category));
            }
        }
        const offsets = try vector(root, 68, n, 4);
        const positions = try vector(root, 69, n, 4);
        const sizes = try vector(root, 70, n, 4);
        const widths = try vector(root, 71, n, 2);
        const heights = try vector(root, 72, n, 2);
        var x: usize = 0;
        var y: usize = 0;
        var end: usize = offset;
        for (result.entries[0..n], 0..) |*tile, i| {
            const start: usize = tiff.word(offsets[4 * i ..], .little);
            const bits: usize = tiff.word(sizes[4 * i ..], .little);
            const tw: usize = tiff.short(widths[2 * i ..], .little);
            const th: usize = tiff.short(heights[2 * i ..], .little);
            if (start < end or (i == 0 and start != offset) or bits < tw * th or bits > 28 * tw * (th + 4)) return error.InvalidStrip;
            if (tw == 0 or th == 0 or (tw | th) & 1 != 0 or x + tw > w or y + th > h) return error.InvalidDimensions;
            if (x != tiff.short(positions[4 * i ..], .little) or y != tiff.short(positions[4 * i + 2 ..], .little)) return error.InvalidOffset;
            if (x != 0 and th != result.entries[i - 1].h) return error.InvalidDimensions;
            const bytes = try tiff.region(root.data, start, (bits + 7) / 8);
            tile.* = .{ .x = x, .y = y, .w = tw, .h = th, .bits = bits, .bytes = bytes };
            end = start + bytes.len;
            x += tw;
            if ((i + 1) % columns == 0) {
                if (x != w) return error.InvalidDimensions;
                x = 0;
                y += th;
            }
        }
        if (y != h) return error.InvalidDimensions;
        return result;
    }

    fn decode(self: *const Tiles, allocator: std.mem.Allocator, width: usize, pixels: []u16) !void {
        var longest: usize = 0;
        for (self.entries[0..self.count]) |tile| longest = @max(longest, tile.bytes.len);
        const buf = try allocator.alloc(u8, longest);
        defer allocator.free(buf);
        for (self.entries[0..self.count]) |tile| {
            if (tile.bits > tile.bytes.len * 8) return error.InvalidStrip;
            const stream = buf[0..tile.bytes.len];
            for (stream, tile.bytes) |*d, v| d.* = @bitReverse(v);
            var scan = jpeg.Scan{ .rest = stream };
            var first = self.initial;
            for (0..tile.h / 2) |row| {
                var prev = first;
                const base = (tile.y + 2 * row) * width + tile.x;
                for (0..tile.w / 2) |col| {
                    inline for (0..4) |k| {
                        const delta = try scan.difference(false, 12, 16, &self.lut);
                        const value = @as(i32, prev[k]) + delta;
                        prev[k] = std.math.cast(u16, value) orelse return error.InvalidSample;
                        pixels[base + 2 * col + (k % 2) * width + k / 2] = prev[k];
                    }
                    if (col == 0) first = prev;
                }
            }
            // The bit count can include additional encoded rows. Their length
            // varies, so only require the complete image to fit in the tile.
            const used = (stream.len - scan.rest.len) * 8 - scan.available;
            if (used > tile.bits or tile.bits - used > 4 * tile.w * 28 + 7) return error.InvalidStrip;
        }
    }
};

test "RW2 V4 keeps the last full split block and checks the crop before Add" {
    const fields = [_][2]u16{
        .{ 2, 14 },    .{ 3, 2 },     .{ 4, 0 },     .{ 5, 0 },    .{ 6, 2 },    .{ 7, 14 },   .{ 9, 1 },    .{ 10, 12 },  .{ 11, 34316 },
        .{ 14, 4095 }, .{ 15, 4095 }, .{ 16, 4095 }, .{ 28, 128 }, .{ 29, 128 }, .{ 30, 128 }, .{ 36, 512 }, .{ 37, 256 }, .{ 38, 384 },
        .{ 45, 4 },    .{ 274, 8 },   .{ 279, 0 },
    };
    var bytes: [512 + 16384]u8 = @splat(0);
    @memcpy(bytes[0..8], "IIU\x00\x18\x00\x00\x00");
    bytes[24] = fields.len + 1;
    for (fields, 0..) |item, i| tiff.field(&bytes, 26 + i * 12, .little, item[0], 3, 1, item[1]);
    const pointer = 26 + fields.len * 12;
    tiff.field(&bytes, pointer, .little, 280, 4, 1, 512);
    for (0..2) |i| std.mem.writeInt(u128, bytes[512 + 8184 + 16 * i ..][0..16], @as(u128, 0x512680) << 104, .little);
    const input = try parse(&bytes);
    try std.testing.expectEqual(Rotation.left, input.rotation);
    try std.testing.expectEqual(@as(u16, 143), input.black[0]);
    var samples: [28]u16 = undefined;
    try input.decode(std.testing.allocator, &samples);
    for (samples, 0..) |value, i| try std.testing.expectEqual(@as(u16, if (i % 2 == 0) 0x512 else 0x680), value);
    // Some V4 files carry an empty optional crop alongside their active area.
    bytes[24] += 4;
    for (0..4) |i| tiff.field(&bytes, pointer + (i + 1) * 12, .little, @intCast(47 + i), 3, 1, 0);
    try std.testing.expectEqual(input.crop, (try parse(&bytes)).crop);
    try std.testing.expectError(error.DamagedFile, parse(bytes[0 .. bytes.len - 1]));
    bytes[pointer + 4 * 12 + 8] = 16;
    try std.testing.expectError(error.DamagedFile, parse(&bytes));
    bytes[pointer + 4 * 12 + 8] = 0;
    var uncalibrated = bytes;
    @memset(uncalibrated[26 + 15 * 12 + 8 ..][0..2], 0);
    try std.testing.expectError(error.UnsupportedRw2, parse(&uncalibrated));
    // The gains may be missing or recorded in another TIFF type.
    for ([_][2]u16{ .{ 35, 3 }, .{ 36, 4 } }) |field| {
        var other = bytes;
        tiff.field(&other, 26 + 15 * 12, .little, field[0], field[1], 1, 512);
        try std.testing.expectError(error.UnsupportedRw2, parse(&other));
    }
    for ([_]usize{ 26 + 8, 26 + 12 + 8, 26 + 5 * 12 + 8, pointer + 8 }) |i| {
        var bad = bytes;
        @memset(bad[i..][0..4], 0);
        try std.testing.expectError(error.DamagedFile, parse(&bad));
    }
}

test "RW2 V6 reads twelve-bit pages without a legacy packet tag" {
    const fields = [_][2]u16{
        .{ 2, 14 },   .{ 3, 2 },     .{ 4, 0 },     .{ 5, 0 },     .{ 6, 2 },    .{ 7, 14 },   .{ 9, 1 },
        .{ 10, 12 },  .{ 14, 4095 }, .{ 15, 4095 }, .{ 16, 4095 }, .{ 28, 128 }, .{ 29, 128 }, .{ 30, 128 },
        .{ 36, 512 }, .{ 37, 256 },  .{ 38, 384 },  .{ 45, 6 },    .{ 274, 1 },
    };
    var bytes: [544]u8 = @splat(0);
    @memcpy(bytes[0..8], "IIU\x00\x18\x00\x00\x00");
    bytes[24] = fields.len + 1;
    for (fields, 0..) |item, i| tiff.field(&bytes, 26 + i * 12, .little, item[0], 3, 1, item[1]);
    tiff.field(&bytes, 26 + fields.len * 12, .little, 280, 4, 1, 512);
    const page = (@as(u128, 256) << 116) | (@as(u128, 512) << 104);
    for (0..2) |i| std.mem.writeInt(u128, bytes[512 + 16 * i ..][0..16], page, .little);
    const input = try parse(&bytes);
    try std.testing.expectEqual(@as(u16, 4079), input.white);
    var pixels: [28]u16 = undefined;
    try input.decode(std.testing.allocator, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 241, 497, 113, 369 }, pixels[0..4]);
    try std.testing.expectError(error.DamagedFile, parse(bytes[0 .. bytes.len - 1]));

    var padded: [bytes.len + 16]u8 = @splat(0);
    @memcpy(padded[0..bytes.len], &bytes);
    try std.testing.expectError(error.UnsupportedRw2, parse(&padded));

    const count = 26 + (fields.len + 1) * 12;
    padded[24] += 1;
    tiff.field(&padded, count, .little, 279, 4, 1, 32);
    try std.testing.expectError(error.UnsupportedRw2, parse(&padded));
    tiff.field(&padded, count, .little, 279, 4, 1, 48);
    try std.testing.expectError(error.UnsupportedRw2, parse(&padded));
    try std.testing.expectError(error.DamagedFile, parse(padded[0..bytes.len]));

    tiff.field(&bytes, 26, .little, 2, 3, 1, 16);
    try std.testing.expectError(error.UnsupportedRw2, parse(&bytes));
}

test "RW2 V8 predicts a square down columns and restarts from the first pair" {
    var tiles: Tiles = undefined;
    tiles.count = 1;
    tiles.initial = .{ 10, 20, 30, 40 };
    @memset(&tiles.lut, .{});
    @memset(tiles.lut[0..2048], jpeg.Code.init(1, 1));
    // Every sample is one more than its predictor, bits 01 in wire order.
    const stream = [_]u8{ 0xaa, 0xaa, 0xaa, 0xaa };
    tiles.entries[0] = .{ .x = 0, .y = 0, .w = 4, .h = 4, .bits = 32, .bytes = &stream };
    var samples: [16]u16 = undefined;
    try tiles.decode(std.testing.allocator, 4, &samples);
    try std.testing.expectEqual([16]u16{ 11, 31, 12, 32, 21, 41, 22, 42, 12, 32, 13, 33, 22, 42, 23, 43 }, samples);
    const with_tail = [_]u8{ 0xaa, 0xaa, 0xaa, 0xaa, 0 };
    tiles.entries[0].bytes = &with_tail;
    tiles.entries[0].bits = 37;
    try tiles.decode(std.testing.allocator, 4, &samples);
    tiles.entries[0].bits = 40;
    try tiles.decode(std.testing.allocator, 4, &samples);
    tiles.entries[0].bytes = &stream;
    tiles.entries[0].bits = 32;
    tiles.initial[0] = 65535;
    try std.testing.expectError(error.InvalidSample, tiles.decode(std.testing.allocator, 4, &samples));
    tiles.initial[0] = 10;
    tiles.entries[0].bits = 31;
    try std.testing.expectError(error.InvalidStrip, tiles.decode(std.testing.allocator, 4, &samples));
    const extended: [9]u8 = @splat(0xaa);
    tiles.entries[0].bytes = &extended;
    tiles.entries[0].bits = 64;
    try tiles.decode(std.testing.allocator, 4, &samples);
    tiles.entries[0].bits = 72;
    try tiles.decode(std.testing.allocator, 4, &samples);
    tiles.entries[0].bits = 73;
    try std.testing.expectError(error.InvalidStrip, tiles.decode(std.testing.allocator, 4, &samples));
}

test "RW2 V6 restarts on each page and subtracts the pedestal once" {
    var page: [32]u8 = @splat(0);
    std.mem.writeInt(u128, page[0..16], (@as(u128, 700) << 114) | (@as(u128, 42) << 100) | (@as(u128, 520) << 88), .little);
    var samples: [22]u16 = undefined;
    unpackPages(14, &page, &samples);
    try std.testing.expectEqualSlices(u16, &.{ 685, 27, 693, 0, 181 }, samples[0..5]);
    try std.testing.expect(std.mem.allEqual(u16, samples[11..], 0));
}

test "RW2 V6 retains a prediction above white for the next delta" {
    var page: [16]u8 = undefined;
    std.mem.writeInt(u128, &page, (@as(u128, 16383) << 114) | (@as(u128, 1023) << 88), .little);
    var samples: [11]u16 = undefined;
    unpackPages(14, &page, &samples);
    try std.testing.expectEqual(16879, samples[2]);
    try std.testing.expectEqual(16367, samples[4]);
}
