//! Canon CRX. Lossless planes and the C-RAW low band
//! share the same adaptive Rice predictor and run coding.
const std = @import("std");

const mosaic = @import("r6_mosaic.zig");
const craw = @import("r6_craw.zig");
const Lossless = [4][]const u8;
const max_width = 12288;
const Strips = struct {
    first: Lossless,
    second: ?Lossless = null,
};
pub const Planes = union(enum) {
    lossless: Strips,
    compressed: craw.Tile,
};

pub fn parse(boxes: @import("r6_container.zig").Container) !Planes {
    if (boxes.tiles != 1 and boxes.tiles != 2) return error.InvalidTile;
    if (!boxes.compressed) return .{ .lossless = try lossless(boxes.raw, boxes.tiles) };
    return .{ .compressed = if (boxes.grid) try craw.parse(boxes.raw) else try craw.fixed(boxes.raw, boxes.tiles) };
}

fn word(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .big);
}

// All tile headers precede all payloads. Only the complete header is
// padded to a multiple of eight bytes.
fn lossless(data: []const u8, tiles: usize) !Strips {
    const start = if (tiles == 1) @as(usize, 112) else 216;
    if (data.len < start or (tiles == 1 and word(data[108..]) != 0)) return error.InvalidTile;
    var rest = data[start..];
    const first = try strip(data[0..108], &rest, 0);
    const second = if (tiles == 2) try strip(data[108..216], &rest, 1) else null;
    if (rest.len != 0) return error.InvalidTile;
    return .{ .first = first, .second = second };
}

fn strip(tile: []const u8, rest: *[]const u8, index: u32) !Lossless {
    const length = word(tile[4..]);
    if (word(tile) != 0xff010008 or word(tile[8..]) != index << 16 or length > rest.len) return error.InvalidTile;
    var payload = rest.*[0..length];
    rest.* = rest.*[length..];
    var planes: Lossless = undefined;
    for (&planes, 0..) |*data, i| {
        const comp = tile[12 + 24 * i ..];
        const size = word(comp[4..]);
        const flags = word(comp[20..]);
        const pad = flags & 7;
        if (word(comp) != 0xff020008 or word(comp[8..]) != (0x08000000 | i << 28) or
            word(comp[12..]) != 0xff030008 or word(comp[16..]) != size or
            size % 8 != 0 or size <= pad or size > payload.len) return error.InvalidComponent;
        if (flags & ~@as(u32, 7) != 0x00200000) return error.InvalidQuantiser;
        const end = size - pad;
        for (payload[end..size]) |byte| if (byte != 0) return error.BadPadding;
        data.* = payload[0..end];
        payload = payload[size..];
    }
    if (payload.len != 0) return error.InvalidTile;
    return planes;
}

pub fn decode(allocator: std.mem.Allocator, planes: Planes) ![]u16 {
    return decodeSensor(allocator, planes, mosaic.sensor_width, mosaic.sensor_height);
}

pub fn decodeSensor(allocator: std.mem.Allocator, planes: Planes, width: usize, height: usize) ![]u16 {
    if (width < 2 or width > max_width or height < 2 or height > max_width or (width | height) & 1 != 0) return error.InvalidDimensions;
    const pixels = try allocator.alloc(u16, width * height);
    errdefer allocator.free(pixels);
    const Jobs = struct {
        data: Strips,
        w: usize,
        h: usize,
        out: []u16,

        fn phases(self: *const @This(), _: []void, first: usize, end: usize) !void {
            const span = if (self.data.second != null) self.w / 2 else self.w;
            for (first..end) |i| {
                try plane(span, self.h, self.data.first[i], self.out, i, self.w);
                if (self.data.second) |other| try plane(span, self.h, other[i], self.out[span..], i, self.w);
            }
        }
    };
    switch (planes) {
        .lossless => |parts| {
            if (parts.second != null and width % 4 != 0) return error.InvalidDimensions;
            const jobs = Jobs{ .data = parts, .out = pixels, .w = width, .h = height };
            try @import("raw_blocks.zig").run(void, allocator, 0, 4, &jobs, Jobs.phases);
        },
        .compressed => |tile| try tile.decodeGrid(allocator, pixels, width / 2, height / 2),
    }
    return pixels;
}

