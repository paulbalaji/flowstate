// Rotate the measured orientation-6 linear RGB crop as each tile is decoded.
const std = @import("std");
const dng = @import("iphone_dng.zig");
const jpeg = @import("iphone_jpeg.zig");
const Camera = [3]u16;
fn place(comptime channels: usize, dst: [][channels]u16, stride: usize, tile: []const Camera, side: usize, lut: *const [1024]u16) void {
    // Contiguous writes in the upright image. Read each sensor column
    // backwards and expand the 10-bit samples only after prediction.
    for (0..side) |x| {
        const row = dst[x * stride ..][0..side];
        for (row, 0..) |*out, y| {
            const pixel = tile[(side - 1 - y) * side + x];
            for (pixel, 0..) |v, i| out[i] = lut[v];
            if (channels == 4) out[3] = 65535;
        }
    }
}

pub fn cameraFrame(allocator: std.mem.Allocator, input: *const dng.Input) ![]Camera {
    const dst = try allocator.alloc(Camera, input.tiles.width * input.tiles.height);
    errdefer allocator.free(dst);
    try decode(3, allocator, input, dst);
    return dst;
}

pub fn decode(comptime channels: usize, allocator: std.mem.Allocator, input: *const dng.Input, dst: [][channels]u16) !void {
    comptime std.debug.assert(channels == 3 or channels == 4);
    const tile_side = input.tiles.tw;
    if (dst.len != input.tiles.height * input.tiles.width) return error.InvalidDimensions;
    const Jobs = struct {
        source: *const dng.Input,
        pixels: [][channels]u16,

        fn tiles(self: *const @This(), tile: []Camera, first: usize, end: usize) !void {
            const width = self.source.tiles.height;
            const side = self.source.tiles.tw;
            const columns = self.source.tiles.width / side;
            for (first..end) |index| {
                const payload = self.source.tiles.get(index);
                if (self.source.jxl) try @import("iphone_jxl.zig").decode(payload, side, tile) else try jpeg.unpack(payload, side, tile);
                const col = width - side * (1 + index / columns);
                const row = side * (index % columns);
                place(channels, self.pixels[row * width + col ..], width, tile, side, &self.source.lut);
            }
        }
    };
    const jobs = Jobs{ .source = input, .pixels = dst };
    try @import("raw_blocks.zig").run(Camera, allocator, tile_side * tile_side, input.tiles.count, &jobs, Jobs.tiles);
}

test "iPhone orientation 6 turns each tile clockwise without touching neighbours" {
    var table: [1024]u16 = undefined;
    for (&table, 0..) |*v, i| v.* = @intCast(i * 64);
    const raw = [_]Camera{ .{ 1, 0, 8 }, .{ 2, 3, 4 }, .{ 10, 11, 12 }, .{ 0, 123, 1023 } };
    var dst: [8]Camera = @splat(@splat(17));
    place(3, dst[1..], 4, &raw, 2, &table);
    try std.testing.expectEqualSlices(Camera, &.{
        @splat(17), .{ 640, 704, 768 },  .{ 64, 0, 512 },    @splat(17),
        @splat(17), .{ 0, 7872, 65472 }, .{ 128, 192, 256 }, @splat(17),
    }, &dst);
    var rgba: [8][4]u16 = @splat(@splat(17));
    place(4, rgba[1..], 4, &raw, 2, &table);
    for (dst, rgba, 0..) |rgb, pixel, i| {
        try std.testing.expectEqual(rgb, pixel[0..3].*);
        try std.testing.expectEqual(@as(u16, if (i % 4 == 1 or i % 4 == 2) 65535 else 17), pixel[3]);
    }
}
