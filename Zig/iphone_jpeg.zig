// iPhone linear DNG tiles. Keep the three 10-bit codes in sensor
// order for the DNG linearisation table, before orientation or colour work.
const std = @import("std");

// JFIF, SOF3, unit sampling and three separate DC tables. The interleaved
// scan selects predictor 7 with no point transform (T.81 Annex H).
const start = "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x02\x01\x00\x48\x00\x48\x00\x00\xff\xc3\x00\x11\x0a";
const frame = "\x03\x00\x11\x00\x01\x11\x00\x02\x11\x00";
const scan = "\xff\xda\x00\x0c\x03\x00\x00\x01\x10\x02\x20\x07\x00\x00";

const jpeg = @import("lossless_jpeg.zig");
const Code = jpeg.Code;
const Table = [1 << 13]Code;

// Each channel only encodes the categories present in this tile.
fn readTable(bytes: []const u8, channel: usize, table: *Table, precision: usize) ![]const u8 {
    if (bytes.len < 22 or !std.mem.startsWith(u8, bytes, "\xff\xc4") or
        bytes[4] != channel) return error.InvalidTable;
    const end = 2 + @as(usize, std.mem.readInt(u16, bytes[2..4], .big));
    if (end < 22 or end > bytes.len) return error.InvalidTable;
    var seen: [16]bool = @splat(false);
    var cursor: usize = 0;
    var symbol: usize = 21;
    for (bytes[5..21], 1..) |count, bits| {
        if (count == 0) continue;
        if (bits > 13) return error.UnsupportedTable;
        const size = @as(usize, table.len) >> @intCast(bits);
        for (0..count) |_| {
            // JPEG reserves the all-ones prefix for padding.
            if (symbol == end or cursor + size >= table.len) return error.InvalidTable;
            const k = bytes[symbol];
            if (k > precision or k >= seen.len or seen[k]) return error.InvalidTable;
            seen[k] = true;
            @memset(table[cursor..][0..size], Code.init(bits, k));
            cursor += size;
            symbol += 1;
        }
    }
    if (symbol != end) return error.InvalidTable;
    @memset(table[cursor..], .{});
    return bytes[end..];
}

pub fn unpack(bytes: []const u8, side: usize, output: [][3]u16) !void {
    if (!std.mem.startsWith(u8, bytes, start)) return error.UnsupportedJpeg;
    return decode(bytes, side, side, 10, output, false);
}

// Linear DNG tiles can be rectangular and omit the JFIF marker.
pub fn unpackRgb(bytes: []const u8, width: usize, height: usize, bits: usize, output: [][3]u16) !void {
    return decode(bytes, width, height, bits, output, true);
}

fn decode(bytes: []const u8, width: usize, height: usize, bits: usize, output: [][3]u16, comptime linear_dng: bool) !void {
    if (bits < 8 or bits > 16 or !std.mem.startsWith(u8, bytes, "\xff\xd8") or
        !std.mem.endsWith(u8, bytes, "\xff\xd9")) return error.UnsupportedJpeg;
    const pos: usize = if (std.mem.startsWith(u8, bytes, start[0..20])) 20 else 2;
    if (bytes.len < pos + 21 or !std.mem.eql(u8, bytes[pos..][0..4], "\xff\xc3\x00\x11") or
        bytes[pos + 4] != bits or !std.mem.eql(u8, bytes[pos + 9 ..][0..frame.len], frame)) return error.UnsupportedJpeg;
    if (width == 0 or height == 0 or output.len != width * height or
        std.mem.readInt(u16, bytes[pos + 5 ..][0..2], .big) != height or
        std.mem.readInt(u16, bytes[pos + 7 ..][0..2], .big) != width) return error.InvalidDimensions;
    var rest = bytes[pos + 19 .. bytes.len - 2];
    var tables: [3]Table = undefined;
    for (&tables, 0..) |*table, c| rest = try readTable(rest, c, table, bits);
    var interval: usize = 0;
    if (linear_dng and std.mem.startsWith(u8, rest, "\xff\xdd\x00\x04")) {
        if (rest.len < 6) return error.UnsupportedJpeg;
        interval = std.mem.readInt(u16, rest[4..6], .big);
        if (interval % width != 0) return error.UnsupportedJpeg;
        rest = rest[6..];
    }
    if (rest.len < scan.len or !std.mem.startsWith(u8, rest, scan[0..11]) or
        rest[12] != 0 or rest[13] != 0 or (rest[11] != 7 and (rest[11] != 1 or bits == 10))) return error.UnsupportedJpeg;
    // T.81 H.1. Each interval starts a fresh set of rows. Bound the
    // bit reader so its prefix lookup cannot consume a restart marker.
    const predictor = rest[11];
    rest = rest[scan.len..];
    var pixels = output;
    var number: u3 = 0;
    while (interval != 0 and pixels.len > interval) {
        const marker = [_]u8{ 0xff, 0xd0 + @as(u8, number) };
        const end = std.mem.indexOf(u8, rest, &marker) orelse return error.UnsupportedJpeg;
        try rows(linear_dng, rest[0..end], width, bits, predictor, &tables, pixels[0..interval]);
        pixels = pixels[interval..];
        rest = rest[end + 2 ..];
        number +%= 1;
    }
    try rows(linear_dng, rest, width, bits, predictor, &tables, pixels);
}