pub const Stream = struct {
    bytes: []const u8,
    bit: usize = 0,

    // A Rice code has up to 41 unary zeros, a stop bit and a 21-bit
    // escape. A refill window need only cover the unary prefix.
    pub fn peek(s: Stream) u64 {
        const tail = s.bytes[s.bit / 8 ..];
        const n: u6 = @intCast(s.bit % 8);
        if (tail.len >= 8) return std.mem.readInt(u64, tail[0..8], .big) << n;
        var end: [8]u8 = @splat(0);
        @memcpy(end[0..tail.len], tail);
        return std.mem.readInt(u64, &end, .big) << n;
    }

    pub fn take(s: *Stream, count: u5) !u32 {
        if (count == 0) return 0;
        if (s.bit + count > s.bytes.len * 8) return error.Truncated;
        const window = s.peek();
        s.bit += count;
        return @intCast(window >> (-%@as(u6, count)));
    }

    pub fn finish(s: Stream) !void {
        if (s.bytes.len * 8 - s.bit >= 8 or s.peek() != 0) return error.BadPadding;
    }

    pub fn rice(s: *Stream, k: u4, comptime escape: u6, comptime bits: u5) !u32 {
        const zeros = @clz(s.peek());
        if (zeros > escape or s.bit + zeros >= s.bytes.len * 8) return error.BadCode;
        s.bit += zeros + 1;
        if (zeros == escape) return s.take(bits);
        return (@as(u32, zeros) << k) | try s.take(k);
    }
};

pub const Coding = struct {
    stream: Stream,
    k: u4 = 0,
    index: u5 = 0,

    // Runs start at one copy. The number of copies per continuation
    // doubles every four, then two, then one successful continuations.
    pub fn run(self: *Coding, remaining: usize) !usize {
        if (try self.stream.take(1) == 0) return 0;
        var length: usize = 1;
        while (length < remaining) {
            const i = self.index;
            const bits: u5 = if (i < 16) i / 4 else if (i < 24) i / 2 - 4 else i - 16;
            if (try self.stream.take(1) == 0) {
                length += try self.stream.take(bits);
                self.index -|= 1;
                if (length > remaining) return error.BadRun;
                break;
            }
            length += @as(usize, 1) << bits;
            if (length > remaining) return remaining;
            self.index +|= 1;
        }
        return length;
    }

    fn sample(self: *Coding, prediction: i32, slope: ?u32) !i32 {
        const u = try self.stream.rice(self.k, 41, 21);
        const value = prediction + signed(u);

        // No upper neighbour on the first line, no lookahead at right.
        const activity = if (slope) |g| g + u / 2 else u;
        self.adapt(activity);
        return value;
    }

    pub fn adapt(self: *Coding, activity: u32) void {
        const scale = @as(u32, 1) << self.k;
        if (activity < scale / 2) {
            self.k -|= 1;
        } else if (activity >= 3 * scale) {
            self.k +|= if (activity >= 6 * scale) @as(u4, 2) else 1;
        }
    }
};

pub fn signed(u: u32) i32 {
    const n: i32 = @intCast(u / 2);
    return if (u & 1 == 0) n else -1 - n;
}

// Decode in RGGB phase order, keeping just the preceding and current
// rows. The predictor is the median of left, above and the local gradient.
pub fn plane(width: usize, height: usize, bytes: []const u8, dest: anytype, phase: usize, stride: usize) !void {
    const low = @TypeOf(dest[0]) == i32;
    const columns = width / 2;
    var state = Coding{ .stream = .{ .bytes = bytes } };
    if (columns > max_width / 2) return error.InvalidDimensions;
    var rows: [2][max_width / 2]i32 = undefined;
    @memset(rows[1][0..columns], if (low) 0 else 8192);
    for (0..height / 2) |y| {
        const prev = &rows[1 - y % 2];
        const row = &rows[y % 2];
        var x: usize = 0;
        while (x < columns) {
            const left = if (x > 0) row[x - 1] else prev[0];
            const above = prev[x];
            var prediction = left;
            if (x + 1 < columns and left == above and above == prev[x + 1]) {
                const n = try state.run(columns - x);
                @memset(row[x..][0..n], left);
                x += n;
                if (x == columns) break;
                prediction = prev[x];
            } else if (y != 0 and x != 0) {
                prediction = std.math.clamp(left + above - prev[x - 1], @min(left, above), @max(left, above));
            }
            const slope = if (y != 0 and x + 1 < columns) @abs(prev[x + 1] - prev[x]) else null;
            row[x] = try state.sample(prediction, slope);
            if (low) {
                if (@abs(row[x]) > 32767) return error.BadSample;
            } else if (row[x] < 0 or row[x] > 16383) return error.BadSample;
            x += 1;
        }
        if (low) {
            @memcpy(dest[y * columns ..][0..columns], row[0..columns]);
        } else {
            const start = stride * (2 * y + phase / 2) + phase % 2;
            for (row[0..columns], 0..) |value, j| dest[start + 2 * j] = @intCast(value);
        }
    }
    try state.stream.finish();
}

