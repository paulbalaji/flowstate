//! One lossless JPEG tile from an upright EOS R6 Mark III conversion.
const std = @import("std");
const lossless = @import("lossless_jpeg.zig");

// Two 16-bit components per sample pair, 128 pairs by 256 rows.
// Unit sampling, predictor 1, separate DC tables and no point transform.
const frame = "\xff\xd8\xff\xc3\x00\x0e\x10\x01\x00\x00\x80\x02\x00\x11\x00\x01\x11\x00";
const scan = "\xff\xda\x00\x0a\x02\x00\x00\x01\x10\x01\x00\x00";

pub fn decode(jpeg: []const u8, pixels: []u16) !void {
    return decodeTile(jpeg, 256, 256, .checked, pixels);
}

pub fn decodeMosaic(jpeg: []const u8, width: usize, height: usize, allow_escape: bool, pixels: []u16) !void {
    return decodeTile(jpeg, width, height, if (allow_escape) .modern else .legacy, pixels);
}

const Layout = enum { checked, legacy, modern };

fn decodeTile(jpeg: []const u8, width: usize, height: usize, layout: Layout, pixels: []u16) !void {
    // SOF3 is lossless. There is no quantisation step. Some writers
    // repeat the second component's ID in its unused table selector.
    if (jpeg.len < frame.len or !std.mem.startsWith(u8, jpeg, frame[0..7]) or
        !std.mem.eql(u8, jpeg[11..17], frame[11..17]) or
        (jpeg[17] != 0 and (layout == .checked or jpeg[17] != 1))) return error.UnsupportedJpeg;
    if (std.mem.readInt(u16, jpeg[7..9], .big) != height or
        @as(usize, std.mem.readInt(u16, jpeg[9..11], .big)) * 2 != width) return error.InvalidDimensions;
    var rest = jpeg[frame.len..];
    var dc: [2][]const u8 = undefined;
    // One DHT segment can define several tables. The sixteen code
    // counts give each table's own length within that segment.
    var segment: []const u8 = &.{};
    for (&dc, 0..) |*table, id| {
        if (segment.len == 0) {
            if (rest.len < 4 or !std.mem.startsWith(u8, rest, "\xff\xc4")) return error.UnsupportedJpeg;
            const len: usize = std.mem.readInt(u16, rest[2..4], .big);
            if (len < 20 or len > 70 or rest.len < len + 2) return error.InvalidTable;
            segment = rest[4 .. len + 2];
            rest = rest[len + 2 ..];
        }
        if (segment.len < 18 or segment[0] != id) return error.InvalidTable;
        var end: usize = 17;
        for (segment[1..17]) |count| end += count;
        if (end > segment.len or end > 34) return error.InvalidTable;
        table.* = segment[1..end];
        segment = segment[end..];
        if (layout == .checked and segment.len != 0) return error.InvalidTable;
        if (layout == .checked and std.mem.findScalar(u8, table.*[16..], 16) != null) return error.UnsupportedTable;
    }
    if (segment.len != 0) return error.InvalidTable;
    if (rest.len <= scan.len + 2 or !std.mem.startsWith(u8, rest, scan) or
        !std.mem.endsWith(u8, rest, "\xff\xd9")) return error.UnsupportedJpeg;
    try lossless.decodeScan16(switch (layout) {
        .modern => .uniform,
        .legacy => .legacy,
        .checked => .ones,
    }, dc, rest[scan.len .. rest.len - 2], width, height, pixels);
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
    try decodeMosaic(joined, 256, 256, false, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 1, 3, 1, 3 }, pixels[0..6]);
    var malformed = joined.*;
    malformed[21] -= 1;
    try std.testing.expectError(error.InvalidTable, decodeMosaic(&malformed, 256, 256, false, &pixels));
}
