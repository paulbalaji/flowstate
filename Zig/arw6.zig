//! Sony compressed RAW 2. Each tile holds three 5/3 pyramids and a green
//! difference plane. See docs/raw-profiles.md for the format references.
const std = @import("std");
const Bits = @import("r6_crx.zig").Stream;
const Allocator = std.mem.Allocator;
const read = std.mem.readInt;

fn depth(bits: *Bits, previous: u5) !u5 {
    if (try bits.take(1) == 0) return previous;
    if (try bits.take(1) == 0) return increase(bits, previous);
    var d = previous -| 1;
    while (d != 0 and try bits.take(1) == 0) d -= 1;
    return d;
}

fn increase(bits: *Bits, previous: u5) !u5 {
    const next = @clz(bits.peek()) + 1 + @as(usize, previous);
    if (next > 16) return error.InvalidCode;
    _ = try bits.take(@intCast(next - previous));
    return @intCast(next);
}

// Four magnitudes, the following group's depth, then signs of non-zero
// coefficients. Runs and adaptation restart at each subband row.
fn coefficients(bits: *Bits, row: []i32, q: u4) !void {
    if (q > 4) return error.InvalidQuantiser;
    var n = try depth(bits, 0);
    var x: usize = 0;
    while (x < row.len) {
        if (n == 0) {
            const left = (row.len - x + 3) / 4;
            const limit = @bitSizeOf(usize) - @clz(left - 1);
            const zeros = @clz(bits.peek());
            const run = if (zeros >= limit) blk: {
                _ = try bits.take(@intCast(limit));
                break :blk left;
            } else blk: {
                _ = try bits.take(@intCast(zeros + 1));
                break :blk (@as(usize, 1) << @intCast(zeros)) + try bits.take(@intCast(zeros));
            };
            const end = @min(row.len, x + run * 4);
            @memset(row[x..end], 0);
            if (end == row.len) return;
            x = end;
            n = try increase(bits, 0);
        }
        var samples: [4]i32 = undefined;
        for (&samples) |*v| {
            const a: i32 = @intCast(try bits.take(n));
            v.* = if (a == 0 or q == 0) a else (((2 * a + 1) << (q - 1)) - (a & 1));
        }
        if (x + 4 < row.len) n = try depth(bits, n);
        for (&samples) |*v| if (v.* != 0 and try bits.take(1) != 0) {
            v.* = -v.*;
        };
        const len = @min(row.len - x, 4);
        @memcpy(row[x..][0..len], samples[0..len]);
        x += 4;
    }
}

const Plane = struct {
    data: []i32,
    width: usize,

    fn init(a: Allocator, w: usize, h: usize) !Plane {
        return .{ .data = try a.alloc(i32, w * h), .width = w };
    }
    fn row(p: Plane, y: usize) []i32 {
        return p.data[y * p.width ..][0..p.width];
    }
    fn height(p: Plane) usize {
        return p.data.len / p.width;
    }
};

// Eight rows per half, except at the sensor boundaries. Count whole
// residual rows in the first half. The three low-pass grids are anchored
// to that boundary, including on a crop that starts on an odd line.
const Grid = struct {
    first: usize,
    phases: [3]usize,

    fn readFirst(a: Allocator, bytes: []const u8, width: usize) !Grid {
        if (bytes.len < 32 or bytes[6] != 0x40) return error.InvalidPacket;
        const start = 16 + @as(usize, read(u16, bytes[0..2], .big)) * 16;
        const len = read(u16, bytes[16..18], .big);
        if (start < 32 or start + len > bytes.len) return error.InvalidPacket;
        const row = try a.alloc(i32, width);
        defer a.free(row);
        var bits = Bits{ .bytes = bytes[start..][0..len] };
        var first: usize = 0;
        while (len * @as(usize, 8) - bits.bit >= 8) {
            if (first == 8) return error.InvalidPacket;
            try coefficients(&bits, row, @intCast(bytes[18] >> 4));
            first += 1;
        }
        if (first == 0) return error.InvalidPacket;
        const origin = (first + 4) % 8;
        return .{ .first = first, .phases = .{ origin & 1, (origin >> 1) & 1, origin >> 2 } };
    }

    fn rows(self: Grid, end: usize, level: usize) [3]usize {
        var low = end;
        var high: usize = 0;
        for (self.phases[0..level]) |phase| {
            const next = lows(low, phase);
            high = low - next;
            low = next;
        }
        return .{ low, high, high };
    }
};

