// Horizontal lossless JPEG predictor for 14- and 16-bit camera mosaics (T.81 Annex H).
const std = @import("std");

pub const Code = struct {
    total: u5 = 0,
    category: u4 = 0,

    pub fn init(bits: usize, category: u8) Code {
        return .{ .total = @intCast(bits + category), .category = @intCast(category) };
    }
};

// The 14-bit cameras use every category. Converted 16-bit DNGs have
// sparse tables and no category 16 escape. Bound code lengths per layout.
fn table(comptime max_bits: u4, comptime precision: u5, data: []const u8, lut: *[1 << max_bits]Code) !void {
    if (data.len < 17) return error.InvalidTable;
    @memset(lut, .{});
    var cursor: usize = 0;
    var symbol: usize = 16;
    var seen: [if (precision == 14) 15 else 16]bool = @splat(false);
    for (data[0..16], 1..) |count, bits| {
        if (count == 0) continue;
        if (bits > max_bits) return error.UnsupportedTable;
        const size = @as(usize, lut.len) >> @intCast(bits);
        for (0..count) |_| {
            if (symbol == data.len or cursor + size > lut.len) return error.InvalidTable;
            const k = data[symbol];
            if (k >= seen.len or seen[k]) return error.InvalidTable;
            seen[k] = true;
            @memset(lut[cursor..][0..size], Code.init(bits, k));
            cursor += size;
            symbol += 1;
        }
    }
    if (symbol != data.len) return error.InvalidTable;
    if (precision == 16 and (!seen[15] or cursor == lut.len)) return error.InvalidTable;
}

// Keep the next prefix in the high bits, zero-padded only for the
// final lookup. A complete symbol (prefix plus amplitude) fits in 30 bits.
pub const Scan = struct {
    rest: []const u8,
    buffer: u64 = 0,
    available: u6 = 0,

    inline fn fill(self: *Scan, comptime stuffed: bool, comptime need: u6) !void {
        if (self.available >= need) return;
        if (self.rest.len >= 4) {
            const word = std.mem.readInt(u32, self.rest[0..4], .big);
            // A zero byte in the complement flags a possible 0xff.
            if (!stuffed or ((~word -% 0x01010101) & word & 0x80808080) == 0) {
                self.buffer |= @as(u64, word) << (32 - self.available);
                self.available += 32;
                self.rest = self.rest[4..];
                return;
            }
        }
        while (self.available < need and self.rest.len != 0) {
            const byte = self.rest[0];
            self.rest = self.rest[1..];
            if (stuffed and byte == 0xff) {
                if (self.rest.len == 0 or self.rest[0] != 0) return error.InvalidStuffing;
                self.rest = self.rest[1..];
            }
            self.buffer |= @as(u64, byte) << (56 - self.available);
            self.available += 8;
        }
    }

    pub inline fn difference(self: *Scan, comptime stuffed: bool, comptime max_bits: u4, comptime amplitude: u5, lut: *const [1 << max_bits]Code) !i32 {
        try self.fill(stuffed, @as(u6, max_bits) + amplitude);
        const code = lut[self.buffer >> (0 -% @as(u6, max_bits))];
        if (code.total == 0) return error.InvalidCode;
        if (code.total > self.available) return error.Truncated;
        const tail: u32 = @truncate(self.buffer >> (0 -% @as(u6, code.total)));
        self.buffer <<= code.total;
        self.available -= code.total;
        const mask = (@as(u32, 1) << code.category) - 1;
        const bits: i32 = @intCast(tail & mask);
        return if (bits <= mask / 2) bits - @as(i32, @intCast(mask)) else bits;
    }

    pub fn finish(self: Scan) !void {
        if (self.rest.len != 0 or self.available > 7 or @clz(~self.buffer) < self.available) return error.InvalidPadding;
    }
};

// One shared DC table and predictor 1. The caller checks the frame and scan
// headers. Width counts interleaved samples in one JPEG row, before reordering.
pub fn decodeScan14(
    comptime max_bits: u4,
    comptime components: usize,
    dc: *const [31]u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    return decodeScan(max_bits, 14, components, 1, .{dc}, entropy, width, height, pixels);
}

// Two independent, sparse DC tables in component order. The largest
// observed code has 15 bits, and the first prediction is 32768.
pub fn decodeScan16(
    dc: [2][]const u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    return decodeScan(15, 16, 2, 2, dc, entropy, width, height, pixels);
}

fn decodeScan(
    comptime max_bits: u4,
    comptime precision: u5,
    comptime components: usize,
    comptime tables: usize,
    dc: [tables][]const u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    if (height == 0 or width == 0 or width % components != 0 or
        pixels.len % width != 0 or pixels.len / width != height) return error.InvalidDimensions;
    var lut: [tables][1 << max_bits]Code = undefined;
    for (dc, &lut) |data, *codes| try table(max_bits, precision, data, codes);
    var reader = Scan{ .rest = entropy };
    for (0..height) |y| {
        const base = y * width;
        // Each component starts at half scale, then predicts from its own
        // left neighbour or from above at the beginning of each row.
        var prior: [components]u16 = if (y == 0) @splat(1 << (precision - 1)) else pixels[base - width ..][0..components].*;
        var x: usize = 0;
        while (x < width) : (x += components) {
            inline for (0..components) |c| {
                const value = prior[c] + try reader.difference(true, max_bits, if (precision == 14) 14 else 15, &lut[c % tables]);
                if (value < 0 or value >= 1 << precision) return error.InvalidSample;
                prior[c] = @intCast(value);
            }
            pixels[base + x ..][0..components].* = prior;
        }
    }
    try reader.finish();
}
