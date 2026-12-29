//! Reduced Sony ARWs are already balanced colour, not CFA samples.
//! Keep the camera's crop and lens projection in sensor coordinates.
const std = @import("std");
const jpeg = @import("lossless_jpeg.zig");
const sony = @import("sony_lossless.zig");
const Pixel = [3]u16;
const Table = [1 << 13]jpeg.Code;
const side = 512;

const frame = "\xff\xd8\xff\xc3\x00\x11\x10\x02\x00\x02\x00\x03\x01";
const chroma = "\x00\x02\x11\x00\x03\x11\x00\xff\xc4\x00\x46\x00";
const scan = "\xff\xda\x00\x0c\x03\x01\x00\x02\x10\x03\x10\x01\x00\x00";

const Levels = struct {
    black: f32,
    scale: [3]f32,

    fn camera(self: Levels, y: u16, cb: u16, cr: u16) Pixel {
        const l = @as(f32, @floatFromInt(y)) - self.black;
        const u = @as(f32, @floatFromInt(cb)) - 16383;
        const v = @as(f32, @floatFromInt(cr)) - 16383;
        const rgb = [3]f32{ l + 1.402 * v, l - 0.344136 * u - 0.714136 * v, l + 1.772 * u };
        var out: Pixel = undefined;
        for (&out, rgb, self.scale) |*value, c, k| value.* = @intFromFloat(std.math.clamp(c * k + 0.5, 0, 65535));
        return out;
    }
};

inline fn read(bits: *jpeg.Scan, table: *const Table, base: u16) !u16 {
    // Category 16 is a prefix only. A 16-bit amplitude is legacy DNG.
    const delta = try bits.difference(true, 13, 15, table);
    return base +% @as(u16, @truncate(@as(u32, @bitCast(delta))));
}

fn tile(data: []const u8, scratch: []Pixel, levels: Levels) !void {
    const d = try sony.jpegBytes(data);
    if (d.len <= 107 or !std.mem.startsWith(u8, d, frame) or !std.mem.eql(u8, d[14..26], chroma) or
        d[59] != 1 or !std.mem.eql(u8, d[93..107], scan)) return error.UnsupportedJpeg;
    const rows: usize = switch (d[13]) {
        0x21 => 1,
        0x22 => 2,
        else => return error.UnsupportedJpeg,
    };
    var tables: [2]Table = undefined;
    try jpeg.table(13, 16, d[26..59], &tables[0]);
    try jpeg.table(13, 16, d[60..93], &tables[1]);
    var bits = jpeg.Scan{ .rest = d[107..] };
    var first: Pixel = @splat(32768);
    for (0..side / rows) |j| {
        var current = first;
        var lower: u16 = 0;
        for (0..side / 2) |i| {
            const y0 = try read(&bits, &tables[0], current[0]);
            current[0] = try read(&bits, &tables[0], y0);
            const y2 = if (rows == 2) try read(&bits, &tables[0], if (i == 0) y0 else lower) else 0;
            if (rows == 2) lower = try read(&bits, &tables[0], y2);
            current[1] = try read(&bits, &tables[1], current[1]);
            current[2] = try read(&bits, &tables[1], current[2]);
            if (i == 0) first = .{ y0, current[1], current[2] };
            const pos = j * rows * side + 2 * i;
            scratch[pos] = levels.camera(y0, current[1], current[2]);
            scratch[pos + 1] = levels.camera(current[0], current[1], current[2]);
            if (rows == 2) {
                scratch[pos + side] = levels.camera(y2, current[1], current[2]);
                scratch[pos + side + 1] = levels.camera(lower, current[1], current[2]);
            }
        }
    }
    try bits.finish();
}

pub fn decode(input: *const @import("arw2_input.zig").Input, pixels: []Pixel) !void {
    const w, const h = input.visible;
    const pitch, const height = input.size;
    const rows = height / side;
    const count = rows * (pitch / side);
    const Jobs = struct {
        bytes: []const u8,
        offsets: []const u32,
        rows: usize,
        width: usize,
        height: usize,
        levels: Levels,
        pixels: []Pixel,
        fn group(self: *const @This(), scratch: []Pixel, begin: usize, end: usize) !void {
            for (begin..end) |i| {
                const start = self.offsets[i];
                const stop = if (i + 1 == self.offsets.len) self.bytes.len else self.offsets[i + 1];
                if (start >= stop or stop > self.bytes.len) return error.InvalidTile;
                try tile(self.bytes[start..stop], scratch, self.levels);
                const x = i / self.rows * side;
                const y = i % self.rows * side;
                const cols = @min(side, self.width -| x);
                if (cols == 0) continue;
                for (0..@min(side, self.height -| y)) |j| {
                    @memcpy(self.pixels[(y + j) * self.width + x ..][0..cols], scratch[j * side ..][0..cols]);
                }
            }
        }
    };
    var levels = Levels{ .black = 2 * @as(f32, @floatFromInt(input.pedestal)), .scale = undefined };
    // The shared pipeline applies As Shot after preparation. Undo the
    // in-camera gains here so the balance is applied only once.
    for (&levels.scale, input.neutral) |*k, n| k.* = @floatCast(n * 65535 / @as(f64, @floatFromInt(input.white_level - input.pedestal)));
    const jobs = Jobs{ .bytes = input.payload, .offsets = input.layout.reduced[0..count], .rows = rows, .width = w, .height = h, .levels = levels, .pixels = pixels };
    try @import("raw_blocks.zig").run(Pixel, std.heap.page_allocator, side * side, count, &jobs, Jobs.group);
}

test "Sony reduced JPEG escape consumes no amplitude and a cut scan fails" {
    var table: Table = @splat(.{});
    table[0] = jpeg.Code.init(1, 16);
    var bits = jpeg.Scan{ .rest = "\x00" };
    try std.testing.expectEqual(0, try read(&bits, &table, 32768));
    try std.testing.expectEqual(7, bits.available);
    bits = .{ .rest = "" };
    try std.testing.expectError(error.Truncated, read(&bits, &table, 32768));
    var scratch: [1]Pixel = undefined;
    const levels = Levels{ .black = 1024, .scale = .{ 2, 4, 3 } };
    try std.testing.expectEqual(Pixel{ 2000, 4000, 3000 }, levels.camera(2024, 16383, 16383));
    try std.testing.expectError(error.UnsupportedJpeg, tile(frame, &scratch, levels));
}