fn rows(comptime linear_dng: bool, bytes: []const u8, width: usize, bits: usize, predictor: u8, tables: *const [3]Table, output: [][3]u16) !void {
    var reader = jpeg.Scan{ .rest = bytes };
    const limit = @as(i32, 1) << @intCast(bits);
    for (output, 0..) |*pixel, i| {
        for (pixel, 0..) |*value, c| {
            const prediction: i32 = if (i == 0)
                limit >> 1
            else if (i < width)
                output[i - 1][c]
            else if (i % width == 0)
                output[i - width][c]
            else if (predictor == 1)
                output[i - 1][c]
            else
                (@as(i32, output[i - 1][c]) + output[i - width][c]) >> 1;
            const sample = prediction + try reader.difference(true, 13, 15, &tables[c]);
            // T.81 H.1.2.1 adds modulo 65536. For narrower linear
            // DNGs keep positive headroom until black/white mapping.
            // Never turn underflow or a runaway predictor into white.
            if (bits == 16) {
                value.* = @truncate(@as(u32, @bitCast(sample)));
            } else {
                if (sample < 0 or sample > 65535 or (!linear_dng and sample >= limit)) return error.InvalidSample;
                value.* = @intCast(sample);
            }
        }
    }
    try reader.finish();
}

// Synthetic 3x3 RGB tile with distinct tables, signed extrema, stuffed
// bytes, odd left + above sums and a short final code.
const fixture = "ffd8ffe000104a46494600010201004800480000ffc300110a0003000303001100011100021100ff" ++
    "c4001700010101010000000000000000000000000002010affc40019010101010101010000000000" ++
    "0000000000000102030a09ffc400160201010100000000000000000000000000020901ffda000c03" ++
    "000001100220070000e7ff00effe77ff00e00600674dbce56b732b6e9b933fffd9";

test "iPhone predictor 7 uses each channel's left and upper neighbours" {
    var buf: [fixture.len / 2]u8 = undefined;
    const bytes = try std.fmt.hexToBytes(&buf, fixture);
    var pixels: [9][3]u16 = undefined;
    try unpack(bytes, 3, &pixels);
    try std.testing.expectEqualDeep([9][3]u16{
        .{ 0, 1023, 511 }, .{ 1023, 1, 0 },    .{ 1022, 5, 1 },
        .{ 3, 1021, 510 }, .{ 515, 513, 256 }, .{ 767, 257, 130 },
        .{ 4, 1022, 511 }, .{ 259, 767, 384 }, .{ 512, 511, 256 },
    }, pixels);
    try std.testing.expectError(error.InvalidDimensions, unpack(bytes, 4, &pixels));
    try std.testing.expectError(error.InvalidDimensions, unpack(bytes, 3, pixels[0..8]));
}

