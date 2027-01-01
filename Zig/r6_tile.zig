//! One lossless JPEG tile from an upright EOS R6 Mark III conversion.
const std = @import("std");
const lossless = @import("lossless_jpeg.zig");

// Two 16-bit components per sample pair, 128 pairs by 256 rows.
// Unit sampling, predictor 1, separate DC tables and no point transform.
const frame = "\xff\xd8\xff\xc3\x00\x0e\x10\x01\x00\x00\x80\x02\x00\x11\x00\x01\x11\x00";
const scan = "\xff\xda\x00\x0a\x02\x00\x00\x01\x10\x01\x00\x00";

pub fn decode(jpeg: []const u8, pixels: []u16) !void {
    return decodeTile(try lossless.Header.read(jpeg), 256, 256, .checked, pixels);
}

pub fn decodeMosaic(header_data: lossless.Header, width: usize, height: usize, allow_escape: bool, pixels: []u16) !void {
    return decodeTile(header_data, width, height, if (allow_escape) .modern else .legacy, pixels);
}

const Layout = enum { checked, legacy, modern };

fn decodeTile(h: lossless.Header, width: usize, height: usize, layout: Layout, pixels: []u16) !void {
    try h.check(16, 0x11, &.{ 0, 1 }, 1);
    if (2 * h.columns != width or h.rows != height) return error.InvalidDimensions;
    const dc = h.dc[0..2].*;
    if (layout == .checked) for (dc) |table| {
        if (std.mem.findScalar(u8, table[16..], 16) != null) return error.UnsupportedTable;
    };
    try lossless.decodeScan16(switch (layout) {
        .modern => .uniform,
        .legacy => .legacy,
        .checked => .ones,
    }, dc, h.entropy, width, height, pixels);
}

// Synthetic sparse tables. Both use 0 for zero. The first uses 10 for
// category 15, the second uses 110 for 15 and 10 for category 1.
const first = "\xff\xc4\x00\x1a\x00" ++
    "\x01\x01\x00\x00\x05\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x0f\x02\x03\x04\x05\x06";
const second = "\xff\xc4\x00\x1a\x01" ++
    "\x01\x01\x01\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x01\x0f\x03\x04\x06\x07";
const header = frame ++ first ++ second ++ scan;
// Differences -32767, -32766, 0, +1 then zeros. Five one bits pad the scan.
const tile = header ++ "\x80\x00\x60\x00\x2a" ++ @as([8191]u8, @splat(0)) ++ "\x1f\xff\xd9";

test "R6 tile predicts each component from its own left or first sample above" {
    var pixels: [256 * 256]u16 = undefined;
    try decode(tile, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 1, 3, 1, 3 }, pixels[0..6]);
    try std.testing.expectEqualSlices(u16, &.{ 1, 3, 1, 2, 1, 2 }, pixels[254..260]);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2 }, pixels[pixels.len - 2 ..]);
}

test "R6 flat component uses only two difference categories" {
    const flat = "\xff\xc4\x00\x15\x00" ++
        "\x01\x01" ++ @as([14]u8, @splat(0)) ++ "\x00\x0f";
    const sparse = frame ++ flat ++ second ++ scan ++ tile[header.len..];
    var pixels: [256 * 256]u16 = undefined;
    try decode(sparse, &pixels);
    for (0..pixels.len / 2) |i| try std.testing.expectEqual(@as(u16, 1), pixels[2 * i]);

    var malformed = sparse.*;
    malformed[frame.len + flat.len - 1] = 0;
    try std.testing.expectError(error.InvalidTable, decode(&malformed, &pixels));
}

test "R6 tile rejects malformed markers, unsupported tables and bad padding" {
    var pixels: [256 * 256]u16 = undefined;
    try std.testing.expectError(error.InvalidDimensions, decode(tile, pixels[1..]));
    for (0..header.len + 1) |end| {
        if (decode(tile[0..end], &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
    for ([_]usize{ 30, 90 }) |percent| {
        if (decode(tile[0 .. tile.len * percent / 100], &pixels)) |_| return error.AcceptedCut else |_| {}
    }
    // Wrong frame precision, truncated DHT, duplicate ID, category 16,
    // duplicate symbol, predictor 2, unescaped FF, padding, missing EOI.
    for ([_][2]usize{
        .{ 6, 14 },               .{ frame.len + 3, 25 }, .{ frame.len + first.len + 4, 0 },
        .{ frame.len + 22, 16 },  .{ frame.len + 22, 0 }, .{ header.len - 3, 2 },
        .{ header.len + 3, 255 }, .{ tile.len - 3, 30 },  .{ tile.len - 1, 0 },
    }) |change| {
        var altered = tile.*;
        altered[change[0]] = @intCast(change[1]);
        if (decode(&altered, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
}

test "R6 camera scan accepts a 15-bit code and a single final pad bit" {
    // The 15-bit code 110100000000000 precedes 15 zero difference
    // bits (-32767). The second component retains the half-scale seed.
    const long = "\x01\x00\x00\x05\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00" ++
        "\x00\x01\x02\x03\x04\x05\x0f";
    const dc = [2][]const u8{ long, second[5..] };
    var pair: [2]u16 = undefined;
    try lossless.decodeScan16(.ones, dc, "\xd0\x00\x00\x01", 2, 1, &pair);
    try std.testing.expectEqual([2]u16{ 1, 32768 }, pair);
    try std.testing.expectError(error.InvalidPadding, lossless.decodeScan16(.ones, dc, "\xd0\x00\x00\x00", 2, 1, &pair));
    try std.testing.expectError(error.Truncated, lossless.decodeScan16(.ones, dc, "\xd0\x00\x00", 2, 1, &pair));
}

test "DNG lossless tiles may put both DC tables in one bounded segment" {
    const joined = frame[0..17] ++ "\x01\xff\xc4\x00\x32" ++ first[4..] ++ second[4..] ++ scan ++ tile[header.len..];
    var pixels: [256 * 256]u16 = undefined;
    try decodeMosaic(try lossless.Header.read(joined), 256, 256, false, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 1, 3, 1, 3 }, pixels[0..6]);
    var malformed = joined.*;
    malformed[21] -= 1;
    try std.testing.expectError(error.InvalidTable, lossless.Header.read(&malformed));
}