test "lossless CRX handles a zero run, a signed difference and raw phase placement" {
    // At the 8192 seed, 0 declines the run. 001 is +1, then 1
    // repeats left. Row two starts with a two-pixel run (11).
    var raw: [4 * 4]u16 = @splat(0);
    try plane(4, 4, "\x1e", &raw, 3, 4);
    for (raw, 0..) |value, i| {
        try std.testing.expectEqual(@as(u16, if (i / 4 % 2 == 1 and i % 2 == 1) 8193 else 0), value);
    }
    try std.testing.expectError(error.BadPadding, plane(4, 4, "\x1f", &raw, 3, 4));
    try std.testing.expectError(error.BadPadding, plane(4, 4, "\x1e\x00", &raw, 3, 4));
    try std.testing.expectError(error.Truncated, plane(4, 4, "", &raw, 3, 4));
}

test "lossless CRX escape consumes a stop bit and 21 raw bits" {
    // Skip run, 41 zeros, one stop bit, and literal 15365 (-7683).
    var bits = Stream{ .bytes = &.{ 0, 0, 0, 0, 0, 0x20, 0x3c, 0x05 }, .bit = 1 };
    try std.testing.expectEqual(@as(u32, 15365), try bits.rice(0, 41, 21));
    try std.testing.expectEqual(@as(usize, 64), bits.bit);
    var invalid = Stream{ .bytes = &@as([8]u8, @splat(0)) };
    try std.testing.expectError(error.BadCode, invalid.rice(0, 41, 21));
    var raw: [4]u16 = undefined;
    try std.testing.expectError(error.BadSample, plane(2, 2, "\x00\x00\x00\x00\x00\x40\x80\x00", &raw, 0, 2));
}

test "lossless CRX rejects inconsistent sizes, phases and alignment padding" {
    var tile: [112 + 4 * 8]u8 = @splat(0);
    std.mem.writeInt(u32, tile[0..4], 0xff010008, .big);
    std.mem.writeInt(u32, tile[4..8], 32, .big);
    for (0..4) |i| {
        const part = tile[12 + i * 24 ..];
        for ([_]u32{ 0xff020008, 8, @intCast(0x08000000 | i << 28), 0xff030008, 8, 0x00200007 }, 0..) |v, j| {
            std.mem.writeInt(u32, part[j * 4 ..][0..4], v, .big);
        }
        tile[112 + i * 8] = 0xc0;
    }
    var unknown = tile;
    unknown[33] = 0x28;
    try std.testing.expectError(error.InvalidQuantiser, lossless(&unknown, 1));
    const planes = try lossless(&tile, 1);
    for (planes.first) |part| try std.testing.expectEqualSlices(u8, "\xc0", part);
    // Only the end of the combined header is aligned. Each tile has
    // its own predictor, but both write to the full sensor stride.
    var pair = tile[0..108].* ++ tile[0..108].* ++ tile[112..].* ++ tile[112..].*;
    pair[117] = 1;
    for (0..4) |phase| pair[248 + phase * 8] = 0x18;
    const joined = try lossless(&pair, 2);
    const pixels = try decodeSensor(std.testing.allocator, .{ .lossless = joined }, 8, 2);
    defer std.testing.allocator.free(pixels);
    for (pixels, 0..) |v, x| try std.testing.expectEqual(@as(u16, if (x % 8 < 4) 8192 else 8193), v);
    for (0..pair.len) |end| {
        if (lossless(pair[0..end], 2)) |_| return error.AcceptedCut else |_| {}
    }
    pair[117] = 0;
    try std.testing.expectError(error.InvalidTile, lossless(&pair, 2));
    for ([_]usize{ 1, 7, 11, 19, 20, 24, 31, 32, 108, 113, tile.len - 1 }) |i| {
        var altered = tile;
        altered[i] ^= 1;
        if (lossless(&altered, 1)) |_| return error.ExpectedRejection else |_| {}
    }
    try std.testing.expectError(error.InvalidTile, lossless(tile[0..111], 1));
}

test "lossless CRX runs at the end of a row and truncated escapes" {
    var partial = Coding{ .index = 8, .stream = .{ .bytes = "\xb0" } };
    try std.testing.expectError(error.BadRun, partial.run(3));
    var whole = Coding{ .index = 8, .stream = .{ .bytes = "\xc0" } };
    try std.testing.expectEqual(@as(usize, 3), try whole.run(3));
    try std.testing.expectEqual(@as(u5, 8), whole.index);
    var short = Stream{ .bytes = &.{ 0, 0, 0, 0, 0, 0x40 } };
    try std.testing.expectError(error.Truncated, short.rice(0, 41, 21));
}
