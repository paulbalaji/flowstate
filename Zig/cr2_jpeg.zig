// Canon CR2 full RAW and Dual Pixel primary strip, in JPEG scan order.
const std = @import("std");
const jpeg = @import("lossless_jpeg.zig");

pub fn decode(payload: []const u8, dst: ?[]u16) !void {
    return unpack(payload, 3440, 2272, dst);
}

// The two DC tables precede SOF3. Scan components 1,2,3,4 use tables
// 0,1,0,1 with unit sampling, predictor 1 and no point transform.
fn unpack(payload: []const u8, columns: usize, rows: usize, dst: ?[]u16) !void {
    const m = try Mosaic.read(payload);
    if (m.bits != 14 or m.components != 4 or m.rows != rows or m.stride != columns * 4) return error.InvalidDimensions;
    // Both strips use the same code lengths, leaving the all-ones prefix free.
    const counts = [_]u8{ 0, 1, 4, 2, 3, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0 };
    if (!std.mem.eql(u8, m.dc[0..16], &counts)) return error.UnsupportedTable;
    if (dst) |pixels| try m.decodeScan(pixels);
}

// Canon stores a single predictor stream. Slice boundaries are applied
// only after prediction, even when the last slice has a different width.
pub const Mosaic = struct {
    bits: u8,
    components: u8,
    stride: usize,
    rows: usize,
    dc: []const u8,
    entropy: []const u8,

    pub fn read(p: []const u8) !Mosaic {
        const h = try jpeg.Header.read(p);
        if ((h.bits != 12 and h.bits != 14) or (h.components != 2 and h.components != 4)) return error.UnsupportedJpeg;
        try h.check(h.bits, 0x11, (&[_]u8{ 0, 1, 0, 1 })[0..h.components], 1);
        if (h.dc[0].len != 17 + h.bits or !std.mem.eql(u8, h.dc[0], h.dc[1])) return error.UnsupportedTable;
        return .{ .bits = h.bits, .components = h.components, .stride = h.columns * h.components, .rows = h.rows, .dc = h.dc[0], .entropy = h.entropy };
    }

    pub fn decodeScan(self: Mosaic, pixels: []u16) !void {
        switch (self.bits) {
            inline 12, 14 => |bits| switch (self.components) {
                inline 2, 4 => |n| return jpeg.decodeScan(if (n == 2) 11 else 10, bits, n, 1, .ones, .{self.dc}, self.entropy, self.stride, self.rows, pixels),
                else => unreachable,
            },
            else => unreachable,
        }
    }
};

// Two rows of three four-component groups. The differences cover all
// categories, both signed extrema, stuffed bytes and a short final code.
const fixture = "ffd8ffc40042000001040203010101010100000000000006040805070309000a02010c0b0d0e" ++
    "010001040203010101010100000000000006040805070309000a02010c0b0d0effc300140e00020003" ++
    "04011100021100031100041100ffda000e040100021003000410010000ff009fff00ff007fff009f3f" ++
    "efff00ff00e0003d634f203f60380d7ff600fe7fff00a003fcff00ff009f79ce73ffd9";

test "5D IV predicts each scan component from the left or above" {
    var buf: [fixture.len / 2]u8 = undefined;
    const payload = try std.fmt.hexToBytes(&buf, fixture);
    var pixels: [24]u16 = undefined;
    try unpack(payload, 3, 2, &pixels);
    try std.testing.expectEqualSlices(u16, &.{
        0,   16383, 8192, 8191, 16383, 0,     8194, 8187, 16375, 16,    8162, 8251,
        128, 16127, 8704, 7167, 2176,  12031, 8703, 7168, 2176,  12031, 8703, 7168,
    }, &pixels);
    try std.testing.expectError(error.InvalidDimensions, decode(payload, &pixels));
    try std.testing.expectError(error.InvalidDimensions, unpack(payload, 3, 2, pixels[0..23]));
}

test "5D IV rejects changed headers, early end markers and invalid entropy" {
    var buf: [fixture.len / 2]u8 = undefined;
    const payload = try std.fmt.hexToBytes(&buf, fixture);
    var pixels: [24]u16 = undefined;
    for (0..108) |index| {
        var changed = buf;
        changed[index] ^= 1;
        if (unpack(&changed, 3, 2, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
    for (0..payload.len - 2) |end| {
        var shortened = buf;
        @memcpy(shortened[end..][0..2], "\xff\xd9");
        if (unpack(shortened[0 .. end + 2], 3, 2, &pixels)) |_| return error.ExpectedRejection else |_| {}
    }
    buf[109] = 1;
    try std.testing.expectError(error.InvalidStuffing, unpack(&buf, 3, 2, &pixels));
    buf[109] = 0;
    buf[152] &= 0xfe;
    try std.testing.expectError(error.InvalidPadding, unpack(&buf, 3, 2, &pixels));
}

test "5D IV rejects matching invalid DC tables" {
    var buf: [fixture.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&buf, fixture);
    var pixels: [24]u16 = undefined;
    // Move the ten-bit code to length nine, assigning an all-ones prefix.
    for ([_]usize{ 15, 47 }) |offset| {
        buf[offset] = 2;
        buf[offset + 1] = 0;
    }
    try std.testing.expectError(error.UnsupportedTable, unpack(&buf, 3, 2, &pixels));
    _ = try std.fmt.hexToBytes(&buf, fixture);
    for ([_]usize{ 23, 55 }) |offset| buf[offset] = 4;
    try std.testing.expectError(error.InvalidTable, unpack(&buf, 3, 2, &pixels));
}

test "12-bit CR2 starts both components at half range" {
    // Category zero has a one-bit code. Eight zero differences.
    const dc = "\x01\x00\x00\x00\x0c" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c";
    const payload = "\xff\xd8\xff\xc4\x00\x3e\x00" ++ dc ++ "\x01" ++ dc ++
        "\xff\xc3\x00\x0e\x0c\x00\x02\x00\x02\x02\x01\x11\x00\x02\x11\x00" ++
        "\xff\xda\x00\x0a\x02\x01\x00\x02\x10\x01\x00\x00\x00\xff\xd9";
    var pixels: [8]u16 = undefined;
    try (try Mosaic.read(payload)).decodeScan(&pixels);
    try std.testing.expectEqual(@as([8]u16, @splat(2048)), pixels);
    for ([_]usize{ 30, 90 }) |percent| {
        const cut = payload[0 .. payload.len * percent / 100];
        const mosaic = Mosaic.read(cut) catch continue;
        if (mosaic.decodeScan(&pixels)) |_| return error.AcceptedCut else |_| {}
    }
}
