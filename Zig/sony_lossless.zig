// Sony Bayer lossless ARW. Each JPEG sample group is a 2x2 RGGB cell.
const std = @import("std");
const lossless = @import("lossless_jpeg.zig");

pub const width = 7168;
pub const height = 5120;
const side = 512;
pub const max_tiles = 80_000_000 / (side * side);
pub const Tiles = [max_tiles]u32;

// SOF3, 14 bits, 256x256 groups, four unit-sampled components sharing DC 0.
// The 31-byte Huffman table follows. SOS selects predictor 1 with no shift.
const frame = "\xff\xd8\xff\xc3\x00\x14\x0e\x01\x00\x01\x00\x04" ++
    "\x01\x11\x00\x02\x11\x00\x03\x11\x00\x04\x11\x00\xff\xc4\x00\x22\x00";
const scan = "\xff\xda\x00\x0e\x04\x01\x00\x02\x00\x03\x00\x04\x00\x01\x00\x00";
const scan_start = frame.len + 31;
const entropy_start = scan_start + scan.len;

pub fn jpegBytes(data: []const u8) ![]const u8 {
    // Sony includes up to 15 fill bytes after EOI in each TIFF byte count.
    var end = data.len;
    while (end != 0 and data[end - 1] == 0xff) {
        end -= 1;
        if (data.len - end > 15) return error.InvalidPadding;
    }
    if (data.len % 16 != 0 or end < 2 or !std.mem.eql(u8, data[end - 2 .. end], "\xff\xd9")) return error.UnsupportedJpeg;
    return data[0 .. end - 2];
}

fn decodeTile(pitch: usize, bytes: []const u8, scratch: []u16, out: []u16) !void {
    const data = try jpegBytes(bytes);
    if (data.len <= entropy_start or
        !std.mem.startsWith(u8, data, frame) or
        !std.mem.eql(u8, data[scan_start..entropy_start], scan)) return error.UnsupportedJpeg;
    const dc = data[frame.len..][0..31];
    try lossless.decodeScan14(10, 4, dc, data[entropy_start..], side * 2, side / 2, scratch);

    for (0..side / 2) |y| {
        const row = scratch[y * 2 * side ..][0 .. 2 * side];
        const top = out[y * 2 * pitch ..][0..side];
        const bottom = out[(y * 2 + 1) * pitch ..][0..side];
        for (0..side / 2) |x| {
            top[2 * x] = row[4 * x];
            top[2 * x + 1] = row[4 * x + 1];
            bottom[2 * x] = row[4 * x + 2];
            bottom[2 * x + 1] = row[4 * x + 3];
        }
    }
}

// Offsets are in physical order, down each column before the next column.
fn tileOrigin(index: usize, pitch: usize, rows: usize) usize {
    return (index % rows) * side * pitch + (index / rows) * side;
}

pub fn decode(payload: []const u8, tiles: *const Tiles, pitch: usize, out: []u16) !void {
    if (pitch == 0 or pitch % side != 0 or out.len % pitch != 0 or (out.len / pitch) % side != 0) return error.InvalidDimensions;
    const rows = out.len / pitch / side;
    const count = rows * (pitch / side);
    if (count == 0 or count > tiles.len) return error.InvalidDimensions;
    if (tiles[0] != 0) return error.InvalidTiles;
    const Jobs = struct {
        bytes: []const u8,
        offsets: []const u32,
        pitch: usize,
        rows: usize,
        pixels: []u16,

        fn group(self: *const @This(), scratch: []u16, first: usize, stop: usize) !void {
            for (first..stop) |i| {
                const start = self.offsets[i];
                const end: usize = if (i + 1 < self.offsets.len) self.offsets[i + 1] else self.bytes.len;
                if (start >= end or end > self.bytes.len) return error.InvalidTiles;
                try decodeTile(self.pitch, self.bytes[start..end], scratch, self.pixels[tileOrigin(i, self.pitch, self.rows)..]);
            }
        }
    };
    const jobs = Jobs{ .bytes = payload, .offsets = tiles[0..count], .pitch = pitch, .rows = rows, .pixels = out };
    try @import("raw_blocks.zig").run(u16, std.heap.page_allocator, side * side, count, &jobs, Jobs.group);
}

test "Sony lossless physical tiles run down columns" {
    try std.testing.expectEqual(0, tileOrigin(0, width, 10));
    try std.testing.expectEqual(512 * 7168, tileOrigin(1, width, 10));
    try std.testing.expectEqual(512, tileOrigin(10, width, 10));
    try std.testing.expectEqual(4608 * 7168 + 6656, tileOrigin(139, width, 10));
}

test "Sony lossless expands four horizontal predictors into RGGB rows and checks EOI fill" {
    // Canonical categories 0..14. First group differences 0,+1,+2,+3,
    // then two zero bits per sample to repeat those values across the tile.
    const dc = "\x00\x01\x04\x02\x03\x01\x01\x01\x01\x01\x00\x00\x00\x00\x00\x00" ++
        "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e";
    var buf: [entropy_start + 65537 + 3]u8 = @splat(0);
    @memcpy(buf[0 .. entropy_start + 2], frame ++ dc ++ scan ++ "\x15\xcf");
    @memcpy(buf[buf.len - 3 ..], "\xff\xd9\xff");
    const allocator = std.testing.allocator;
    const scratch = try allocator.alloc(u16, side * side);
    defer allocator.free(scratch);
    const out = try allocator.alloc(u16, width * side);
    defer allocator.free(out);
    try decodeTile(width, &buf, scratch, out);
    for ([_]usize{ 0, (side - 2) * width + side - 2 }) |i| {
        try std.testing.expectEqualSlices(u16, &.{ 8192, 8193 }, out[i..][0..2]);
        try std.testing.expectEqualSlices(u16, &.{ 8194, 8195 }, out[i + width ..][0..2]);
    }
    buf[buf.len - 1] = 0;
    try std.testing.expectError(error.UnsupportedJpeg, decodeTile(width, &buf, scratch, out));
    buf[buf.len - 1] = 0xff;
    buf[entropy_start - 3] = 2;
    try std.testing.expectError(error.UnsupportedJpeg, decodeTile(width, &buf, scratch, out));
}
