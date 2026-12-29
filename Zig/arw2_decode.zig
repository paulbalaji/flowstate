//! Sony compressed ARW2 sensor decode.
const std = @import("std");

// A 32-pixel run stores its even sites first, then its odd sites. Each
// little-endian packet places two absolute samples among 14 differences.
const Packet = packed struct(u128) {
    high: u11,
    low: u11,
    high_index: u4,
    low_index: u4,
    differences: u98,
};

const Levels = [2048]u16;

pub fn validateCurve(curve: [4]u16) !void {
    var previous: u16 = 0;
    for (curve) |word| {
        if (word <= previous or word >= 1 << 14 or word & 3 != 0) return error.InvalidCurve;
        previous = word;
    }
}

fn levels(curve: [4]u16) !Levels {
    try validateCurve(curve);
    // The four knees in tag 0x7010 use quarter-steps on the 12-bit
    // input axis. Each knee doubles the slope. Expand the even input
    // codes only, retaining values above sensor white for the caller.
    var lut: Levels = undefined;
    for (&lut, 0..) |*value, i| {
        const x: u16 = @intCast(i * 2);
        value.* = x;
        inline for (curve, 0..) |word, j| value.* += (x -| (word >> 2)) << j;
    }
    return lut;
}

fn unpack(data: *const [32]u8, lut: *const Levels, out: *[32]u16) !void {
    for (0..2) |parity| {
        const bytes = data[parity * 16 ..][0..16];
        const packet: Packet = @bitCast(std.mem.readInt(u128, bytes, .little));
        if (packet.high < packet.low or packet.high_index == packet.low_index) return error.InvalidPacket;

        const bits = @bitSizeOf(u11) - @clz(packet.high - packet.low);
        const shift = bits -| 7;
        var differences = packet.differences;
        for (0..16) |i| {
            const code = if (i == packet.high_index) packet.high else if (i == packet.low_index) packet.low else blk: {
                const delta: u7 = @truncate(differences);
                differences >>= 7;
                // Rounding can carry a difference above the stored high.
                const sample = packet.low + (@as(u16, delta) << shift);
                break :blk @min(sample, 2047);
            };
            out[2 * i + parity] = lut[code];
        }
    }
}

// Mode 1 stores two little-endian 12-bit samples in three bytes. Keep
// the same left-aligned scale as the packet decoder and the file levels.
pub fn pairs(payload: []const u8, out: []u16) !void {
    if (out.len % 2 != 0 or payload.len != out.len / 2 * 3) return error.InvalidDimensions;
    for (0..out.len / 2) |i| {
        const pair = std.mem.readInt(u24, payload[i * 3 ..][0..3], .little);
        out[2 * i] = @as(u16, @truncate(pair & 4095)) << 2;
        out[2 * i + 1] = @as(u16, @intCast(pair >> 12)) << 2;
    }
}

// Mode 3 has one predictor for the entire frame. A leading 11 or 10
// gives one or two bits. 011 means unchanged, 010 means three bits.
// With a 00 prefix each further zero adds a bit to the magnitude.
fn difference(bits: *@import("r6_crx.zig").Stream) !i32 {
    const count: u5 = switch (try bits.take(2)) {
        3 => 1,
        2 => 2,
        1 => if (try bits.take(1) == 1) return 0 else 3,
        else => blk: {
            const zeros = @clz(bits.peek());
            if (zeros > 8) return error.InvalidSample;
            _ = try bits.take(@intCast(zeros + 1));
            break :blk @intCast(4 + zeros);
        },
    };
    const v: i32 = @intCast(try bits.take(count));
    const limit = @as(i32, 1) << count;
    return if (v < limit >> 1) v + 1 - limit else v;
}

pub fn columns(payload: []const u8, width: usize, out: []u16) !void {
    if (width == 0 or out.len % width != 0 or (out.len / width) % 2 != 0) return error.InvalidDimensions;
    const height = out.len / width;
    var bits = @import("r6_crx.zig").Stream{ .bytes = payload };
    var value: i32 = 0;
    for (0..width) |column| {
        for (0..2) |parity| {
            var y = parity;
            // Eight hidden rows also contribute to the next column.
            while (y < height + 8) : (y += 2) {
                value += try difference(&bits);
                if (value < 0 or value > 4095) return error.InvalidSample;
                if (y < height) out[y * width + width - column - 1] = @intCast(value << 2);
            }
        }
    }
}

test "Sony 12-bit pairs and column predictors keep the 14-bit scale" {
    var pixels: [4]u16 = undefined;
    try pairs(&.{ 0x23, 0x61, 0x45, 0, 0xf0, 0xff }, &pixels);
    try std.testing.expectEqual([4]u16{ 0x123 * 4, 0x456 * 4, 0, 16380 }, pixels);
    try std.testing.expectError(error.InvalidDimensions, pairs(&.{ 0, 0 }, &pixels));
    // 111 is +1. Two columns, each with one visible and four hidden
    // samples on either side of the parity switch.
    const codes: [8]u8 = @splat(0xff);
    try columns(&codes, 2, &pixels);
    try std.testing.expectEqual([4]u16{ 44, 4, 64, 24 }, pixels);
    try std.testing.expectError(error.Truncated, columns(codes[0..7], 2, &pixels));
    try std.testing.expectError(error.InvalidSample, columns(&.{0xc0}, 2, &pixels));
}