test "iPhone rejects incomplete tiles, invalid DC tables and malformed scans" {
    var buf: [fixture.len / 2]u8 = undefined;
    const bytes = try std.fmt.hexToBytes(&buf, fixture);
    var pixels: [9][3]u16 = undefined;
    for (0..bytes.len - 2) |end| {
        var shortened = buf;
        @memcpy(shortened[end..][0..2], "\xff\xd9");
        if (unpack(shortened[0 .. end + 2], 3, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
    // Precision, width, length, all-ones code, duplicate and invalid
    // categories, table ID, predictor, impossible sample, stuffing, padding.
    for ([_][2]u8{
        .{ 24, 12 }, .{ 28, 2 },  .{ 42, 1 },     .{ 44, 2 },  .{ 61, 0 },     .{ 63, 11 },
        .{ 68, 0 },  .{ 126, 1 }, .{ 129, 0xe0 }, .{ 131, 1 }, .{ 150, 0x3e },
    }) |change| {
        var altered = buf;
        altered[change[0]] = change[1];
        if (unpack(&altered, 3, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
}

test "iPhone table that promises more codes than it holds stops at its end" {
    // Two 2-bit codes, one category, and no byte after the segment.
    var bytes: [22]u8 = @splat(0);
    @memcpy(bytes[0..7], "\xff\xc4\x00\x14\x00\x00\x02");
    var table: Table = undefined;
    try std.testing.expectError(error.InvalidTable, readTable(&bytes, 0, &table, 10));
}

test "RGB restart rows reset prediction and verify marker order and padding" {
    // Two pixels per row. All channels step up twice, hold, then step down twice.
    const counts = "\x01\x01" ++ @as([14]u8, @splat(0)) ++ "\x00\x01";
    const header = "\xff\xd8\xff\xc3\x00\x11\x10\x00\x03\x00\x02" ++ frame ++
        "\xff\xc4\x00\x15\x00" ++ counts ++ "\xff\xc4\x00\x15\x01" ++ counts ++
        "\xff\xc4\x00\x15\x02" ++ counts ++ "\xff\xdd\x00\x04\x00\x02";
    const bytes = header ++ scan ++ "\xb6\xdb\x7f\xff\xd0\x03\xff\xd1\x92\x49\x3f\xff\xd9";
    var pixels: [6][3]u16 = undefined;
    try unpackRgb(bytes, 2, 3, 16, &pixels);
    for (pixels, [_]u16{ 32769, 32770, 32768, 32768, 32767, 32766 }) |pixel, expected|
        try std.testing.expectEqual([3]u16{ expected, expected, expected }, pixel);
    for ([_][2]usize{
        .{ header.len - 1, 3 }, // interval splits a row
        .{ header.len + scan.len + 2, 0x7e }, // invalid padding
        .{ header.len + scan.len + 4, 0xd1 }, // out of order
        .{ header.len + scan.len + 7, 0 }, // missing marker
    }) |change| {
        var damaged = bytes.*;
        damaged[change[0]] = @intCast(change[1]);
        if (unpackRgb(&damaged, 2, 3, 16, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
}

test "linear DNG keeps highlights above white for the next prediction" {
    const counts = "\x01\x01" ++ @as([14]u8, @splat(0)) ++ "\x0b\x02";
    const header = "\xff\xd8\xff\xc3\x00\x11\x0c\x00\x01\x00\x03" ++ frame ++
        "\xff\xc4\x00\x15\x00" ++ counts ++ "\xff\xc4\x00\x15\x01" ++ counts ++
        "\xff\xc4\x00\x15\x02" ++ counts ++ scan;
    // Each channel adds 2047, then 3, then subtracts 3.
    var pixels: [3][3]u16 = undefined;
    try unpackRgb(header ++ "\x7f\xf7\xff\x00\x7f\xfb\xbb\x88\x8f\xff\xd9", 3, 1, 12, &pixels);
    for (pixels, [_]u16{ 4095, 4098, 4095 }) |p, expected|
        try std.testing.expectEqual([3]u16{ expected, expected, expected }, p);
    // An underflow is not a highlight.
    try std.testing.expectError(error.InvalidSample, unpackRgb(header ++ "\x00\x00\x00\x00\x08\x88\xbb\xbf\xff\xd9", 3, 1, 12, &pixels));
}

test "a narrow lossless scan cannot run past the 16-bit working range" {
    // The shortest prefix adds 2048. The 31st pixel would be 65536.
    const counts = "\x01" ++ @as([15]u8, @splat(0)) ++ "\x0c";
    const header = "\xff\xd8\xff\xc3\x00\x11\x0c\x00\x01\x00\x1f" ++ frame ++
        "\xff\xc4\x00\x14\x00" ++ counts ++ "\xff\xc4\x00\x14\x01" ++ counts ++
        "\xff\xc4\x00\x14\x02" ++ counts ++ scan;
    var data: [152]u8 = @splat(0);
    for (0..93) |i| {
        const bit = 13 * i + 1;
        data[bit / 8] |= @as(u8, 128) >> @intCast(bit % 8);
    }
    var pixels: [31][3]u16 = undefined;
    try std.testing.expectError(error.InvalidSample, unpackRgb(header ++ data ++ "\xff\xd9", 31, 1, 12, &pixels));
}