fn lows(n: usize, phase: usize) usize {
    return (n + 1 - phase) / 2;
}

fn words(d: []const u8) usize {
    return @as(usize, read(u24, d[0..3], .big)) * 16;
}

fn packet(a: Allocator, bytes: []const u8, group: usize, w: usize, h: usize, grid: Grid) ![3]Plane {
    const count: usize = if (group == 0 or group == 4) 1 else 3;
    const levels = [5]usize{ 3, 3, 2, 1, 0 };
    const level = levels[group];
    if (bytes.len < 16 or bytes[5] != 0x40 or bytes[6] != count * 64) return error.InvalidPacket;
    const start = 16 + @as(usize, read(u16, bytes[0..2], .big)) * 16;
    const halves: usize = read(u16, bytes[7..9], .big);
    if (start + words(bytes[2..]) != bytes.len or halves != 1 + (h - grid.first + 7) / 8 or
        halves * (16 + 4 * count) > 8 * (start - 16)) return error.InvalidPacket;
    var index = Bits{ .bytes = bytes[16..start] };
    var rest = bytes[start..];
    var result: [3]Plane = undefined;
    var previous: [3]usize = @splat(0);
    const sizes = grid.rows(h, level);
    for (0..count) |c| result[c] = try Plane.init(a, w >> @intCast(level), sizes[c]);
    for (0..halves) |i| {
        const heights = grid.rows(@min(h, grid.first + 8 * i), level);
        const len = try index.take(16);
        if (len > rest.len) return error.Truncated;
        var bits = Bits{ .bytes = rest[0..len] };
        rest = rest[len..];
        for (0..count) |c| {
            const q: u4 = @intCast(try index.take(4));
            for (previous[c]..heights[c]) |y| try coefficients(&bits, result[c].row(y), q);
            previous[c] = heights[c];
        }
        if (bits.bytes.len * 8 - bits.bit >= 8) return error.InvalidPadding;
    }
    if (rest.len >= 16) return error.InvalidPadding;
    return result;
}

// Reconstruct vertical pairs first. An odd phase starts with a high
// sample, so its first and last neighbours mirror differently.
fn vertical(a: Allocator, lo: Plane, hi: Plane, phase: usize) !Plane {
    const h = lo.height() + hi.height();
    if (lo.width != hi.width or lows(h, phase) != lo.height() or h < 2) return error.InvalidDimensions;
    const out = try Plane.init(a, lo.width, h);
    if (phase == 0) {
        @import("r6_craw.zig").lift(lo.data, hi.data, out.data, h, lo.width);
    } else {
        for (0..lo.height()) |y| {
            for (out.row(2 * y + 1), lo.row(y), hi.row(y), hi.row(@min(y + 1, hi.height() - 1))) |*v, l, x, z| v.* = l - ((x + z + 2) >> 2);
        }
        for (0..hi.height()) |y| {
            const left = if (y == 0) 1 else 2 * y - 1;
            for (out.row(2 * y), hi.row(y), out.row(left), out.row(if (2 * y + 1 < h) 2 * y + 1 else left)) |*v, d, x, z| v.* = d + ((x + z) >> 1);
        }
    }
    return out;
}