pub fn uncompressed(payload: []const u8, out: []u16) !void {
    if (payload.len % 2 != 0 or payload.len / 2 != out.len) return error.InvalidDimensions;
    for (out, 0..) |*v, i| {
        v.* = std.mem.readInt(u16, payload[i * 2 ..][0..2], .little);
        if (v.* > 16383) return error.InvalidSample;
    }
}

/// Decode one complete strip including right padding.
pub fn decode(payload: []const u8, curve: [4]u16, out: []u16) !void {
    if (payload.len < 64 or payload.len % 32 != 0 or out.len != payload.len) return error.InvalidDimensions;
    const Jobs = struct {
        bytes: []const u8,
        pixels: []u16,
        lut: Levels,

        fn packets(self: *const @This(), _: []void, first: usize, end: usize) !void {
            for (first..end) |i| {
                try unpack(self.bytes[32 * i ..][0..32], &self.lut, self.pixels[32 * i ..][0..32]);
            }
        }
    };
    const jobs = Jobs{ .bytes = payload, .pixels = out, .lut = try levels(curve) };
    try @import("raw_blocks.zig").run(void, std.heap.page_allocator, 0, payload.len / 32, &jobs, Jobs.packets);
}

const test_curve = [4]u16{ 8000, 10400, 12900, 14100 };

test "ARW2 expansion preserves odd knees and codes above sensor white" {
    const lut = try levels(test_curve);
    try std.testing.expectEqualSlices(u16, &.{ 3196, 3200, 3208 }, lut[1299..1302]);
    try std.testing.expectEqualSlices(u16, &.{ 5696, 5708 }, lut[1612..1614]);
    try std.testing.expectEqualSlices(u16, &.{ 8092, 8116 }, lut[1762..1764]);
    try std.testing.expectEqual(16628, lut[2029]);
}

test "ARW2 interleaves both parities and consumes all fourteen differences" {
    // Synthetic even packet spans 245..372, with the high at index 0.
    // Odd spans 263..2047, with the low at index 1 and a final 112
    // difference that rounds beyond the representable 11-bit range.
    var bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, "74a90764403020140c074442b16034fc" ++ "ff3f884780d2f2fd804464b43b26bfe1");
    var out: [32]u16 = undefined;
    const lut = try levels(test_curve);
    try unpack(&bytes, &lut, &out);
    try std.testing.expectEqualSlices(u16, &.{
        744, 558,   492, 526,   494, 1166,  496, 1966,
        498, 3020,  500, 3084,  502, 3148,  504, 3608,
        506, 4120,  490, 5272,  508, 7916,  510, 10804,
        512, 11316, 514, 16948, 516, 17204, 742, 17204,
    }, &out);
}

test "ARW2 quantisation changes at each power of two and permits flat packets" {
    var bytes: [32]u8 = @splat(0);
    var out: [32]u16 = undefined;
    const lut = try levels(test_curve);
    for ([_]u16{ 0, 127, 128, 255, 256, 511, 512, 1023, 1024 }, [_]u16{ 0, 1, 2, 2, 4, 4, 8, 8, 16 }) |span, step| {
        // Low at 0, high at 15, first difference 1 except for a flat packet.
        const first: u32 = if (span == 0) 0 else 1 << 30;
        std.mem.writeInt(u32, bytes[0..4], first | (15 << 22) | (256 << 11) | (256 + span), .little);
        @memcpy(bytes[16..], bytes[0..16]);
        try unpack(&bytes, &lut, &out);
        try std.testing.expectEqual(2 * (256 + step), out[2]);
        try std.testing.expectEqual(lut[256 + span], out[31]);
    }
}

test "ARW2 rejects incomplete frames, invalid knees and impossible extrema" {
    var bytes: [32]u8 = @splat(0);
    var out: [32]u16 = undefined;
    try std.testing.expectError(error.InvalidDimensions, decode(&bytes, test_curve, &out));
    try std.testing.expectError(error.InvalidCurve, levels(.{ 8000, 8000, 12900, 14100 }));
    try std.testing.expectError(error.InvalidCurve, levels(.{ 8000, 10400, 12901, 14100 }));
    try std.testing.expectError(error.InvalidCurve, levels(.{ 8000, 10400, 12900, 16384 }));
    const lut = try levels(test_curve);
    try std.testing.expectError(error.InvalidPacket, unpack(&bytes, &lut, &out));
    std.mem.writeInt(u32, bytes[0..4], (15 << 22) | (1 << 11), .little);
    try std.testing.expectError(error.InvalidPacket, unpack(&bytes, &lut, &out));
}

test "Sony uncompressed reads 14-bit words and rejects excess bits or a short strip" {
    var out: [2]u16 = undefined;
    try uncompressed("\x34\x12\xff\x3f", &out);
    try std.testing.expectEqual([2]u16{ 0x1234, 16383 }, out);
    try std.testing.expectError(error.InvalidSample, uncompressed("\x00\x00\x00\x40", &out));
    try std.testing.expectError(error.InvalidDimensions, uncompressed("\x00\x00\x00", &out));
}
