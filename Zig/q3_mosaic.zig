// Offline Q3 sensor probe. The GR III uses the same two-component, 14-bit
// lossless JPEG predictor (T.81 Annex H) with a different header and table.
const std = @import("std");
const pages = @import("pages.zig");
const dng = @import("dng_warp.zig");

const lossless = @import("lossless_jpeg.zig");

// Frame component IDs 0/1, unit sampling, shared DC table 0, horizontal
// prediction, no point transform, restart markers or additional scans.
fn unpack(jpeg: []const u8, width: usize, height: usize, pixels: []u16) !void {
    return unpackHorizontal14(8, try lossless.Header.read(jpeg), width, height, pixels);
}

pub fn unpackHorizontal14(comptime max_bits: u4, header: lossless.Header, width: usize, height: usize, pixels: []u16) !void {
    try header.check(14, 0x11, &.{ 0, 0 }, 1);
    if (header.dc[0].len != 31) return error.InvalidTable;
    if (width != 2 * header.columns or height != header.rows) return error.InvalidDimensions;
    return lossless.decodeScan14(max_bits, 2, header.dc[0][0..31], header.entropy, width, height, pixels);
}

pub const sensor_width = 9536;
pub const sensor_height = 6344;

pub fn decode(allocator: std.mem.Allocator, data: []const u8) ![]u16 {
    const jpeg = try dng.q3Strip(data);
    const pixels = try pages.buffer(allocator, u16, sensor_width * sensor_height);
    errdefer pages.discard(allocator, pixels);
    try unpack(jpeg, sensor_width, sensor_height, pixels);
    return pixels;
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

// Synthetic 3x3 pairs, independently decoded by LibRaw. The differences
// cover every category, including signed extrema and a stuffed final byte.
const fixture = "ffd8ffc3000e0e0003000302001100011100ffc400220000010402020301020000000000000000" ++
    "0706080509040a030b0c0200010d0effda000a0200000100010000ff007fff00fbff00ff00ff00" ++
    "ff00ff008001f7efefaf263c827c80dfec035ffec00f1fff00ffd9";

test "Q3 horizontal prediction restarts each component from the preceding row" {
    var buf: [fixture.len / 2]u8 = undefined;
    const jpeg = try std.fmt.hexToBytes(&buf, fixture);
    var pixels: [18]u16 = undefined;
    try unpack(jpeg, 6, 3, &pixels);
    try std.testing.expectEqualSlices(u16, &.{
        0,  16383, 16383, 0,     16383, 1,
        1,  16381, 5,     16373, 21,    16341,
        65, 16253, 321,   15741, 1345,  13693,
    }, &pixels);
    try std.testing.expectError(error.InvalidDimensions, unpack(jpeg, 6, 3, pixels[0..17]));
    try std.testing.expectError(error.InvalidDimensions, unpack(jpeg, 2, 9, &pixels));
}

test "Q3 rejects incomplete entropy, malformed tables and unsupported scans" {
    var buf: [fixture.len / 2]u8 = undefined;
    const jpeg = try std.fmt.hexToBytes(&buf, fixture);
    var pixels: [18]u16 = undefined;
    for (0..jpeg.len - 2) |end| {
        var shortened = buf;
        @memcpy(shortened[end..][0..2], "\xff\xd9");
        if (unpack(shortened[0 .. end + 2], 6, 3, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
    // Overfull tree, duplicate category, out-of-range category, predictor,
    // unescaped marker, impossible first sample, surplus bytes, missing escape.
    for ([_][2]u8{
        .{ 23, 3 }, .{ 39, 6 }, .{ 39, 15 },    .{ 63, 2 },
        .{ 67, 1 }, .{ 68, 0 }, .{ 101, 0xfe }, .{ 102, 1 },
    }) |change| {
        var altered = buf;
        altered[change[0]] = change[1];
        if (unpack(&altered, 6, 3, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
}

test "Q3 reads a final short code before a single padding bit" {
    var buf: [fixture.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&buf, fixture);
    @memcpy(buf[7..11], "\x00\x01\x00\x01");
    var pixels: [2]u16 = undefined;
    // +64 (00 1000000) then zero (111110), followed by one pad bit.
    @memcpy(buf[66..70], "\x20\x7d\xff\xd9");
    try unpack(buf[0..70], 2, 1, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 8256, 8192 }, &pixels);
    buf[67] &= 0xfe;
    try std.testing.expectError(error.InvalidPadding, unpack(buf[0..70], 2, 1, &pixels));
}

test "Q3 JPEG permits fill before frame, table, scan and end markers" {
    var buf: [fixture.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&buf, fixture);
    const filled = buf[0..2].* ++ "\xff" ++ buf[2..18].* ++ "\xff\xff" ++ buf[18..54].* ++ "\xff" ++ buf[54 .. buf.len - 2].* ++ "\xff" ++ buf[buf.len - 2 ..].*;
    var a: [18]u16 = undefined;
    var b: [18]u16 = undefined;
    try unpack(&buf, 6, 3, &a);
    try unpack(filled, 6, 3, &b);
    try std.testing.expectEqual(a, b);
}