fn component(a: Allocator, dest: Allocator, streams: *const [5][3][]const u8, c: usize, w: usize, h: usize, grid: Grid) !Plane {
    var base = (try packet(a, streams[0][c], 0, w, h, grid))[0];
    for (0..base.height()) |y| {
        var value: i32 = if (c == 0) 2048 else 0;
        for (base.row(y)) |*v| {
            value += v.*;
            if (value < -65536 or value > 65535) return error.InvalidSample;
            v.* = value;
        }
    }
    for (1..4) |g| {
        const hl, const lh, const hh = try packet(a, streams[g][c], g, w, h, grid);
        const phase = grid.phases[3 - g];
        const low = try vertical(a, base, lh, phase);
        const high = try vertical(a, hl, hh, phase);
        if (low.height() != high.height() or low.width != high.width) return error.InvalidDimensions;
        base = try Plane.init(if (g == 3) dest else a, 2 * low.width, low.height());
        for (0..low.height()) |y| @import("r6_craw.zig").lift(low.row(y), high.row(y), base.row(y), base.width, 1);
    }
    return base;
}

// The first codes are already linear. Invert the logarithmic knots in
// double 14-bit units, then round once into the file's black/white scale.
fn curve() [4096]u16 {
    @setEvalBranchQuota(200000);
    var table: [4096]u16 = undefined;
    var k: f64 = 11;
    var left: f64 = 1408;
    var right: f64 = 356.89 + 655.646 * @log(6.0);
    for (&table, 0..) |*v, i| {
        const x: f64 = @floatFromInt(i);
        if (x > right) {
            k += 1;
            left = right;
            right = 356.89 + 655.646 * @log(k - 5);
        }
        v.* = @intFromFloat(@round(if (i <= 1408) x / 2 else 64 * (k + (x - left) / (right - left))));
    }
    return table;
}
const linear = curve();

fn code(v: i32) u16 {
    return linear[@intCast(std.math.clamp(v, 0, 4095))];
}

fn tile(data: []const u8, w: usize, h: usize, pitch: usize, out: []u16) !void {
    if (data.len < 128 or !(std.mem.eql(u8, data[0..4], "A000") or std.mem.eql(u8, data[0..4], "0000")) or
        read(u16, data[8..10], .big) != w * 2 or read(u16, data[10..12], .big) != h or
        read(u16, data[12..14], .big) & 0x3f0 != 0x100 or read(u16, data[14..16], .big) != 0x6e00) return error.InvalidTile;
    var streams: [5][3][]const u8 = undefined;
    var rest = data[128..];
    for (0..5) |g| {
        const header = data[48 + g * 16 ..][0..16];
        const count: usize = if (g == 4) 1 else 3;
        if (header[0] != count) return error.InvalidDirectory;
        const start = rest.len;
        for (0..count) |c| {
            const n = words(header[1 + 3 * c ..]);
            if (n > rest.len) return error.Truncated;
            streams[g][c] = rest[0..n];
            rest = rest[n..];
        }
        if (start - rest.len != words(data[16 + 3 * g ..])) return error.InvalidTile;
    }
    if (rest.len >= 512) return error.InvalidPadding;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const grid = try Grid.readFirst(a, streams[4][0], w);
    var planes: [3]Plane = undefined;
    for (&planes, 0..) |*p, c| {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        p.* = try component(scratch.allocator(), a, &streams, c, w, h, grid);
        if (p.width != w or p.height() != h) return error.InvalidDimensions;
    }
    const green, const red, const blue = planes;
    const residual = (try packet(a, streams[4][0], 4, w, h, grid))[0];
    for (0..h) |y| {
        const prev = residual.row(y -| 1);
        const row = residual.row(y);
        for (green.row(y), 0..) |*v, x| {
            const next = @min(x + 1, w - 1);
            v.* -= (prev[x] + prev[next] + row[x] + row[next] + 4) >> 3;
        }
    }
    for (0..h) |y| {
        const row = green.row(y);
        const below = green.row(@min(y + 1, h - 1));
        const top = out[2 * y * pitch ..];
        const bottom = top[pitch..];
        for (row, 0..) |g1, x| {
            const prev = x -| 1;
            const g2 = ((row[prev] + g1 + below[prev] + below[x]) >> 2) + residual.row(y)[x];
            const mean = (std.math.clamp(g1, 0, 4095) + std.math.clamp(g2, 0, 4095)) >> 1;
            top[2 * x] = code(mean + 2 * red.row(y)[x]);
            top[2 * x + 1] = code(g1);
            bottom[2 * x] = code(g2);
            bottom[2 * x + 1] = code(mean + 2 * blue.row(y)[x]);
        }
    }
}

