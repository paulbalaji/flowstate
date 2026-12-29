//! R6 Mark III C-RAW. One 14-bit tile, four RGGB components and
//! three levels of integer 5/3 wavelets. All four share a step map.
const std = @import("std");
const crx = @import("r6_crx.zig");
const mosaic = @import("r6_mosaic.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Bands = [10]Bytes;

fn word(data: Bytes) u32 {
    return std.mem.readInt(u32, data[0..4], .big);
}

fn payload(rest: *Bytes, size: usize, pad: usize) !Bytes {
    if (size > rest.len or size % 8 != 0 or pad > 7 or pad >= size) return error.InvalidBand;
    for (rest.*[size - pad .. size]) |byte| if (byte != 0) return error.BadPadding;
    const bytes = rest.*[0 .. size - pad];
    rest.* = rest.*[size..];
    return bytes;
}

pub fn parse(data: Bytes) !Tile {
    const header = 872;
    if (data.len < header or word(data) != 0xff110010 or word(data[4..]) != data.len - header or
        word(data[8..]) != 0x4000 or word(data[16..]) & 0xffff != 0 or word(data[868..]) != 0) return error.InvalidTile;
    var rest = data[header..];
    const pad = word(data[16..]) >> 16;
    var tile: Tile = undefined;
    tile.grid = try payload(&rest, @as(usize, word(data[12..])) + pad, pad);
    for (&tile.components, 0..) |*bands, phase| {
        const c = data[20 + 212 * phase ..];
        if (word(c) != 0xff120008 or word(c[8..]) != (phase << 28 | 0x08000000)) return error.InvalidComponent;
        const start = rest.len;
        for (bands, 0..) |*band, i| {
            const b = c[12 + 20 * i ..];
            // The four coarsest bands use unit steps. Finer bands use
            // 1/2, 1 or 2 times the local step according to direction.
            const scale = [_]u32{ 0, 0, 0, 0, 4, 4, 8, 8, 8, 16 };
            if (word(b) != 0xff130010 or word(b[8..]) != (i << 28 | scale[i]) or
                word(b[12..]) != @intFromBool(i < 4) or word(b[16..]) & 0xffff != 0) return error.InvalidBand;
            band.* = try payload(&rest, word(b[4..]), word(b[16..]) >> 16);
        }
        if (start - rest.len != word(c[4..])) return error.InvalidComponent;
    }
    if (rest.len != 0) return error.InvalidTile;
    return tile;
}

pub const Tile = struct {
    grid: Bytes,
    components: [4]Bands,

    pub fn decode(self: Tile, allocator: Allocator, out: []u16) !void {
        return self.decodeGrid(allocator, out, mosaic.sensor_width / 2, mosaic.sensor_height / 2);
    }

    fn decodeGrid(self: Tile, allocator: Allocator, out: []u16, comptime width: usize, comptime height: usize) !void {
        const cols = (width + 7) / 8;
        const rows = height / 2;
        if (out.len != width * height * 4) return error.InvalidDimensions;
        const grid = try allocator.alloc(i32, cols * rows);
        defer allocator.free(grid);
        try quantisation(self.grid, grid, cols);
        const work = try allocator.alloc(i32, width * height);
        defer allocator.free(work);
        const scratch = try allocator.alloc(i32, width * height);
        defer allocator.free(scratch);
        // Each detail stream has its own Rice state. The three bands at
        // each level follow the whole coarser rectangle in work, so all
        // ten streams can be decoded before the first lifting step.
        const Jobs = struct {
            bands: Bands,
            grid: []const i32,
            work: []i32,

            fn unpack(job: *const @This(), _: []void, first: usize, end: usize) !void {
                for (first..end) |i| {
                    if (i == 0) {
                        try crx.plane(2 * cols, 2 * ((rows + 3) / 4), job.bands[0], job.work[0 .. cols * ((rows + 3) / 4)], 0);
                        continue;
                    }
                    const step = ([_]usize{ 4, 2, 1 })[(i - 1) / 3];
                    const w = width / step;
                    const h = height / step;
                    const left = (w + 1) / 2;
                    const top = (h + 1) / 2;
                    const dir = (i - 1) % 3;
                    const start = switch (dir) {
                        0 => left * top,
                        1 => w * top,
                        else => w * top + left * (h / 2),
                    };
                    const bw = if (dir == 1) left else w / 2;
                    const bh = if (dir == 0) top else h / 2;
                    const band = job.work[start..][0 .. bw * bh];
                    try detail(job.bands[i], band, bw);
                    if (step != 4) try dequantise(band, bw, job.grid, step, dir == 2);
                }
            }
        };
        for (self.components, 0..) |bands, phase| {
            const jobs = Jobs{ .bands = bands, .grid = grid, .work = work };
            try @import("raw_blocks.zig").run(void, allocator, 0, bands.len, &jobs, Jobs.unpack);
            for ([_]usize{ 4, 2, 1 }) |step| {
                const w = width / step;
                const h = height / step;
                const left = (w + 1) / 2;
                const top = (h + 1) / 2;
                // Bands occupy consecutive rectangles LL, HL, LH, HH.
                // Undo the horizontal lifting first, then the vertical.
                for (0..h) |y| {
                    const first = if (y < top) 0 else top * w;
                    const n = if (y < top) top else h / 2;
                    const row = if (y < top) y else y - top;
                    lift(work[first + row * left ..], work[first + n * left + row * (w / 2) ..], scratch[y * w ..], w, 1);
                }
                lift(scratch, scratch[top * w ..], work, h, w);
            }
            for (0..height) |y| {
                const start = (2 * y + phase / 2) * (width * 2) + phase % 2;
                for (work[y * width ..][0..width], 0..) |v, x| out[start + 2 * x] = @intCast(std.math.clamp(v + 8192, 0, 16383));
            }
        }
    }
};

// One quantiser per 8 columns and 2 rows of a component. Median
// prediction as in the base band, with a shorter escape and no runs.
fn quantisation(data: Bytes, grid: []i32, cols: usize) !void {
    const rows = grid.len / cols;
    var state = crx.Coding{ .stream = .{ .bytes = data } };
    for (0..rows) |y| {
        const row = grid[y * cols ..][0..cols];
        const prev = grid[(y -| 1) * cols ..][0..cols];
        for (row, 0..) |*q, x| {
            const left = if (x != 0) row[x - 1] else if (y != 0) prev[0] else 4;
            const prediction = if (y == 0 or x == 0) left else std.math.clamp(left + prev[x] - prev[x - 1], @min(left, prev[x]), @max(left, prev[x]));
            const code = try state.stream.rice(state.k, 23, 8);
            q.* = prediction + crx.signed(code);
            if (q.* < 0 or q.* > 63) return error.InvalidQuantiser;
            state.adapt(if (y != 0 and x + 1 < cols) code / 2 + @abs(prev[x + 1] - prev[x]) else code);
            state.k = @min(state.k, 7);
        }
    }
    try state.stream.finish();
}

// Detail bands store signed coefficients directly. In an all-zero
// neighbourhood a run is followed by a guaranteed non-zero symbol.
fn detail(data: Bytes, band: []i32, w: usize) !void {
    var state = crx.Coding{ .stream = .{ .bytes = data } };
    var next: [mosaic.sensor_width / 4]u4 = @splat(0);
    for (0..band.len / w) |y| {
        const row = band[y * w ..][0..w];
        const prev = band[(y -| 1) * w ..][0..w];
        var x: usize = 0;
        while (x < w) {
            const run = x + 1 < w and (x == 0 or row[x - 1] == 0) and (y == 0 or (prev[x] == 0 and prev[x + 1] == 0));
            if (run) {
                const n = try state.run(w - x);
                @memset(row[x..][0..n], 0);
                @memset(next[x..][0..n], 0);
                x += n;
                if (x == w) break;
            }
            const code = try state.stream.rice(state.k, 41, 21);
            row[x] = crx.signed(code + @as(u32, @intFromBool(run)));
            if (@abs(row[x]) > 32767) return error.BadSample;
            state.adapt(code);
            if (y != 0 and x + 1 < w and next[x + 1] > state.k +| 1) state.k += 1;
            next[x] = state.k;
            x += 1;
        }
    }
    try state.stream.finish();
}

fn dequantise(band: []i32, w: usize, grid: []const i32, step: usize, diagonal: bool) !void {
    // CRX uses the six inverse-quantiser factors from HEVC (ITU-T H.265).
    // The CRX QP mapping was identified in LibRaw crx.cpp
    // (crxMakeQStep). A six-index rise doubles the step, with 6 fractional
    // bits. Each cell covers 8 x 2 component samples before subsampling.
    const units = [_]i32{ 40, 45, 51, 57, 64, 72 };
    const span = 4 / step;
    const pitch = (w + span - 1) / span;
    for (0..band.len / w) |y| {
        const row = band[y * w ..][0..w];
        const start = y * step * pitch;
        for (grid[start..][0..pitch], 0..) |top, x| {
            const index: usize = @intCast(if (step == 1) top else @divFloor(top + grid[start + pitch + x], 2));
            const unit = units[index % 6] << @intCast(index / 6);
            const horizontal = @divFloor(unit, 64);
            const divisor: i32 = @intCast(step);
            const multiplier = @max(1, @divFloor(if (diagonal) horizontal * 2 else horizontal, divisor));
            for (row[x * span .. @min(w, (x + 1) * span)]) |*v| {
                v.* *= multiplier;
                if (@abs(v.*) > 65535) return error.BadSample;
            }
        }
    }
}

// Horizontal lifting advances one site at a time. For vertical lifting
// process a whole row together, keeping both neighbours contiguous.
pub inline fn lift(low: []const i32, high: []const i32, out: []i32, n: usize, span: usize) void {
    for (0..(n + 1) / 2) |i| {
        const a = high[(i -| 1) * span ..][0..span];
        const b = high[@min(i, n / 2 - 1) * span ..][0..span];
        const dst = out[2 * i * span ..][0..span];
        for (dst, low[i * span ..][0..span], a, b) |*v, base, x, y| v.* = base - ((x + y + 2) >> 2);
    }
    for (0..n / 2) |i| {
        const a = out[2 * i * span ..][0..span];
        const b = if (2 * i + 2 < n) out[(2 * i + 2) * span ..][0..span] else a;
        const dst = out[(2 * i + 1) * span ..][0..span];
        for (dst, high[i * span ..][0..span], a, b) |*v, base, x, y| v.* = base + ((x + y) >> 1);
    }
}

test "C-RAW detail run, signed steps and symmetric wavelet boundaries" {
    // One zero, -1 after the run, +1 and an ordinary zero.
    var band: [4]i32 = undefined;
    try detail("\xa6", &band, 4);
    try std.testing.expectEqual([4]i32{ 0, -1, 1, 0 }, band);
    try std.testing.expectError(error.BadPadding, detail("\xa7", &band, 4));
    try std.testing.expectError(error.Truncated, detail("", &band, 4));
    try dequantise(&band, 4, &.{36}, 1, false);
    try std.testing.expectEqual([4]i32{ 0, -40, 40, 0 }, band);

    const low = [_]i32{ 12, 6, -5 };
    const high = [_]i32{ 3, -2 };
    var out: [5]i32 = undefined;
    lift(&low, &high, &out, 5, 1);
    try std.testing.expectEqual([5]i32{ 10, 11, 6, -1, -4 }, out);
    lift(&low, &high, &out, 4, 1);
    try std.testing.expectEqualSlices(i32, &.{ 10, 11, 6, 4 }, out[0..4]);
}

test "C-RAW rejects a truncated tile or a band consuming its padding" {
    try std.testing.expectError(error.InvalidTile, parse(&@as([871]u8, @splat(0))));
    var rest: Bytes = &@as([8]u8, @splat(0));
    try std.testing.expectError(error.InvalidBand, payload(&rest, 16, 0));
    try std.testing.expectError(error.InvalidBand, payload(&rest, 8, 8));
    rest = "\x00\x00\x00\x00\x00\x00\x00\x01";
    try std.testing.expectError(error.BadPadding, payload(&rest, 8, 1));
}

test "C-RAW tile reconstructs the four independent Bayer phases across three levels" {
    // One quantiser column and four rows with no change from the seed.
    // One LL code per phase (+1, -1, 0, +2), then zero detail at each size.
    var tile = Tile{ .grid = "\xf0", .components = undefined };
    for (&tile.components, [_]Bytes{ "\x20", "\x40", "\x80", "\x08" }) |*component, ll| {
        component.* = .{ ll, "\x80", "\x80", "\x80", "\xf0", "\xf0", "\xf0", "\xff\xf8", "\xff\xf8", "\xff\xf8" };
    }
    var raw: [16 * 16]u16 = undefined;
    try tile.decodeGrid(std.testing.allocator, &raw, 8, 8);
    for (raw, 0..) |code, i| {
        const expected = [_][2]u16{ .{ 8193, 8191 }, .{ 8192, 8194 } };
        try std.testing.expectEqual(expected[i / 16 % 2][i % 2], code);
    }
    for (tile.components, 0..) |bands, phase| {
        for (bands, 0..) |stream, i| {
            var damaged = tile;
            var extended: [3]u8 = @splat(0);
            @memcpy(extended[0..stream.len], stream);
            damaged.components[phase][i] = extended[0 .. stream.len + 1];
            try std.testing.expectError(error.BadPadding, damaged.decodeGrid(std.testing.allocator, &raw, 8, 8));
        }
    }
}

test "C-RAW vertical lifting keeps adjacent columns independent through odd and even edges" {
    const low = [_]i32{ 12, -12, 6, -6, -5, 5 };
    const high = [_]i32{ 3, -3, -2, 2 };
    for ([_]usize{ 4, 5 }) |n| {
        var out: [10]i32 = undefined;
        lift(&low, &high, &out, n, 2);
        for (0..2) |x| {
            var column: [5]i32 = undefined;
            lift(&.{ low[x], low[2 + x], low[4 + x] }, &.{ high[x], high[2 + x] }, &column, n, 1);
            for (0..n) |y| try std.testing.expectEqual(column[y], out[2 * y + x]);
        }
    }
}