pub fn decode(data: []const u8, pitch: usize, out: []u16) !void {
    if (data.len < 512 or pitch == 0 or out.len % pitch != 0 or out.len > 80000000) return error.InvalidDimensions;
    const count = read(u64, data[0..8], .little);
    if (count != 1 and count != 4) return error.UnsupportedArw;
    var x: usize = 0;
    var y: usize = 0;
    const height = out.len / pitch;
    for (0..count) |i| {
        const r = data[8 + 24 * i ..];
        const offset = read(u64, r[0..8], .little);
        const end = if (i + 1 < count) read(u64, r[24..32], .little) else data.len;
        const w: usize = read(u32, r[16..20], .little);
        const h: usize = read(u32, r[20..24], .little);
        if (offset < 512 or offset >= end or end > data.len or read(u32, r[8..12], .little) != x or read(u32, r[12..16], .little) != y or
            w < 16 or w % 16 != 0 or h < 16 or h % 2 != 0 or w > pitch - x or h > height - y) return error.InvalidTile;
        if (y != 0 and w != read(u32, data[24 + 24 * (i - 1) ..][0..4], .little)) return error.InvalidTile;
        try tile(data[offset..end], w / 2, h / 2, pitch, out[y * pitch + x ..]);
        y += h;
        if (y == height) {
            x += w;
            y = 0;
        }
    }
    if (x != pitch or y != 0) return error.InvalidTile;
}

test "Sony wavelet groups keep signs after the depth code and bound runs" {
    // Depth one (101), magnitudes 1011, signs 010. Then a zero row.
    var bits = Bits{ .bytes = "\xb6\x80" };
    var row: [4]i32 = undefined;
    try coefficients(&bits, &row, 1);
    try std.testing.expectEqual([4]i32{ 2, 0, -2, 2 }, row);
    try coefficients(&bits, &row, 0);
    try std.testing.expectEqual([4]i32{ 0, 0, 0, 0 }, row);
    var cut = Bits{ .bytes = "\xb6" };
    try std.testing.expectError(error.Truncated, coefficients(&cut, &row, 0));
    var bad = Bits{ .bytes = "\x80\x00\x00" };
    try std.testing.expectError(error.InvalidCode, coefficients(&bad, &row, 0));
}

test "Sony wavelet tile offsets and packet lengths stay inside the strip" {
    var data: [640]u8 = @splat(0);
    var out: [16 * 24]u16 = undefined;
    data[0] = 1;
    data[9] = 2;
    data[24] = 16;
    data[28] = 24;
    try std.testing.expectError(error.InvalidDimensions, decode(data[0..511], 16, &out));
    try std.testing.expectError(error.InvalidTile, decode(data[0..512], 16, &out));
    data[15] = 1;
    try std.testing.expectError(error.InvalidTile, decode(&data, 16, &out));
    data[15] = 0;
    @memcpy(data[512..528], "0000\x00\x00\x00\x01\x00\x10\x00\x0c\x3d\x00\x6e\x00");
    data[560] = 3;
    data[563] = 1;
    try std.testing.expectError(error.Truncated, decode(&data, 16, &out));
}

test "Sony wavelet grids follow the first residual rows in full and cropped tiles" {
    // A zero run over 512 coefficients takes one depth and seven run bits.
    var bytes: [48]u8 = @splat(0);
    bytes[1] = 1;
    bytes[6] = 0x40;
    for ([_]u8{ 2, 4, 5 }, [_][3]usize{ .{ 0, 1, 1 }, .{ 0, 0, 0 }, .{ 1, 0, 0 } }) |n, phases| {
        bytes[17] = n;
        const grid = try Grid.readFirst(std.testing.allocator, &bytes, 512);
        try std.testing.expectEqual(n, grid.first);
        try std.testing.expectEqual(phases, grid.phases);
    }
    bytes[17] = 9;
    try std.testing.expectError(error.InvalidPacket, Grid.readFirst(std.testing.allocator, &bytes, 512));
}
